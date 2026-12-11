--!strict
-- Fixed-timestep driver: accumulates PreRender frame time (clamped to 0.05s),
-- steps MatchRules (player input vs BotBrain) at config.substepDt, and renders
-- interpolated positions. The player's input is sampled once per frame and its
-- target motion is spread evenly over that frame's substeps, so a 60Hz touch
-- never moves the mallet at double speed on one substep and not at all on the
-- next. Snaps interpolation whenever the sim teleports
-- (serve reset / rematch) so nothing streaks across the table. Interpolation
-- never draws an overlap: if the most recent substep had a mallet hit, or the
-- interpolated puck would overlap an interpolated mallet, the exact post-substep
-- positions are drawn instead (alpha = 1). If the player's mallet was pushed
-- back off the puck (`blocked`) entering a frame, the spread starts from the
-- mallet itself rather than the stale target it could not reach.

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
type MalletInput = TableSim.MalletInput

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

local OVERLAP_EPS = 1e-3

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

	-- Player target at the end of the previous frame: the start of this frame's
	-- spread. Resynced to the mallet on teleports and when input (re)starts.
	local prevTargetX, prevTargetZ = state.mallets[1].x, state.mallets[1].z
	local hadInput = false
	local function resyncTarget()
		prevTargetX, prevTargetZ = state.mallets[1].x, state.mallets[1].z
	end

	-- This frame's spread: substep i (> spreadFrom) targets
	-- lerp(start, end, (i - spreadFrom) / (steps - spreadFrom)).
	local startX, startZ, endX, endZ, spreadFrom = 0, 0, 0, 0, 0
	local function beginSpread(p1Input: MalletInput?, from: number): boolean
		if p1Input == nil then
			hadInput = false
			return false
		end
		if not hadInput then
			resyncTarget()
		end
		hadInput = true
		if p1Input.mode == "direct" then
			local x, z = TableSim.clampMalletTarget(state, 1, p1Input.targetX, p1Input.targetZ)
			if x == x and z == z then
				local mallet = state.mallets[1]
				if mallet.blocked then
					startX, startZ = mallet.x, mallet.z
				else
					startX, startZ = prevTargetX, prevTargetZ
				end
				endX, endZ = x, z
				prevTargetX, prevTargetZ = x, z
				spreadFrom = from
				return true
			end
		end
		return false
	end

	local frameSimEvents: { SimEvent } = {}
	local frameMatchEvents: { MatchEvent } = {}
	-- Whether the most recent substep emitted a "malletHit".
	local lastSubstepHit = false

	-- True if the puck and any active mallet, both interpolated at `alpha`,
	-- would be drawn overlapping.
	local function interpolatedOverlap(alpha: number): boolean
		local contact = state.config.puckRadius + state.config.malletRadius - OVERLAP_EPS
		local puckX = lerp(prevPuckX, state.puckX, alpha)
		local puckZ = lerp(prevPuckZ, state.puckZ, alpha)
		for i, mallet in state.mallets do
			if mallet.active then
				local dx = puckX - lerp(prevMalletX[i], mallet.x, alpha)
				local dz = puckZ - lerp(prevMalletZ[i], mallet.z, alpha)
				if dx * dx + dz * dz < contact * contact then
					return true
				end
			end
		end
		return false
	end

	local connection = RunService.PreRender:Connect(function(deltaTime: number)
		accumulator += math.min(deltaTime, MAX_FRAME_DT)
		table.clear(frameSimEvents)
		table.clear(frameMatchEvents)

		-- Resets from outside the loop (RESET / REMATCH buttons).
		if state.teleportCount ~= seenTeleport then
			seenTeleport = state.teleportCount
			snapshot()
			resyncTarget()
		end

		local steps = math.floor(accumulator / substepDt)
		local p1Input: MalletInput? = nil
		local spread = false
		if steps > 0 then
			p1Input = input.getInput()
			spread = beginSpread(p1Input, 0)
		end
		for i = 1, steps do
			snapshot()
			local botInput = BotBrain.computeInput(bot, state, match, BOT_SIDE, substepDt)
			local stepInput = p1Input
			if spread then
				local t = (i - spreadFrom) / (steps - spreadFrom)
				stepInput = { mode = "direct", targetX = lerp(startX, endX, t), targetZ = lerp(startZ, endZ, t) }
			end
			local simEvents, matchEvents = MatchRules.step(match, stepInput, botInput, substepDt)
			lastSubstepHit = false
			for _, event in simEvents do
				table.insert(frameSimEvents, event)
				if event.kind == "malletHit" then
					lastSubstepHit = true
				end
			end
			for _, event in matchEvents do
				table.insert(frameMatchEvents, event)
				if event.kind == "goalScored" and event.scorer then
					view.flashGoal(event.scorer)
				end
			end
			if state.teleportCount ~= seenTeleport then
				-- Serve/rematch mid-frame: restart the spread from the reset
				-- mallet with fresh input (getInput drops stale taps on teleport).
				seenTeleport = state.teleportCount
				snapshot()
				resyncTarget()
				if i < steps then
					p1Input = input.getInput()
					spread = beginSpread(p1Input, i)
				end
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
		if lastSubstepHit or interpolatedOverlap(alpha) then
			alpha = 1
		end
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
