--!strict
-- Fixed-timestep driver: accumulates PreRender frame time (clamped to 0.05s),
-- steps TableSim at config.substepDt, and renders interpolated positions.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local TableSim = require(ReplicatedStorage.Shared.Sim.TableSim)
local TableCamera = require(script.Parent.TableCamera)
local TableInput = require(script.Parent.TableInput)
local TableView = require(script.Parent.TableView)

type SimState = TableSim.SimState
type SimEvent = TableSim.SimEvent

export type Options = {
	state: SimState,
	input: TableInput.TableInput,
	view: TableView.TableView,
	camera: TableCamera.TableCamera,
	onFrame: ((state: SimState, events: { SimEvent }) -> ())?,
}

export type Runner = {
	stop: () -> (),
}

local MAX_FRAME_DT = 0.05

local LocalRunner = {}

local function lerp(a: number, b: number, t: number): number
	return a + (b - a) * t
end

function LocalRunner.start(options: Options): Runner
	local state = options.state
	local input = options.input
	local view = options.view
	local camera = options.camera
	local onFrame = options.onFrame
	local substepDt = state.config.substepDt

	local accumulator = 0
	local prevPuckX, prevPuckZ = state.puckX, state.puckZ
	local prevMalletX: { number } = {}
	local prevMalletZ: { number } = {}
	for i, mallet in state.mallets do
		prevMalletX[i] = mallet.x
		prevMalletZ[i] = mallet.z
	end
	local frameEvents: { SimEvent } = {}

	local connection = RunService.PreRender:Connect(function(deltaTime: number)
		accumulator += math.min(deltaTime, MAX_FRAME_DT)
		table.clear(frameEvents)

		while accumulator >= substepDt do
			prevPuckX, prevPuckZ = state.puckX, state.puckZ
			for i, mallet in state.mallets do
				prevMalletX[i] = mallet.x
				prevMalletZ[i] = mallet.z
			end
			local events = TableSim.step(state, input.getInput(), nil, substepDt)
			for _, event in events do
				table.insert(frameEvents, event)
			end
			accumulator -= substepDt
		end

		local alpha = accumulator / substepDt
		view.setPuck(lerp(prevPuckX, state.puckX, alpha), lerp(prevPuckZ, state.puckZ, alpha))
		for i, mallet in state.mallets do
			view.setMallet(i, lerp(prevMalletX[i], mallet.x, alpha), lerp(prevMalletZ[i], mallet.z, alpha))
		end
		view.flush()
		camera.update()

		if onFrame then
			onFrame(state, frameEvents)
		end
	end)

	return {
		stop = function()
			connection:Disconnect()
		end,
	}
end

return LocalRunner
