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
	check(cfg.maxMalletMoveSpeed == 76, `maxMalletMoveSpeed should be 76 ({cfg.maxMalletMoveSpeed})`)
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

test("mallet tracking: reaches a far target at ~76 studs/s while strike speed stays clamped", function()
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
	check(steps <= 10, `mallet lagged: {steps} substeps for 6 studs`)
	check(speed > 70, `mallet tracked at only {speed} studs/s`)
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

test("non-bulldozing: full-speed (76) swipes through a stationary puck launch it at <= 66", function()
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
			tz -= cfg.maxMalletMoveSpeed * DT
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
		check(
			maxMalletSpeed > cfg.maxMalletMoveSpeed - 1,
			`offset {offsetX}: mallet not actually swiping at full speed ({maxMalletSpeed})`
		)
		check(state.puckVZ < 0, `offset {offsetX}: puck not driven forward`)
		if offsetX == 0 then
			check(
				firstHitSpeed >= 60 and firstHitSpeed <= cfg.maxPuckSpeed + 1e-3,
				`head-on launch speed {firstHitSpeed} outside 60-{cfg.maxPuckSpeed}`
			)
		end
	end
end)

test("non-bulldozing: a full-speed drive into a puck on the end wall never crosses or crushes it", function()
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

test("rail grace: a deflection rebounding off the rail toward the striker's own goal meets a solid paddle", function()
	-- An incoming shot clips a held paddle beside the +X rail; the rail sends
	-- it straight back into the paddle while it still heads for the paddle's
	-- own goal. Rail grace must not open (the puck is not heading toward the
	-- opponent), so the paddle blocks: it is never shoved off its held spot,
	-- and the puck leaves toward the opponent.
	local cfg = TableConfig
	-- (Paddles at least a puck's width off the rail: closer, the puck cannot
	-- pass and the hard-blocker pinch rightly moves the paddle instead.)
	local cases = { { 5.4, 6, 30 }, { 5.4, 6, 45 }, { 5.4, 9, 30 }, { 5.4, 9, 45 } }
	for _, case in cases do
		local mx, mz, speed = case[1], case[2], case[3]
		local label = `deflection mallet ({mx}, {mz}) speed {speed}`
		local state = TableSim.createState()
		local m = state.mallets[1]
		for _ = 1, 60 do
			TableSim.step(state, direct(mx, mz), P2_HOME, DT)
		end
		local a = math.rad(40)
		TableSim.placePuck(state, mx - 0.3, mz - CONTACT - 1.5)
		state.puckVX, state.puckVZ = math.sin(a) * speed, math.cos(a) * speed
		local hits, walls, maxShove = 0, 0, 0
		for i = 1, 90 do
			local events = TableSim.step(state, direct(mx, mz), P2_HOME, DT)
			for _, event in events do
				if event.kind == "malletHit" then
					hits += 1
				elseif event.kind == "wallHit" then
					walls += 1
				end
			end
			assertInvariants(state, `{label} step {i}`)
			assertNoOverlap(state, `{label} step {i}`)
			check(
				not (state.railGraceSide == 1 and state.puckVZ > 0),
				`{label} step {i}: rail grace open while the puck heads for the striker's own goal`
			)
			maxShove = math.max(maxShove, distance(m.x, m.z, mx, mz))
		end
		check(hits >= 2 and walls >= 1, `{label}: expected paddle -> rail -> paddle (hits {hits}, walls {walls})`)
		check(maxShove < 0.05, `{label}: the rebound shoved the held paddle {maxShove} studs (ghosted through it)`)
		check(state.puckVZ < 0, `{label}: puck still heading for the striker's goal (vz {state.puckVZ})`)
		check(state.goalSide == nil, `{label}: conceded`)
	end
	-- End walls, chamfers and goalposts never open rail grace.
	for _, case in { { 5.4, 11.5, 1, 1 }, { 4.5, 10.5, 0.2, 0.98 } } do
		local state = TableSim.createState()
		local m = state.mallets[1]
		local dx, dz = case[3], case[4]
		local len = math.sqrt(dx * dx + dz * dz)
		dx, dz = dx / len, dz / len
		local px, pz = case[1], case[2]
		local tx, tz = px - dx * (CONTACT + 1.2), pz - dz * (CONTACT + 1.2)
		for _ = 1, 40 do
			TableSim.step(state, direct(tx, tz), P2_HOME, DT)
		end
		state.puckX, state.puckZ = px, pz
		local struck, mx0, mz0 = false, 0, 0
		local shove = 0
		local flatX = HALF_W - cfg.puckRadius
		-- Flat side rail: where the rail plane is still inside the chamfer limit.
		local flatZ = HALF_W + HALF_L - cfg.cornerChamfer - cfg.puckRadius * math.sqrt(2) - flatX
		for i = 1, 30 do
			tx += dx * 40 * DT
			tz += dz * 40 * DT
			local graceBefore = state.railGraceSide
			local events = TableSim.step(state, direct(tx, tz), P2_HOME, DT)
			if not struck and firstEvent(events, "malletHit") then
				struck, mx0, mz0 = true, m.x, m.z
			end
			if graceBefore == nil and state.railGraceSide ~= nil then
				-- Only a flat side-rail hit with the puck heading at the
				-- opponent may open it.
				local wall = firstEvent(events, "wallHit")
				local flatRail = wall ~= nil and math.abs(math.abs(wall.x) - flatX) < 0.05 and math.abs(wall.z) < flatZ
				check(flatRail and state.puckVZ < -4, `boundary ({px}, {pz}) step {i}: rail grace opened off a non-rail bounce`)
			end
			assertNoOverlap(state, `boundary ({px}, {pz}) step {i}`)
			if struck then
				-- The follow-through drives toward the corner/end wall: the
				-- rebound may stop it, but never shove it back along its path.
				shove = math.max(shove, (mx0 - m.x) * dx + (mz0 - m.z) * dz)
			end
		end
		check(struck, `boundary ({px}, {pz}): swing never hit the puck`)
		check(shove < 0.05, `boundary ({px}, {pz}): rebound shoved the paddle back {shove} studs`)
	end
end)

test("blocked: set only while the puck pushes a mallet back; free motion leaves it clear", function()
	-- Held kickoff puck: pressing into it blocks every substep.
	local match = MatchRules.createMatch()
	local m = match.sim.mallets[1]
	local blockedTicks = 0
	for _ = 1, 80 do
		MatchRules.step(match, direct(0, 0.5), P2_HOME, DT)
		if m.blocked then
			blockedTicks += 1
		end
	end
	check(match.phase == "kickoff", "kickoff ended early")
	check(m.blocked, "pressing into the held kickoff puck did not set blocked")
	check(math.abs(m.z - CONTACT) < 1e-3, `mallet not held at contact by the kickoff puck (z {m.z})`)
	check(blockedTicks > 20, `blocked only {blockedTicks} ticks while pressing the held puck`)

	-- Wall-pinned puck with the target past it.
	local state = TableSim.createState()
	local wallX = HALF_W - TableConfig.puckRadius
	local pinned = state.mallets[1]
	for _ = 1, 40 do
		TableSim.step(state, direct(4.5, 8), P2_HOME, DT)
	end
	for _ = 1, 30 do
		state.puckX, state.puckZ, state.puckVX, state.puckVZ = wallX, 8, 0, 0
		TableSim.step(state, direct(TableConfig.width, 8), P2_HOME, DT)
	end
	check(pinned.blocked, "pressing past a wall-pinned puck did not set blocked")

	-- Free space: long fast moves well clear of the puck never set it.
	local free = TableSim.createState()
	TableSim.placePuck(free, 0, -6)
	local fm = free.mallets[1]
	for i = 1, 240 do
		local tx = if (i // 30) % 2 == 0 then -5 else 5
		local tz = if (i // 45) % 2 == 0 then 4 else 12
		TableSim.step(free, direct(tx, tz), P2_HOME, DT)
		check(not fm.blocked, `free-space move flagged blocked at step {i}`)
	end
	-- Serve/rematch resets clear it.
	MatchRules.resetMatch(match)
	check(not m.blocked, "resetMallets kept a stale blocked flag")
end)

-- Mirrors TableInput (PAD) + LocalRunner for one 60Hz frame of two 120Hz
-- substeps: a drag of (dragX, dragZ) table studs accumulates as a pending
-- delta, re-anchors on the mallet if the sim pushed it back (`blocked`), and
-- the frame's target spread starts from the mallet rather than a stale target
-- it could not reach. `legacy` replays the pre-fix logic (the drag moved the
-- persistent target immediately; the spread always started at the old target).
type PadDriver = { padX: number, padZ: number, prevX: number, prevZ: number, legacy: boolean }

local function newPadDriver(state: SimState, legacy: boolean): PadDriver
	local m = state.mallets[1]
	return { padX = m.x, padZ = m.z, prevX = m.x, prevZ = m.z, legacy = legacy }
end

local function padFrame(match: MatchRules.MatchState, drv: PadDriver, dragX: number, dragZ: number): { SimEvent }
	local state = match.sim
	local m = state.mallets[1]
	local startX, startZ = drv.prevX, drv.prevZ
	if not drv.legacy and m.blocked then
		drv.padX, drv.padZ = m.x, m.z
		startX, startZ = m.x, m.z
	end
	drv.padX, drv.padZ = TableSim.clampMalletTarget(state, 1, drv.padX + dragX, drv.padZ + dragZ)
	drv.prevX, drv.prevZ = drv.padX, drv.padZ
	local events: { SimEvent } = {}
	for i = 1, 2 do
		local t = i / 2
		local simEvents =
			MatchRules.step(match, direct(startX + (drv.padX - startX) * t, startZ + (drv.padZ - startZ) * t), P2_HOME, DT)
		for _, event in simEvents do
			table.insert(events, event)
		end
	end
	return events
end

-- Serve on side 1: the puck is held at (0, SERVE_Z) for the kickoff.
local function sideOneServe(): MatchRules.MatchState
	local match = MatchRules.createMatch()
	match.sim.goalSide = 2
	match.phase = "goalPause"
	match.phaseTimer = DT
	MatchRules.step(match, nil, P2_HOME, DT)
	return match
end

test("PAD: pressing into a held puck builds no deadzone; a fresh drag launches cleanly; a parked press adds nothing", function()
	-- 1. Press forward into the held serve puck for ~0.4s, then pull back.
	local pullBack: { [boolean]: number } = {}
	for _, legacy in { false, true } do
		local match = sideOneServe()
		local m = match.sim.mallets[1]
		local drv = newPadDriver(match.sim, legacy)
		for _ = 1, 24 do
			padFrame(match, drv, 0, -0.4)
		end
		check(m.blocked, "press never reached the held puck")
		local z0 = m.z
		for _ = 1, 3 do
			padFrame(match, drv, 0, 0.5)
		end
		pullBack[legacy] = m.z - z0
	end
	check(pullBack[false] > 1.2, `PAD pull-back after a press moved only {pullBack[false]} (deadzone)`)
	check(pullBack[true] < 0.1, `legacy PAD should show the deadzone (moved {pullBack[true]})`)

	-- 2. Press into the held puck, keep holding still through the release,
	-- then a fresh 18 studs/s drag: the launch follows the drag (a push from
	-- rest against the puck, so below a full 18 swing), not the stored press.
	local launch: { [boolean]: number } = {}
	local idleLaunch: { [boolean]: number } = {}
	for _, legacy in { false, true } do
		local match = sideOneServe()
		local drv = newPadDriver(match.sim, legacy)
		for _ = 1, 24 do
			padFrame(match, drv, 0, -0.4)
		end
		local idle = 0
		while match.phase == "kickoff" do
			padFrame(match, drv, 0, 0)
		end
		for _ = 1, 6 do
			local hit = firstEvent(padFrame(match, drv, 0, 0), "malletHit")
			if hit then
				idle = math.max(idle, hit.speed)
			end
		end
		idleLaunch[legacy] = math.max(idle, TableSim.puckSpeed(match.sim))
		local speed = 0
		for _ = 1, 12 do
			local hit = firstEvent(padFrame(match, drv, 0, -0.3), "malletHit")
			if hit then
				speed = math.max(speed, hit.speed)
			end
		end
		launch[legacy] = math.max(speed, idleLaunch[legacy])
	end
	check(idleLaunch[false] < 1, `a still finger launched the released puck at {idleLaunch[false]}`)
	check(launch[false] >= 10 and launch[false] <= 32, `fresh 18 studs/s drag launched at {launch[false]} (expected 10-32)`)
	check(launch[true] < 5, `legacy PAD should swallow the fresh drag in its stored press (launched {launch[true]})`)

	-- 3. A parked press against a wall-pinned puck adds no strike speed.
	local match = MatchRules.createMatch()
	match.phase = "playing"
	match.sim.puckHeld = false
	local state = match.sim
	local m = state.mallets[1]
	local wallX = HALF_W - TableConfig.puckRadius
	local drv = newPadDriver(state, false)
	for _ = 1, 30 do
		state.puckX, state.puckZ, state.puckVX, state.puckVZ = 0, -6, 0, 0
		padFrame(match, drv, (4.5 - drv.padX) / 4, (8 - drv.padZ) / 4)
	end
	local peakStrike, peakPuck = 0, 0
	for i = 1, 60 do
		state.puckX, state.puckZ, state.puckVX, state.puckVZ = wallX, 8, 0, 0
		padFrame(match, drv, if i <= 10 then 0.4 else 0, 0)
		if i > 12 then
			peakStrike = math.max(peakStrike, math.sqrt(m.strikeVX ^ 2 + m.strikeVZ ^ 2))
			peakPuck = math.max(peakPuck, TableSim.puckSpeed(state))
		end
	end
	check(peakStrike < 1, `parked PAD press generated strike speed {peakStrike}`)
	check(peakPuck <= TableConfig.pinchMinSpeed + 1e-3, `parked PAD press flung the pinned puck to {peakPuck}`)
end)

test("mallet-driven pinch: full-speed lunges into wall/corner-pinned pucks never jump or embed the puck", function()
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
						-- Pinch zone only: a puck that has already escaped at
						-- max speed may graze a goalpost far from the mallet,
						-- whose exact projection is not a pinch jump.
						local moved = distance(state.puckX, state.puckZ, lastX, lastZ)
						if distance(lastX, lastZ, m.x, m.z) < CONTACT + 1 then
							check(moved <= bound, `{label} step {i}: puck jumped {moved} (bound {bound})`)
						end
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
	local bot2 = BotBrain.create(BotBrain.getProfile("WALL"), seed2)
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
	-- WALL positions against maxMalletStrikeSpeed (42), not the 76 tracking cap.
	check(aPeak >= 38 and aPeak <= 42, `WALL bot peak speed {aPeak} outside 38-42 studs/s`)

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

test("bot serve: WALL's opening serve against an idle player leaves below 50", function()
	local match = MatchRules.createMatch()
	local bot = BotBrain.create(BotBrain.getProfile("WALL"), 7)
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
-- 4b. Five-bot personality ladder
----------------------------------------------------------------------------

type BotProfile = BotBrain.BotProfile

local ROSTER_IDS = { "CHASER", "RUSHER", "WALL", "BANKER", "SHARK" }
local FLAT_RAIL_X = HALF_W - TableConfig.puckRadius
local FLAT_RAIL_Z = HALF_L - TableConfig.cornerChamfer - TableConfig.puckRadius

type LadderStats = {
	score: { number },
	winner: number,
	ticks: number,
	peak: { number },
	absZ: { number },
	offensive: { number },
	deliberateBanks: { number },
	railFirst: { number },
	maxBait: { number },
	minBaitGap: { number },
	trapHits: { number },
}

-- Full first-to-7 match between two roster profiles with every invariant
-- checked each tick: finite, in bounds, no overlap, bot commands within the
-- profile's legal speed, and no dead puck for 3s.
local function runLadderMatch(p1: BotProfile, p2: BotProfile, seed1: number, seed2: number, tickCap: number): LadderStats
	local match = MatchRules.createMatch()
	local bots = { BotBrain.create(p1, seed1), BotBrain.create(p2, seed2) }
	local stats: LadderStats = {
		score = { 0, 0 },
		winner = 0,
		ticks = 0,
		peak = { 0, 0 },
		absZ = { 0, 0 },
		offensive = { 0, 0 },
		deliberateBanks = { 0, 0 },
		railFirst = { 0, 0 },
		maxBait = { 0, 0 },
		minBaitGap = { math.huge, math.huge },
		trapHits = { 0, 0 },
	}
	local still, maxStill, playTicks = 0, 0, 0
	local baitRun = { 0, 0 }
	local lastBaitStart = { -math.huge, -math.huge }
	-- Offensive strike awaiting its first rail/mallet/goal contact.
	local pendingSide: number? = nil
	local pendingBank = false
	while match.phase ~= "matchOver" and stats.ticks < tickCap do
		local inputs = {}
		local modes = {}
		local banks = {}
		-- A controlled drive: slow puck on the striker's own half (not a
		-- chase-back or a scramble).
		local slowPuck = TableSim.puckSpeed(match.sim) < 14
		local controlled = { slowPuck and match.sim.puckZ > 0, slowPuck and match.sim.puckZ < 0 }
		for side = 1, 2 do
			local bot = bots[side]
			local prevMode = bot.mode
			local input = BotBrain.computeInput(bot, match.sim, match, side, DT)
			inputs[side] = input
			modes[side] = bot.mode
			banks[side] = bot.lastShotBank
			if input.mode == "direct" then
				local m = match.sim.mallets[side]
				check(finite(input.targetX) and finite(input.targetZ), `{bot.profile.id} emitted a NaN target`)
				stats.peak[side] = math.max(stats.peak[side], distance(input.targetX, input.targetZ, m.x, m.z) / DT)
			end
			if bot.mode == "bait" then
				if prevMode ~= "bait" then
					local now = stats.ticks * DT
					stats.minBaitGap[side] = math.min(stats.minBaitGap[side], now - lastBaitStart[side])
					lastBaitStart[side] = now
				end
				baitRun[side] += DT
				stats.maxBait[side] = math.max(stats.maxBait[side], baitRun[side])
			else
				baitRun[side] = 0
			end
		end
		local simEvents = MatchRules.step(match, inputs[1], inputs[2], DT)
		stats.ticks += 1
		for _, event in simEvents do
			if event.kind == "malletHit" then
				local side = event.side :: number
				if modes[side] == "trap" then
					stats.trapHits[side] += 1
				end
				if (modes[side] == "clear" or modes[side] == "snap") and controlled[side] then
					stats.offensive[side] += 1
					pendingSide, pendingBank = side, banks[side]
				else
					pendingSide = nil
				end
			elseif event.kind == "wallHit" and pendingSide then
				local side = pendingSide :: number
				local flatRail = math.abs(math.abs(event.x) - FLAT_RAIL_X) < 0.05 and math.abs(event.z) < FLAT_RAIL_Z
				if flatRail then
					stats.railFirst[side] += 1
					if pendingBank then
						stats.deliberateBanks[side] += 1
					end
				end
				pendingSide = nil
			elseif event.kind == "goal" then
				pendingSide = nil
			end
		end
		local label = `{p1.id} v {p2.id} tick {stats.ticks}`
		assertInvariants(match.sim, label)
		assertNoOverlap(match.sim, label)
		if match.phase == "playing" then
			playTicks += 1
			for side = 1, 2 do
				stats.absZ[side] += math.abs(match.sim.mallets[side].z)
			end
			if TableSim.puckSpeed(match.sim) < 0.5 then
				still += DT
				maxStill = math.max(maxStill, still)
			else
				still = 0
			end
		end
	end
	check(
		match.phase == "matchOver",
		`{p1.id} v {p2.id} did not finish within {tickCap} ticks ({match.p1Score} - {match.p2Score})`
	)
	check(maxStill < 3, `{p1.id} v {p2.id}: puck stalled for {maxStill}s`)
	for side, profile in { p1, p2 } do
		local legal = profile.speedScale * TableConfig.maxMalletStrikeSpeed + 1e-6
		check(stats.peak[side] <= legal, `{profile.id} commanded {stats.peak[side]} studs/s (> {legal})`)
		stats.absZ[side] /= math.max(playTicks, 1)
	end
	stats.score = { match.p1Score, match.p2Score }
	stats.winner = match.winner or 0
	return stats
end

test("bot ladder: ROSTER order, getProfile, default WALL, setProfile resets transient state", function()
	check(#BotBrain.ROSTER == 5, `ROSTER has {#BotBrain.ROSTER} bots`)
	for i, id in ROSTER_IDS do
		local profile = BotBrain.ROSTER[i]
		check(profile.id == id and profile.tier == i, `ROSTER[{i}] is {profile.id}, expected {id}`)
		check(profile.name == `{i} {id}`, `ROSTER[{i}] label '{profile.name}'`)
		check(BotBrain.getProfile(id) == profile and BotBrain.getProfile(profile.name) == profile, `getProfile({id})`)
		check(profile.reactionTime > 0, `{id} has no reaction delay`)
		check(profile.speedScale <= 1, `{id} may move faster than maxMalletStrikeSpeed`)
	end
	check(not pcall(BotBrain.getProfile, "NOPE"), "getProfile accepted an unknown id")
	check(BotBrain.create().profile.id == "WALL", "create() without a profile is not WALL")

	-- Dirty a SHARK's transient state mid-rally, then swap it out.
	local match = MatchRules.createMatch()
	local bot = BotBrain.create(BotBrain.getProfile("SHARK"), 3)
	match.phase = "playing"
	match.sim.puckHeld = false
	TableSim.placePuck(match.sim, 1, -5)
	for _ = 1, 30 do
		MatchRules.step(match, direct(0, 10), BotBrain.computeInput(bot, match.sim, match, 2, DT), DT)
	end
	check(bot.obsCount > 0 and bot.mode ~= "home", "SHARK never engaged the slow puck")
	bot.baitTimer, bot.pullTimer, bot.commitTimer, bot.lockTimer = 0.1, 0.1, 0.1, 0.1
	bot.laneCount, bot.serving = 3, true
	local rng = bot.rng
	BotBrain.setProfile(bot, BotBrain.getProfile("RUSHER"))
	check(bot.profile.id == "RUSHER", "setProfile did not swap the profile")
	check(bot.rng == rng, "setProfile reseeded the bot")
	check(bot.obsCount == 0 and bot.mode == "home", "setProfile kept stale perception")
	check(
		bot.baitTimer == 0 and bot.pullTimer == 0 and bot.commitTimer == 0 and bot.lockTimer == 0,
		"setProfile kept a stale bait/trap/commit/aim plan"
	)
	check(bot.laneCount == 0 and BotBrain.laneBias(bot) == 0 and not bot.serving, "setProfile kept anti-spam/serve memory")
	for _ = 1, 240 do
		local input = BotBrain.computeInput(bot, match.sim, match, 2, DT)
		MatchRules.step(match, direct(0, 10), input, DT)
		assertInvariants(match.sim, "after setProfile")
	end
end)

local ladderResults: { [string]: LadderStats } = {}
local function ladderKey(a: string, b: string, seed: number): string
	return `{a}|{b}|{seed}`
end

test("bot ladder: all pairings + WALL/SHARK mirrors finish legally, stall-free, higher tiers win", function()
	local seeds = { { 11, 29 }, { 41, 5 } }
	local crossWins, crossGames = 0, 0
	for i = 1, 5 do
		for j = 1, 5 do
			local mirror = i == j and (ROSTER_IDS[i] == "WALL" or ROSTER_IDS[i] == "SHARK")
			if i ~= j or mirror then
				for s, seed in seeds do
					-- Each pairing plays once from each side.
					if i < j or mirror or s == 2 then
						local pa, pb = BotBrain.ROSTER[i], BotBrain.ROSTER[j]
						local result = runLadderMatch(pa, pb, seed[1], seed[2], 60000)
						ladderResults[ladderKey(pa.id, pb.id, s)] = result
						if i ~= j then
							crossGames += 1
							local higher = if i > j then 1 else 2
							if result.winner == higher then
								crossWins += 1
							end
						end
					end
				end
			end
		end
	end
	check(crossGames == 30, `expected 30 cross-tier games, ran {crossGames}`)
	check(crossWins >= 26, `higher tier won only {crossWins}/{crossGames} cross-tier games`)

	-- The boss reliably beats the easy bot from either side, across seeds.
	local sharkWins = 0
	for _, seed in { { 11, 29 }, { 41, 5 }, { 3, 77 }, { 101, 202 } } do
		local a = runLadderMatch(BotBrain.getProfile("SHARK"), BotBrain.getProfile("CHASER"), seed[1], seed[2], 60000)
		local b = runLadderMatch(BotBrain.getProfile("CHASER"), BotBrain.getProfile("SHARK"), seed[2], seed[1], 60000)
		sharkWins += (if a.winner == 1 then 1 else 0) + (if b.winner == 2 then 1 else 0)
	end
	check(sharkWins == 8, `SHARK beat CHASER only {sharkWins}/8 times`)
	print(`      ladder: higher tier won {crossWins}/{crossGames} cross-tier games, SHARK v CHASER {sharkWins}/8`)
end)

-- Profile stats aggregated over its ladder matches (side-aware).
local function profileStat(id: string, field: string): number
	local total = 0
	for key, result in ladderResults do
		local a, b = string.match(key, "^(%w+)|(%w+)|")
		local values = (result :: any)[field] :: { number }
		if a == id then
			total += values[1]
		end
		if b == id then
			total += values[2]
		end
	end
	return total
end

test("bot ladder: RUSHER camps forward, WALL deep, BANKER banks its drives on purpose", function()
	check(next(ladderResults) ~= nil, "ladder matches did not run")
	-- avg |z| per profile over every ladder match it played.
	local function avgAbsZ(id: string): number
		local sum, n = 0, 0
		for key, result in ladderResults do
			local a, b = string.match(key, "^(%w+)|(%w+)|")
			if a == id then
				sum += result.absZ[1]
				n += 1
			end
			if b == id then
				sum += result.absZ[2]
				n += 1
			end
		end
		return sum / n
	end
	local rusherZ, wallZ = avgAbsZ("RUSHER"), avgAbsZ("WALL")
	check(rusherZ < wallZ - 3, `RUSHER avg |z| {rusherZ} not well forward of WALL {wallZ}`)

	local bankerDrives = profileStat("BANKER", "offensive")
	local bankerBanks = profileStat("BANKER", "deliberateBanks")
	local bankShare = bankerBanks / bankerDrives
	check(bankShare >= 0.3, `BANKER banked only {bankerBanks}/{bankerDrives} offensive drives`)
	for _, id in { "CHASER", "RUSHER", "WALL" } do
		check(profileStat(id, "deliberateBanks") == 0, `{id} chose a bank shot`)
	end
	print(
		`      avg |z| RUSHER {string.format("%.1f", rusherZ)} vs WALL {string.format("%.1f", wallZ)}; BANKER banked {bankerBanks}/{bankerDrives} drives`
	)

	-- BANKER serves off a side rail into the open lane.
	local railServes = 0
	for seed = 1, 6 do
		local match = MatchRules.createMatch()
		local bot = BotBrain.create(BotBrain.getProfile("BANKER"), seed * 7)
		local parkX = if seed % 2 == 0 then 2.5 else -2.5
		-- Opening goal for side 1 so the serve is on the bot's half.
		match.sim.goalSide = 1
		match.phase = "goalPause"
		match.phaseTimer = DT
		local served, firstRail = false, false
		for _ = 1, math.ceil(3 / DT) do
			local events = MatchRules.step(match, direct(parkX, 11), BotBrain.computeInput(bot, match.sim, match, 2, DT), DT)
			for _, event in events do
				if event.kind == "malletHit" and event.side == 2 then
					served = true
				elseif event.kind == "wallHit" and served then
					firstRail = math.abs(math.abs(event.x) - FLAT_RAIL_X) < 0.05
					break
				end
			end
			if served and (firstRail or #events > 0 and not firstEvent(events, "malletHit")) then
				break
			end
		end
		check(served, `BANKER never served (seed {seed})`)
		if firstRail then
			railServes += 1
		end
	end
	check(railServes >= 4, `BANKER banked only {railServes}/6 serves`)
end)

-- Fire one shot from the player's half at the side-2 goal (straight, or a
-- 1-rail bank via BotBrain.bankWallZ) at a settled side-2 bot. Returns
-- whether it scored and the speed of the bot's first touch (or -1).
local function shotAtBot(profile: BotProfile, x0: number, z0: number, tx: number, rail: number, speed: number, seed: number): (boolean?, number)
	local match = MatchRules.createMatch()
	local bot = BotBrain.create(profile, seed)
	local sim = match.sim
	match.phase = "playing"
	sim.puckHeld = false
	for _ = 1, 90 do
		TableSim.placePuck(sim, x0, z0)
		MatchRules.step(match, direct(x0, z0 + 2.5), BotBrain.computeInput(bot, sim, match, 2, DT), DT)
	end
	TableSim.placePuck(sim, x0, z0)
	local ax, az = tx, -HALF_L
	if rail ~= 0 then
		local zWall = BotBrain.bankWallZ(TableConfig, x0, z0, tx, -HALF_L, rail)
		if zWall == nil then
			return nil, -1
		end
		ax, az = rail * FLAT_RAIL_X, zWall
	end
	local len = distance(ax, az, x0, z0)
	sim.puckVX, sim.puckVZ = (ax - x0) / len * speed, (az - z0) / len * speed
	local touch = -1
	for _ = 1, 300 do
		local events = MatchRules.step(match, direct(x0, 12), BotBrain.computeInput(bot, sim, match, 2, DT), DT)
		for _, event in events do
			if event.kind == "malletHit" and event.side == 2 and touch < 0 then
				touch = event.speed
			elseif event.kind == "goal" then
				return event.side == 1, touch
			end
		end
	end
	return false, touch
end

test("bank math: bankWallZ is exact against TableSim and rejects chamfer/behind banks", function()
	for _, case in { { -2, 4, 1.2, 1 }, { 3, 2, -1.5, -1 }, { 0, 6, 0, 1 }, { 5, 1, -2, 1 } } do
		local x0, z0, tx, rail = case[1], case[2], case[3], case[4]
		local zWall = BotBrain.bankWallZ(TableConfig, x0, z0, tx, -HALF_L, rail)
		check(zWall ~= nil, `no bank lane from ({x0}, {z0}) to {tx} off rail {rail}`)
		local state = TableSim.createState()
		state.mallets[1].x, state.mallets[1].z = 0, HALF_L - 1.05
		state.mallets[2].active = false
		TableSim.placePuck(state, x0, z0)
		local wx = rail * FLAT_RAIL_X
		local len = distance(wx, zWall :: number, x0, z0)
		state.puckVX, state.puckVZ = (wx - x0) / len * 40, ((zWall :: number) - z0) / len * 40
		local bounced = false
		local crossX: number? = nil
		for _ = 1, 400 do
			local events = TableSim.step(state, nil, nil, DT)
			local wall = firstEvent(events, "wallHit")
			if wall and not bounced then
				bounced = true
				check(math.abs(wall.z - (zWall :: number)) < 0.4, `rail hit at z {wall.z}, predicted {zWall}`)
			end
			if state.puckZ <= -HALF_L then
				crossX = state.puckX
				break
			end
		end
		check(bounced and crossX ~= nil, "bank never reached the goal line")
		check(math.abs((crossX :: number) - tx) < 0.25, `bank arrived at x {crossX}, aimed {tx}`)
	end
	-- A bank that would land on the corner chamfer, or behind the puck, is refused.
	check(BotBrain.bankWallZ(TableConfig, -6, -9, 2.5, -HALF_L, 1) == nil, "chamfer-clipping bank accepted")
	check(BotBrain.bankWallZ(TableConfig, 0, 5, 2, 5, 1) == nil, "bank with no travel toward the target accepted")
	check(BotBrain.bankWallZ(TableConfig, 7.5, 4, 0, -HALF_L, 1) == nil, "bank from beyond the rail plane accepted")
end)

test("bot defense: WALL saves straight center shots far more than CHASER; SHARK reads routine banks", function()
	local function saveRate(id: string, banks: boolean): number
		local saves, shots, seed = 0, 0, 100
		for _, x0 in { -3, 0, 3 } do
			for _, z0 in { 3, 6 } do
				for _, tx in { -2, -1, 0, 1, 2 } do
					for _, speed in (if banks then { 38, 46 } else { 34, 42, 50 }) do
						for _, rail in (if banks then { -1, 1 } else { 0 }) do
							seed += 1
							local scored = shotAtBot(BotBrain.getProfile(id), x0, z0, tx, rail, speed, seed)
							if scored ~= nil then
								shots += 1
								if not scored then
									saves += 1
								end
							end
						end
					end
				end
			end
		end
		return saves / shots
	end
	local wallStraight, chaserStraight = saveRate("WALL", false), saveRate("CHASER", false)
	check(wallStraight >= 0.9, `WALL saved only {wallStraight} of straight center shots`)
	check(chaserStraight <= wallStraight - 0.15, `CHASER saved {chaserStraight} vs WALL {wallStraight}`)
	local sharkBank, wallBank = saveRate("SHARK", true), saveRate("WALL", true)
	check(sharkBank >= 0.95, `SHARK saved only {sharkBank} of routine 1-rail banks`)
	check(wallBank <= sharkBank - 0.3, `straight-reading WALL saved {wallBank} of banks vs SHARK {sharkBank}`)
	print(
		string.format(
			"      straight saves WALL %.0f%% CHASER %.0f%%; routine bank saves SHARK %.0f%% WALL %.0f%%",
			wallStraight * 100,
			chaserStraight * 100,
			sharkBank * 100,
			wallBank * 100
		)
	)
end)

test("SHARK trap: pulls back through a >= 48 shot, rebounding far softer than a still block", function()
	local function stillBlock(x0: number, tx: number, speed: number): number
		-- A mallet parked exactly on the shot line at SHARK's trap line.
		local state = TableSim.createState()
		local trapZ = -(HALF_L - BotBrain.getProfile("SHARK").trapDepth)
		local k = (trapZ - 3) / (-HALF_L - 3)
		local bx = x0 + (tx - x0) * k
		for _ = 1, 60 do
			TableSim.step(state, direct(x0, 12), direct(bx, trapZ), DT)
		end
		TableSim.placePuck(state, x0, 3)
		local len = distance(tx, -HALF_L, x0, 3)
		state.puckVX, state.puckVZ = (tx - x0) / len * speed, (-HALF_L - 3) / len * speed
		for _ = 1, 200 do
			local hit = firstEvent(TableSim.step(state, direct(x0, 12), direct(bx, trapZ), DT), "malletHit")
			if hit then
				return hit.speed
			end
		end
		return -1
	end
	local shark = BotBrain.getProfile("SHARK")
	for _, case in { { 0, 0.6, 48 }, { -2, 1.2, 54 }, { 2.5, -0.8, 60 } } do
		local x0, tx, speed = case[1], case[2], case[3]
		local scored, rebound = shotAtBot(shark, x0, 3, tx, 0, speed, 21)
		local block = stillBlock(x0, tx, speed)
		check(scored == false and rebound >= 0, `SHARK did not touch a {speed} shot`)
		check(block > 25, `still block rebound {block} unexpectedly soft`)
		check(rebound <= block * 0.5, `SHARK trap rebound {rebound} vs still block {block} at {speed}`)
	end
end)

test("SHARK bait: holds a slow puck <= 0.2s, snaps, never stalls; anti-spam lane bias; adaptive serve", function()
	local shark = BotBrain.getProfile("SHARK")
	for i, pos in { { 2, -6 }, { -3, -4 }, { 0, -9 }, { 5, -3 } } do
		local match = MatchRules.createMatch()
		local bot = BotBrain.create(shark, 9 + i)
		match.phase = "playing"
		match.sim.puckHeld = false
		TableSim.placePuck(match.sim, pos[1], pos[2])
		local baitRun, maxBait, struck = 0, 0, false
		local oppX = 0
		for t = 1, math.ceil(0.8 / DT) do
			local input = BotBrain.computeInput(bot, match.sim, match, 2, DT)
			if bot.mode == "bait" then
				baitRun += DT
				maxBait = math.max(maxBait, baitRun)
			else
				baitRun = 0
			end
			oppX = math.clamp(oppX + (if i % 2 == 0 then 12 else -12) * DT, -5, 5)
			local hit = firstEvent(MatchRules.step(match, direct(oppX, 11), input, DT), "malletHit")
			if hit and hit.side == 2 then
				struck = true
				check(hit.speed >= 45, `snap left at only {hit.speed}`)
				check(t * DT <= 0.6, `snap took {t * DT}s`)
				break
			end
		end
		check(maxBait > 0, `SHARK never baited the slow puck at ({pos[1]}, {pos[2]})`)
		check(maxBait <= shark.baitTime + DT + 1e-9, `SHARK baited for {maxBait}s`)
		check(struck, `SHARK never snapped the puck at ({pos[1]}, {pos[2]})`)
		check(bot.baitCooldown >= shark.baitCooldown - 0.5, "bait cooldown not armed after the snap")
	end

	-- Mirror match: bait timer capped, cooldown respected between baits.
	local mirror = ladderResults[ladderKey("SHARK", "SHARK", 1)]
	check(mirror ~= nil, "SHARK mirror did not run")
	for side = 1, 2 do
		check(mirror.maxBait[side] <= shark.baitTime + DT + 1e-9, `mirror bait ran {mirror.maxBait[side]}s`)
		check(mirror.minBaitGap[side] >= shark.baitCooldown, `baits {mirror.minBaitGap[side]}s apart`)
		check(mirror.trapHits[side] > 0, "SHARK never trapped in its mirror match")
	end

	-- Anti-spam: three attacks down the +x lane shift its home toward +x;
	-- one attack down the other lane resets it.
	local match = MatchRules.createMatch()
	local bot = BotBrain.create(shark, 4)
	match.phase = "playing"
	match.sim.puckHeld = false
	local function attack(x: number)
		TableSim.placePuck(match.sim, x, 3)
		match.sim.puckVX, match.sim.puckVZ = 0, -30
		for _ = 1, 30 do
			MatchRules.step(match, direct(0, 11), BotBrain.computeInput(bot, match.sim, match, 2, DT), DT)
		end
	end
	for _ = 1, 3 do
		attack(2.5)
	end
	check(BotBrain.laneBias(bot) > 0, `no anti-spam bias after three +x attacks ({BotBrain.laneBias(bot)})`)
	attack(-2.5)
	check(BotBrain.laneBias(bot) == 0, "anti-spam bias stuck after a mixed attack")

	-- Adaptive serve: it reads where the opponent parks and serves away.
	for _, parkX in { 3, -3 } do
		local serveMatch = MatchRules.createMatch()
		local server = BotBrain.create(shark, 12)
		serveMatch.sim.goalSide = 1
		serveMatch.phase = "goalPause"
		serveMatch.phaseTimer = DT
		local sim = serveMatch.sim
		local arrivedX: number? = nil
		for _ = 1, math.ceil(3 / DT) do
			MatchRules.step(serveMatch, direct(parkX, 11), BotBrain.computeInput(server, sim, serveMatch, 2, DT), DT)
			if serveMatch.phase == "playing" and sim.puckZ > HALF_L - 3 then
				arrivedX = sim.puckX
				break
			end
		end
		check(arrivedX ~= nil, `SHARK serve never reached the far end (parked {parkX})`)
		check((arrivedX :: number) * parkX < 0, `SHARK served at x {arrivedX} into the parked side {parkX}`)
	end
end)

----------------------------------------------------------------------------
-- 4c. Humanized bots (PR #7 quirk regressions)
----------------------------------------------------------------------------

-- A side-2 bot settled at its home (puck parked on the far half), then the
-- puck is set rolling at (x0, z0) with (vx, vz). Returns the time of the
-- bot's first touch (-1 if none in 2s), the puck velocity right after it, the
-- deepest (most negative) z the bot's mallet reached, and whether it conceded.
local function rollerAtBot(id: string, x0: number, z0: number, vx: number, vz: number, seed: number): (number, number, number, boolean)
	local match = MatchRules.createMatch()
	local bot = BotBrain.create(BotBrain.getProfile(id), seed)
	local sim = match.sim
	match.phase = "playing"
	sim.puckHeld = false
	for _ = 1, 120 do
		TableSim.placePuck(sim, 0, 9)
		MatchRules.step(match, direct(0, 12), BotBrain.computeInput(bot, sim, match, 2, DT), DT)
	end
	TableSim.placePuck(sim, x0, z0)
	sim.puckVX, sim.puckVZ = vx, vz
	local m = sim.mallets[2]
	local deepest = m.z
	for i = 1, math.ceil(2 / DT) do
		local events = MatchRules.step(match, direct(0, 12), BotBrain.computeInput(bot, sim, match, 2, DT), DT)
		deepest = math.min(deepest, m.z)
		for _, event in events do
			if event.kind == "malletHit" and event.side == 2 then
				return i * DT, sim.puckVZ, deepest, false
			elseif event.kind == "goal" then
				return i * DT, sim.puckVZ, deepest, true
			end
		end
	end
	return -1, 0, deepest, false
end

test("bot serve: every bot stages on a clean runway behind the held serve puck and opens with one forward stroke", function()
	for _, id in ROSTER_IDS do
		for _, parkX in { 2.5, -2.5 } do
			local label = `{id} serve (player parked at {parkX})`
			local match = MatchRules.createMatch()
			local bot = BotBrain.create(BotBrain.getProfile(id), 7)
			local sim = match.sim
			local m = sim.mallets[2]
			-- Opening goal for side 1, so the serve is held on the bot's half.
			sim.goalSide = 1
			match.phase = "goalPause"
			match.phaseTimer = DT
			local playStart: number? = nil
			local strikeTime: number? = nil
			for i = 1, math.ceil(3 / DT) do
				local events = MatchRules.step(match, direct(parkX, 11), BotBrain.computeInput(bot, sim, match, 2, DT), DT)
				if match.phase == "kickoff" and sim.puckHeld then
					check(not m.blocked, `{label}: pushed into the held serve puck during the kickoff`)
					check(
						distance(m.x, m.z, sim.puckX, sim.puckZ) > CONTACT + 0.3,
						`{label}: staged inside the serve puck's reach during the kickoff`
					)
				end
				if match.phase == "playing" and playStart == nil then
					playStart = i * DT
				end
				local hit = firstEvent(events, "malletHit")
				if hit and hit.side == 2 then
					strikeTime = i * DT - (playStart or 0)
					check(sim.puckVZ > 20, `{label}: opening stroke left at vz {sim.puckVZ} (not one forward stroke)`)
					break
				end
			end
			check(strikeTime ~= nil, `{label}: never served`)
			check((strikeTime :: number) <= 0.5, `{label}: took {strikeTime}s to serve (orbit dance)`)
		end
	end
end)

test("CHASER: beginner pace on 40-speed shots, and meets a rolling puck at its goal from the front", function()
	-- Straight 40 shots down every lane: soft/medium returns, no rockets.
	local touches, maxTouch, seed = 0, 0, 500
	for _, x0 in { -2.5, -1, 0, 1, 2.5 } do
		for _, z0 in { 4, 7, 10 } do
			for _, dx in { -0.5, 0, 0.5 } do
				seed += 1
				local _, touch = shotAtBot(BotBrain.getProfile("CHASER"), x0, z0, math.clamp(x0 + dx, -2.3, 2.3), 0, 40, seed)
				if touch > 0 then
					touches += 1
					maxTouch = math.max(maxTouch, touch)
				end
			end
		end
	end
	check(touches >= 40, `CHASER touched only {touches}/45 straight 40 shots`)
	check(maxTouch < 52, `CHASER returned a 40 shot at {maxTouch} (beginner rocket)`)

	-- A 10 studs/s roller heading at its goal: block it forward from the
	-- front, never orbit behind it into the crease.
	for _, case in { { 0, -3, 0, -10 }, { 2, -4, -2, -9.8 }, { -2, -2, 1.5, -9.9 }, { 0, -6, 0, -10 } } do
		local label = `CHASER vs roller from ({case[1]}, {case[2]})`
		local t, vzAfter, deepest, conceded = rollerAtBot("CHASER", case[1], case[2], case[3], case[4], 5)
		check(not conceded and t > 0, `{label}: never touched it (conceded {conceded})`)
		check(vzAfter > 0, `{label}: first touch left the puck heading at its own goal (vz {vzAfter})`)
		check(deepest > -(HALF_L - 3), `{label}: backed into its crease (mallet z {deepest})`)
	end
end)

test("SHARK/BANKER: strike a rolling 8-speed puck promptly (no glued slide); SHARK's trap still soaks a 48 shot", function()
	local cases = { { 2, -5, 8, 0 }, { -2, -5, -8, 0 }, { 0, -4, 0, 8 }, { -1, -7, 5.6, -5.6 }, { 0, -6, 8, 0 }, { 3, -6, -5.6, 5.6 } }
	for _, id in { "SHARK", "BANKER" } do
		for _, case in cases do
			for _, seed in { 9, 7 } do
				local t = rollerAtBot(id, case[1], case[2], case[3], case[4], seed)
				check(
					t > 0 and t <= 0.55,
					`{id} took {t}s on an 8-speed puck rolling ({case[3]}, {case[4]}) from ({case[1]}, {case[2]}) seed {seed}`
				)
			end
		end
	end
	-- Hand inertia must not delay the pullback trap.
	for _, case in { { 0, 0.6, 48 }, { 1, 0, 50 }, { -1, -1.5, 56 } } do
		local scored, rebound = shotAtBot(BotBrain.getProfile("SHARK"), case[1], 3, case[2], 0, case[3], 21)
		check(scored == false and rebound >= 0, `SHARK missed a {case[3]} shot`)
		check(rebound <= 12, `SHARK trap let a {case[3]} shot rebound at {rebound}`)
	end
end)

test("SHARK bank reads: save rate fades smoothly with speed; routine banks saved, hard banks can beat it", function()
	local shark = BotBrain.getProfile("SHARK")
	-- Save rate falls smoothly with bank speed.
	local function bankSaves(speed: number): number
		local saves, shots, seed = 0, 0, 100
		for _, x0 in { -3, 0, 3 } do
			for _, z0 in { 3, 6 } do
				for _, tx in { -2, -1, 0, 1, 2 } do
					for _, rail in { -1, 1 } do
						seed += 1
						local scored = shotAtBot(shark, x0, z0, tx, rail, speed, seed)
						if scored ~= nil then
							shots += 1
							if not scored then
								saves += 1
							end
						end
					end
				end
			end
		end
		return saves / shots
	end
	local rates = {}
	for i, speed in { 42, 48, 54, 60, 66 } do
		rates[i] = bankSaves(speed)
	end
	check(rates[1] >= 0.95, `SHARK saved only {rates[1]} of 42-speed banks`)
	check(rates[5] <= 0.6, `SHARK still saved {rates[5]} of 66-speed banks: hard banks should beat it`)
	for i = 2, 5 do
		check(rates[i] <= rates[i - 1] + 0.05, `bank saves rose with speed ({rates[i - 1]} -> {rates[i]})`)
		check(rates[i - 1] - rates[i] <= 0.4, `bank saves fell off a cliff ({rates[i - 1]} -> {rates[i]})`)
	end
	print(
		string.format(
			"      SHARK bank saves 42/48/54/60/66: %.0f%% %.0f%% %.0f%% %.0f%% %.0f%%",
			rates[1] * 100,
			rates[2] * 100,
			rates[3] * 100,
			rates[4] * 100,
			rates[5] * 100
		)
	)
end)

test("bot hands: smooth inertia (no 120Hz snaps), calm home stance, jitter only re-rolled on real changes", function()
	-- 1. No per-substep velocity snaps: outside puck contact and teleports,
	-- the commanded hand velocity changes by at most accel * dt (+ wall clamps).
	for _, id in ROSTER_IDS do
		local profile = BotBrain.getProfile(id)
		local match = MatchRules.createMatch()
		local bots = { BotBrain.create(profile, 11), BotBrain.create(BotBrain.getProfile("WALL"), 29) }
		local sim = match.sim
		local m = sim.mallets[1]
		local prevVX, prevVZ = 0, 0
		local snaps, counted = 0, 0
		for _ = 1, 9000 do
			local wasBlocked, teleports = m.blocked, sim.teleportCount
			local i1 = BotBrain.computeInput(bots[1], sim, match, 1, DT)
			local i2 = BotBrain.computeInput(bots[2], sim, match, 2, DT)
			local vx, vz = (i1.targetX - m.x) / DT, (i1.targetZ - m.z) / DT
			MatchRules.step(match, i1, i2, DT)
			if sim.teleportCount == teleports and not wasBlocked and match.phase == "playing" then
				counted += 1
				if math.sqrt((vx - prevVX) ^ 2 + (vz - prevVZ) ^ 2) > 20 then
					snaps += 1
				end
			end
			prevVX, prevVZ = vx, vz
			if match.phase == "matchOver" then
				break
			end
		end
		local perMinute = snaps / (counted * DT) * 60
		check(perMinute < 15, `{id} hand snapped {perMinute} times/min (> 20 studs/s in one substep)`)
	end

	-- 2. Calm stance: a slow drift of the puck on the far half doesn't make a
	-- settled defender micro-track it, but a real shift still moves it.
	for _, id in { "WALL", "BANKER", "SHARK" } do
		local match = MatchRules.createMatch()
		local sim = match.sim
		local bot = BotBrain.create(BotBrain.getProfile(id), 5)
		local m = sim.mallets[2]
		match.phase = "playing"
		sim.puckHeld = false
		TableSim.placePuck(sim, -3, 6)
		for _ = 1, 120 do
			sim.puckX, sim.puckZ, sim.puckVX, sim.puckVZ = -3, 6, 0, 0
			MatchRules.step(match, direct(0, 12), BotBrain.computeInput(bot, sim, match, 2, DT), DT)
		end
		local moving = 0
		for i = 1, 180 do
			sim.puckX, sim.puckZ, sim.puckVX, sim.puckVZ = -3 + 2 * i * DT, 6, 2, 0
			local px, pz = m.x, m.z
			MatchRules.step(match, direct(0, 12), BotBrain.computeInput(bot, sim, match, 2, DT), DT)
			if distance(px, pz, m.x, m.z) > 1e-4 then
				moving += 1
			end
		end
		check(moving <= 20, `{id} micro-tracked a slow far drift on {moving}/180 ticks`)
		local x0, z0 = m.x, m.z
		for _ = 1, 120 do
			sim.puckX, sim.puckZ, sim.puckVX, sim.puckVZ = 4, 6, 0, 0
			MatchRules.step(match, direct(0, 12), BotBrain.computeInput(bot, sim, match, 2, DT), DT)
		end
		check(distance(x0, z0, m.x, m.z) > 0.3, `{id} ignored a real shift of the puck`)
	end

	-- 3. Toggling between intercept and home (no strike, no reset) keeps the
	-- same aim/intercept/drift error instead of re-rolling it on every flip.
	local match = MatchRules.createMatch()
	local sim = match.sim
	local bot = BotBrain.create(BotBrain.getProfile("WALL"), 13)
	match.phase = "playing"
	sim.puckHeld = false
	TableSim.placePuck(sim, 1, 6)
	for _ = 1, 30 do
		MatchRules.step(match, direct(0, 12), BotBrain.computeInput(bot, sim, match, 2, DT), DT)
	end
	local aim, intercept, drift = bot.aimJitter, bot.interceptJitter, bot.driftJitter
	local flips, lastMode = 0, bot.mode
	for i = 1, 240 do
		-- Drift toward / away from the bot on the far half, flipping its plan.
		local toward = (i // 20) % 2 == 0
		sim.puckX, sim.puckZ, sim.puckVX, sim.puckVZ = 1, 6, 0, if toward then -6 else 0
		MatchRules.step(match, direct(0, 12), BotBrain.computeInput(bot, sim, match, 2, DT), DT)
		if bot.mode ~= lastMode then
			flips += 1
			lastMode = bot.mode
		end
	end
	check(flips >= 6, `test setup: the bot only changed plan {flips} times`)
	check(
		bot.aimJitter == aim and bot.interceptJitter == intercept and bot.driftJitter == drift,
		"aim/intercept/drift error re-rolled on a plan flip"
	)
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
