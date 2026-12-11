--!strict
-- Headless invariant tests for the pure sim, match rules and bot.
-- Run: lune run tests/sim.luau
local process = require("@lune/process")

local BotBrain = require("../src/shared/Sim/BotBrain")
local MatchRules = require("../src/shared/Sim/MatchRules")
local TableConfig = require("../src/shared/Sim/TableConfig")
local TableSim = require("../src/shared/Sim/TableSim")

type Config = TableSim.Config
type SimState = TableSim.SimState
type MalletInput = TableSim.MalletInput
type SimEvent = TableSim.SimEvent
type MatchEvent = MatchRules.MatchEvent

local DT = TableConfig.substepDt
local CONTACT = TableConfig.puckRadius + TableConfig.malletRadius
local HALF_W = TableConfig.width * 0.5
local HALF_L = TableConfig.length * 0.5
local GOAL_HALF = TableConfig.goalWidth * 0.5
local EPS = 1e-6
local SERVE_Z = 4.8

local function direct(x: number, z: number): MalletInput
	return { mode = "direct", targetX = x, targetZ = z }
end

local function pad(dx: number, dz: number): MalletInput
	return { mode = "pad", deltaX = dx, deltaZ = dz }
end

local function check(condition: boolean, message: string)
	if not condition then
		error(message, 2)
	end
end

local function finite(n: number): boolean
	return n == n and n ~= math.huge and n ~= -math.huge
end

local function config(overrides: { wallRallyMode: boolean? }?): Config
	local cfg = table.clone(TableConfig)
	if overrides and overrides.wallRallyMode ~= nil then
		cfg.wallRallyMode = overrides.wallRallyMode
	end
	return cfg
end

local function firstEvent(events: { SimEvent }, kind: string): SimEvent?
	for _, event in events do
		if event.kind == kind then
			return event
		end
	end
	return nil
end

local function hasMatchEvent(events: { MatchEvent }, kind: string): MatchEvent?
	for _, event in events do
		if event.kind == kind then
			return event
		end
	end
	return nil
end

local function distance(ax: number, az: number, bx: number, bz: number): number
	return math.sqrt((ax - bx) ^ 2 + (az - bz) ^ 2)
end

local function assertInvariants(state: SimState, label: string)
	local cfg = state.config
	check(finite(state.puckX) and finite(state.puckZ), label .. ": puck position not finite")
	check(finite(state.puckVX) and finite(state.puckVZ), label .. ": puck velocity not finite")
	check(
		TableSim.isPuckInBounds(cfg, state.puckX, state.puckZ, 1e-4),
		`{label}: puck out of bounds ({state.puckX}, {state.puckZ})`
	)
	local speed = TableSim.puckSpeed(state)
	check(speed <= cfg.maxPuckSpeed + 1e-3, `{label}: puck speed {speed} exceeds max`)
	for _, m in state.mallets do
		check(finite(m.x) and finite(m.z), label .. ": mallet position not finite")
		check(TableSim.isMalletInBounds(cfg, m, 1e-4), `{label}: mallet {m.side} out of bounds ({m.x}, {m.z})`)
		check(math.abs(m.z) <= HALF_L - cfg.malletRadius + 1e-4, `{label}: mallet {m.side} past goal line`)
	end
end

-- Post-substep overlap invariant: while the puck is live, no active mallet may
-- overlap it (no phasing, nothing embedded across substeps).
local OVERLAP_TOL = 1e-3
local function assertNoOverlap(state: SimState, label: string)
	if state.goalSide ~= nil then
		return
	end
	local cfg = state.config
	local contact = cfg.puckRadius + cfg.malletRadius
	for _, m in state.mallets do
		if m.active then
			local gap = distance(state.puckX, state.puckZ, m.x, m.z)
			check(
				gap >= contact - OVERLAP_TOL,
				`{label}: puck overlaps mallet {m.side} (gap {gap}, need {contact}; puck {state.puckX}, {state.puckZ} mallet {m.x}, {m.z})`
			)
		end
	end
end

-- Park the p2 mallet out of the way at its home.
local P2_HOME = direct(0, -12)

-- Drive mallet 1 along a straight line at `speed` toward -Z (or along a
-- direction) until the first malletHit; returns the puck speed a few steps later.
local function swipe(
	state: SimState,
	startX: number,
	startZ: number,
	dirX: number,
	dirZ: number,
	speed: number
): SimEvent?
	local tx, tz = startX, startZ
	for _ = 1, 30 do
		TableSim.step(state, direct(tx, tz), P2_HOME, DT)
	end
	local hit: SimEvent? = nil
	for _ = 1, 240 do
		tx += dirX * speed * DT
		tz += dirZ * speed * DT
		local events = TableSim.step(state, direct(tx, tz), P2_HOME, DT)
		hit = firstEvent(events, "malletHit")
		if hit then
			break
		end
	end
	if hit then
		-- Keep following through a few steps: no re-hit may stack speed.
		for _ = 1, 6 do
			tx += dirX * speed * DT
			tz += dirZ * speed * DT
			TableSim.step(state, direct(tx, tz), P2_HOME, DT)
		end
	end
	return hit
end

-- One 60Hz render frame of a finger moving from (fromX, fromZ) to (toX, toZ),
-- fed exactly like LocalRunner: the target is spread evenly over the frame's
-- two 120Hz substeps. Returns the frame's sim events.
local function dragFrame(state: SimState, fromX: number, fromZ: number, toX: number, toZ: number): { SimEvent }
	local events: { SimEvent } = {}
	for i = 1, 2 do
		local t = i / 2
		local stepEvents = TableSim.step(state, direct(fromX + (toX - fromX) * t, fromZ + (toZ - fromZ) * t), P2_HOME, DT)
		for _, event in stepEvents do
			table.insert(events, event)
		end
	end
	return events
end

local tests: { { name: string, fn: () -> () } } = {}
local function test(name: string, fn: () -> ())
	table.insert(tests, { name = name, fn = fn })
end

----------------------------------------------------------------------------
-- 0. Session 2.5 proportions & speed constants
----------------------------------------------------------------------------

test("config: compact arcade proportions, decoupled mallet speeds, single hard-plastic restitution", function()
	local cfg = TableConfig
	check(cfg.width == 16 and cfg.length == 28, `table should be 16 x 28 ({cfg.width} x {cfg.length})`)
	check(cfg.puckRadius == 0.78 and cfg.malletRadius == 1.05, "puck/mallet radii changed")
	check(cfg.goalWidth == 6.2 and cfg.cornerChamfer == 2.0, "goal width / chamfer changed")
	check(cfg.maxPuckSpeed == 66, `maxPuckSpeed should be 66 ({cfg.maxPuckSpeed})`)
	check(cfg.maxMalletMoveSpeed == 100, `maxMalletMoveSpeed should be 100 ({cfg.maxMalletMoveSpeed})`)
	check(cfg.maxMalletStrikeSpeed == 42, `maxMalletStrikeSpeed should be 42 ({cfg.maxMalletStrikeSpeed})`)
	check(cfg.malletRestitution == 0.64, `malletRestitution should be 0.64 ({cfg.malletRestitution})`)
	check(cfg.velocityWindowSec == 0.020 and cfg.railGraceSec == 0.045, "strike window / rail grace changed")
	check(cfg.wallRestitution == 0.88 and cfg.surfaceDrag == 0.18, "wall restitution / drag changed")
	check(not (cfg :: any).maxMalletSpeed and not (cfg :: any).shockwaveDuration, "stale Session 2 config keys remain")
	local stale = cfg :: any
	check(
		not stale.malletBlockRestitution
			and not stale.malletDriveRestitution
			and not stale.blockApproachSpeed
			and not stale.driveRampSpeed,
		"stale block/drive restitution keys remain"
	)
end)

test("mallet tracking: reaches a far target at ~100 studs/s while strike speed stays clamped", function()
	local state = TableSim.createState()
	local m = state.mallets[1]
	local startX = m.x
	local steps = 0
	local peakStrike = 0
	while math.abs(m.x - 6) > 1e-6 and steps < 120 do
		TableSim.step(state, direct(6, m.z), P2_HOME, DT)
		steps += 1
		peakStrike = math.max(peakStrike, math.sqrt(m.strikeVX ^ 2 + m.strikeVZ ^ 2))
	end
	local speed = (6 - startX) / (steps * DT)
	check(steps <= 8, `mallet lagged: {steps} substeps for 6 studs`)
	check(speed > 85, `mallet tracked at only {speed} studs/s`)
	check(peakStrike <= TableConfig.maxMalletStrikeSpeed + 1e-6, `strike velocity unclamped ({peakStrike})`)
	check(peakStrike > TableConfig.maxMalletStrikeSpeed - 1e-3, `strike velocity never built up ({peakStrike})`)
end)

----------------------------------------------------------------------------
-- 1. Tunneling & real-life speed curve
----------------------------------------------------------------------------

test("no tunneling: max-speed head-on strike reverses puck", function()
	local state = TableSim.createState()
	local mallet = state.mallets[1]
	state.puckX, state.puckZ = 0, 4
	state.puckVX, state.puckVZ = 0, TableConfig.maxPuckSpeed

	local hit = false
	for _ = 1, 120 do
		local events = TableSim.step(state, direct(0, 0), P2_HOME, DT)
		check(state.puckZ < mallet.z, `puck tunneled through mallet (puck z {state.puckZ}, mallet z {mallet.z})`)
		if firstEvent(events, "malletHit") then
			hit = true
			break
		end
	end
	check(hit, "no malletHit event emitted")
	check(state.puckVZ < 0, `puck velocity not reversed (vz {state.puckVZ})`)

	for _ = 1, 6 do
		TableSim.step(state, direct(0, 0), P2_HOME, DT)
		check(distance(state.puckX, state.puckZ, mallet.x, mallet.z) >= CONTACT - 1e-4, "puck overlaps mallet after strike")
	end
	assertInvariants(state, "tunneling")
end)

test("speed curve: 32 swipe into a stationary puck leaves at 44-54", function()
	local state = TableSim.createState()
	state.puckX, state.puckZ = 0, 6
	local hit = swipe(state, 0, 12, 0, -1, 32)
	check(hit ~= nil, "swipe never hit the puck")
	local speed = TableSim.puckSpeed(state)
	check(speed >= 44 and speed <= 54, `swipe exit speed {speed} outside 44-54`)
	check(state.puckVZ < 0, "swipe did not drive the puck forward")
	assertInvariants(state, "swipe")
end)

-- A 50 shot straight at mallet 1 while the mallet moves along z at malletVZ
-- (+ = retreating toward its goal, - = driving forward). Returns the exit speed.
local function incomingShot(malletVZ: number): number
	local state = TableSim.createState()
	local tz = 8
	for _ = 1, 30 do
		TableSim.step(state, direct(0, tz), P2_HOME, DT)
	end
	state.puckX, state.puckZ = 0, -2
	state.puckVX, state.puckVZ = 0, 50
	local hit: SimEvent? = nil
	for _ = 1, 240 do
		tz += malletVZ * DT
		hit = firstEvent(TableSim.step(state, direct(0, tz), P2_HOME, DT), "malletHit")
		if hit then
			break
		end
	end
	check(hit ~= nil, `shot never reached the mallet (mallet vz {malletVZ})`)
	check(state.puckVZ < 0, `puck did not rebound (mallet vz {malletVZ})`)
	assertNoOverlap(state, `incoming shot vs mallet vz {malletVZ}`)
	return TableSim.puckSpeed(state)
end

test("hard-plastic curve: a 50 shot is trapped by a retreat, blocked crisply, driven back hard", function()
	local trap = incomingShot(15)
	check(trap < 18, `retreating mallet failed to trap a 50 shot ({trap})`)
	local block = incomingShot(0)
	check(block >= 29 and block <= 35, `stationary block rebound {block} outside 29-35`)
	local drive = incomingShot(-15)
	check(drive >= 52, `forward drive returned a 50 shot at only {drive}`)
	check(trap < block and block < drive, "restitution curve not monotonic in mallet speed")
end)

test("hard-plastic curve: gentle 15 nudge ~25, medium 28 swing ~46, full drive hits the cap", function()
	for _, case in { { 15, 22, 28 }, { 28, 43, 49 }, { 42, TableConfig.maxPuckSpeed - 1e-3, math.huge } } do
		local state = TableSim.createState()
		state.puckX, state.puckZ = 0, 6
		local hit = swipe(state, 0, 12, 0, -1, case[1])
		check(hit ~= nil, `{case[1]} swing never hit`)
		local speed = (hit :: SimEvent).speed
		check(speed >= case[2] and speed <= case[3], `{case[1]} swing exit {speed} outside {case[2]}-{case[3]}`)
		assertInvariants(state, `{case[1]} swing`)
	end
end)

test("60Hz touch: a slow 15 studs/s drag spread over 120Hz substeps leaves gently (20-28)", function()
	-- Spread exactly like LocalRunner, and also raw (target held for both
	-- substeps of a frame): neither may spike toward max speed.
	for _, spread in { true, false } do
		local state = TableSim.createState()
		local m = state.mallets[1]
		state.puckX, state.puckZ = 0, 6
		local fz = 11
		for _ = 1, 30 do
			TableSim.step(state, direct(0, fz), P2_HOME, DT)
		end
		local hit = false
		local peakStrike = 0
		for _ = 1, 120 do
			local toZ = fz - 15 / 60
			local events
			if spread then
				events = dragFrame(state, 0, fz, 0, toZ)
			else
				events = TableSim.step(state, direct(0, toZ), P2_HOME, DT)
				for _, event in TableSim.step(state, direct(0, toZ), P2_HOME, DT) do
					table.insert(events, event)
				end
			end
			fz = toZ
			peakStrike = math.max(peakStrike, math.sqrt(m.strikeVX ^ 2 + m.strikeVZ ^ 2))
			if firstEvent(events, "malletHit") then
				hit = true
				break
			end
		end
		local label = if spread then "spread" else "raw"
		check(hit, `{label}: slow drag never reached the puck`)
		local speed = TableSim.puckSpeed(state)
		check(speed >= 20 and speed <= 28, `{label}: slow drag exit speed {speed} outside 20-28`)
		check(peakStrike <= 15 + 1e-3, `{label}: slow drag strike speed spiked to {peakStrike}`)
		assertNoOverlap(state, `{label} slow drag`)
	end
end)

test("speed curve: pushing a 25 puck at 35 leaves near 38-44 (no doubling)", function()
	local state = TableSim.createState()
	-- Get the mallet moving at a steady 35 before the puck is in reach.
	local tx, tz = 0, 14
	for _ = 1, 30 do
		TableSim.step(state, direct(tx, tz), P2_HOME, DT)
	end
	state.puckX, state.puckZ = 0, 10.5
	state.puckVX, state.puckVZ = 0, -25
	local hits = 0
	for _ = 1, 60 do
		tz -= 35 * DT
		local events = TableSim.step(state, direct(tx, tz), P2_HOME, DT)
		if firstEvent(events, "malletHit") then
			hits += 1
		end
		if hits > 0 and state.puckZ < 4 then
			break
		end
	end
	check(hits > 0, "follow-through never caught the puck")
	local speed = TableSim.puckSpeed(state)
	check(speed >= 38 and speed <= 44, `follow-through exit speed {speed} outside 38-44`)
end)

test("speed curve: diagonal swipe imparts tangential cut velocity", function()
	local state = TableSim.createState()
	state.puckX, state.puckZ = 0, 6
	local dirX, dirZ = 0.6, -0.8
	-- Line up so the mallet center passes straight through the puck center.
	local startX, startZ = -dirX * 6, 6 - dirZ * 6
	local hit = swipe(state, startX, startZ, dirX, dirZ, 30)
	check(hit ~= nil, "diagonal swipe never hit")
	check(state.puckVX > 5, `diagonal swipe gave no +X velocity ({state.puckVX})`)
	check(state.puckVZ < 0, "diagonal swipe did not drive forward")

	-- Off-center straight swipe: the tangential transfer is what bends it.
	local s2 = TableSim.createState()
	s2.puckX, s2.puckZ = 0, 6
	local ref = TableSim.createState()
	ref.puckX, ref.puckZ = 0, 6
	check(swipe(s2, -2, 12, 0.3, -1, 32) ~= nil, "cut swipe missed")
	check(swipe(ref, 0, 12, 0, -1, 32) ~= nil, "straight swipe missed")
	check(math.abs(ref.puckVX) < 1e-3, "straight swipe should not bend")
	check(s2.puckVX > 1, `cut swipe imparted no tangential velocity ({s2.puckVX})`)
end)

test("non-bulldozing: 100 studs/s swipes through a stationary puck launch it at <= 66", function()
	local cfg = TableConfig
	for _, offsetX in { 0, 0.9, -1.4 } do
		local state = TableSim.createState()
		local m = state.mallets[1]
		state.puckX, state.puckZ = offsetX, 6
		local tx, tz = 0, 12
		for _ = 1, 30 do
			TableSim.step(state, direct(tx, tz), P2_HOME, DT)
		end
		local hit = false
		local firstHitSpeed = 0
		local maxMalletSpeed = 0
		local maxPuckSpeed = 0
		for i = 1, 60 do
			tz -= 100 * DT
			local px, pz = m.x, m.z
			local events = TableSim.step(state, direct(tx, tz), P2_HOME, DT)
			local label = `offset {offsetX} step {i}`
			maxMalletSpeed = math.max(maxMalletSpeed, distance(m.x, m.z, px, pz) / DT)
			local puckSpeed = TableSim.puckSpeed(state)
			maxPuckSpeed = math.max(maxPuckSpeed, puckSpeed)
			check(puckSpeed <= cfg.maxPuckSpeed + 1e-3, `{label}: puck shoved to {puckSpeed}`)
			-- Never phased through or into the puck.
			check(
				distance(state.puckX, state.puckZ, m.x, m.z) >= CONTACT - 1e-3,
				`{label}: mallet overlaps puck (gap {distance(state.puckX, state.puckZ, m.x, m.z)})`
			)
			if offsetX == 0 then
				check(m.z >= state.puckZ, `{label}: mallet phased past the puck (mallet z {m.z}, puck z {state.puckZ})`)
			end
			assertInvariants(state, label)
			if firstEvent(events, "malletHit") and not hit then
				hit = true
				firstHitSpeed = puckSpeed
			end
			if hit and state.puckZ < -4 then
				break
			end
		end
		check(hit, `offset {offsetX}: swipe never hit the puck`)
		check(maxMalletSpeed > 99, `offset {offsetX}: mallet not actually swiping at ~100 ({maxMalletSpeed})`)
		check(state.puckVZ < 0, `offset {offsetX}: puck not driven forward`)
		if offsetX == 0 then
			check(
				firstHitSpeed >= 60 and firstHitSpeed <= cfg.maxPuckSpeed + 1e-3,
				`head-on launch speed {firstHitSpeed} outside 60-{cfg.maxPuckSpeed}`
			)
		end
	end
end)

test("non-bulldozing: 100 studs/s drive into a puck on the end wall never crosses or crushes it", function()
	local cfg = TableConfig
	local state = TableSim.createState()
	local m = state.mallets[2]
	local wallZ = -(HALF_L - cfg.puckRadius)
	state.puckX, state.puckZ = 4, wallZ
	local lastX, lastZ = state.puckX, state.puckZ
	for i = 1, 240 do
		-- Target sits behind the puck, inside the mallet's own half: it can
		-- only be reached by going through the puck.
		TableSim.step(state, P2_HOME, direct(4, -(HALF_L - cfg.malletRadius)), DT)
		local label = `wall drive step {i}`
		assertInvariants(state, label)
		check(distance(state.puckX, state.puckZ, m.x, m.z) >= CONTACT - 0.05, `{label}: puck forced into the mallet`)
		check(
			distance(state.puckX, state.puckZ, lastX, lastZ) <= cfg.maxPuckSpeed * DT + 1e-3,
			`{label}: puck teleported`
		)
		lastX, lastZ = state.puckX, state.puckZ
	end
end)

test("goal corridor: a centered paddle at the goal line leaves a scorable lane", function()
	local cfg = TableConfig
	local state = TableSim.createState()
	local m = state.mallets[1]
	local lane = GOAL_HALF - cfg.puckRadius - 0.1 -- hugging the mouth wall
	check(lane - (cfg.malletRadius + cfg.puckRadius) > 0.2, "no open lane beside a centered paddle")
	state.puckX, state.puckZ = lane, 2
	state.puckVX, state.puckVZ = 0, 40
	local scored = false
	for _ = 1, 120 do
		local events = TableSim.step(state, direct(0, HALF_L - cfg.malletRadius), P2_HOME, DT)
		if firstEvent(events, "goal") then
			scored = true
			break
		end
	end
	check(m.x == 0 and math.abs(m.z - (HALF_L - cfg.malletRadius)) < 1e-6, "paddle not parked at the goal line")
	check(scored, "centered paddle walled off the goal")
end)

test("flick from rest: a single fast target across a puck launches it on the first impact substep", function()
	local state = TableSim.createState()
	local m = state.mallets[1]
	check(m.strikeVX == 0 and m.strikeVZ == 0, "mallet should start at rest")
	-- Puck 0.17 studs from contact: the very first substep of the flick hits.
	state.puckX, state.puckZ = 0, m.z - CONTACT - 0.17
	local events = TableSim.step(state, direct(0, 2), P2_HOME, DT)
	check(firstEvent(events, "malletHit") ~= nil, "flick never hit on the first substep")
	check(m.strikeVZ < -40, `first impact used a stale strike velocity ({m.strikeVZ})`)
	check(state.puckVZ < -40, `dead hit: puck left at vz {state.puckVZ}`)
	check(math.abs(state.puckVX) < 1e-6, "head-on flick should not bend")
	assertNoOverlap(state, "flick")
	assertInvariants(state, "flick")

	-- Following through after the impact never phases into the puck, and the
	-- launched puck keeps its speed.
	local s2 = TableSim.createState()
	local m2 = s2.mallets[1]
	s2.puckX, s2.puckZ = 0, m2.z - CONTACT - 0.17
	for i = 1, 6 do
		local ev = TableSim.step(s2, direct(0, 2), P2_HOME, DT)
		assertNoOverlap(s2, `flick follow-through {i}`)
		if i == 1 then
			check(firstEvent(ev, "malletHit") ~= nil, "second flick missed the first substep")
		end
	end
	check(s2.puckVZ < 0 and TableSim.puckSpeed(s2) > 40, `puck not launched by follow-through ({TableSim.puckSpeed(s2)})`)
end)

test("strike velocity: alternating 60Hz touch ticks across 120Hz substeps read a steady speed", function()
	local state = TableSim.createState()
	local m = state.mallets[1]
	-- 60Hz touch fed raw: the target jumps every other 120Hz substep, 0.25
	-- studs apart (true speed 15). The one-frame window sees exactly one jump
	-- on every substep: no 30/0 sawtooth.
	local tz = m.z
	local minSpeed, maxSpeed = math.huge, 0
	for i = 1, 24 do
		if i % 2 == 1 then
			tz -= 0.25
		end
		TableSim.step(state, direct(0, tz), P2_HOME, DT)
		if i >= 4 then
			local speed = math.sqrt(m.strikeVX ^ 2 + m.strikeVZ ^ 2)
			minSpeed = math.min(minSpeed, speed)
			maxSpeed = math.max(maxSpeed, speed)
		end
	end
	check(minSpeed >= 15 - 1e-3 and maxSpeed <= 15 + 1e-3, `strike speed sawtoothed between {minSpeed} and {maxSpeed}`)
end)

----------------------------------------------------------------------------
-- 2. Chamfered corners & hard-blocker pinch
----------------------------------------------------------------------------

test("corner pinch: driving into a puck pinned in a 45° corner never pops it", function()
	local cfg = TableConfig
	local limit = HALF_W + HALF_L - cfg.cornerChamfer - cfg.puckRadius * math.sqrt(2)
	local approaches = {
		{ 8, 16 }, -- straight into the corner bisector
		{ 12, 13 }, -- along the side wall
		{ 4, 20 }, -- along the end wall
	}
	for ai, target in approaches do
		local state = TableSim.createState()
		-- Puck sitting where the chamfer meets the side wall.
		local px = HALF_W - cfg.puckRadius
		state.puckX, state.puckZ = px, limit - px
		local mallet = state.mallets[1]
		local lastX, lastZ = state.puckX, state.puckZ
		for i = 1, 360 do
			TableSim.step(state, direct(target[1], target[2]), P2_HOME, DT)
			local label = `corner {ai} step {i}`
			assertInvariants(state, label)
			-- Never pushed into/through the mallet: at most a hair of overlap
			-- (with bounded per-step motion the puck cannot hop across it).
			local gap = distance(state.puckX, state.puckZ, mallet.x, mallet.z)
			check(gap >= CONTACT - 0.05, `{label}: puck forced into the mallet (gap {gap})`)
			-- No teleport: bounded per-step displacement.
			local moved = distance(state.puckX, state.puckZ, lastX, lastZ)
			check(moved <= cfg.maxPuckSpeed * DT + 1e-3, `{label}: puck teleported {moved}`)
			lastX, lastZ = state.puckX, state.puckZ
		end
	end
end)

test("rail pinch: mallet pinning puck against side rail slides it, never through", function()
	local state = TableSim.createState()
	local cfg = state.config
	local wallX = HALF_W - cfg.puckRadius
	local startZ = 8
	state.puckX, state.puckZ = wallX, startZ
	local mallet = state.mallets[1]

	local maxDisplacement = 0
	local lastZ = startZ
	for i = 1, 240 do
		TableSim.step(state, direct(cfg.width, startZ), P2_HOME, DT)
		assertInvariants(state, `pinch step {i}`)
		local gap = distance(state.puckX, state.puckZ, mallet.x, mallet.z)
		check(gap >= CONTACT - 0.05, `pinch step {i}: puck forced into the mallet (gap {gap})`)
		check(math.abs(state.puckZ - lastZ) <= cfg.maxPuckSpeed * DT + 1e-3, `pinch step {i}: puck teleported`)
		lastZ = state.puckZ
		maxDisplacement = math.max(maxDisplacement, math.abs(state.puckZ - startZ))
	end
	check(distance(state.puckX, state.puckZ, mallet.x, mallet.z) >= CONTACT - 1e-3, "puck still overlapping mallet")
	check(maxDisplacement > 0.5, `puck froze in pinch (max displacement {maxDisplacement})`)
end)

test("clamped pinch: a mallet held at the center line never leaves a rail-pinned puck embedded", function()
	local cfg = TableConfig
	local wallX = HALF_W - cfg.puckRadius
	for _, puckZ in { 1.6, 2.0, 2.2, 2.6 } do
		for _, malletX in { 4.5, 5.2, 5.85 } do
			local state = TableSim.createState()
			local m = state.mallets[1]
			-- Park the mallet on its own boundary (center line), then pin the puck
			-- on the rail right beside it and keep pressing toward the rail.
			for _ = 1, 40 do
				TableSim.step(state, direct(malletX, cfg.malletRadius), P2_HOME, DT)
			end
			state.puckX, state.puckZ = wallX, puckZ
			state.puckVX, state.puckVZ = 0, 0
			local lastX, lastZ = state.puckX, state.puckZ
			for i = 1, 240 do
				TableSim.step(state, direct(cfg.width * 0.75, cfg.malletRadius), P2_HOME, DT)
				local label = `clamped pinch z {puckZ} x {malletX} step {i}`
				assertInvariants(state, label)
				assertNoOverlap(state, label)
				-- The full-clearance slide stays within one mallet-puck contact
				-- diameter per substep: never a hop across the mallet.
				local moved = distance(state.puckX, state.puckZ, lastX, lastZ)
				check(moved <= CONTACT, `{label}: puck jumped {moved}`)
				lastX, lastZ = state.puckX, state.puckZ
			end
			check(m.z >= cfg.malletRadius - EPS, "mallet crossed the center line")
		end
	end
end)

test("parked finger: a stationary target pressed past a wall-pinned puck adds no phantom strike speed", function()
	local cfg = TableConfig
	local wallX = HALF_W - cfg.puckRadius
	for _, puckZ in { 8, 3, 12 } do
		local state = TableSim.createState()
		local m = state.mallets[1]
		-- Mallet settles beside the rail first.
		for _ = 1, 40 do
			TableSim.step(state, direct(4.5, puckZ), P2_HOME, DT)
		end
		local peakStrike = 0
		local peakPuck = 0
		for i = 1, 240 do
			-- The puck stays wall-pinned (as if wedged) while the finger is parked
			-- on a fixed target past it: the mallet is pushed back every substep.
			state.puckX, state.puckZ = wallX, puckZ
			state.puckVX, state.puckVZ = 0, 0
			TableSim.step(state, direct(cfg.width, puckZ), P2_HOME, DT)
			assertInvariants(state, `parked step {i}`)
			if i > 20 then
				peakStrike = math.max(peakStrike, math.sqrt(m.strikeVX ^ 2 + m.strikeVZ ^ 2))
				peakPuck = math.max(peakPuck, TableSim.puckSpeed(state))
			end
		end
		-- Feeding the strike from the post-pushback motion would read the 110
		-- studs/s re-advance every substep (clamped to 54) and fling the puck.
		check(peakStrike < 1, `z {puckZ}: parked finger generated strike speed {peakStrike}`)
		check(peakPuck <= cfg.pinchMinSpeed + 1e-3, `z {puckZ}: parked finger flung the pinned puck to {peakPuck}`)
	end
end)

test("rail bank shot: a sharp close-range shot into the rail escapes the follow-through at >= 40", function()
	local cfg = TableConfig
	local wallX = HALF_W - cfg.puckRadius
	for _, case in { { 85, 0.4, 40 }, { 85, 0.8, 40 }, { 85, 0.8, 30 }, { 75, 0.8, 40 }, { 75, 0.4, 30 } } do
		local angle, gap, swing = math.rad(case[1]), case[2], case[3]
		local label = `bank {case[1]}° gap {gap} swing {swing}`
		local state = TableSim.createState()
		local px, pz = wallX - gap, 8
		-- Swing almost straight at the +X rail, slightly forward.
		local dx, dz = math.sin(angle), -math.cos(angle)
		local tx, tz = px - dx * (CONTACT + 1.2), pz - dz * (CONTACT + 1.2)
		for _ = 1, 30 do
			TableSim.step(state, direct(tx, tz), P2_HOME, DT)
		end
		state.puckX, state.puckZ = px, pz
		local hitStep: number? = nil
		local wallStep: number? = nil
		local minAfterWall = math.huge
		for i = 1, 60 do
			local hs = hitStep
			if hs == nil or i - hs <= 4 then
				-- Swing, then follow through hard toward the rail.
				tx += dx * swing * DT
				tz += dz * swing * DT
			else
				-- Keep pressing slightly toward the rail.
				tx += 6 * DT
			end
			local events = TableSim.step(state, direct(tx, tz), P2_HOME, DT)
			assertInvariants(state, `{label} step {i}`)
			assertNoOverlap(state, `{label} step {i}`)
			if hitStep == nil and firstEvent(events, "malletHit") then
				hitStep = i
			end
			if hitStep ~= nil and wallStep == nil and firstEvent(events, "wallHit") then
				wallStep = i
			end
			local ws = wallStep
			if ws ~= nil then
				minAfterWall = math.min(minAfterWall, TableSim.puckSpeed(state))
				if i - ws >= 12 then
					break
				end
			end
		end
		check(hitStep ~= nil and wallStep ~= nil, `{label}: shot never banked off the rail`)
		check(minAfterWall >= 40, `{label}: bank shot sandwiched down to {minAfterWall}`)
		check(state.puckVX < 0, `{label}: puck did not leave the rail (vx {state.puckVX})`)
	end
end)

test("mallet-driven pinch: 100 studs/s lunges into wall/corner-pinned pucks never jump or embed the puck", function()
	local cfg = TableConfig
	local wallX = HALF_W - cfg.puckRadius
	local cornerLimit = HALF_W + HALF_L - cfg.cornerChamfer - cfg.puckRadius * math.sqrt(2)
	local spots = {
		{ wallX, 8, 1, 0 }, -- side rail
		{ wallX, cornerLimit - wallX, 1, 0 }, -- where the chamfer meets the side rail
		{ wallX, 1.6, 1, 0 }, -- side rail by the center line (mallet clamps)
		{ 4, HALF_L - cfg.puckRadius, 0, 1 }, -- end wall beside the goal
	}
	local bound = cfg.maxPuckSpeed * DT + 1e-3
	for si, spot in spots do
		for deg = -60, 60, 15 do
			for _, runUp in { 2.4, 4.6 } do
				local label = `pinch spot {si} angle {deg} run-up {runUp}`
				local a = math.rad(deg)
				-- Lunge direction: the wall normal (into the wall) rotated by `deg`.
				local dx = spot[3] * math.cos(a) - spot[4] * math.sin(a)
				local dz = spot[4] * math.cos(a) + spot[3] * math.sin(a)
				local state = TableSim.createState()
				local m = state.mallets[1]
				local tx, tz = spot[1] - dx * (CONTACT + runUp), spot[2] - dz * (CONTACT + runUp)
				for _ = 1, 40 do
					TableSim.step(state, direct(tx, tz), P2_HOME, DT)
				end
				if distance(spot[1], spot[2], m.x, m.z) >= CONTACT + 0.05 then
					state.puckX, state.puckZ = spot[1], spot[2]
					state.puckVX, state.puckVZ = 0, 0
					local lastX, lastZ = state.puckX, state.puckZ
					for i = 1, 40 do
						tx += dx * cfg.maxMalletMoveSpeed * DT
						tz += dz * cfg.maxMalletMoveSpeed * DT
						TableSim.step(state, direct(tx, tz), P2_HOME, DT)
						assertInvariants(state, `{label} step {i}`)
						assertNoOverlap(state, `{label} step {i}`)
						local moved = distance(state.puckX, state.puckZ, lastX, lastZ)
						check(moved <= bound, `{label} step {i}: puck jumped {moved} (bound {bound})`)
						lastX, lastZ = state.puckX, state.puckZ
					end
				end
			end
		end
	end

	-- Straight lunge into a rail-pinned puck: the mallet backs off along its own
	-- path, so the impact substep moves the puck only by its own new velocity.
	local state = TableSim.createState()
	local m = state.mallets[1]
	for _ = 1, 40 do
		TableSim.step(state, direct(wallX - CONTACT - 0.3, 8), P2_HOME, DT)
	end
	state.puckX, state.puckZ = wallX, 8
	local events = TableSim.step(state, direct(cfg.width, 8), P2_HOME, DT)
	check(firstEvent(events, "malletHit") ~= nil, "straight lunge missed the pinned puck")
	check(math.abs(state.puckZ - 8) < 1e-9 and math.abs(state.puckX - wallX) < 1e-9, "straight lunge shoved the pinned puck")
	check(math.abs(distance(state.puckX, state.puckZ, m.x, m.z) - CONTACT) < 1e-3, "mallet not stopped at contact")
end)

test("50/50: both mallets hitting a center puck separate it laterally", function()
	local state = TableSim.createState()
	state.puckX, state.puckZ = 0, 0
	local m1, m2 = state.mallets[1], state.mallets[2]
	local hitSides: { [number]: boolean } = {}
	for i = 1, 240 do
		local events = TableSim.step(state, direct(0, 0), direct(0, 0), DT)
		for _, event in events do
			if event.kind == "malletHit" and event.side then
				hitSides[event.side] = true
			end
		end
		assertInvariants(state, `50/50 step {i}`)
	end
	check(hitSides[1] == true and hitSides[2] == true, "both mallets should contact the puck")
	check(distance(state.puckX, state.puckZ, m1.x, m1.z) >= CONTACT - 0.05, "puck crushed into mallet 1")
	check(distance(state.puckX, state.puckZ, m2.x, m2.z) >= CONTACT - 0.05, "puck crushed into mallet 2")
end)

test("mallets stay inside the goal line and chamfers", function()
	local state = TableSim.createState()
	for _, target in { { 0, 40 }, { 20, 20 }, { -20, 20 }, { 0, -40 } } do
		for _ = 1, 120 do
			TableSim.step(state, direct(target[1], target[2]), direct(target[1], -target[2]), DT)
			assertInvariants(state, "mallet clamp")
		end
	end
	local m = state.mallets[1]
	TableSim.step(state, pad(0, 50), nil, DT)
	check(m.targetZ <= HALF_L - TableConfig.malletRadius + EPS, "pad target escaped goal line")
end)

----------------------------------------------------------------------------
-- 3. Goalposts & goal lifecycle
----------------------------------------------------------------------------

test("goalpost: edge shot ricochets off the post without scoring or snagging", function()
	local state = TableSim.createState()
	state.mallets[2].active = true
	-- Center just inside the mouth corridor: only the post vertex can stop it.
	local postOffset = -0.1
	state.puckX, state.puckZ = GOAL_HALF + postOffset, -10
	state.puckVX, state.puckVZ = 0, -40
	local postHit = false
	for i = 1, 120 do
		local events = TableSim.step(state, direct(0, 12), direct(-5, -3), DT)
		check(firstEvent(events, "goal") == nil, "edge shot counted as a goal")
		assertInvariants(state, `post step {i}`)
		if firstEvent(events, "wallHit") and not postHit then
			postHit = true
			check(state.puckVZ > 0, "post did not send the puck back out")
			check(state.puckVX < 0, "post ricochet went the wrong way")
			check(TableSim.puckSpeed(state) > 20, "puck snagged on the post")
		end
	end
	check(postHit, "puck never touched the post")
	check(math.abs(state.puckZ) <= HALF_L - TableConfig.puckRadius + 1e-3, "puck ended up inside the goal")
end)

test("goal: -Z mouth scores for p1; mallets stay controllable in goalPause; serve on conceded side", function()
	local match = MatchRules.createMatch()
	local sim = match.sim
	check(match.phase == "kickoff" and sim.puckHeld, "match should open with a held kickoff")
	for _ = 1, math.ceil(0.8 / DT) do
		MatchRules.step(match, nil, nil, DT)
	end
	check(match.phase == "playing", "kickoff never released")

	sim.puckX, sim.puckZ = 0.5, -7
	sim.puckVX, sim.puckVZ = 0, -40
	local m1, m2 = sim.mallets[1], sim.mallets[2]
	local scored = false
	for _ = 1, 240 do
		local _, events = MatchRules.step(match, nil, direct(-6, -8), DT)
		local goal = hasMatchEvent(events, "goalScored")
		if goal then
			scored = true
			check(goal.scorer == 1, "wrong scorer")
			check(goal.goalZ == -HALF_L, "goal event should name the -Z goal mouth")
			break
		end
	end
	check(scored, "goal never registered")
	check(match.p1Score == 1 and match.p2Score == 0, `score should be 1 - 0 ({match.p1Score} - {match.p2Score})`)
	check(match.phase == "goalPause", "goal did not enter goalPause")
	check((sim :: any).shockwaveTimer == nil, "shockwave state still exists")

	-- Full control during goalPause: both mallets reach the commanded spots at once.
	local p1Target, p2Target = { 3, 9 }, { -3, -9 }
	local reached = false
	local pauseTicks = 0
	local kicked = false
	for _ = 1, math.ceil(0.9 / DT) do
		local _, events = MatchRules.step(match, direct(p1Target[1], p1Target[2]), direct(p2Target[1], p2Target[2]), DT)
		if hasMatchEvent(events, "kickoffStarted") then
			kicked = true
			break
		end
		pauseTicks += 1
		assertInvariants(sim, "goalPause")
		check(match.phase == "goalPause", "goalPause ended early")
		if
			distance(m1.x, m1.z, p1Target[1], p1Target[2]) < 1e-6
			and distance(m2.x, m2.z, p2Target[1], p2Target[2]) < 1e-6
		then
			reached = true
		end
		if pauseTicks == 12 then
			check(reached, "mallets did not respond to input within 0.1s of the goal")
		end
	end
	check(reached, "mallet input was locked during goalPause")
	check(kicked, "no kickoff after goalPause")
	check(pauseTicks * DT > 0.6 and pauseTicks * DT < 0.7, `goalPause lasted {pauseTicks * DT}s, expected ~0.65s`)
	check(TableSim.isPuckInBounds(sim.config, sim.puckX, sim.puckZ, 1e-4), "puck left the pocket")

	check(match.phase == "kickoff" and sim.puckHeld, "serve should be held")
	check(
		sim.puckZ < 0 and math.abs(sim.puckZ + SERVE_Z) < EPS,
		`serve should be on p2's half at z = -{SERVE_Z} ({sim.puckZ})`
	)
	check(m1.z == m1.homeZ and m2.z == m2.homeZ, "mallets not reset home for the serve")
	-- Input is live during the 0.5s serve hold too.
	for _ = 1, math.ceil(0.55 / DT) do
		MatchRules.step(match, nil, nil, DT)
	end
	check(match.phase == "playing" and not sim.puckHeld, "serve kickoff never released")
end)

test("match: seventh goal ends the match, rematch resets to 0 - 0", function()
	local match = MatchRules.createMatch()
	local sim = match.sim
	match.p2Score = 6
	for _ = 1, math.ceil(0.8 / DT) do
		MatchRules.step(match, nil, nil, DT)
	end
	sim.puckX, sim.puckZ = -0.4, 7
	sim.puckVX, sim.puckVZ = 0, 40
	local ended: MatchEvent? = nil
	for _ = 1, 240 do
		local _, events = MatchRules.step(match, direct(6, 10), nil, DT)
		ended = hasMatchEvent(events, "matchEnded")
		if ended then
			break
		end
	end
	check(ended ~= nil and ended.winner == 2, "matchEnded not emitted for p2")
	check(match.phase == "matchOver" and match.winner == 2 and match.p2Score == 7, "match not over")
	for _ = 1, 240 do
		MatchRules.step(match, nil, nil, DT)
		check(match.phase == "matchOver", "matchOver should persist")
	end
	local events = MatchRules.resetMatch(match)
	check(hasMatchEvent(events, "kickoffStarted") ~= nil, "rematch emitted no kickoff")
	check(match.p1Score == 0 and match.p2Score == 0 and match.winner == nil, "rematch did not reset score")
	check(match.phase == "kickoff" and sim.puckX == 0 and sim.puckZ == 0, "rematch not a center serve")
end)

----------------------------------------------------------------------------
-- 4. Deterministic bot-vs-bot match
----------------------------------------------------------------------------

local TICK_CAP = 14400

type BotMatchStats = {
	serveSpeeds: { number },
	hitSpeeds: { number },
}

local function runBotMatch(seed1: number, seed2: number): (number, number, number, number, number, BotMatchStats)
	local match = MatchRules.createMatch()
	local bot1 = BotBrain.create(nil, seed1)
	local bot2 = BotBrain.create(BotBrain.Profiles.Medium, seed2)
	local ticks = 0
	local still, maxStill = 0, 0
	local hits = 0
	local peakCommand = 0
	local stats: BotMatchStats = { serveSpeeds = {}, hitSpeeds = {} }
	local awaitingServe = true
	while match.phase ~= "matchOver" and ticks < TICK_CAP do
		local i1 = BotBrain.computeInput(bot1, match.sim, match, 1, DT)
		local i2 = BotBrain.computeInput(bot2, match.sim, match, 2, DT)
		for side, input in { i1, i2 } do
			if input.mode == "direct" then
				local m = match.sim.mallets[side]
				peakCommand = math.max(peakCommand, distance(input.targetX, input.targetZ, m.x, m.z) / DT)
			end
		end
		local simEvents, matchEvents = MatchRules.step(match, i1, i2, DT)
		ticks += 1
		if hasMatchEvent(matchEvents, "kickoffStarted") then
			awaitingServe = true
		end
		for _, event in simEvents do
			if event.kind == "malletHit" then
				hits += 1
				table.insert(stats.hitSpeeds, event.speed)
				if awaitingServe then
					awaitingServe = false
					table.insert(stats.serveSpeeds, event.speed)
				end
			end
		end
		assertInvariants(match.sim, `bot match tick {ticks}`)
		if match.phase == "playing" and TableSim.puckSpeed(match.sim) < 0.5 then
			still += DT
			maxStill = math.max(maxStill, still)
		else
			still = 0
		end
	end
	check(match.phase == "matchOver", `bot match did not finish within {TICK_CAP} ticks ({match.p1Score} - {match.p2Score})`)
	check(maxStill < 3, `puck stalled for {maxStill}s`)
	check(hits > 20, "bots barely touched the puck")
	return match.p1Score, match.p2Score, ticks, match.winner or 0, peakCommand, stats
end

test("bot vs bot: deterministic first-to-7 match finishes cleanly", function()
	local a1, a2, aTicks, aWinner, aPeak, aStats = runBotMatch(17, 36)
	check((a1 == 7) ~= (a2 == 7), `invalid final score {a1} - {a2}`)
	check(aWinner == (if a1 == 7 then 1 else 2), "winner does not match the score")
	check(aTicks <= TICK_CAP * 0.75, `bot match took {aTicks} ticks: not well inside the {TICK_CAP} cap`)
	local b1, b2, bTicks, bWinner = runBotMatch(17, 36)
	check(a1 == b1 and a2 == b2 and aTicks == bTicks and aWinner == bWinner, "same seeds produced different matches")
	-- Medium positions against maxMalletStrikeSpeed (42), not the 100 tracking cap.
	check(aPeak >= 38 and aPeak <= 42, `Medium bot peak speed {aPeak} outside 38-42 studs/s`)

	-- Serves/clears and routine rally hits stay fair, not constant lasers.
	check(#aStats.serveSpeeds >= 7, "too few serves recorded")
	for i, speed in aStats.serveSpeeds do
		check(speed >= 32 and speed <= 48, `serve {i} left at {speed}, outside 32-48`)
	end
	local sorted = table.clone(aStats.hitSpeeds)
	table.sort(sorted)
	local median = sorted[#sorted // 2 + 1]
	check(median >= 32 and median <= 48, `median bot hit speed {median} outside 32-48`)
	print(
		`      bot match {a1} - {a2} in {aTicks} ticks, bot peak {string.format("%.1f", aPeak)} studs/s, median hit {string.format("%.1f", median)}`
	)
end)

test("bot serve: Medium's opening serve against an idle player leaves below 50", function()
	local match = MatchRules.createMatch()
	local bot = BotBrain.create(BotBrain.Profiles.Medium, 7)
	local serve: SimEvent? = nil
	for _ = 1, math.ceil(4 / DT) do
		local simEvents = MatchRules.step(match, nil, BotBrain.computeInput(bot, match.sim, match, 2, DT), DT)
		serve = firstEvent(simEvents, "malletHit")
		if serve then
			break
		end
	end
	check(serve ~= nil and serve.side == 2, "bot never served the opening faceoff")
	local speed = (serve :: SimEvent).speed
	check(speed >= 32 and speed < 50, `opening serve left at {speed}, expected 32-50`)
end)

----------------------------------------------------------------------------
-- 5. Stress
----------------------------------------------------------------------------

test("stress: 10,000 randomized steps (open goals, 50/50s, corners) keep invariants", function()
	for pass = 1, 2 do
		math.randomseed(1234 + pass)
		local state = TableSim.createState(config({ wallRallyMode = pass == 2 }))
		local function randomInput(side: number): MalletInput?
			local roll = math.random()
			if roll < 0.45 then
				local sign = if side == 1 then 1 else -1
				return direct((math.random() * 2 - 1) * 14, sign * (math.random() * 24 - 4))
			elseif roll < 0.9 then
				return pad((math.random() * 2 - 1) * 4, (math.random() * 2 - 1) * 4)
			end
			return nil
		end
		local faceoff = 0
		for i = 1, 10000 do
			if i % 500 == 0 then
				-- Deliberate overspeed kick: the sim must re-clamp.
				state.puckVX = (math.random() * 2 - 1) * 200
				state.puckVZ = (math.random() * 2 - 1) * 200
			end
			if i % 700 == 0 then
				TableSim.placePuck(state, 0, 0)
				faceoff = 60
			end
			if i % 900 == 0 then
				-- Fire the puck into a random chamfered corner.
				local sx = if math.random() < 0.5 then -1 else 1
				local sz = if math.random() < 0.5 then -1 else 1
				TableSim.placePuck(state, sx * 5, sz * 12)
				state.puckVX, state.puckVZ = sx * 40, sz * 40
			end
			local p1, p2
			if faceoff > 0 then
				faceoff -= 1
				p1, p2 = direct(0, 0), direct(0, 0)
			else
				p1, p2 = randomInput(1), randomInput(2)
			end
			local dt = if math.random() < 0.1 then DT * 3 else DT
			local events = TableSim.step(state, p1, p2, dt)
			assertInvariants(state, `stress pass {pass} step {i}`)
			assertNoOverlap(state, `stress pass {pass} step {i}`)
			if firstEvent(events, "goal") then
				check(pass == 1, "goal scored in wall-rally mode")
				TableSim.placePuck(state, 0, if math.random() < 0.5 then -SERVE_Z else SERVE_Z)
			end
		end
	end
end)

----------------------------------------------------------------------------
-- Wall-rally config flag (Session 1 mode kept for tests)
----------------------------------------------------------------------------

test("wall rally: far-half dead puck auto-serves toward +Z after 1.5s", function()
	local state = TableSim.createState(config({ wallRallyMode = true }))
	check(not state.mallets[2].active, "p2 mallet should be inactive in wall-rally mode")
	state.puckX, state.puckZ = 0, -8
	state.puckVX, state.puckVZ = 0, 0
	for _ = 1, math.floor(1.4 / DT) do
		TableSim.step(state, nil, nil, DT)
	end
	check(state.puckVZ == 0 and state.puckVX == 0, "puck served too early")
	local served = false
	for _ = 1, math.ceil(0.2 / DT) do
		TableSim.step(state, nil, nil, DT)
		if state.puckVZ > 0 then
			served = true
			break
		end
	end
	check(served, "dead puck was not auto-served")
	check(state.puckVZ > math.abs(state.puckVX), "serve not aimed toward +Z")
end)

test("two-sided: p2 mallet clamps to its half and strikes back", function()
	local state = TableSim.createState()
	local opponent = state.mallets[2]
	check(opponent.active, "opponent mallet inactive with wallRallyMode = false")

	for _ = 1, 120 do
		TableSim.step(state, nil, direct(3, 5), DT)
		check(opponent.z <= -TableConfig.malletRadius + EPS, `p2 mallet crossed center (z {opponent.z})`)
	end
	check(math.abs(opponent.x - 3) < 1e-6, "p2 mallet did not reach target x")
	check(math.abs(opponent.z + TableConfig.malletRadius) < 1e-6, "p2 mallet not clamped to -malletR")

	for _ = 1, 120 do
		TableSim.step(state, nil, direct(0, -12), DT)
	end
	state.puckX, state.puckZ = 0, -4
	state.puckVX, state.puckVZ = 0, -25

	local hit: SimEvent? = nil
	for _ = 1, 240 do
		hit = firstEvent(TableSim.step(state, nil, direct(0, -12), DT), "malletHit")
		if hit then
			break
		end
	end
	check(hit ~= nil and hit.side == 2, "no malletHit attributed to side 2")
	check(state.puckVZ > 0, "puck not deflected back toward +Z by p2")
	assertInvariants(state, "two-sided")
end)

local failures = 0
for _, case in tests do
	local ok, err = pcall(case.fn)
	if ok then
		print(`PASS  {case.name}`)
	else
		failures += 1
		print(`FAIL  {case.name}\n      {err}`)
	end
end

print(`\n{#tests - failures}/{#tests} passed`)
if failures > 0 then
	process.exit(1)
end
