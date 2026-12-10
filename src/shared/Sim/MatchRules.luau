--!strict
--[[
	MatchRules: first-to-N match flow wrapped around TableSim. Pure Luau, no
	Roblox globals. TableSim stays physics-only; this is the outer runner that
	future ELO ladders, finishers, audio hooks and PvP plug into.

	Phases:
	  kickoff   - puck held still on its serve spot, mallets free on their halves
	  playing   - live puck
	  goalPause - puck held in the scored pocket, goal shockwave plays out
	  matchOver - winner decided; mallets still move, puck stays in the pocket
]]

local TableConfig = require("./TableConfig")
local TableSim = require("./TableSim")

type Config = TableConfig.Config
type SimState = TableSim.SimState
type SimEvent = TableSim.SimEvent
type MalletInput = TableSim.MalletInput

export type Phase = "kickoff" | "playing" | "goalPause" | "matchOver"

export type MatchState = {
	phase: Phase,
	phaseTimer: number,
	p1Score: number,
	p2Score: number,
	winScore: number,
	winner: number?,
	-- Side whose half the current/next serve is placed on (0 = center faceoff).
	serveSide: number,
	sim: SimState,
}

export type MatchEventKind = "kickoffStarted" | "goalScored" | "matchEnded"

export type MatchEvent = {
	kind: MatchEventKind,
	scorer: number?,
	winner: number?,
	goalX: number?,
	goalZ: number?,
}

local WIN_SCORE = 7
local OPENING_KICKOFF_SEC = 0.75 -- 0 - 0 center faceoff hold
local SERVE_KICKOFF_SEC = 0.5 -- hold after a goal, on the conceding half
local GOAL_PAUSE_SEC = 1.1
local SERVE_Z = 5.5

local MatchRules = {}

local function startKickoff(match: MatchState, serveSide: number, holdSec: number, matchEvents: { MatchEvent })
	local sim = match.sim
	local z = if serveSide == 1 then SERVE_Z elseif serveSide == 2 then -SERVE_Z else 0
	TableSim.placePuck(sim, 0, z)
	TableSim.resetMallets(sim)
	sim.puckHeld = true
	match.serveSide = serveSide
	match.phase = "kickoff"
	match.phaseTimer = holdSec
	local event: MatchEvent = { kind = "kickoffStarted" }
	table.insert(matchEvents, event)
end

function MatchRules.createMatch(config: Config?): MatchState
	local cfg: Config = config or TableConfig
	if cfg.wallRallyMode then
		-- Matches need both mallets and open goals.
		local copy = table.clone(cfg)
		copy.wallRallyMode = false
		cfg = copy
	end
	local match: MatchState = {
		phase = "kickoff",
		phaseTimer = OPENING_KICKOFF_SEC,
		p1Score = 0,
		p2Score = 0,
		winScore = WIN_SCORE,
		winner = nil,
		serveSide = 0,
		sim = TableSim.createState(cfg),
	}
	startKickoff(match, 0, OPENING_KICKOFF_SEC, {})
	return match
end

-- Full rematch: 0 - 0, center serve. Returns the kickoffStarted event list.
function MatchRules.resetMatch(match: MatchState): { MatchEvent }
	local matchEvents: { MatchEvent } = {}
	match.p1Score = 0
	match.p2Score = 0
	match.winner = nil
	startKickoff(match, 0, OPENING_KICKOFF_SEC, matchEvents)
	return matchEvents
end

local function onGoal(match: MatchState, scorer: number, matchEvents: { MatchEvent })
	local sim = match.sim
	local halfL = sim.config.length * 0.5
	if scorer == 1 then
		match.p1Score += 1
	else
		match.p2Score += 1
	end
	-- Side 1 scores into the -Z goal mouth, side 2 into +Z.
	local goalZ = if scorer == 1 then -halfL else halfL
	TableSim.applyShockwave(sim, 0, goalZ)
	sim.puckHeld = true
	local goalEvent: MatchEvent = { kind = "goalScored", scorer = scorer, goalX = 0, goalZ = goalZ }
	table.insert(matchEvents, goalEvent)

	local score = if scorer == 1 then match.p1Score else match.p2Score
	if score >= match.winScore then
		match.phase = "matchOver"
		match.phaseTimer = 0
		match.winner = scorer
		local endEvent: MatchEvent = { kind = "matchEnded", winner = scorer }
		table.insert(matchEvents, endEvent)
	else
		match.phase = "goalPause"
		match.phaseTimer = GOAL_PAUSE_SEC
	end
end

function MatchRules.step(
	match: MatchState,
	p1Input: MalletInput?,
	p2Input: MalletInput?,
	dt: number
): ({ SimEvent }, { MatchEvent })
	local matchEvents: { MatchEvent } = {}
	local sim = match.sim
	if not (dt > 0 and dt < math.huge) then
		return {}, matchEvents
	end

	local simEvents = TableSim.step(sim, p1Input, p2Input, dt)

	if match.phase == "kickoff" then
		match.phaseTimer -= dt
		if match.phaseTimer <= 0 then
			match.phase = "playing"
			match.phaseTimer = 0
			sim.puckHeld = false
		end
	elseif match.phase == "playing" then
		for _, event in simEvents do
			if event.kind == "goal" and event.side then
				onGoal(match, event.side, matchEvents)
				break
			end
		end
	elseif match.phase == "goalPause" then
		match.phaseTimer -= dt
		if match.phaseTimer <= 0 then
			-- Serve on the conceding player's half.
			local lastScorer = sim.goalSide or 1
			local concededSide = if lastScorer == 1 then 2 else 1
			startKickoff(match, concededSide, SERVE_KICKOFF_SEC, matchEvents)
		end
	end

	return simEvents, matchEvents
end

return MatchRules
