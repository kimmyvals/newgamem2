--!strict
-- Fixed-timestep driver: accumulates PreRender frame time (clamped to 0.05s),
-- steps MatchRules (player input vs BotBrain) at config.substepDt, and renders
-- interpolated positions. Snaps interpolation whenever the sim teleports
-- (serve reset / rematch) so nothing streaks across the table.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local BotBrain = require(ReplicatedStorage.Shared.Sim.BotBrain)
local MatchRules = require(ReplicatedStorage.Shared.Sim.MatchRules)
local TableSim = require(ReplicatedStorage.Shared.Sim.TableSim)
local TableCamera = require(script.Parent.TableCamera)
local TableInput = require(script.Parent.TableInput)
local TableView = require(script.Parent.TableView)

type MatchState = MatchRules.MatchState
type MatchEvent = MatchRules.MatchEvent
type SimEvent = TableSim.SimEvent

export type Options = {
	match: MatchState,
	input: TableInput.TableInput,
	bot: BotBrain.Bot,
	view: TableView.TableView,
	camera: TableCamera.TableCamera,
	onFrame: ((match: MatchState, simEvents: { SimEvent }, matchEvents: { MatchEvent }) -> ())?,
}

export type Runner = {
	stop: () -> (),
}

local MAX_FRAME_DT = 0.05
local BOT_SIDE = 2

local LocalRunner = {}

local function lerp(a: number, b: number, t: number): number
	return a + (b - a) * t
end

function LocalRunner.start(options: Options): Runner
	local match = options.match
	local input = options.input
	local bot = options.bot
	local view = options.view
	local camera = options.camera
	local onFrame = options.onFrame
	local state = match.sim
	local substepDt = state.config.substepDt

	local accumulator = 0
	local prevPuckX, prevPuckZ = state.puckX, state.puckZ
	local prevMalletX: { number } = {}
	local prevMalletZ: { number } = {}
	local seenTeleport = state.teleportCount

	local function snapshot()
		prevPuckX, prevPuckZ = state.puckX, state.puckZ
		for i, mallet in state.mallets do
			prevMalletX[i] = mallet.x
			prevMalletZ[i] = mallet.z
		end
	end
	snapshot()

	local frameSimEvents: { SimEvent } = {}
	local frameMatchEvents: { MatchEvent } = {}

	local connection = RunService.PreRender:Connect(function(deltaTime: number)
		accumulator += math.min(deltaTime, MAX_FRAME_DT)
		table.clear(frameSimEvents)
		table.clear(frameMatchEvents)

		-- Resets from outside the loop (RESET / REMATCH buttons).
		if state.teleportCount ~= seenTeleport then
			seenTeleport = state.teleportCount
			snapshot()
		end

		while accumulator >= substepDt do
			snapshot()
			local botInput = BotBrain.computeInput(bot, state, match, BOT_SIDE, substepDt)
			local simEvents, matchEvents = MatchRules.step(match, input.getInput(), botInput, substepDt)
			for _, event in simEvents do
				table.insert(frameSimEvents, event)
			end
			for _, event in matchEvents do
				table.insert(frameMatchEvents, event)
				if event.kind == "goalScored" and event.scorer then
					view.flashGoal(event.scorer)
				end
			end
			if state.teleportCount ~= seenTeleport then
				seenTeleport = state.teleportCount
				snapshot()
			end
			accumulator -= substepDt
		end

		local phase = match.phase
		if state.goalSide ~= nil and (phase == "goalPause" or phase == "matchOver") then
			view.setPuckStyle("hidden")
		elseif phase == "kickoff" then
			view.setPuckStyle("dim")
		else
			view.setPuckStyle("normal")
		end

		local alpha = accumulator / substepDt
		view.setPuck(lerp(prevPuckX, state.puckX, alpha), lerp(prevPuckZ, state.puckZ, alpha))
		for i, mallet in state.mallets do
			view.setMallet(i, lerp(prevMalletX[i], mallet.x, alpha), lerp(prevMalletZ[i], mallet.z, alpha))
		end
		view.flush()
		camera.update()

		if onFrame then
			onFrame(match, frameSimEvents, frameMatchEvents)
		end
	end)

	return {
		stop = function()
			connection:Disconnect()
		end,
	}
end

return LocalRunner
