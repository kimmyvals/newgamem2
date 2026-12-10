--!strict
--[[
	TableSim: pure 2D air hockey physics on the table-local XZ plane.

	No Roblox globals: runs identically in Roblox and Lune. Match flow (score,
	serves, phases) lives in MatchRules; this module is physics only.

	Coordinates: table centered at (0, 0). +X right, -Z far end (side 2),
	+Z near end (side 1 / local player). Side 1 mallet lives on z >= malletR,
	side 2 mirrors on z <= -malletR. The four corners are cut by 45° chamfers
	(|x| + |z| <= halfW + halfL - cornerChamfer). Goals are open slots of
	goalWidth in the end walls leading into a pocket goalPocketDepth deep.

	Substep order (hard-blocker ordering):
	  1. mallets move toward their input targets (maxMalletMoveSpeed), clamped
	     inside their half; the intended (pre-pushback) position feeds the
	     strike velocity before any collision runs
	  2. resolveMalletPuck: swept puck-vs-mallet impacts, then any residual
	     overlap pushes only the mallet back; 50/50 separation
	  3. resolveWallsAndChamfers + resolveGoalposts (+ goal detection)
	  4. resolveWallPinch: a puck held by a wall never moves through a mallet;
	     only the mallet is pushed back, the puck slides along the wall
	  5. final safety net, then a last mallet-only separation pass so no
	     substep ends with the puck embedded in a mallet
]]

local TableConfig = require("./TableConfig")

export type Config = TableConfig.Config

export type MalletInput =
	{ mode: "direct", targetX: number, targetZ: number }
	| { mode: "pad", deltaX: number, deltaZ: number }

export type EventKind = "malletHit" | "wallHit" | "goal"

export type SimEvent = {
	kind: EventKind,
	side: number?,
	speed: number,
	x: number,
	z: number,
}

export type MalletState = {
	side: number,
	active: boolean,
	x: number,
	z: number,
	prevX: number,
	prevZ: number,
	targetX: number,
	targetZ: number,
	homeX: number,
	homeZ: number,
	-- Rolling strike velocity over config.velocityWindowSec, clamped to
	-- config.maxMalletStrikeSpeed (impact impulse only; not movement)
	strikeVX: number,
	strikeVZ: number,
	minX: number,
	maxX: number,
	minZ: number,
	maxZ: number,
	-- Ring buffer of recent positions
	histX: { number },
	histZ: { number },
	histT: { number },
	histHead: number,
	histCount: number,
}

export type SimState = {
	config: Config,
	time: number,
	puckX: number,
	puckZ: number,
	puckVX: number,
	puckVZ: number,
	mallets: { MalletState },
	-- Puck frozen in place (kickoff hold / goal pocket); mallets still blocked by it.
	puckHeld: boolean,
	-- Side that scored while the puck sits in a goal pocket (nil while live).
	goalSide: number?,
	-- Incremented on every discontinuous reset so renderers can snap.
	teleportCount: number,
	stallTimer: number,
	serveCount: number,
}

local HISTORY_CAPACITY = 16
local CONTACT_EPS = 1e-3
local MAX_SUBSTEPS = 32
local SERVE_ANGLE = 0.15
local SQRT2 = math.sqrt(2)
local INV_SQRT2 = 1 / SQRT2
local POCKET_SETTLE_DAMPING = 10

local TableSim = {}

local function isFinite(n: number): boolean
	return n == n and n ~= math.huge and n ~= -math.huge
end

local function signOf(n: number): number
	return if n < 0 then -1 else 1
end

local function normalize(x: number, z: number, fallbackX: number, fallbackZ: number): (number, number)
	local len = math.sqrt(x * x + z * z)
	if len < 1e-9 then
		return fallbackX, fallbackZ
	end
	return x / len, z / len
end

local function pushEvent(events: { SimEvent }, kind: EventKind, side: number?, speed: number, x: number, z: number)
	local event: SimEvent = { kind = kind, side = side, speed = speed, x = x, z = z }
	table.insert(events, event)
end

-- Direction from a mallet toward the opponent's end (used when puck and
-- mallet centers coincide).
local function forwardZ(side: number): number
	return if side == 1 then -1 else 1
end

local function goalsOpen(cfg: Config): boolean
	return not cfg.wallRallyMode
end

-- Chamfer limit for a body of the given radius: |x| + |z| <= limit.
local function chamferLimit(cfg: Config, radius: number): number
	return cfg.width * 0.5 + cfg.length * 0.5 - cfg.cornerChamfer - radius * SQRT2
end

----------------------------------------------------------------------------
-- Mallets
----------------------------------------------------------------------------

-- Clamp a mallet position inside its half, the side walls, the goal line
-- (even in front of the goal opening) and the 45° chamfers.
local function clampMalletPosition(cfg: Config, m: MalletState, x: number, z: number): (number, number)
	x = math.clamp(x, m.minX, m.maxX)
	z = math.clamp(z, m.minZ, m.maxZ)
	local limit = chamferLimit(cfg, cfg.malletRadius)
	local excess = math.abs(x) + math.abs(z) - limit
	if excess > 0 then
		x -= signOf(x) * excess * 0.5
		z -= signOf(z) * excess * 0.5
		x = math.clamp(x, m.minX, m.maxX)
		z = math.clamp(z, m.minZ, m.maxZ)
	end
	return x, z
end

local function newMallet(cfg: Config, side: number, active: boolean): MalletState
	local halfW = cfg.width * 0.5
	local halfL = cfg.length * 0.5
	local r = cfg.malletRadius
	local minZ = if side == 1 then r else -halfL + r
	local maxZ = if side == 1 then halfL - r else -r
	local homeZ = if side == 1 then halfL * 0.75 else -halfL * 0.75

	local mallet: MalletState = {
		side = side,
		active = active,
		x = 0,
		z = homeZ,
		prevX = 0,
		prevZ = homeZ,
		prevMovedX = 0,
		prevMovedZ = homeZ,
		targetX = 0,
		targetZ = homeZ,
		homeX = 0,
		homeZ = homeZ,
		strikeVX = 0,
		strikeVZ = 0,
		minX = -halfW + r,
		maxX = halfW - r,
		minZ = minZ,
		maxZ = maxZ,
		histX = table.create(HISTORY_CAPACITY, 0),
		histZ = table.create(HISTORY_CAPACITY, homeZ),
		histT = table.create(HISTORY_CAPACITY, 0),
		histHead = 1,
		histCount = 1,
	}
	return mallet
end

local function resetMalletTo(state: SimState, m: MalletState, x: number, z: number)
	x, z = clampMalletPosition(state.config, m, x, z)
	m.x, m.z = x, z
	m.prevX, m.prevZ = x, z
	m.prevMovedX, m.prevMovedZ = x, z
	m.targetX, m.targetZ = x, z
	m.strikeVX, m.strikeVZ = 0, 0
	m.histHead = 1
	m.histCount = 1
	m.histX[1] = x
	m.histZ[1] = z
	m.histT[1] = state.time
end

local function setTarget(cfg: Config, m: MalletState, x: number, z: number)
	m.targetX, m.targetZ = clampMalletPosition(cfg, m, x, z)
end

local function applyInput(cfg: Config, input: MalletInput?, mallet: MalletState)
	if input == nil then
		return
	end
	if input.mode == "direct" then
		if isFinite(input.targetX) and isFinite(input.targetZ) then
			setTarget(cfg, mallet, input.targetX, input.targetZ)
		end
	elseif isFinite(input.deltaX) and isFinite(input.deltaZ) then
		setTarget(cfg, mallet, mallet.targetX + input.deltaX, mallet.targetZ + input.deltaZ)
	end
end

local function recordHistory(m: MalletState, t: number)
	local head = m.histHead % HISTORY_CAPACITY + 1
	m.histHead = head
	m.histX[head] = m.x
	m.histZ[head] = m.z
	m.histT[head] = t
	m.histCount = math.min(m.histCount + 1, HISTORY_CAPACITY)
end

-- Strike velocity of the mallet's intended motion this substep, called right
-- after moveMalletToTarget and before any collision pushback. It is the faster
-- of:
--   1. the rolling-window velocity from the oldest intended-position sample
--      still inside velocityWindowSec (bridges ~60Hz touch gaps), and
--   2. the intended substep velocity (m - prevMoved) / h, so a flick from rest
--      hits with full speed on its very first substep.
-- A finger held still past a wall-pinned puck keeps m == prevMoved (the mallet
-- is pushed back and re-advances by the same step), so it adds no fake speed.
local function updateStrikeVelocity(m: MalletState, now: number, h: number, cfg: Config)
	local best = m.histHead
	local idx = m.histHead
	for _ = 2, m.histCount do
		idx -= 1
		if idx < 1 then
			idx = HISTORY_CAPACITY
		end
		if now - m.histT[idx] > cfg.velocityWindowSec + 1e-9 then
			break
		end
		best = idx
	end

	local vx, vz = 0, 0
	local age = now - m.histT[best]
	if age > 1e-9 then
		vx = (m.x - m.histX[best]) / age
		vz = (m.z - m.histZ[best]) / age
	end

	local sx = (m.x - m.prevMovedX) / h
	local sz = (m.z - m.prevMovedZ) / h
	if sx * sx + sz * sz > vx * vx + vz * vz then
		vx, vz = sx, sz
	end

	local s2 = vx * vx + vz * vz
	local maxSpeed = cfg.maxMalletStrikeSpeed
	if s2 > maxSpeed * maxSpeed then
		local k = maxSpeed / math.sqrt(s2)
		vx *= k
		vz *= k
	end
	m.strikeVX = vx
	m.strikeVZ = vz
end

-- Kinematic: move straight toward the target, capped only by the (high)
-- tracking speed so the mallet never visibly lags the finger/cursor.
local function moveMalletToTarget(m: MalletState, h: number, cfg: Config)
	local dx = m.targetX - m.x
	local dz = m.targetZ - m.z
	local dist = math.sqrt(dx * dx + dz * dz)
	local maxStep = cfg.maxMalletMoveSpeed * h
	if dist <= maxStep then
		m.x = m.targetX
		m.z = m.targetZ
	else
		local k = maxStep / dist
		m.x += dx * k
		m.z += dz * k
	end
end

----------------------------------------------------------------------------
-- Puck helpers
----------------------------------------------------------------------------

local function clampSpeed(state: SimState)
	local maxSpeed = state.config.maxPuckSpeed
	local vx, vz = state.puckVX, state.puckVZ
	local s2 = vx * vx + vz * vz
	if s2 > maxSpeed * maxSpeed then
		local k = maxSpeed / math.sqrt(s2)
		state.puckVX = vx * k
		state.puckVZ = vz * k
	end
end

local function placePuck(state: SimState, x: number, z: number)
	state.puckX = x
	state.puckZ = z
	state.puckVX = 0
	state.puckVZ = 0
	state.goalSide = nil
	state.stallTimer = 0
	state.teleportCount += 1
end

local function resetPuck(state: SimState)
	local cfg = state.config
	placePuck(state, 0, if cfg.wallRallyMode then cfg.length * 0.15 else 0)
end

-- Restitution blend: block (still/retreating mallet) -> drive (forward swing).
local function malletRestitution(cfg: Config, vnMallet: number): number
	if vnMallet <= cfg.blockApproachSpeed then
		return cfg.malletBlockRestitution
	end
	local t = math.clamp((vnMallet - cfg.blockApproachSpeed) / cfg.driveRampSpeed, 0, 1)
	t = t * t * (3 - 2 * t)
	return cfg.malletBlockRestitution + (cfg.malletDriveRestitution - cfg.malletBlockRestitution) * t
end

-- Infinite-mass mallet impulse along unit normal (nx, nz) pointing mallet -> puck.
-- Returns true if the puck was approaching and got a new velocity.
local function bounceOffMallet(state: SimState, m: MalletState, nx: number, nz: number, events: { SimEvent }): boolean
	local cfg = state.config
	local vnPuck = state.puckVX * nx + state.puckVZ * nz
	local vnMallet = m.strikeVX * nx + m.strikeVZ * nz
	if vnPuck >= vnMallet then
		return false
	end
	local e = malletRestitution(cfg, vnMallet)
	local vnOut = vnMallet + e * (vnMallet - vnPuck)

	local tx, tz = -nz, nx
	local vtPuck = state.puckVX * tx + state.puckVZ * tz
	local vtMallet = m.strikeVX * tx + m.strikeVZ * tz
	local vtOut = vtPuck + cfg.malletTangentialTransfer * (vtMallet - vtPuck)

	state.puckVX = nx * vnOut + tx * vtOut
	state.puckVZ = nz * vnOut + tz * vtOut
	clampSpeed(state)
	local speed = math.sqrt(state.puckVX * state.puckVX + state.puckVZ * state.puckVZ)
	pushEvent(events, "malletHit", m.side, speed, state.puckX, state.puckZ)
	return true
end

local function overlapsMallet(state: SimState, m: MalletState, slack: number): boolean
	local contact = state.config.puckRadius + state.config.malletRadius - slack
	local dx = state.puckX - m.x
	local dz = state.puckZ - m.z
	return dx * dx + dz * dz < contact * contact
end

----------------------------------------------------------------------------
-- resolveMalletPuck
----------------------------------------------------------------------------

-- Swept circle-vs-circle time of impact between the moving puck and each
-- moving mallet within one substep (resolved sequentially), then advance the
-- puck for the remainder. Returns per-side contact flags.
local function sweepPuck(state: SimState, h: number, events: { SimEvent }, contacted: { boolean })
	local cfg = state.config
	local contact = cfg.puckRadius + cfg.malletRadius
	local t0 = 0
	local px, pz = state.puckX, state.puckZ

	for i, m in state.mallets do
		if m.active then
			local frac = 1 - t0
			local mx0 = m.prevX + (m.x - m.prevX) * t0
			local mz0 = m.prevZ + (m.z - m.prevZ) * t0
			local dmx = m.x - mx0
			local dmz = m.z - mz0
			local d0x = px - mx0
			local d0z = pz - mz0
			local ddx = state.puckVX * h * frac - dmx
			local ddz = state.puckVZ * h * frac - dmz
			local c = d0x * d0x + d0z * d0z - contact * contact

			local hitT = -1
			if c <= 0 then
				hitT = 0
			else
				local a = ddx * ddx + ddz * ddz
				local b = 2 * (d0x * ddx + d0z * ddz)
				if a > 1e-12 and b < 0 then
					local disc = b * b - 4 * a * c
					if disc >= 0 then
						local t = (-b - math.sqrt(disc)) / (2 * a)
						if t >= 0 and t <= 1 then
							hitT = t
						end
					end
				end
			end

			if hitT >= 0 then
				px += state.puckVX * h * frac * hitT
				pz += state.puckVZ * h * frac * hitT
				local mcx = mx0 + dmx * hitT
				local mcz = mz0 + dmz * hitT
				local nx, nz = normalize(px - mcx, pz - mcz, 0, forwardZ(m.side))
				px = mcx + nx * contact
				pz = mcz + nz * contact
				state.puckX = px
				state.puckZ = pz
				bounceOffMallet(state, m, nx, nz, events)
				contacted[i] = true
				t0 += frac * hitT
			end
		end
	end

	state.puckX = px + state.puckVX * h * (1 - t0)
	state.puckZ = pz + state.puckVZ * h * (1 - t0)
end

-- 50/50 safety: the puck is squeezed by both mallets at once. Slide it
-- laterally to the nearest x that clears both, instead of crushing it.
local function separateLaterally(state: SimState): boolean
	local cfg = state.config
	local contact = cfg.puckRadius + cfg.malletRadius + CONTACT_EPS
	local lo: { number } = {}
	local hi: { number } = {}
	local sumX, count = 0, 0
	for _, m in state.mallets do
		if m.active then
			local dz = state.puckZ - m.z
			if math.abs(dz) < contact then
				local w = math.sqrt(contact * contact - dz * dz)
				table.insert(lo, m.x - w)
				table.insert(hi, m.x + w)
				sumX += m.x
				count += 1
			end
		end
	end
	if count == 0 then
		return false
	end

	local limitX = cfg.width * 0.5 - cfg.puckRadius
	local preferred = signOf(state.puckX - sumX / count)
	local bestX: number? = nil
	local bestCost = math.huge
	local function consider(x: number)
		if math.abs(x) > limitX then
			return
		end
		for i = 1, #lo do
			if x > lo[i] and x < hi[i] then
				return
			end
		end
		local cost = math.abs(x - state.puckX)
		if signOf(x - state.puckX) ~= preferred then
			cost += 1e-6
		end
		if cost < bestCost then
			bestCost = cost
			bestX = x
		end
	end
	for i = 1, #lo do
		consider(lo[i])
		consider(hi[i])
	end
	local newX = bestX
	if newX == nil then
		return false
	end

	local dir = signOf(newX - state.puckX)
	state.puckX = newX
	state.puckVX = dir * math.max(math.abs(state.puckVX), cfg.pinchMinSpeed)
	state.puckVZ *= 0.5
	return true
end

-- Residual overlap between a free puck and a mallet (the mallet kept moving
-- after the impact, e.g. a 110 stud/s follow-through). The puck is never
-- shoved: only the mallet is pushed back behind
-- puckPos - normal * (puckRadius + malletRadius), clamped to its half/walls.
-- Only if the mallet cannot retreat any further (clamped against its own
-- boundary) is the puck projected out instead. Returns true if the puck moved.
local function separateMalletFromPuck(state: SimState, m: MalletState, events: { SimEvent }): boolean
	local cfg = state.config
	local contact = cfg.puckRadius + cfg.malletRadius
	local nx, nz = normalize(state.puckX - m.x, state.puckZ - m.z, 0, forwardZ(m.side))
	-- No-op unless the puck is genuinely approaching the mallet's face.
	bounceOffMallet(state, m, nx, nz, events)

	m.x, m.z = clampMalletPosition(cfg, m, state.puckX - nx * contact, state.puckZ - nz * contact)
	if not overlapsMallet(state, m, CONTACT_EPS) then
		return false
	end
	nx, nz = normalize(state.puckX - m.x, state.puckZ - m.z, nx, nz)
	state.puckX = m.x + nx * contact
	state.puckZ = m.z + nz * contact
	return true
end

local function separateFromMallets(state: SimState, events: { SimEvent }, contacted: { boolean })
	for i, m in state.mallets do
		if m.active and overlapsMallet(state, m, 0) then
			separateMalletFromPuck(state, m, events)
			contacted[i] = true
		end
	end
end

local function resolveMalletPuck(state: SimState, h: number, events: { SimEvent })
	local contacted = { false, false }
	sweepPuck(state, h, events, contacted)
	separateFromMallets(state, events, contacted)

	local m1, m2 = state.mallets[1], state.mallets[2]
	if m1.active and m2.active and contacted[1] and contacted[2] then
		if overlapsMallet(state, m1, CONTACT_EPS) or overlapsMallet(state, m2, CONTACT_EPS) then
			separateLaterally(state)
		end
	end
end

----------------------------------------------------------------------------
-- resolveWallsAndChamfers / resolveGoalposts
----------------------------------------------------------------------------

-- Side walls, end walls (open goal slot unless wallRallyMode), goal mouth
-- corridor + pocket, then the 45° chamfers. Positions are projected, never
-- reflected, so nothing pops.
local function resolveWallsAndChamfers(state: SimState, events: { SimEvent }?)
	local cfg = state.config
	local r = cfg.puckRadius
	local e = cfg.wallRestitution
	local halfW = cfg.width * 0.5
	local halfL = cfg.length * 0.5
	local gw2 = cfg.goalWidth * 0.5

	-- Side walls
	local maxX = halfW - r
	if math.abs(state.puckX) > maxX then
		local sx = signOf(state.puckX)
		state.puckX = sx * maxX
		if state.puckVX * sx > 0 then
			if events then
				pushEvent(events, "wallHit", nil, math.abs(state.puckVX), state.puckX, state.puckZ)
			end
			state.puckVX = -state.puckVX * e
		end
	end

	-- End walls / goal mouth
	local maxZ = halfL - r
	local absZ = math.abs(state.puckZ)
	if absZ > maxZ then
		local sz = signOf(state.puckZ)
		if not goalsOpen(cfg) or math.abs(state.puckX) >= gw2 then
			state.puckZ = sz * maxZ
			if state.puckVZ * sz > 0 then
				if events then
					pushEvent(events, "wallHit", nil, math.abs(state.puckVZ), state.puckX, state.puckZ)
				end
				state.puckVZ = -state.puckVZ * e
			end
		elseif absZ > halfL then
			-- Inside the goal mouth: lateral walls and pocket back wall.
			local lat = gw2 - r
			if math.abs(state.puckX) > lat then
				local sx = signOf(state.puckX)
				state.puckX = sx * lat
				if state.puckVX * sx > 0 then
					state.puckVX = -state.puckVX * e
				end
			end
			local depth = halfL + cfg.goalPocketDepth - r
			if absZ > depth then
				state.puckZ = sz * depth
				if state.puckVZ * sz > 0 then
					state.puckVZ = -state.puckVZ * cfg.pocketRestitution
				end
			end
		end
	end

	-- 45° chamfers
	local limit = chamferLimit(cfg, r)
	local excess = math.abs(state.puckX) + math.abs(state.puckZ) - limit
	if excess > 0 then
		local sx, sz = signOf(state.puckX), signOf(state.puckZ)
		state.puckX -= sx * excess * 0.5
		state.puckZ -= sz * excess * 0.5
		local nx, nz = -sx * INV_SQRT2, -sz * INV_SQRT2
		local vn = state.puckVX * nx + state.puckVZ * nz
		if vn < 0 then
			if events then
				pushEvent(events, "wallHit", nil, -vn, state.puckX, state.puckZ)
			end
			state.puckVX -= (1 + e) * vn * nx
			state.puckVZ -= (1 + e) * vn * nz
		end
	end
end

-- Exact circle-vs-point bounce off the nearest goalpost vertex (±gw/2, ±halfL).
local function resolveGoalposts(state: SimState, events: { SimEvent }?)
	local cfg = state.config
	if not goalsOpen(cfg) then
		return
	end
	local r = cfg.puckRadius
	local postX = signOf(state.puckX) * cfg.goalWidth * 0.5
	local postZ = signOf(state.puckZ) * cfg.length * 0.5
	local dx = state.puckX - postX
	local dz = state.puckZ - postZ
	local d2 = dx * dx + dz * dz
	if d2 >= r * r then
		return
	end
	-- Fallback normal points back into the table, away from the post.
	local nx, nz = normalize(dx, dz, -signOf(postX) * INV_SQRT2, -signOf(postZ) * INV_SQRT2)
	state.puckX = postX + nx * r
	state.puckZ = postZ + nz * r
	local vn = state.puckVX * nx + state.puckVZ * nz
	if vn < 0 then
		local e = cfg.wallRestitution
		if events then
			pushEvent(events, "wallHit", nil, -vn, state.puckX, state.puckZ)
		end
		state.puckVX -= (1 + e) * vn * nx
		state.puckVZ -= (1 + e) * vn * nz
	end
end

local function detectGoal(state: SimState, events: { SimEvent })
	local cfg = state.config
	if state.goalSide ~= nil or not goalsOpen(cfg) then
		return
	end
	local halfL = cfg.length * 0.5
	if math.abs(state.puckX) < cfg.goalWidth * 0.5 and math.abs(state.puckZ) >= halfL + cfg.puckRadius * 0.5 then
		-- Side 1 scores into the far (-Z) goal; side 2 into the near (+Z) goal.
		local scorer = if state.puckZ < 0 then 1 else 2
		state.goalSide = scorer
		local speed = math.sqrt(state.puckVX * state.puckVX + state.puckVZ * state.puckVZ)
		pushEvent(events, "goal", scorer, speed, state.puckX, state.puckZ)
	end
end

-- Sum of inward normals of every boundary the puck currently touches.
local function wallContactNormal(cfg: Config, x: number, z: number): (number, number)
	local r = cfg.puckRadius
	local halfW = cfg.width * 0.5
	local halfL = cfg.length * 0.5
	local gw2 = cfg.goalWidth * 0.5
	local nx, nz = 0, 0

	if math.abs(x) >= halfW - r - CONTACT_EPS then
		nx -= signOf(x)
	end
	local inMouth = goalsOpen(cfg) and math.abs(x) < gw2
	if not inMouth and math.abs(z) >= halfL - r - CONTACT_EPS then
		nz -= signOf(z)
	end
	if math.abs(x) + math.abs(z) >= chamferLimit(cfg, r) - CONTACT_EPS then
		nx -= signOf(x) * INV_SQRT2
		nz -= signOf(z) * INV_SQRT2
	end
	if goalsOpen(cfg) then
		local postX = signOf(x) * gw2
		local postZ = signOf(z) * halfL
		local dx, dz = x - postX, z - postZ
		local d = math.sqrt(dx * dx + dz * dz)
		if d <= r + CONTACT_EPS and d > 1e-9 then
			nx += dx / d
			nz += dz / d
		end
		if math.abs(z) > halfL and math.abs(x) < gw2 then
			if math.abs(x) >= gw2 - r - CONTACT_EPS then
				nx -= signOf(x)
			end
			if math.abs(z) >= halfL + cfg.goalPocketDepth - r - CONTACT_EPS then
				nz -= signOf(z)
			end
		end
	end
	return nx, nz
end

----------------------------------------------------------------------------
-- resolveWallPinch
----------------------------------------------------------------------------

-- Hard-blocker pinch: the puck touches a wall/chamfer/post AND overlaps a
-- mallet. The wall wins: push only the mallet back out along the separation
-- normal (clamped to its half) and give the puck a tangential slide. If the
-- mallet cannot retreat (its own boundary), the puck slides the full clearance
-- along the wall. The puck is never moved through or behind the mallet.
local function resolveWallPinch(state: SimState, m: MalletState, events: { SimEvent })
	local cfg = state.config
	if not overlapsMallet(state, m, 0) then
		return
	end
	local contact = cfg.puckRadius + cfg.malletRadius
	local dx = state.puckX - m.x
	local dz = state.puckZ - m.z
	local rawNX, rawNZ = wallContactNormal(cfg, state.puckX, state.puckZ)

	if rawNX == 0 and rawNZ == 0 then
		-- Free overlap (no wall behind the puck): the mallet retreats.
		if separateMalletFromPuck(state, m, events) then
			resolveWallsAndChamfers(state, nil)
			resolveGoalposts(state, nil)
		end
		return
	end

	local wnx, wnz = normalize(rawNX, rawNZ, 0, -forwardZ(m.side))

	-- 1) Push only the mallet out (direction puck -> mallet).
	local mnx, mnz = normalize(-dx, -dz, wnx, wnz)
	m.x, m.z = clampMalletPosition(cfg, m, state.puckX + mnx * contact, state.puckZ + mnz * contact)

	-- 2) Puck keeps a bounded tangential velocity along the wall, away from the mallet.
	local tx, tz = -wnz, wnx
	local along = (state.puckX - m.x) * tx + (state.puckZ - m.z) * tz
	if along < 0 then
		tx, tz = -tx, -tz
	end
	local tangential = math.abs(state.puckVX * tx + state.puckVZ * tz)
	local slide = math.clamp(tangential, cfg.pinchMinSpeed, cfg.pinchMaxSpeed)
	local away = math.clamp(state.puckVX * wnx + state.puckVZ * wnz, 0, cfg.pinchMaxSpeed)
	state.puckVX = tx * slide + wnx * away
	state.puckVZ = tz * slide + wnz * away

	-- 3) Mallet was clamped (its own boundary) and still overlaps: slide the
	-- puck the full tangential clearance along the wall (then clamp it to the
	-- table) so it never stays embedded in the mallet across substeps. The
	-- slide always points away from the mallet, so it never crosses it.
	local qx = state.puckX - m.x
	local qz = state.puckZ - m.z
	local q2 = qx * qx + qz * qz
	if q2 < contact * contact then
		local proj = qx * tx + qz * tz
		local s = -proj + math.sqrt(math.max(proj * proj - (q2 - contact * contact), 0))
		s = math.max(s, 0)
		state.puckX += tx * s
		state.puckZ += tz * s
		resolveWallsAndChamfers(state, nil)
		resolveGoalposts(state, nil)
	end
end

----------------------------------------------------------------------------
-- Final mallet separation
----------------------------------------------------------------------------

-- After the last wall clamp, any mallet still overlapping the live puck is
-- pushed back to contact distance along the separation normal (clamped to its
-- half/chamfers). Only mallets move, so a wall clamp can never leave the puck
-- embedded in a mallet at the end of a substep.
local function separateMalletsFromPuckFinal(state: SimState)
	local cfg = state.config
	local contact = cfg.puckRadius + cfg.malletRadius
	for _, m in state.mallets do
		if m.active and overlapsMallet(state, m, 0) then
			local nx, nz = normalize(m.x - state.puckX, m.z - state.puckZ, 0, -forwardZ(m.side))
			m.x, m.z = clampMalletPosition(cfg, m, state.puckX + nx * contact, state.puckZ + nz * contact)
		end
	end
end

----------------------------------------------------------------------------
-- Held puck: mallets are blocked by it, it never moves.
----------------------------------------------------------------------------

local function blockMalletsByHeldPuck(state: SimState)
	local cfg = state.config
	local contact = cfg.puckRadius + cfg.malletRadius
	for _, m in state.mallets do
		if m.active and overlapsMallet(state, m, 0) then
			local nx, nz = normalize(m.x - state.puckX, m.z - state.puckZ, 0, -forwardZ(m.side))
			m.x, m.z = clampMalletPosition(cfg, m, state.puckX + nx * contact, state.puckZ + nz * contact)
		end
	end
end

----------------------------------------------------------------------------
-- Wall-rally stall serve (Session 1 test mode)
----------------------------------------------------------------------------

local function updateStall(state: SimState, h: number)
	local cfg = state.config
	if not cfg.wallRallyMode then
		state.stallTimer = 0
		return
	end
	local speed = math.sqrt(state.puckVX * state.puckVX + state.puckVZ * state.puckVZ)
	if state.puckZ < 0 and speed < cfg.stallSpeed then
		state.stallTimer += h
		if state.stallTimer >= cfg.stallSeconds then
			-- Gentle auto-serve back toward the player with a slight alternating angle.
			state.serveCount += 1
			local angle = if state.serveCount % 2 == 0 then SERVE_ANGLE else -SERVE_ANGLE
			state.puckVX = math.sin(angle) * cfg.serveSpeed
			state.puckVZ = math.cos(angle) * cfg.serveSpeed
			state.stallTimer = 0
		end
	else
		state.stallTimer = 0
	end
end

----------------------------------------------------------------------------
-- Substep
----------------------------------------------------------------------------

local function substep(state: SimState, h: number, events: { SimEvent })
	local cfg = state.config
	state.time += h

	for _, m in state.mallets do
		if m.active then
			m.prevX = m.x
			m.prevZ = m.z
			moveMalletToTarget(m, h, cfg)
			-- Intended position, before any collision pushback: this is what
			-- the player's hand is doing, so it feeds the strike velocity.
			recordHistory(m, state.time)
			updateStrikeVelocity(m, state.time, h, cfg)
			m.prevMovedX, m.prevMovedZ = m.x, m.z
		end
	end

	if state.goalSide ~= nil then
		-- Scored: the puck settles in its pocket and no longer interacts.
		local settle = math.exp(-POCKET_SETTLE_DAMPING * h)
		state.puckVX *= settle
		state.puckVZ *= settle
		if not state.puckHeld then
			state.puckX += state.puckVX * h
			state.puckZ += state.puckVZ * h
		end
		local minDepth = cfg.length * 0.5 + cfg.puckRadius * 0.5
		if math.abs(state.puckZ) < minDepth then
			state.puckZ = signOf(state.puckZ) * minDepth
			state.puckVZ = 0
		end
		resolveWallsAndChamfers(state, nil)
	elseif state.puckHeld then
		state.puckVX, state.puckVZ = 0, 0
		blockMalletsByHeldPuck(state)
	else
		local damp = math.exp(-cfg.surfaceDrag * h)
		state.puckVX *= damp
		state.puckVZ *= damp

		resolveMalletPuck(state, h, events)
		resolveWallsAndChamfers(state, events)
		resolveGoalposts(state, events)
		detectGoal(state, events)

		if state.goalSide == nil then
			for _, m in state.mallets do
				if m.active then
					resolveWallPinch(state, m, events)
				end
			end
		end

		-- Final safety net: finite, in bounds, speed-capped.
		if not (isFinite(state.puckX) and isFinite(state.puckZ) and isFinite(state.puckVX) and isFinite(state.puckVZ)) then
			resetPuck(state)
		end
		resolveWallsAndChamfers(state, nil)
		resolveGoalposts(state, nil)
		if state.goalSide == nil then
			separateMalletsFromPuckFinal(state)
		end
		clampSpeed(state)
		updateStall(state, h)
	end
end

----------------------------------------------------------------------------
-- Public API
----------------------------------------------------------------------------

function TableSim.createState(config: Config?): SimState
	local cfg: Config = config or TableConfig
	local state: SimState = {
		config = cfg,
		time = 0,
		puckX = 0,
		puckZ = 0,
		puckVX = 0,
		puckVZ = 0,
		mallets = { newMallet(cfg, 1, true), newMallet(cfg, 2, not cfg.wallRallyMode) },
		puckHeld = false,
		goalSide = nil,
		teleportCount = 0,
		stallTimer = 0,
		serveCount = 0,
	}
	resetPuck(state)
	return state
end

TableSim.resetPuck = resetPuck
TableSim.placePuck = placePuck

-- Teleport every mallet back to its home position (serve reset).
function TableSim.resetMallets(state: SimState)
	for _, m in state.mallets do
		resetMalletTo(state, m, m.homeX, m.homeZ)
	end
	state.teleportCount += 1
end

function TableSim.puckSpeed(state: SimState): number
	return math.sqrt(state.puckVX * state.puckVX + state.puckVZ * state.puckVZ)
end

-- Clamp a would-be target for `side`'s mallet to its half, walls and chamfers
-- (the same clamp the sim applies to input targets).
function TableSim.clampMalletTarget(state: SimState, side: number, x: number, z: number): (number, number)
	return clampMalletPosition(state.config, state.mallets[side], x, z)
end

-- True if (x, z) is a legal puck center (playing surface or goal pocket).
function TableSim.isPuckInBounds(cfg: Config, x: number, z: number, eps: number?): boolean
	local tol = eps or 1e-6
	local r = cfg.puckRadius
	local halfW = cfg.width * 0.5
	local halfL = cfg.length * 0.5
	if not (isFinite(x) and isFinite(z)) then
		return false
	end
	if math.abs(z) > halfL - r + tol then
		if not goalsOpen(cfg) then
			return false
		end
		if math.abs(x) > cfg.goalWidth * 0.5 - (if math.abs(z) > halfL then r else 0) + tol then
			return false
		end
		if math.abs(z) > halfL + cfg.goalPocketDepth - r + tol then
			return false
		end
	end
	return math.abs(x) <= halfW - r + tol and math.abs(x) + math.abs(z) <= chamferLimit(cfg, r) + tol
end

-- True if a mallet center (x, z) is inside its half, walls and chamfers.
function TableSim.isMalletInBounds(cfg: Config, m: MalletState, eps: number?): boolean
	local tol = eps or 1e-6
	return isFinite(m.x)
		and isFinite(m.z)
		and m.x >= m.minX - tol
		and m.x <= m.maxX + tol
		and m.z >= m.minZ - tol
		and m.z <= m.maxZ + tol
		and math.abs(m.x) + math.abs(m.z) <= chamferLimit(cfg, cfg.malletRadius) + tol
end

function TableSim.step(state: SimState, p1Input: MalletInput?, p2Input: MalletInput?, dt: number): { SimEvent }
	local events: { SimEvent } = {}
	if not isFinite(dt) or dt <= 0 then
		return events
	end

	local cfg = state.config
	applyInput(cfg, p1Input, state.mallets[1])
	local opponent = state.mallets[2]
	if opponent.active then
		applyInput(cfg, p2Input, opponent)
	end

	local count = math.clamp(math.ceil(dt / cfg.substepDt - 1e-6), 1, MAX_SUBSTEPS)
	local h = dt / count
	for _ = 1, count do
		substep(state, h, events)
	end
	return events
end

return TableSim
