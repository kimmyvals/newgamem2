--!strict
--[[
	TableSim: pure 2D air hockey simulation on the table-local XZ plane.

	No Roblox globals: runs identically in Roblox and Lune.

	Coordinates: table centered at (0, 0). +X right, -Z far end (side 2),
	+Z near end (side 1 / local player). Side 1 mallet lives on z >= 0,
	side 2 mallet mirrors on z <= 0 (inactive while wallRallyMode = true).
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
	-- Rolling strike velocity over config.velocityWindowSec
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
	stallTimer: number,
	serveCount: number,
}

local HISTORY_CAPACITY = 16
local CONTACT_EPS = 1e-4
local CATCH_APPROACH_SPEED = 2
local MAX_SUBSTEPS = 32
local SERVE_ANGLE = 0.15

local TableSim = {}

local function isFinite(n: number): boolean
	return n == n and n ~= math.huge and n ~= -math.huge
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

local function puckBounds(cfg: Config): (number, number, number, number)
	local hw = cfg.width * 0.5 - cfg.puckRadius
	local hl = cfg.length * 0.5 - cfg.puckRadius
	return -hw, hw, -hl, hl
end

-- Direction from a mallet toward the opponent's end (used when puck and
-- mallet centers coincide).
local function forwardZ(side: number): number
	return if side == 1 then -1 else 1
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
		targetX = 0,
		targetZ = homeZ,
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

local function resetPuck(state: SimState)
	local cfg = state.config
	state.puckX = 0
	state.puckZ = if cfg.wallRallyMode then cfg.length * 0.15 else 0
	state.puckVX = 0
	state.puckVZ = 0
	state.stallTimer = 0
end

local function setTarget(m: MalletState, x: number, z: number)
	m.targetX = math.clamp(x, m.minX, m.maxX)
	m.targetZ = math.clamp(z, m.minZ, m.maxZ)
end

local function applyInput(m: MalletInput?, mallet: MalletState)
	if m == nil then
		return
	end
	if m.mode == "direct" then
		if isFinite(m.targetX) and isFinite(m.targetZ) then
			setTarget(mallet, m.targetX, m.targetZ)
		end
	elseif isFinite(m.deltaX) and isFinite(m.deltaZ) then
		setTarget(mallet, mallet.targetX + m.deltaX, mallet.targetZ + m.deltaZ)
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

-- Velocity from the oldest sample still inside the rolling window. Smooths
-- touch-frame quantization without lagging the mallet's position.
local function updateStrikeVelocity(m: MalletState, now: number, cfg: Config)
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

	local age = now - m.histT[best]
	if age <= 1e-9 then
		m.strikeVX = 0
		m.strikeVZ = 0
		return
	end

	local vx = (m.x - m.histX[best]) / age
	local vz = (m.z - m.histZ[best]) / age
	local s2 = vx * vx + vz * vz
	local maxSpeed = cfg.maxMalletSpeed
	if s2 > maxSpeed * maxSpeed then
		local k = maxSpeed / math.sqrt(s2)
		vx *= k
		vz *= k
	end
	m.strikeVX = vx
	m.strikeVZ = vz
end

-- Kinematic: move straight toward the target, capped only by max speed.
local function moveMallet(m: MalletState, h: number, cfg: Config)
	m.prevX = m.x
	m.prevZ = m.z
	local dx = m.targetX - m.x
	local dz = m.targetZ - m.z
	local dist = math.sqrt(dx * dx + dz * dz)
	local maxStep = cfg.maxMalletSpeed * h
	if dist <= maxStep then
		m.x = m.targetX
		m.z = m.targetZ
	else
		local k = maxStep / dist
		m.x += dx * k
		m.z += dz * k
	end
end

local function malletRestitution(cfg: Config, approach: number): number
	if approach <= CATCH_APPROACH_SPEED then
		return cfg.malletCatchRestitution
	end
	local t = math.clamp((approach - CATCH_APPROACH_SPEED) / cfg.strikeRampSpeed, 0, 1)
	t = t * t * (3 - 2 * t)
	return cfg.malletCatchRestitution + (cfg.malletStrikeRestitution - cfg.malletCatchRestitution) * t
end

-- Infinite-mass mallet impulse along normal (nx, nz) pointing mallet -> puck.
local function bounceOffMallet(state: SimState, m: MalletState, nx: number, nz: number, events: { SimEvent })
	local relN = (state.puckVX - m.strikeVX) * nx + (state.puckVZ - m.strikeVZ) * nz
	if relN >= 0 then
		return
	end
	local approach = m.strikeVX * nx + m.strikeVZ * nz
	local e = malletRestitution(state.config, approach)
	local impulse = -(1 + e) * relN
	state.puckVX += impulse * nx
	state.puckVZ += impulse * nz
	clampSpeed(state)
	local speed = math.sqrt(state.puckVX * state.puckVX + state.puckVZ * state.puckVZ)
	pushEvent(events, "malletHit", m.side, speed, state.puckX, state.puckZ)
end

-- Swept circle-vs-circle time of impact between the moving puck and each
-- moving mallet within one substep, then advance the puck for the remainder.
local function sweepPuck(state: SimState, h: number, events: { SimEvent })
	local cfg = state.config
	local contact = cfg.puckRadius + cfg.malletRadius
	local t0 = 0
	local px, pz = state.puckX, state.puckZ

	for _, m in state.mallets do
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
				t0 += frac * hitT
			end
		end
	end

	state.puckX = px + state.puckVX * h * (1 - t0)
	state.puckZ = pz + state.puckVZ * h * (1 - t0)
end

-- Residual overlap after the sweep (e.g. mallet accelerating faster than the
-- rolling velocity): push the puck out and make sure it separates.
local function separateFromMallets(state: SimState, events: { SimEvent })
	local cfg = state.config
	local contact = cfg.puckRadius + cfg.malletRadius
	for _, m in state.mallets do
		if m.active then
			local dx = state.puckX - m.x
			local dz = state.puckZ - m.z
			if dx * dx + dz * dz < contact * contact then
				local nx, nz = normalize(dx, dz, 0, forwardZ(m.side))
				state.puckX = m.x + nx * contact
				state.puckZ = m.z + nz * contact
				bounceOffMallet(state, m, nx, nz, events)
			end
		end
	end
end

-- Returns true if a goal was scored (puck already reset).
local function resolveWalls(state: SimState, events: { SimEvent }): boolean
	local cfg = state.config
	local minX, maxX, minZ, maxZ = puckBounds(cfg)
	local e = cfg.wallRestitution

	if state.puckX < minX then
		state.puckX = math.min(minX + (minX - state.puckX) * e, maxX)
		if state.puckVX < 0 then
			pushEvent(events, "wallHit", nil, -state.puckVX, state.puckX, state.puckZ)
			state.puckVX = -state.puckVX * e
		end
	elseif state.puckX > maxX then
		state.puckX = math.max(maxX - (state.puckX - maxX) * e, minX)
		if state.puckVX > 0 then
			pushEvent(events, "wallHit", nil, state.puckVX, state.puckX, state.puckZ)
			state.puckVX = -state.puckVX * e
		end
	end

	if state.puckZ < minZ or state.puckZ > maxZ then
		if not cfg.wallRallyMode and math.abs(state.puckX) + cfg.puckRadius <= cfg.goalWidth * 0.5 then
			-- Puck entered a goal slot. Side 1 scores on the far (-Z) end.
			local scorer = if state.puckZ < minZ then 1 else 2
			local speed = math.sqrt(state.puckVX * state.puckVX + state.puckVZ * state.puckVZ)
			pushEvent(events, "goal", scorer, speed, state.puckX, state.puckZ)
			resetPuck(state)
			return true
		end
		if state.puckZ < minZ then
			state.puckZ = math.min(minZ + (minZ - state.puckZ) * e, maxZ)
			if state.puckVZ < 0 then
				pushEvent(events, "wallHit", nil, -state.puckVZ, state.puckX, state.puckZ)
				state.puckVZ = -state.puckVZ * e
			end
		else
			state.puckZ = math.max(maxZ - (state.puckZ - maxZ) * e, minZ)
			if state.puckVZ > 0 then
				pushEvent(events, "wallHit", nil, state.puckVZ, state.puckX, state.puckZ)
				state.puckVZ = -state.puckVZ * e
			end
		end
	end

	return false
end

-- Explicit rail-pinch solver: puck touching a wall AND overlapping a mallet.
-- Push the mallet out first, then slide the puck along the wall with a
-- bounded speed so it never jitters, traps, or spikes.
local function resolvePinch(state: SimState, m: MalletState, events: { SimEvent })
	local cfg = state.config
	local contact = cfg.puckRadius + cfg.malletRadius
	local dx = state.puckX - m.x
	local dz = state.puckZ - m.z
	if dx * dx + dz * dz >= contact * contact then
		return
	end

	local minX, maxX, minZ, maxZ = puckBounds(cfg)
	local wallNX, wallNZ = 0, 0
	if state.puckX <= minX + CONTACT_EPS then
		wallNX += 1
	end
	if state.puckX >= maxX - CONTACT_EPS then
		wallNX -= 1
	end
	if state.puckZ <= minZ + CONTACT_EPS then
		wallNZ += 1
	end
	if state.puckZ >= maxZ - CONTACT_EPS then
		wallNZ -= 1
	end

	if wallNX == 0 and wallNZ == 0 then
		-- Free overlap (not against a wall): push the puck out.
		local nx, nz = normalize(dx, dz, 0, forwardZ(m.side))
		state.puckX = math.clamp(m.x + nx * contact, minX, maxX)
		state.puckZ = math.clamp(m.z + nz * contact, minZ, maxZ)
		bounceOffMallet(state, m, nx, nz, events)
		return
	end

	local wnx, wnz = normalize(wallNX, wallNZ, 0, 1)

	-- 1) Push the mallet out of overlap (direction puck -> mallet).
	local mnx, mnz = normalize(-dx, -dz, wnx, wnz)
	m.x = math.clamp(state.puckX + mnx * contact, m.minX, m.maxX)
	m.z = math.clamp(state.puckZ + mnz * contact, m.minZ, m.maxZ)

	-- 2) Slide the puck tangentially along the wall, away from the mallet.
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

	-- 3) If the mallet was clamped and still overlaps, move the puck along
	-- the wall tangent until separated.
	local qx = state.puckX - m.x
	local qz = state.puckZ - m.z
	local q2 = qx * qx + qz * qz
	if q2 < contact * contact then
		local proj = qx * tx + qz * tz
		local s = -proj + math.sqrt(math.max(proj * proj - (q2 - contact * contact), 0))
		state.puckX = math.clamp(state.puckX + tx * s, minX, maxX)
		state.puckZ = math.clamp(state.puckZ + tz * s, minZ, maxZ)
	end
end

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

local function substep(state: SimState, h: number, events: { SimEvent })
	local cfg = state.config
	state.time += h

	for _, m in state.mallets do
		if m.active then
			moveMallet(m, h, cfg)
			recordHistory(m, state.time)
			updateStrikeVelocity(m, state.time, cfg)
		end
	end

	local damp = math.exp(-cfg.surfaceDrag * h)
	state.puckVX *= damp
	state.puckVZ *= damp

	sweepPuck(state, h, events)
	separateFromMallets(state, events)

	if resolveWalls(state, events) then
		return
	end

	for _, m in state.mallets do
		if m.active then
			resolvePinch(state, m, events)
		end
	end

	-- Final safety net: finite, in bounds, speed-capped.
	if not (isFinite(state.puckX) and isFinite(state.puckZ) and isFinite(state.puckVX) and isFinite(state.puckVZ)) then
		resetPuck(state)
	end
	local minX, maxX, minZ, maxZ = puckBounds(cfg)
	state.puckX = math.clamp(state.puckX, minX, maxX)
	state.puckZ = math.clamp(state.puckZ, minZ, maxZ)
	clampSpeed(state)

	updateStall(state, h)
end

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
		stallTimer = 0,
		serveCount = 0,
	}
	resetPuck(state)
	return state
end

TableSim.resetPuck = resetPuck

function TableSim.puckSpeed(state: SimState): number
	return math.sqrt(state.puckVX * state.puckVX + state.puckVZ * state.puckVZ)
end

function TableSim.step(state: SimState, p1Input: MalletInput?, p2Input: MalletInput?, dt: number): { SimEvent }
	local events: { SimEvent } = {}
	if not isFinite(dt) or dt <= 0 then
		return events
	end

	local cfg = state.config
	applyInput(p1Input, state.mallets[1])
	local opponent = state.mallets[2]
	if opponent.active then
		applyInput(p2Input, opponent)
	end

	local count = math.clamp(math.ceil(dt / cfg.substepDt - 1e-6), 1, MAX_SUBSTEPS)
	local h = dt / count
	for _ = 1, count do
		substep(state, h, events)
	end
	return events
end

return TableSim
