--!strict
-- Headless invariant tests for the pure 2D sim. Run: lune run tests/sim.luau
local process = require("@lune/process")

local TableConfig = require("../src/shared/Sim/TableConfig")
local TableSim = require("../src/shared/Sim/TableSim")

type Config = TableSim.Config
type SimState = TableSim.SimState
type MalletInput = TableSim.MalletInput
type SimEvent = TableSim.SimEvent

local DT = TableConfig.substepDt
local CONTACT = TableConfig.puckRadius + TableConfig.malletRadius
local EPS = 1e-6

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

local function assertInvariants(state: SimState, label: string)
	local cfg = state.config
	local maxX = cfg.width * 0.5 - cfg.puckRadius + EPS
	local maxZ = cfg.length * 0.5 - cfg.puckRadius + EPS
	check(finite(state.puckX) and finite(state.puckZ), label .. ": puck position not finite")
	check(finite(state.puckVX) and finite(state.puckVZ), label .. ": puck velocity not finite")
	check(math.abs(state.puckX) <= maxX, `{label}: puck x out of bounds ({state.puckX})`)
	check(math.abs(state.puckZ) <= maxZ, `{label}: puck z out of bounds ({state.puckZ})`)
	local speed = TableSim.puckSpeed(state)
	check(speed <= cfg.maxPuckSpeed + 1e-3, `{label}: puck speed {speed} exceeds max`)
	for _, m in state.mallets do
		check(finite(m.x) and finite(m.z), label .. ": mallet position not finite")
		check(m.x >= m.minX - EPS and m.x <= m.maxX + EPS, `{label}: mallet {m.side} x out of bounds ({m.x})`)
		check(m.z >= m.minZ - EPS and m.z <= m.maxZ + EPS, `{label}: mallet {m.side} z out of bounds ({m.z})`)
	end
end

local tests: { { name: string, fn: () -> () } } = {}
local function test(name: string, fn: () -> ())
	table.insert(tests, { name = name, fn = fn })
end

test("no tunneling: max-speed head-on strike reverses puck", function()
	local state = TableSim.createState()
	local mallet = state.mallets[1]
	state.puckX, state.puckZ = 0, 4
	state.puckVX, state.puckVZ = 0, TableConfig.maxPuckSpeed

	local hit = false
	for _ = 1, 120 do
		local events = TableSim.step(state, direct(0, 0), nil, DT)
		check(state.puckZ < mallet.z, `puck tunneled through mallet (puck z {state.puckZ}, mallet z {mallet.z})`)
		if firstEvent(events, "malletHit") then
			hit = true
			break
		end
	end
	check(hit, "no malletHit event emitted")
	check(state.puckVZ < 0, `puck velocity not reversed (vz {state.puckVZ})`)

	for _ = 1, 6 do
		TableSim.step(state, direct(0, 0), nil, DT)
		local dx, dz = state.puckX - mallet.x, state.puckZ - mallet.z
		check(math.sqrt(dx * dx + dz * dz) >= CONTACT - 1e-4, "puck overlaps mallet after strike")
	end
	assertInvariants(state, "tunneling")
end)

test("stress: 10,000 randomized steps keep invariants", function()
	for pass = 1, 2 do
		math.randomseed(1234 + pass)
		local state = TableSim.createState(config({ wallRallyMode = pass == 1 }))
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
		for i = 1, 10000 do
			if i % 500 == 0 then
				-- Deliberate overspeed kick: the sim must re-clamp.
				state.puckVX = (math.random() * 2 - 1) * 200
				state.puckVZ = (math.random() * 2 - 1) * 200
			end
			local dt = if math.random() < 0.1 then DT * 3 else DT
			TableSim.step(state, randomInput(1), randomInput(2), dt)
			assertInvariants(state, `stress pass {pass} step {i}`)
		end
	end
end)

test("rail pinch: mallet pinning puck against side rail resolves cleanly", function()
	local state = TableSim.createState()
	local cfg = state.config
	local wallX = cfg.width * 0.5 - cfg.puckRadius
	local startZ = 8
	state.puckX, state.puckZ = wallX, startZ
	state.puckVX, state.puckVZ = 0, 0
	local mallet = state.mallets[1]

	local maxDisplacement = 0
	for i = 1, 240 do
		TableSim.step(state, direct(cfg.width, startZ), nil, DT)
		assertInvariants(state, `pinch step {i}`)
		maxDisplacement = math.max(maxDisplacement, math.abs(state.puckZ - startZ))
	end
	local dx, dz = state.puckX - mallet.x, state.puckZ - mallet.z
	check(math.sqrt(dx * dx + dz * dz) >= CONTACT - 1e-3, "puck still overlapping mallet after pinch")
	check(maxDisplacement > 0.5, `puck froze in pinch (max displacement {maxDisplacement})`)
end)

test("catch vs strike: stationary mallet absorbs, forward strike fires", function()
	local function rebound(target: MalletInput, puckZ: number): number
		local state = TableSim.createState()
		state.puckX, state.puckZ = 0, puckZ
		state.puckVX, state.puckVZ = 0, 30
		for _ = 1, 240 do
			local hit = firstEvent(TableSim.step(state, target, nil, DT), "malletHit")
			if hit then
				return hit.speed
			end
		end
		error("puck never reached mallet")
	end
	local home = TableSim.createState().mallets[1]
	local catchSpeed = rebound(direct(home.x, home.z), 4)
	local strikeSpeed = rebound(direct(0, 0), 1)
	check(catchSpeed < 30 * 0.7, `catch rebound too lively ({catchSpeed})`)
	check(strikeSpeed > catchSpeed * 1.5, `strike ({strikeSpeed}) not noticeably faster than catch ({catchSpeed})`)
end)

test("far-half stall: dead puck auto-serves toward +Z after 1.5s", function()
	local state = TableSim.createState()
	state.puckX, state.puckZ = 0, -8
	state.puckVX, state.puckVZ = 0, 0
	local steps14 = math.floor(1.4 / DT)
	for _ = 1, steps14 do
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

test("two-sided readiness: p2 mallet clamps to its half and strikes", function()
	local state = TableSim.createState(config({ wallRallyMode = false }))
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
		check(opponent.z <= -TableConfig.malletRadius + EPS, "p2 mallet crossed center")
		if hit then
			break
		end
	end
	check(hit ~= nil, "no malletHit against p2 mallet")
	check(hit ~= nil and hit.side == 2, "hit event not attributed to side 2")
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
