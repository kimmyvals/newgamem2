--!strict
--[[
	BotBrain: profile-driven deterministic air hockey bot. Pure Luau, no
	Roblox globals, no math.random (internal seeded Park-Miller LCG), so
	bot-vs-bot matches replay identically from the same seeds.

	All reasoning happens in a "local" frame where the bot defends the +Z goal
	(side 1 layout); side 2 mirrors z. Output is a direct-mode MalletInput
	whose target is capped to profile.speedScale * maxMalletStrikeSpeed
	(not the much higher free-tracking maxMalletMoveSpeed); the drive through
	the puck on a clear/serve and the intercept jab use their own lower caps,
	so routine clears leave at a fair speed while positioning stays quick.

	Behaviors (priority order while playing):
	  1. Clear: dead/center puck, or puck behind the mallet (own-goal
	     prevention) -> get behind the puck, then drive it forward into
	     open space away from the opponent mallet.
	  2. Intercept: puck coming at the bot -> straight-line prediction
	     (no multi-rail reads) to the crease line, jab forward on arrival.
	  3. Home arc: otherwise hold an arc in front of the crease tracking puck x.
]]

local MatchRules = require("./MatchRules")
local TableConfig = require("./TableConfig")
local TableSim = require("./TableSim")

type Config = TableConfig.Config
type SimState = TableSim.SimState
type MalletInput = TableSim.MalletInput

-- Pure data: Session 3 ELO tiers are just different tables of these.
export type BotProfile = {
	name: string,
	speedScale: number, -- fraction of config.maxMalletStrikeSpeed the bot may move at
	homeDepth: number, -- crease arc radius measured from the goal center
	arcMaxAngle: number, -- radians: how far the home arc swings to either side
	aimVariance: number, -- studs of deterministic jitter on shot aim
	interceptError: number, -- studs of deterministic jitter on intercept x
	deadPuckSpeed: number, -- puck slower than this on the bot's half gets cleared
	strikeReach: number, -- studs the mallet drives past the puck when striking
	jabLeadTime: number, -- seconds before an intercept to jab forward
	reactionTime: number, -- seconds of delay on the puck state used for reads
	jabSpeedScale: number, -- speed cap (fraction of maxMalletStrikeSpeed) for intercept jabs
	clearSpeedScale: number, -- speed cap (fraction of maxMalletStrikeSpeed) driving through a clear/serve
}

export type Bot = {
	profile: BotProfile,
	rng: number,
	aimJitter: number,
	interceptJitter: number,
	mode: string,
	-- Delayed puck observations (ring buffer) for reaction time.
	obsX: { number },
	obsZ: { number },
	obsVX: { number },
	obsVZ: { number },
	obsHead: number,
	obsCount: number,
	lastTeleport: number,
}

type MatchState = MatchRules.MatchState

local MEDIUM: BotProfile = table.freeze({
	name = "Medium",
	speedScale = 0.95,
	homeDepth = 3.0,
	arcMaxAngle = 0.85,
	aimVariance = 1.1,
	interceptError = 0.7,
	deadPuckSpeed = 12,
	strikeReach = 2.4,
	jabLeadTime = 0.06,
	reactionTime = 0.12,
	jabSpeedScale = 0.28,
	clearSpeedScale = 0.62,
})

local LCG_MOD = 2147483647
local LCG_MUL = 48271
local BEHIND_GAP = 0.35
local ALIGN_TOLERANCE = 0.5
local OBS_CAPACITY = 64
local ORBIT_STEP = math.rad(40) -- radians the route-around waypoint advances per tick

local BotBrain = {}

BotBrain.Profiles = table.freeze({ Medium = MEDIUM })
BotBrain.DefaultProfile = MEDIUM

local function nextRandom(bot: Bot): number
	bot.rng = (bot.rng * LCG_MUL) % LCG_MOD
	return bot.rng / LCG_MOD
end

local function jitter(bot: Bot, amount: number): number
	return (nextRandom(bot) * 2 - 1) * amount
end

function BotBrain.create(profile: BotProfile?, seed: number?): Bot
	local s = math.floor(math.abs(seed or 1)) % LCG_MOD
	if s == 0 then
		s = 1
	end
	local bot: Bot = {
		profile = profile or MEDIUM,
		rng = s,
		aimJitter = 0,
		interceptJitter = 0,
		mode = "home",
		obsX = table.create(OBS_CAPACITY, 0),
		obsZ = table.create(OBS_CAPACITY, 0),
		obsVX = table.create(OBS_CAPACITY, 0),
		obsVZ = table.create(OBS_CAPACITY, 0),
		obsHead = 0,
		obsCount = 0,
		lastTeleport = -1,
	}
	return bot
end

local function normalize(x: number, z: number, fx: number, fz: number): (number, number)
	local len = math.sqrt(x * x + z * z)
	if len < 1e-9 then
		return fx, fz
	end
	return x / len, z / len
end

-- Mallet bounds in the local frame (the bot owns z in [r, halfL - r]).
local function clampLocal(cfg: Config, x: number, z: number): (number, number)
	local r = cfg.malletRadius
	local halfW = cfg.width * 0.5
	local halfL = cfg.length * 0.5
	x = math.clamp(x, -halfW + r, halfW - r)
	z = math.clamp(z, r, halfL - r)
	local limit = halfW + halfL - cfg.cornerChamfer - r * math.sqrt(2)
	local excess = math.abs(x) + math.abs(z) - limit
	if excess > 0 then
		x -= (if x < 0 then -1 else 1) * excess * 0.5
		z -= excess * 0.5
		x = math.clamp(x, -halfW + r, halfW - r)
		z = math.clamp(z, r, halfL - r)
	end
	return x, z
end

local function reachable(cfg: Config, x: number, z: number): boolean
	local cx, cz = clampLocal(cfg, x, z)
	return math.abs(cx - x) < 0.05 and math.abs(cz - z) < 0.05
end

local function setMode(bot: Bot, mode: string)
	if bot.mode ~= mode then
		bot.mode = mode
		bot.aimJitter = jitter(bot, bot.profile.aimVariance)
		bot.interceptJitter = jitter(bot, bot.profile.interceptError)
	end
end

local function homeArc(bot: Bot, cfg: Config, px: number, pz: number): (number, number)
	local halfL = cfg.length * 0.5
	local dx, dz = normalize(px, pz - halfL, 0, -1)
	local angle = math.clamp(math.atan2(dx, -dz), -bot.profile.arcMaxAngle, bot.profile.arcMaxAngle)
	local depth = bot.profile.homeDepth
	return math.sin(angle) * depth, halfL - math.cos(angle) * depth
end

-- Pick a forward shot direction whose "behind the puck" staging point is
-- reachable. Returns the shot direction (unit, local frame).
local function chooseShot(bot: Bot, cfg: Config, px: number, pz: number, oppX: number): (number, number)
	local halfW = cfg.width * 0.5
	local halfL = cfg.length * 0.5
	local gw2 = cfg.goalWidth * 0.5
	local contact = cfg.puckRadius + cfg.malletRadius
	local stage = contact + BEHIND_GAP

	-- Open space: the goal side away from the opponent's mallet.
	local openSign = if oppX > 0 then -1 else 1
	local aimX = openSign * gw2 * 0.55 + bot.aimJitter
	local wallX = halfW - cfg.puckRadius
	local aims = {
		{ aimX, -halfL },
		{ 2 * wallX - aimX, -halfL }, -- bank off the +X rail
		{ -2 * wallX - aimX, -halfL }, -- bank off the -X rail
	}
	for _, aim in aims do
		local dx, dz = normalize(aim[1] - px, aim[2] - pz, 0, -1)
		if dz < -0.25 and reachable(cfg, px - dx * stage, pz - dz * stage) then
			return dx, dz
		end
	end
	-- Scan forward-ish angles, then anything that moves the puck away.
	for step = 1, 17 do
		local angle = math.rad(5 * step)
		for _, s in { 1, -1 } do
			local dx, dz = math.sin(angle * s), -math.cos(angle)
			if reachable(cfg, px - dx * stage, pz - dz * stage) then
				return dx, dz
			end
		end
	end
	return normalize(-px, -1, 0, -1)
end

-- Get behind the puck along the shot line, routing around it, then drive
-- through. The third return is true while driving through the puck.
local function clearPuck(
	bot: Bot,
	cfg: Config,
	px: number,
	pz: number,
	mx: number,
	mz: number,
	oppX: number
): (number, number, boolean)
	local contact = cfg.puckRadius + cfg.malletRadius
	local stage = contact + BEHIND_GAP
	local dx, dz = chooseShot(bot, cfg, px, pz, oppX)
	local vx, vz = mx - px, mz - pz
	local behind = -(vx * dx + vz * dz)
	local perpX, perpZ = -dz, dx
	local lateral = vx * perpX + vz * perpZ

	if behind > contact * 0.6 and math.abs(lateral) < ALIGN_TOLERANCE then
		local reach = bot.profile.strikeReach
		return px + dx * reach, pz + dz * reach, true
	end

	local bx, bz = px - dx * stage, pz - dz * stage
	-- Route around the puck if the straight path to the staging point crosses it.
	local sx, sz = bx - mx, bz - mz
	local segLen2 = sx * sx + sz * sz
	local t = if segLen2 > 1e-9 then math.clamp(((px - mx) * sx + (pz - mz) * sz) / segLen2, 0, 1) else 0
	local cx, cz = mx + sx * t - px, mz + sz * t - pz
	if behind < contact and cx * cx + cz * cz < (contact + 0.25) ^ 2 then
		local ringR = contact + 0.6
		local ux, uz = mx - px, mz - pz
		if ux * ux + uz * uz < (ringR + 0.6) ^ 2 then
			-- Already circling the puck: step the waypoint further around the
			-- ring toward the staging point. A fixed side waypoint would be
			-- re-targeted forever once the mallet sits on it.
			local sign = if lateral < 0 then -1 else 1
			local bxn, bzn = -dx, -dz
			local curAngle = math.atan2(uz, ux)
			local behindAngle = math.atan2(bzn, bxn)
			local delta = (behindAngle - curAngle + math.pi) % (2 * math.pi) - math.pi
			if math.abs(delta) > 1e-3 then
				sign = if delta < 0 then -1 else 1
			end
			for _, s in { sign, -sign } do
				local a = curAngle + s * math.min(math.abs(delta), ORBIT_STEP)
				local ox, oz = px + math.cos(a) * ringR, pz + math.sin(a) * ringR
				if reachable(cfg, ox, oz) then
					return ox, oz, false
				end
			end
		end
		local side = if lateral < 0 then -1 else 1
		local wx = px + perpX * side * (contact + 0.6) - dx * 0.3
		local wz = pz + perpZ * side * (contact + 0.6) - dz * 0.3
		if not reachable(cfg, wx, wz) then
			wx = px - perpX * side * (contact + 0.6) - dx * 0.3
			wz = pz - perpZ * side * (contact + 0.6) - dz * 0.3
		end
		return wx, wz, false
	end
	return bx, bz, false
end

-- Record the live puck state and return the one reactionTime ago.
local function observe(bot: Bot, sim: SimState, dt: number): (number, number, number, number)
	if sim.teleportCount ~= bot.lastTeleport then
		bot.lastTeleport = sim.teleportCount
		bot.obsCount = 0
	end
	local head = bot.obsHead % OBS_CAPACITY + 1
	bot.obsHead = head
	bot.obsX[head], bot.obsZ[head] = sim.puckX, sim.puckZ
	bot.obsVX[head], bot.obsVZ[head] = sim.puckVX, sim.puckVZ
	bot.obsCount = math.min(bot.obsCount + 1, OBS_CAPACITY)

	local delay = if dt > 0 then math.floor(bot.profile.reactionTime / dt + 0.5) else 0
	delay = math.clamp(delay, 0, bot.obsCount - 1)
	local idx = (head - 1 - delay) % OBS_CAPACITY + 1
	return bot.obsX[idx], bot.obsZ[idx], bot.obsVX[idx], bot.obsVZ[idx]
end

function BotBrain.computeInput(bot: Bot, sim: SimState, match: MatchState, side: number, dt: number): MalletInput
	local cfg = sim.config
	local profile = bot.profile
	local flip = if side == 2 then -1 else 1
	local mallet = sim.mallets[side]
	local opponent = sim.mallets[if side == 1 then 2 else 1]

	-- Local frame: bot defends +Z. Reads use the reaction-delayed puck.
	local ox, oz, ovx, ovz = observe(bot, sim, dt)
	-- Straight-line extrapolation over the delay: exact for direct shots,
	-- wrong after a rail bounce (bank shots beat the bot).
	local lead = bot.profile.reactionTime
	local halfW = cfg.width * 0.5 - cfg.puckRadius
	local px = math.clamp(ox + ovx * lead, -halfW, halfW)
	local pz = (oz + ovz * lead) * flip
	local pvx, pvz = ovx, ovz * flip
	local mx, mz = mallet.x, mallet.z * flip
	local oppX = opponent.x
	local halfL = cfg.length * 0.5
	local contact = cfg.puckRadius + cfg.malletRadius
	local speed = math.sqrt(pvx * pvx + pvz * pvz)

	local tx: number, tz: number
	local speedCap = profile.speedScale
	if match.phase ~= "playing" then
		setMode(bot, "home")
		tx, tz = homeArc(bot, cfg, if match.phase == "kickoff" then px else 0, if match.phase == "kickoff" then pz else -halfL)
	else
		local centerDead = math.abs(pz) <= cfg.puckRadius and speed < 3
		local deadOnMyHalf = pz > 0 and speed < profile.deadPuckSpeed
		local behindMallet = pz > 0 and pz > mz - 0.2
		if centerDead or deadOnMyHalf or behindMallet then
			setMode(bot, "clear")
			-- Lead a slow puck slightly.
			local striking
			tx, tz, striking = clearPuck(bot, cfg, px + pvx * 0.08, pz + pvz * 0.08, mx, mz, oppX)
			if striking then
				speedCap = math.min(speedCap, profile.clearSpeedScale)
			end
		elseif pvz > 1 and pz > -halfL * 0.6 then
			setMode(bot, "intercept")
			local lineZ = halfL - profile.homeDepth
			local timeToLine = (lineZ - pz) / pvz
			local timeToMallet = math.max((mz - contact - pz) / pvz, 0)
			if timeToMallet <= profile.jabLeadTime then
				-- Jab forward to meet the puck.
				local hitX = px + pvx * timeToMallet
				tx, tz = hitX + bot.interceptJitter * 0.5, mz - profile.strikeReach
				speedCap = math.min(speedCap, profile.jabSpeedScale)
			else
				local ix = px + pvx * math.max(timeToLine, 0)
				tx, tz = ix + bot.interceptJitter, lineZ
			end
		else
			setMode(bot, "home")
			tx, tz = homeArc(bot, cfg, px, pz)
		end
	end

	tx, tz = clampLocal(cfg, tx, tz)

	-- Cap the bot's movement speed.
	local maxStep = speedCap * cfg.maxMalletStrikeSpeed * dt
	local dx, dz = tx - mx, tz - mz
	local dist = math.sqrt(dx * dx + dz * dz)
	if dist > maxStep and dist > 1e-9 then
		tx = mx + dx / dist * maxStep
		tz = mz + dz / dist * maxStep
	end

	return { mode = "direct", targetX = tx, targetZ = tz * flip }
end

return BotBrain
