--!strict
--[[
	BotBrain: a 5-opponent, chess-style personality ladder for air hockey.
	Pure Luau, no Roblox globals, no math.random (internal seeded Park-Miller
	LCG), so bot-vs-bot matches replay identically from the same seeds.

	Every bot plays by TableSim's rules: it only emits a direct-mode
	MalletInput whose step is capped to a fraction of maxMalletStrikeSpeed and
	clamped to its own half and chamfers. Strength comes from decisions, not
	from cheating physics. The hand has inertia: its velocity steers toward the
	plan at the profile's `accel` (braking smoothly into a resting spot, never
	braking a strike), so no 120Hz substep snaps it from one direction to
	another.

	All reasoning happens in a "local" frame where the bot defends the +Z goal
	(side 1 layout); side 2 mirrors z (x is unchanged, the table is symmetric).

	Ladder (BotBrain.ROSTER order), each with a readable habit to exploit:
	  1 CHASER  lunges forward and wide at the puck (over-leads its jabs),
	            drifts loosely when the puck is away, recovers slowly; loose
	            straight shots, no bank reads. Tap around the lunge.
	  2 RUSHER  camps high near the center line, rips fast straight drives,
	            then commits to a ~0.18s follow-through. No bank reads: angled
	            cuts and quick counters get behind it.
	  3 WALL    deep, calm crease defender that won't chase fast pucks into the
	            side corners; controlled straight clears. Reads straight lines
	            only, so sharp 1-rail banks beat it.
	  4 BANKER  mid-depth; banks (exact 1-rail math) into the open lane on
	            serves, clears and drives. Slow to recover from wide angles.
	  5 SHARK   reads routine 1-rail banks on defense (it misjudges the
	            exit angle smoothly more above bankReadSoftSpeed, so hard,
	            sharp banks can still beat it), pulls back to trap fast shots,
	            baits slow pucks for <= 0.2s then snaps straight or bank into
	            the open lane, biases against repeated attack lanes, and reads
	            the opponent's kickoff stance for its serve.

	Shared to every bot: a reaction delay (> 0) on the puck reads, an
	own-goal-safe clear that gets behind the puck (locking its aim for a beat
	so two readers never chase each other's twitches), and a deadlock-safe
	route-around orbit plus a seeded stuck-breaker so no matchup ever freezes
	on a dead puck. Aim/intercept/drift jitter is re-rolled only on real
	changes of situation (an opponent strike, a serve reset, a fresh
	possession), never on mode flips, and the resting home spot ignores small
	puck drifts, so a defender holds a calm stance. A serving bot stages on a
	clean runway behind the held serve puck, and a puck rolling at the bot's
	goal is met from the front, never orbited from behind.
]]

local MatchRules = require("./MatchRules")
local TableConfig = require("./TableConfig")
local TableSim = require("./TableSim")

type Config = TableConfig.Config
type SimState = TableSim.SimState
type MalletInput = TableSim.MalletInput
type MatchState = MatchRules.MatchState

export type ShotStyle = "loose" | "straight" | "controlled" | "bank" | "adaptive"

-- Pure data: ELO tiers are just different tables of these.
export type BotProfile = {
	id: string, -- roster key, e.g. "WALL"
	name: string, -- HUD label, e.g. "3 WALL"
	tier: number, -- 1 (easiest) .. 5 (boss)
	speedScale: number, -- fraction of config.maxMalletStrikeSpeed the bot may move at
	accel: number, -- studs/s^2: how fast the hand can change velocity (inertia)
	recoverSpeedScale: number, -- speed cap (same units) while moving back toward its goal
	homeDepth: number, -- home position distance from the goal center
	arcMaxAngle: number, -- radians: how far the home arc swings to either side
	homeTrack: number, -- 0 = arc home; > 0 = loose home that follows puck x by this fraction
	awayDrift: number, -- studs the home drifts forward while the puck is on the opponent half
	interceptDepth: number, -- intercept line distance from the goal center
	cornerHoldSpeed: number, -- puck in a side corner faster than this is left alone (0 = chase it)
	interceptOverlead: number, -- seconds of extra lateral lead (overcommits wide)
	aimVariance: number, -- studs of deterministic jitter on shot aim
	aimLane: number, -- aim lanes at +-goalWidth/2 * aimLane (higher = closer to the posts)
	interceptError: number, -- studs of deterministic jitter on intercept x
	deadPuckSpeed: number, -- puck slower than this on the bot's half gets attacked/cleared
	strikeReach: number, -- studs the mallet drives past the puck when striking
	jabLeadTime: number, -- seconds before an intercept to jab forward
	reactionTime: number, -- seconds of delay on the puck state used for reads (> 0)
	jabSpeedScale: number, -- speed cap for intercept jabs
	clearSpeedScale: number, -- speed cap driving through a clear/serve/drive
	alignTolerance: number, -- studs of lateral slack before driving through the puck
	commitTime: number, -- seconds of forced follow-through after the bot's own strike
	shotStyle: ShotStyle,
	readsBanks: boolean, -- predicts one flat side-rail bounce on defense
	bankReadSoftSpeed: number, -- banks faster than this are misjudged, smoothly more with speed...
	bankReadMaxSpeed: number, -- ...up to the full BANK_MISREAD at this speed
	trapMinSpeed: number, -- incoming speed that triggers a pullback trap (0 = never)
	trapSpeed: number, -- studs/s the mallet retreats through a trap
	trapDepth: number, -- trap line distance from the goal center
	baitTime: number, -- max seconds to shadow a slow puck before snapping (0 = never)
	baitCooldown: number, -- seconds between baits
	antiSpamBias: number, -- studs the home shifts toward a repeated attack lane (0 = off)
}

export type Bot = {
	profile: BotProfile,
	rng: number,
	aimJitter: number,
	interceptJitter: number,
	driftJitter: number,
	mode: string,
	-- Hand velocity in the local frame (inertia).
	vx: number,
	vz: number,
	-- Delayed puck observations (ring buffer) for reaction time.
	obsX: { number },
	obsZ: { number },
	obsVX: { number },
	obsVZ: { number },
	obsHead: number,
	obsCount: number,
	lastTeleport: number,
	-- Transient tactical state (cleared by setProfile / resets).
	seenHitTime: number,
	seenOppHitTime: number,
	stageTimer: number,
	homeX: number,
	homeZ: number,
	commitTimer: number,
	pullTimer: number,
	pullDX: number,
	pullDZ: number,
	baitTimer: number,
	baitCooldown: number,
	baitOppX: number,
	lockTimer: number,
	lockDX: number,
	lockDZ: number,
	stuckTimer: number,
	waitTimer: number,
	lastShotBank: boolean,
	serving: boolean,
	kickoffOppX: number,
	kickoffOppZ: number,
	oppX: number,
	oppVX: number,
	prevPuckZ: number,
	lanes: { number },
	laneCount: number,
	laneHead: number,
}

local LCG_MOD = 2147483647
local LCG_MUL = 48271
local BEHIND_GAP = 0.35
local OBS_CAPACITY = 64
local ORBIT_STEP = math.rad(40) -- radians the route-around waypoint advances per tick
local LANE_MEMORY = 3
local TRAP_PULL_LEAD = 0.075 -- seconds before contact the pullback starts
local TRAP_HOLD = 0.05 -- seconds the pullback continues past predicted contact
local BAIT_MAX_SPEED = 7
local LOCK_SEC = 0.9
local STUCK_SEC = 0.3 -- a clear that hasn't moved the puck this long re-rolls its angle
local HOME_DEADZONE = 0.35 -- studs the ideal home spot must drift before a settled bot follows it
local HOME_SETTLED = 0.05 -- studs from its home spot at which the hand counts as settled
local SERVE_RUNWAY = 1.8 -- studs of clear runway behind the held serve puck
local SETTLE_MAX_SPEED = 4 -- precision shooters only settle their feet on a puck slower than this
local SETTLE_SLIP = 5 -- ...and only while sliding sideways faster than this
local STAGE_SETTLE_MAX = 0.18 -- seconds a precision shooter may settle once aligned
local BAIT_SHADOW = 0.9 -- extra studs a baiting SHARK hangs back from the staging point
local BAIT_RANGE = 1.8 -- bait aborts once the puck is this far past the shadow spot
local ROLLER_SPEED = 3 -- a puck rolling at the goal faster than this is met from the front
local RUNWAY_MAX = 1.6 -- studs: longest wind-up behind the staging point
local ROLLING_ALIGN = 0.45 -- studs of lateral slack on a rolling puck (any profile)
local ROLL_LEAD_MAX = 0.3 -- seconds: longest lead on a rolling puck
local BANK_MISREAD = 2.0 -- fraction of a bank's exit angle a reader misses at bankReadMaxSpeed

local function profile(p: BotProfile): BotProfile
	return table.freeze(p)
end

local CHASER = profile({
	id = "CHASER",
	name = "1 CHASER",
	tier = 1,
	speedScale = 0.7,
	accel = 380,
	recoverSpeedScale = 0.42,
	homeDepth = 4.6,
	arcMaxAngle = 1.1,
	homeTrack = 0.8,
	awayDrift = 3.2,
	interceptDepth = 7.6,
	cornerHoldSpeed = 0,
	interceptOverlead = 0.32,
	aimVariance = 2.3,
	aimLane = 0,
	interceptError = 1.5,
	deadPuckSpeed = 20,
	strikeReach = 3.4,
	jabLeadTime = 0.17,
	reactionTime = 0.2,
	jabSpeedScale = 0.36,
	clearSpeedScale = 0.48,
	alignTolerance = 0.6,
	commitTime = 0.1,
	shotStyle = "loose",
	readsBanks = false,
	bankReadSoftSpeed = 0,
	bankReadMaxSpeed = 0,
	trapMinSpeed = 0,
	trapSpeed = 0,
	trapDepth = 0,
	baitTime = 0,
	baitCooldown = 0,
	antiSpamBias = 0,
})

local RUSHER = profile({
	id = "RUSHER",
	name = "2 RUSHER",
	tier = 2,
	speedScale = 0.9,
	accel = 750,
	recoverSpeedScale = 0.62,
	homeDepth = 8.4,
	arcMaxAngle = 0.5,
	homeTrack = 0.55,
	awayDrift = 0.6,
	interceptDepth = 8.4,
	cornerHoldSpeed = 0,
	interceptOverlead = 0,
	aimVariance = 1.0,
	aimLane = 0.55,
	interceptError = 0.9,
	deadPuckSpeed = 22,
	strikeReach = 3.0,
	jabLeadTime = 0.09,
	reactionTime = 0.15,
	jabSpeedScale = 0.55,
	clearSpeedScale = 0.82,
	alignTolerance = 0.45,
	commitTime = 0.18,
	shotStyle = "straight",
	readsBanks = false,
	bankReadSoftSpeed = 0,
	bankReadMaxSpeed = 0,
	trapMinSpeed = 0,
	trapSpeed = 0,
	trapDepth = 0,
	baitTime = 0,
	baitCooldown = 0,
	antiSpamBias = 0,
})

local WALL = profile({
	id = "WALL",
	name = "3 WALL",
	tier = 3,
	speedScale = 0.95,
	accel = 1200,
	recoverSpeedScale = 0.95,
	homeDepth = 2.9,
	arcMaxAngle = 0.85,
	homeTrack = 0,
	awayDrift = 0,
	interceptDepth = 2.9,
	cornerHoldSpeed = 10,
	interceptOverlead = 0,
	aimVariance = 1.1,
	aimLane = 0.55,
	interceptError = 0.7,
	deadPuckSpeed = 12,
	strikeReach = 2.4,
	jabLeadTime = 0.05,
	reactionTime = 0.12,
	jabSpeedScale = 0.28,
	clearSpeedScale = 0.62,
	alignTolerance = 0.45,
	commitTime = 0,
	shotStyle = "controlled",
	readsBanks = false,
	bankReadSoftSpeed = 0,
	bankReadMaxSpeed = 0,
	trapMinSpeed = 0,
	trapSpeed = 0,
	trapDepth = 0,
	baitTime = 0,
	baitCooldown = 0,
	antiSpamBias = 0,
})

local BANKER = profile({
	id = "BANKER",
	name = "4 BANKER",
	tier = 4,
	speedScale = 0.97,
	accel = 750,
	recoverSpeedScale = 0.8,
	homeDepth = 3.8,
	arcMaxAngle = 0.8,
	homeTrack = 0,
	awayDrift = 0,
	interceptDepth = 3.6,
	cornerHoldSpeed = 0,
	interceptOverlead = 0,
	aimVariance = 0.45,
	aimLane = 0.66,
	interceptError = 0.45,
	deadPuckSpeed = 12,
	strikeReach = 2.6,
	jabLeadTime = 0.06,
	reactionTime = 0.1,
	jabSpeedScale = 0.3,
	clearSpeedScale = 0.7,
	alignTolerance = 0.16,
	commitTime = 0,
	shotStyle = "bank",
	readsBanks = false,
	bankReadSoftSpeed = 0,
	bankReadMaxSpeed = 0,
	trapMinSpeed = 0,
	trapSpeed = 0,
	trapDepth = 0,
	baitTime = 0,
	baitCooldown = 0,
	antiSpamBias = 0,
})

local SHARK = profile({
	id = "SHARK",
	name = "5 SHARK",
	tier = 5,
	speedScale = 1.0,
	accel = 900,
	recoverSpeedScale = 1.0,
	homeDepth = 3.2,
	arcMaxAngle = 0.85,
	homeTrack = 0,
	awayDrift = 0,
	interceptDepth = 3.2,
	cornerHoldSpeed = 0,
	interceptOverlead = 0,
	aimVariance = 0.35,
	aimLane = 0.72,
	interceptError = 0.25,
	deadPuckSpeed = 12,
	strikeReach = 2.6,
	jabLeadTime = 0.05,
	reactionTime = 0.07,
	jabSpeedScale = 0.65,
	clearSpeedScale = 0.86,
	alignTolerance = 0.15,
	commitTime = 0,
	shotStyle = "adaptive",
	readsBanks = true,
	bankReadSoftSpeed = 36,
	bankReadMaxSpeed = 60,
	trapMinSpeed = 46,
	trapSpeed = 15,
	trapDepth = 4.4,
	baitTime = 0.2,
	baitCooldown = 1.0,
	antiSpamBias = 0.9,
})

local BotBrain = {}

BotBrain.ROSTER = table.freeze({ CHASER, RUSHER, WALL, BANKER, SHARK }) :: { BotProfile }
BotBrain.Profiles = table.freeze({
	CHASER = CHASER,
	RUSHER = RUSHER,
	WALL = WALL,
	BANKER = BANKER,
	SHARK = SHARK,
})
BotBrain.DefaultProfile = WALL

-- Look up a roster profile by id ("SHARK") or HUD name ("5 SHARK").
function BotBrain.getProfile(id: string): BotProfile
	for _, p in BotBrain.ROSTER do
		if p.id == id or p.name == id then
			return p
		end
	end
	error(`BotBrain.getProfile: unknown bot '{id}'`, 2)
end

local function nextRandom(bot: Bot): number
	bot.rng = (bot.rng * LCG_MUL) % LCG_MOD
	return bot.rng / LCG_MOD
end

local function jitter(bot: Bot, amount: number): number
	return (nextRandom(bot) * 2 - 1) * amount
end

local function signOf(n: number): number
	return if n < 0 then -1 else 1
end

-- Clear every transient read/plan; keeps profile and rng.
local function resetTransient(bot: Bot)
	bot.mode = "home"
	bot.vx, bot.vz = 0, 0
	bot.obsHead = 0
	bot.obsCount = 0
	bot.lastTeleport = -1
	bot.seenHitTime = -math.huge
	bot.seenOppHitTime = -math.huge
	bot.stageTimer = 0
	bot.homeX, bot.homeZ = 0 / 0, 0 / 0
	bot.commitTimer = 0
	bot.pullTimer = 0
	bot.pullDX, bot.pullDZ = 0, 1
	bot.baitTimer = 0
	bot.baitCooldown = 0
	bot.baitOppX = 0
	bot.lockTimer = 0
	bot.lockDX, bot.lockDZ = 0, -1
	bot.stuckTimer = 0
	bot.waitTimer = 0
	bot.lastShotBank = false
	bot.serving = false
	bot.kickoffOppX = 0
	bot.kickoffOppZ = 0
	bot.oppX = 0 / 0
	bot.oppVX = 0
	bot.prevPuckZ = 0
	bot.laneCount = 0
	bot.laneHead = 0
	table.clear(bot.lanes)
end

function BotBrain.create(profileArg: BotProfile?, seed: number?): Bot
	local s = math.floor(math.abs(seed or 1)) % LCG_MOD
	if s == 0 then
		s = 1
	end
	local bot: Bot = {
		profile = profileArg or WALL,
		rng = s,
		aimJitter = 0,
		interceptJitter = 0,
		driftJitter = 0,
		mode = "home",
		vx = 0,
		vz = 0,
		obsX = table.create(OBS_CAPACITY, 0),
		obsZ = table.create(OBS_CAPACITY, 0),
		obsVX = table.create(OBS_CAPACITY, 0),
		obsVZ = table.create(OBS_CAPACITY, 0),
		obsHead = 0,
		obsCount = 0,
		lastTeleport = -1,
		seenHitTime = -math.huge,
		seenOppHitTime = -math.huge,
		stageTimer = 0,
		homeX = 0,
		homeZ = 0,
		commitTimer = 0,
		pullTimer = 0,
		pullDX = 0,
		pullDZ = 1,
		baitTimer = 0,
		baitCooldown = 0,
		baitOppX = 0,
		lockTimer = 0,
		lockDX = 0,
		lockDZ = -1,
		stuckTimer = 0,
		waitTimer = 0,
		lastShotBank = false,
		serving = false,
		kickoffOppX = 0,
		kickoffOppZ = 0,
		oppX = 0,
		oppVX = 0,
		prevPuckZ = 0,
		lanes = {},
		laneCount = 0,
		laneHead = 0,
	}
	resetTransient(bot)
	return bot
end

-- Swap personality mid-session; all perception, bait, commit, trap and
-- anti-spam memory starts fresh so the new bot carries no stale plan.
function BotBrain.setProfile(bot: Bot, newProfile: BotProfile)
	bot.profile = newProfile
	resetTransient(bot)
	bot.aimJitter = 0
	bot.interceptJitter = 0
	bot.driftJitter = 0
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
		x -= signOf(x) * excess * 0.5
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
	bot.mode = mode
end

-- Fresh aim/intercept/drift error. Rolled only when the situation really
-- changes (opponent strike, serve reset, fresh possession), never on a mode
-- flip, so a bot toggling between two plans doesn't twitch between two aims.
local function rerollJitter(bot: Bot)
	bot.aimJitter = jitter(bot, bot.profile.aimVariance)
	bot.interceptJitter = jitter(bot, bot.profile.interceptError)
	bot.driftJitter = jitter(bot, 1)
end

----------------------------------------------------------------------------
-- Exact 1-rail geometry (shared by BANKER offense and SHARK offense/defense)
----------------------------------------------------------------------------

-- Largest |z| at which a puck center still meets the flat side rail rather
-- than the 45° corner chamfer.
local function flatRailLimit(cfg: Config): number
	return cfg.length * 0.5 - cfg.cornerChamfer - cfg.puckRadius
end

--[[
	Bank point on side rail `railSign` (+1 / -1) for a puck at (px, pz) to
	reach (tx, tz) after one bounce. The puck-center rail plane is
	W = railSign * (halfW - puckRadius); a rail bounce keeps vz and turns vx
	into -e * vx (e = wallRestitution), so the exit leg is flatter:
	  zWall = pz + (tz - pz) * e(W - px) / (e(W - px) + (W - tx))
	Surface drag scales both components equally, so the path is exact.
	Returns nil if the bounce would land on a corner chamfer, or would not lie
	between the puck and the target.
]]
function BotBrain.bankWallZ(cfg: Config, px: number, pz: number, tx: number, tz: number, railSign: number): number?
	local e = cfg.wallRestitution
	local W = signOf(railSign) * (cfg.width * 0.5 - cfg.puckRadius)
	local a = e * (W - px)
	local b = W - tx
	if a * signOf(railSign) <= 1e-6 or b * signOf(railSign) <= 1e-6 then
		return nil
	end
	local zWall = pz + (tz - pz) * a / (a + b)
	if math.abs(zWall) >= flatRailLimit(cfg) then
		return nil
	end
	if (zWall - pz) * (tz - pz) <= 0 then
		return nil
	end
	return zWall
end

-- How badly a bank reader misjudges a 1-rail bounce at this puck speed:
-- 0 = exact; it grows smoothly (quadratically) from bankReadSoftSpeed and
-- reaches BANK_MISREAD at bankReadMaxSpeed. The reader underestimates the
-- exit angle by that fraction, so the miss grows with the bank's speed and
-- sharpness, with no speed cliff.
local function bankMisread(p: BotProfile, speed: number): number
	local span = p.bankReadMaxSpeed - p.bankReadSoftSpeed
	if span <= 1e-6 then
		return if speed <= p.bankReadSoftSpeed then 0 else BANK_MISREAD
	end
	local k = math.clamp((speed - p.bankReadSoftSpeed) / span, 0, 1)
	return k * k * BANK_MISREAD
end

--[[
	Follow a puck from (x, z) with velocity (vx, vz), vz > 0 (local frame,
	heading at the bot), to the line z = zLine. With readBanks, one flat
	side-rail bounce on the way is reflected (its exit angle underestimated by
	the `misread` fraction); otherwise the straight line runs through the rail
	(the reader is fooled by banks).
	Returns x at the line, the time to it, and the start of the final leg
	(x, z, vx, vz, its start time).
]]
local function pathToLine(
	cfg: Config,
	x: number,
	z: number,
	vx: number,
	vz: number,
	zLine: number,
	readBanks: boolean,
	misread: number
): (number, number, number, number, number, number, number)
	local t = (zLine - z) / vz
	local xl = x + vx * t
	local W = cfg.width * 0.5 - cfg.puckRadius
	if readBanks and math.abs(xl) > W and math.abs(vx) > 1e-6 then
		local wallX = signOf(vx) * W
		local tw = (wallX - x) / vx
		if tw >= 0 and tw < t then
			local zw = z + vz * tw
			if math.abs(zw) < flatRailLimit(cfg) then
				local nvx = -vx * cfg.wallRestitution * (1 - misread)
				local rem = t - tw
				return wallX + nvx * rem, t, wallX, zw, nvx, vz, tw
			end
		end
	end
	return xl, t, x, z, vx, vz, 0
end

-- Extrapolate the observed puck over `lead` seconds. Bank readers reflect a
-- flat-rail crossing (misjudged by `misread`, see bankMisread); everyone else
-- just clamps at the rail. The read never leaves the table (end walls / goal
-- mouths).
local function extrapolate(
	cfg: Config,
	x: number,
	z: number,
	vx: number,
	vz: number,
	lead: number,
	readBanks: boolean,
	misread: number
): (number, number, number, number)
	local W = cfg.width * 0.5 - cfg.puckRadius
	local nx = x + vx * lead
	local nz = z + vz * lead
	if math.abs(nx) > W then
		if readBanks and math.abs(nz) < flatRailLimit(cfg) then
			local s = signOf(nx)
			local e = cfg.wallRestitution * (1 - misread)
			nx = s * W - (nx - s * W) * e
			vx = -vx * e
			nx = math.clamp(nx, -W, W)
		else
			nx = math.clamp(nx, -W, W)
		end
	end
	local zMax = cfg.length * 0.5
	nz = math.clamp(nz, -zMax, zMax)
	return nx, nz, vx, vz
end

----------------------------------------------------------------------------
-- Shot selection
----------------------------------------------------------------------------

-- Distance from (qx, qz) to the segment (ax, az)-(bx, bz).
local function segmentDistance(qx: number, qz: number, ax: number, az: number, bx: number, bz: number): number
	local sx, sz = bx - ax, bz - az
	local len2 = sx * sx + sz * sz
	local t = if len2 > 1e-9 then math.clamp(((qx - ax) * sx + (qz - az) * sz) / len2, 0, 1) else 0
	local cx, cz = ax + sx * t - qx, az + sz * t - qz
	return math.sqrt(cx * cx + cz * cz)
end

type Shot = { dx: number, dz: number, score: number, bank: boolean, lane: number }

local function stagingOk(cfg: Config, px: number, pz: number, dx: number, dz: number): boolean
	local stage = cfg.puckRadius + cfg.malletRadius + BEHIND_GAP
	return reachable(cfg, px - dx * stage, pz - dz * stage)
end

-- Straight and 1-rail bank candidates into both goal lanes. Each is scored
-- by how far its path passes from where the opponent mallet is heading
-- (its x plus horizontal velocity): a bigger gap is a more open lane.
local function shotCandidates(
	bot: Bot,
	cfg: Config,
	px: number,
	pz: number,
	oppX: number,
	oppZ: number,
	oppVX: number
): { Shot }
	local halfL = cfg.length * 0.5
	local gw2 = cfg.goalWidth * 0.5
	local tz = -halfL
	local W = cfg.width * 0.5 - cfg.puckRadius
	local qx = math.clamp(oppX + oppVX * 0.18, -W, W)
	local shots: { Shot } = {}
	for _, lane in { -1, 1 } do
		local tx = math.clamp(
			lane * gw2 * bot.profile.aimLane + bot.aimJitter,
			-gw2 + cfg.puckRadius,
			gw2 - cfg.puckRadius
		)
		local dx, dz = normalize(tx - px, tz - pz, 0, -1)
		if dz < -0.25 and stagingOk(cfg, px, pz, dx, dz) then
			local score = segmentDistance(qx, oppZ, px, pz, tx, tz)
			table.insert(shots, { dx = dx, dz = dz, score = score, bank = false, lane = lane })
		end
		for _, rail in { -1, 1 } do
			local zWall = BotBrain.bankWallZ(cfg, px, pz, tx, tz, rail)
			if zWall then
				local wx = rail * W
				local bdx, bdz = normalize(wx - px, zWall - pz, 0, -1)
				if bdz < -0.25 and stagingOk(cfg, px, pz, bdx, bdz) then
					local score = math.min(
						segmentDistance(qx, oppZ, px, pz, wx, zWall),
						segmentDistance(qx, oppZ, wx, zWall, tx, tz)
					)
					table.insert(shots, { dx = bdx, dz = bdz, score = score, bank = true, lane = lane })
				end
			end
		end
	end
	return shots
end

-- Pick a forward shot direction whose "behind the puck" staging point is
-- reachable, by personality. Returns the unit shot direction and whether it
-- is a bank.
local function chooseShot(
	bot: Bot,
	cfg: Config,
	px: number,
	pz: number,
	oppX: number,
	oppZ: number,
	oppVX: number
): (number, number, boolean)
	local p = bot.profile
	local style = p.shotStyle
	local halfL = cfg.length * 0.5
	local gw2 = cfg.goalWidth * 0.5

	if style == "loose" then
		-- Straight at the goal center with loose aim; never banks.
		local dx, dz = normalize(bot.aimJitter - px, -halfL - pz, 0, -1)
		if dz < -0.25 and stagingOk(cfg, px, pz, dx, dz) then
			return dx, dz, false
		end
	elseif style == "straight" or style == "controlled" then
		-- Straight into the lane away from the opponent mallet.
		local openSign = if oppX > 0 then -1 else 1
		local tx = openSign * gw2 * p.aimLane + bot.aimJitter
		local dx, dz = normalize(tx - px, -halfL - pz, 0, -1)
		if dz < -0.25 and stagingOk(cfg, px, pz, dx, dz) then
			return dx, dz, false
		end
	else
		local shots = shotCandidates(bot, cfg, px, pz, oppX, oppZ, oppVX)
		local best: Shot? = nil
		local bestScore = -math.huge
		if style == "bank" then
			-- Bank into the open lane (away from where the opponent is
			-- heading) whenever a chamfer-safe bank exists; any bank next;
			-- straight only when no bank lane exists at all.
			local openLane = if oppX + oppVX * 0.18 > 0 then -1 else 1
			for _, shot in shots do
				local score = (if shot.bank then 100 else 0) + (if shot.lane == openLane then 50 else 0) + shot.score
				if score > bestScore then
					best, bestScore = shot, score
				end
			end
		else
			-- Adaptive: widest gap from the opponent's lean; a bank wins
			-- near-ties (straight readers can't follow it).
			for _, shot in shots do
				local score = shot.score + (if shot.bank then 0.6 else 0)
				if score > bestScore then
					best, bestScore = shot, score
				end
			end
		end
		if best then
			return best.dx, best.dz, best.bank
		end
	end

	-- Scan forward-ish angles, then anything that moves the puck away.
	local stage = cfg.puckRadius + cfg.malletRadius + BEHIND_GAP
	for step = 1, 17 do
		local angle = math.rad(5 * step)
		for _, s in { 1, -1 } do
			local dx, dz = math.sin(angle * s), -math.cos(angle)
			if reachable(cfg, px - dx * stage, pz - dz * stage) then
				return dx, dz, false
			end
		end
	end
	local dx, dz = normalize(-px, -1, 0, -1)
	return dx, dz, false
end

-- Wind-up point behind the puck on the shot line (dx, dz). A hand with
-- inertia needs runway to reach its drive speed (and fill TableSim's strike
-- window) before contact, so it sits that much behind the staging distance,
-- shortened wherever a wall is in the way so it is always reachable.
local function windupPoint(bot: Bot, cfg: Config, px: number, pz: number, dx: number, dz: number): (number, number)
	local p = bot.profile
	local stage = cfg.puckRadius + cfg.malletRadius + BEHIND_GAP
	local driveSpeed = math.min(p.clearSpeedScale, p.speedScale) * cfg.maxMalletStrikeSpeed
	local runway =
		math.min(driveSpeed * driveSpeed / (2 * p.accel) + driveSpeed * cfg.velocityWindowSec, RUNWAY_MAX)
	local bx, bz = px - dx * (stage + runway), pz - dz * (stage + runway)
	while runway > 0.05 and not reachable(cfg, bx, bz) do
		runway *= 0.5
		bx, bz = px - dx * (stage + runway), pz - dz * (stage + runway)
	end
	return bx, bz
end

-- Get behind the puck along the shot line (dx, dz), routing around it, then
-- drive through. Returns the target, whether it is driving through, and
-- whether the mallet is staged (aligned behind the puck, ready to strike).
local function clearPuck(
	bot: Bot,
	cfg: Config,
	px: number,
	pz: number,
	mx: number,
	mz: number,
	dx: number,
	dz: number,
	approach: number,
	slip: number,
	puckSpeed: number,
	dt: number
): (number, number, boolean, boolean)
	local contact = cfg.puckRadius + cfg.malletRadius
	local vx, vz = mx - px, mz - pz
	local behind = -(vx * dx + vz * dz)
	local perpX, perpZ = -dz, dx
	local lateral = vx * perpX + vz * perpZ
	local bx, bz = windupPoint(bot, cfg, px, pz, dx, dz)

	-- Nobody fine-aligns on a rolling puck: precision tolerances only apply
	-- to a slow one.
	local tolerance = bot.profile.alignTolerance
	if puckSpeed >= SETTLE_MAX_SPEED then
		tolerance = math.max(tolerance, ROLLING_ALIGN)
	end
	if behind > contact * 0.6 and math.abs(lateral) < tolerance then
		bot.stageTimer += dt
		-- A mallet resting against the puck has no swing: TableSim reads
		-- strike speed from the mallet's own motion, so back up to the
		-- staging point first unless the drive is already under way.
		if behind < contact + 0.2 and approach < 6 then
			return bx, bz, false, true
		end
		-- Precision shooters set their feet first on a slow puck: a mallet
		-- still sliding sideways fast would bend the shot (tangential
		-- transfer and an off-line contact normal). Only briefly, though: a
		-- rolling puck is never shadowed, so after STAGE_SETTLE_MAX it drives.
		if
			bot.profile.alignTolerance <= 0.2
			and puckSpeed < SETTLE_MAX_SPEED
			and math.abs(slip) > SETTLE_SLIP
			and bot.stageTimer < STAGE_SETTLE_MAX
		then
			return bx, bz, false, true
		end
		-- Drive along the shot line. If its end would leave the half (a puck
		-- on the center line), pull it back along the line rather than letting
		-- the half clamp bend the drive sideways off the shot.
		local reach = bot.profile.strikeReach
		local hx, hz = px + dx * reach, pz + dz * reach
		while reach > -contact and not reachable(cfg, hx, hz) do
			reach -= 0.25
			hx, hz = px + dx * reach, pz + dz * reach
		end
		if not reachable(cfg, hx, hz) then
			hx, hz = px + dx * bot.profile.strikeReach, pz + dz * bot.profile.strikeReach
		end
		return hx, hz, true, true
	end
	bot.stageTimer = 0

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
			local curAngle = math.atan2(uz, ux)
			local behindAngle = math.atan2(-dz, -dx)
			local delta = (behindAngle - curAngle + math.pi) % (2 * math.pi) - math.pi
			if math.abs(delta) > 1e-3 then
				sign = if delta < 0 then -1 else 1
			end
			for _, s in { sign, -sign } do
				local a = curAngle + s * math.min(math.abs(delta), ORBIT_STEP)
				local ox, oz = px + math.cos(a) * ringR, pz + math.sin(a) * ringR
				if reachable(cfg, ox, oz) then
					return ox, oz, false, false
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
		return wx, wz, false, false
	end
	local staged = behind > contact * 0.6 and math.abs(lateral) < 0.6 and (mx - bx) ^ 2 + (mz - bz) ^ 2 < 0.36
	return bx, bz, false, staged
end

----------------------------------------------------------------------------
-- Perception
----------------------------------------------------------------------------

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

-- SHARK anti-spam: remember where the last few attacks crossed into its half.
local function recordLane(bot: Bot, x: number)
	bot.laneHead = bot.laneHead % LANE_MEMORY + 1
	bot.lanes[bot.laneHead] = x
	bot.laneCount = math.min(bot.laneCount + 1, LANE_MEMORY)
end

-- Home x shift toward a lane the opponent keeps attacking (all of the last
-- three attacks on the same side); zero once they mix it up.
local function antiSpamShift(bot: Bot): number
	local bias = bot.profile.antiSpamBias
	if bias <= 0 or bot.laneCount < LANE_MEMORY then
		return 0
	end
	local pos, neg = 0, 0
	for i = 1, LANE_MEMORY do
		local x = bot.lanes[i]
		if x > 0.6 then
			pos += 1
		elseif x < -0.6 then
			neg += 1
		end
	end
	if pos == LANE_MEMORY then
		return bias
	elseif neg == LANE_MEMORY then
		return -bias
	end
	return 0
end

-- Read-only view of the anti-spam home bias (for tests / debug HUDs).
function BotBrain.laneBias(bot: Bot): number
	return antiSpamShift(bot)
end

----------------------------------------------------------------------------
-- Positioning
----------------------------------------------------------------------------

local function homePosition(bot: Bot, cfg: Config, px: number, pz: number): (number, number)
	local p = bot.profile
	local halfL = cfg.length * 0.5
	if p.homeTrack > 0 then
		-- Loose home: follows puck x and drifts forward while the puck is away.
		local drift = if pz < 0 then p.awayDrift else 0
		local x = px * p.homeTrack + bot.driftJitter * drift * 0.5
		return x, halfL - p.homeDepth - drift
	end
	local dx, dz = normalize(px, pz - halfL, 0, -1)
	local angle = math.clamp(math.atan2(dx, -dz), -p.arcMaxAngle, p.arcMaxAngle)
	local depth = p.homeDepth
	return math.sin(angle) * depth + antiSpamShift(bot), halfL - math.cos(angle) * depth
end

-- The home spot with a small hysteresis band: while the hand is still on its
-- way it tracks the ideal spot smoothly, but once it has settled it only
-- moves again when the ideal spot drifts more than HOME_DEADZONE away, so a
-- defender holds a calm stance instead of micro-tracking every puck drift.
local function settledHome(bot: Bot, mx: number, mz: number, x: number, z: number): (number, number)
	local unset = bot.homeX ~= bot.homeX
	local travelling = unset or (mx - bot.homeX) ^ 2 + (mz - bot.homeZ) ^ 2 > HOME_SETTLED ^ 2
	if travelling or (x - bot.homeX) ^ 2 + (z - bot.homeZ) ^ 2 > HOME_DEADZONE ^ 2 then
		bot.homeX, bot.homeZ = x, z
	end
	return bot.homeX, bot.homeZ
end

----------------------------------------------------------------------------
-- Main entry
----------------------------------------------------------------------------

function BotBrain.computeInput(bot: Bot, sim: SimState, match: MatchState, side: number, dt: number): MalletInput
	local cfg = sim.config
	local p = bot.profile
	local flip = if side == 2 then -1 else 1
	local mallet = sim.mallets[side]
	local opponent = sim.mallets[if side == 1 then 2 else 1]
	local halfL = cfg.length * 0.5
	local contact = cfg.puckRadius + cfg.malletRadius
	local stage = contact + BEHIND_GAP

	if sim.teleportCount ~= bot.lastTeleport then
		-- Serve reset / rematch: the hand was teleported to rest, and the
		-- situation is new.
		bot.vx, bot.vz = 0, 0
		bot.homeX = 0 / 0
		rerollJitter(bot)
	elseif mallet.blocked and dt > 0 then
		-- The puck pushed the hand back: its velocity is what it actually did.
		bot.vx, bot.vz = (mallet.x - mallet.prevX) / dt, (mallet.z - mallet.prevZ) * flip / dt
	end

	-- Local frame: bot defends +Z. Reads use the reaction-delayed puck,
	-- extrapolated over the delay (bank readers reflect a rail crossing,
	-- blurring smoothly as the bank gets faster).
	local ox, oz, ovx, ovz = observe(bot, sim, dt)
	local obsSpeed = math.sqrt(ovx * ovx + ovz * ovz)
	-- How much a hard bank is misjudged (and whether the angle is under- or
	-- over-read) varies shot to shot with the seeded intercept error,
	-- re-rolled on every opponent strike.
	local misreadSpread = if p.interceptError > 0 then bot.interceptJitter / p.interceptError else 1
	local px, pz, pvx, pvz =
		extrapolate(cfg, ox, oz * flip, ovx, ovz * flip, p.reactionTime, p.readsBanks, bankMisread(p, obsSpeed) * misreadSpread)
	local mx, mz = mallet.x, mallet.z * flip
	local speed = math.sqrt(pvx * pvx + pvz * pvz)

	-- Routine banks are read exactly; harder ones are misjudged more and
	-- more until they actually come off the rail.
	local readBank = p.readsBanks
	local misread = bankMisread(p, speed) * misreadSpread

	-- Opponent mallet read (visible position, smoothed velocity).
	if dt > 0 and bot.oppX == bot.oppX then -- NaN until the first read
		local rawVX = (opponent.x - bot.oppX) / dt
		bot.oppVX += (math.clamp(rawVX, -60, 60) - bot.oppVX) * 0.2
	end
	bot.oppX = opponent.x
	local oppX, oppZ, oppVX = opponent.x, opponent.z * flip, bot.oppVX

	-- Own strike just happened (sim bookkeeping, not a puck read).
	local struck = false
	if sim.lastHitSide == side and sim.lastHitTime ~= bot.seenHitTime then
		bot.seenHitTime = sim.lastHitTime
		struck = true
		bot.commitTimer = p.commitTime
		bot.lockTimer = 0
		bot.serving = false
	end
	if sim.lastHitSide ~= nil and sim.lastHitSide ~= side then
		bot.serving = false
		if sim.lastHitTime ~= bot.seenOppHitTime then
			-- New opponent strike: a fresh read of a fresh shot.
			bot.seenOppHitTime = sim.lastHitTime
			rerollJitter(bot)
		end
	end

	bot.commitTimer = math.max(bot.commitTimer - dt, 0)
	bot.baitCooldown = math.max(bot.baitCooldown - dt, 0)
	bot.lockTimer = math.max(bot.lockTimer - dt, 0)
	bot.pullTimer = math.max(bot.pullTimer - dt, 0)
	bot.waitTimer = math.max(bot.waitTimer - dt, 0)

	local tx: number, tz: number
	local speedCap = p.speedScale
	local drivingThrough = false
	-- Chasing a moving carrot (jab, pullback, follow-through): no arrival braking.
	local carrot = false
	local clearing = false

	if match.phase ~= "playing" then
		setMode(bot, "home")
		bot.pullTimer, bot.baitTimer, bot.lockTimer, bot.commitTimer = 0, 0, 0, 0
		bot.serving = match.phase == "kickoff" and (match.serveSide == side or match.serveSide == 0)
		if match.phase == "kickoff" then
			-- Read where the opponent parks for the serve.
			bot.kickoffOppX, bot.kickoffOppZ = oppX, oppZ
			if match.serveSide == side then
				-- Serving: stand on a clean runway straight behind the held
				-- puck (never inside its contact radius), ready for one stroke.
				tx, tz = px, pz + contact + SERVE_RUNWAY
			else
				tx, tz = settledHome(bot, mx, mz, homePosition(bot, cfg, px, pz))
			end
		else
			tx, tz = settledHome(bot, mx, mz, homePosition(bot, cfg, 0, -halfL))
		end
	else
		if pz < 0 then
			bot.serving = false
			bot.lockTimer = 0
		end
		-- Anti-spam memory: where an attack crosses into this half.
		if bot.prevPuckZ <= 0 and pz > 0 and pvz > 12 then
			recordLane(bot, px + pvx * math.max((halfL - p.homeDepth - pz) / pvz, 0))
		end
		bot.prevPuckZ = pz

		local centerDead = math.abs(pz) <= cfg.puckRadius and speed < 3
		-- A puck rolling at the goal in front of the mallet is not dead: meet
		-- it from the front (intercept) instead of orbiting behind it, which
		-- would back the mallet into its own crease.
		local rollingAtGoal = pvz > ROLLER_SPEED and pz < mz
		local deadOnMyHalf = pz > 0 and speed < p.deadPuckSpeed and not rollingAtGoal
		local behindMallet = pz > 0 and pz > mz - 0.2
		-- Positional discipline: a live puck rattling in a side corner is no
		-- threat, so a corner-holder keeps its crease and lets it come out
		-- (it is still cleared once it slows: no deadlock).
		local holdCorner = p.cornerHoldSpeed > 0
			and speed > p.cornerHoldSpeed
			and pz > halfL - 5.5
			and math.abs(px) > cfg.goalWidth * 0.5 + 1.2
		local trapLine = halfL - p.trapDepth
		local trapReady = p.trapMinSpeed > 0
			-- Hysteresis: a shot already being trapped stays trapped as drag
			-- bleeds it below the trigger speed.
			and speed >= p.trapMinSpeed - (if bot.mode == "trap" then 8 else 0)
			and pvz > 4
			and pz < trapLine - contact
			and pz > -halfL * 0.75
			and not behindMallet

		if bot.pullTimer > 0 then
			-- Pullback trap in progress: keep retreating along the shot line
			-- right through contact so the restitution soaks up the shot.
			setMode(bot, "trap")
			local step = p.trapSpeed * dt
			tx, tz = mx + bot.pullDX * step, mz + bot.pullDZ * step
			speedCap = math.max(p.trapSpeed / cfg.maxMalletStrikeSpeed, 0.05)
			carrot = true
		elseif bot.commitTimer > 0 and not struck and p.commitTime > 0 then
			-- Post-strike commitment: forward follow-through, no reads.
			setMode(bot, "commit")
			tx, tz = mx, mz - 0.6
			speedCap = math.min(speedCap, 0.35)
			carrot = true
		elseif trapReady then
			setMode(bot, "trap")
			local lx, _, sx, sz, svx, svz, t0 = pathToLine(cfg, px, pz, pvx, pvz, trapLine, readBank, misread)
			local legSpeed = math.sqrt(svx * svx + svz * svz)
			local ux, uz = svx / legSpeed, svz / legSpeed
			-- Distance along the final leg from its start to the mallet, minus contact.
			local along = (mx - sx) * ux + (mz - sz) * uz
			local lat = (mx - sx) * -uz + (mz - sz) * ux
			local timeToContact = t0 + math.max(along - contact, 0) / legSpeed
			local onLine = math.abs(lat) < 0.5 + math.abs(bot.interceptJitter)
			if onLine and along > contact and timeToContact <= TRAP_PULL_LEAD then
				bot.pullDX, bot.pullDZ = ux, uz
				bot.pullTimer = timeToContact + TRAP_HOLD
				local step = p.trapSpeed * dt
				tx, tz = mx + ux * step, mz + uz * step
				speedCap = math.max(p.trapSpeed / cfg.maxMalletStrikeSpeed, 0.05)
				carrot = true
			else
				-- Line up on the (bank-read) shot path at the trap line.
				tx, tz = lx + bot.interceptJitter, trapLine
			end
		elseif (centerDead or deadOnMyHalf or behindMallet) and not holdCorner then
			clearing = true
			if bot.mode ~= "clear" and bot.mode ~= "bait" and bot.mode ~= "snap" then
				bot.lockTimer = 0 -- fresh possession: fresh aim
				rerollJitter(bot)
			end
			setMode(bot, if bot.baitTimer > 0 then "bait" else "clear")
			-- Lead the puck: slightly when slow, by the rough time to reach it
			-- when rolling, so a drive meets it instead of sliding after it.
			local lead = 0.08
			if speed >= SETTLE_MAX_SPEED then
				local reachSpeed = math.max(math.min(p.clearSpeedScale, p.speedScale) * cfg.maxMalletStrikeSpeed, 1)
				lead = math.clamp(math.sqrt((mx - px) ^ 2 + (mz - pz) ^ 2) / reachSpeed, 0.08, ROLL_LEAD_MAX)
			end
			local lpx, lpz = px + pvx * lead, pz + pvz * lead
			local dx: number, dz: number, bank: boolean
			if bot.lockTimer > 0 and stagingOk(cfg, lpx, lpz, bot.lockDX, bot.lockDZ) then
				dx, dz, bank = bot.lockDX, bot.lockDZ, bot.lastShotBank
			else
				local readX = if bot.serving and p.shotStyle == "adaptive" then bot.kickoffOppX else oppX
				local readZ = if bot.serving and p.shotStyle == "adaptive" then bot.kickoffOppZ else oppZ
				local readVX = if bot.serving then 0 else oppVX
				dx, dz, bank = chooseShot(bot, cfg, lpx, lpz, readX, readZ, readVX)
				-- Commit to the read so the aim doesn't wobble with every
				-- twitch of the opponent (two readers would chase each other).
				bot.lockTimer = LOCK_SEC
				bot.lockDX, bot.lockDZ = dx, dz
			end
			bot.lastShotBank = bank

			-- Deadlock breaker: a puck that stays dead while this bot works it
			-- (a 50/50 squeeze, a jammed corner) gets a fresh seeded angle.
			-- Travel time to reach a far dead puck does not count.
			local working = (mx - lpx) ^ 2 + (mz - lpz) ^ 2 < (stage + RUNWAY_MAX + 0.6) ^ 2
			if speed < 1 and bot.baitTimer <= 0 and bot.waitTimer <= 0 and working then
				bot.stuckTimer += dt
				if bot.stuckTimer > STUCK_SEC then
					bot.stuckTimer = 0
					-- Seeded hesitation breaks symmetric simultaneous strikes.
					bot.waitTimer = 0.05 + nextRandom(bot) * 0.3
					for _ = 1, 8 do
						local angle = jitter(bot, math.rad(75))
						local rdx, rdz = math.sin(angle), -math.cos(angle)
						if stagingOk(cfg, lpx, lpz, rdx, rdz) then
							dx, dz, bank = rdx, rdz, false
							bot.lockTimer = LOCK_SEC
							bot.lockDX, bot.lockDZ = dx, dz
							bot.lastShotBank = false
							break
						end
					end
				end
			else
				bot.stuckTimer = 0
			end

			-- SHARK bait-and-snap on a slow puck it already controls.
			local baitable = p.baitTime > 0
				and not bot.serving
				and not behindMallet
				and pz > contact
				and speed < BAIT_MAX_SPEED
			if bot.baitTimer > 0 then
				local far = (mx - lpx) ^ 2 + (mz - lpz) ^ 2 > (stage + BAIT_SHADOW + BAIT_RANGE) ^ 2
				if not baitable or far then
					-- Puck left range: abort, never stall.
					bot.baitTimer = 0
					bot.baitCooldown = p.baitCooldown
				else
					bot.baitTimer -= dt
					if bot.baitTimer <= 1e-9 then
						-- Snap: read the opponent's lean over the bait and fire
						-- straight or bank into the open lane.
						bot.baitTimer = 0
						bot.baitCooldown = p.baitCooldown
						local lean = (oppX - bot.baitOppX) / p.baitTime * 0.5 + oppVX * 0.5
						setMode(bot, "snap")
						dx, dz, bank = chooseShot(bot, cfg, lpx, lpz, oppX, oppZ, lean)
						bot.lockTimer = LOCK_SEC
						bot.lockDX, bot.lockDZ = dx, dz
						bot.lastShotBank = bank
					end
				end
			end

			local striking: boolean, staged: boolean
			local svx, svz = mallet.strikeVX, mallet.strikeVZ * flip
			local approach = svx * dx + svz * dz
			local slip = (svx - pvx) * -dz + (svz - pvz) * dx
			tx, tz, striking, staged = clearPuck(bot, cfg, lpx, lpz, mx, mz, dx, dz, approach, slip, speed, dt)
			if bot.waitTimer > 0 then
				-- Hesitate on the wind-up point, clear of the puck and ready.
				tx, tz = windupPoint(bot, cfg, lpx, lpz, dx, dz)
			elseif bot.baitTimer > 0 then
				-- Shadow the puck from a step behind the staging point (room
				-- to swing), never hugging it.
				tx, tz = lpx - dx * (stage + BAIT_SHADOW), lpz - dz * (stage + BAIT_SHADOW)
			elseif baitable and bot.baitCooldown <= 0 and staged then
				bot.baitTimer = p.baitTime
				bot.baitOppX = oppX
				setMode(bot, "bait")
				tx, tz = lpx - dx * (stage + BAIT_SHADOW), lpz - dz * (stage + BAIT_SHADOW)
			elseif striking then
				drivingThrough = true
				speedCap = math.min(speedCap, p.clearSpeedScale)
			end
		elseif pvz > 1 and pz > -halfL * 0.6 then
			setMode(bot, "intercept")
			local lineZ = halfL - p.interceptDepth
			local lx, _, sx, sz, svx, svz, t0 = pathToLine(cfg, px, pz, pvx, pvz, lineZ, readBank, misread)
			local timeToMallet = t0 + math.max((mz - contact - sz) / svz, 0)
			if timeToMallet <= p.jabLeadTime then
				-- Jab forward to meet the puck.
				local hitX = sx + svx * (timeToMallet - t0)
				-- Overcommitters lunge at where they guess the puck is going.
				tx, tz = hitX + svx * p.interceptOverlead + bot.interceptJitter * 0.5, mz - p.strikeReach
				speedCap = math.min(speedCap, p.jabSpeedScale)
				carrot = true
			else
				local ix = lx + svx * p.interceptOverlead + bot.interceptJitter
				tx, tz = ix, lineZ
			end
		else
			setMode(bot, "home")
			tx, tz = settledHome(bot, mx, mz, homePosition(bot, cfg, px, pz))
		end
		if not clearing and bot.baitTimer > 0 then
			-- Left the possession mid-bait (trap, intercept, ...): the bait is
			-- over, so it can never resume later as a fresh one.
			bot.baitTimer = 0
			bot.baitCooldown = p.baitCooldown
		end
	end

	tx, tz = clampLocal(cfg, tx, tz)

	-- Sluggish recovery: moving back toward the goal (except a strike).
	if not drivingThrough and bot.pullTimer <= 0 and tz > mz + 0.05 then
		speedCap = math.min(speedCap, p.recoverSpeedScale)
	end

	-- Hand inertia: steer the hand's velocity toward the plan at most
	-- p.accel * dt per tick. Positioning brakes smoothly into its spot (the
	-- exact discrete-time stopping speed for that distance, so the last tick
	-- sheds at most accel * dt); strikes, jabs and pullbacks never brake.
	local maxSpeed = speedCap * cfg.maxMalletStrikeSpeed
	local dx, dz = tx - mx, tz - mz
	local dist = math.sqrt(dx * dx + dz * dz)
	local wantVX, wantVZ = 0, 0
	if dist > 1e-9 then
		local half = p.accel * dt * 0.5
		local stopping = math.sqrt(2 * p.accel * dist + half * half) - half
		local want = if drivingThrough or carrot then maxSpeed else math.min(maxSpeed, stopping)
		wantVX, wantVZ = dx / dist * want, dz / dist * want
	end
	local ax, az = wantVX - bot.vx, wantVZ - bot.vz
	local dv = math.sqrt(ax * ax + az * az)
	local maxDv = p.accel * dt
	if dv > maxDv then
		ax, az = ax / dv * maxDv, az / dv * maxDv
	end
	local vx, vz = bot.vx + ax, bot.vz + az
	-- Never faster than the profile's legal speed.
	local legal = p.speedScale * cfg.maxMalletStrikeSpeed
	local vLen = math.sqrt(vx * vx + vz * vz)
	if vLen > legal then
		vx, vz = vx / vLen * legal, vz / vLen * legal
	end
	local nx, nz = mx + vx * dt, mz + vz * dt
	if not (drivingThrough or carrot) and vLen * dt >= dist then
		-- Arrived: settle exactly on the spot instead of overshooting it.
		nx, nz = tx, tz
	end
	nx, nz = clampLocal(cfg, nx, nz)
	if dt > 0 then
		-- The hand's velocity is what it actually commanded (walls, arrival).
		bot.vx, bot.vz = (nx - mx) / dt, (nz - mz) / dt
	end

	return { mode = "direct", targetX = nx, targetZ = nz * flip }
end

return BotBrain
