--!strict
--[[
	TableAudio: drop-in table sounds driven by the sim/match event streams.

	Silent by default: every slot below ships with id = "" and creates no
	Sound instance, no warning and no error. To add sound later, paste an
	asset id into a slot's `id` (either raw "<digits>" or "rbxassetid://<digits>");
	volume / pitch / startOffset are optional fine-tuning.

	Built in:
	  - ID normalization (raw digits or rbxassetid://digits)
	  - async ContentProvider preload (task.spawn + pcall) so the first hit
	    isn't silent
	  - 4 pooled voices per active slot (idle first, else steal the voice
	    furthest along)
	  - goalpost detection on "wallHit" near a post corner, without touching
	    TableSim
	  - per-frame dedupe (highest-speed hit per slot), grazing-hit filter
	    (speed < 3) and a 0.03s per-slot cooldown so rattles never flange
	  - speed-scaled volume/pitch for impacts
]]

local ContentProvider = game:GetService("ContentProvider")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local SoundService = game:GetService("SoundService")

local MatchRules = require(ReplicatedStorage.Shared.Sim.MatchRules)
local TableConfig = require(ReplicatedStorage.Shared.Sim.TableConfig)
local TableSim = require(ReplicatedStorage.Shared.Sim.TableSim)

type Config = TableConfig.Config
type SimEvent = TableSim.SimEvent
type MatchEvent = MatchRules.MatchEvent

export type SoundSpec = {
	id: string, -- "" = silent slot; raw "<digits>" or "rbxassetid://<digits>"
	volume: number, -- base Volume (impacts scale this by puck speed)
	pitch: number, -- base PlaybackSpeed
	startOffset: number, -- seconds trimmed from the start of the clip (leading silence)
}

-- One of: malletHit, wallHit, postHit, goalPlayer, goalBot, matchWin, matchLoss.
export type SlotName = string

export type TableAudio = {
	onEvents: (simEvents: { SimEvent }, matchEvents: { MatchEvent }) -> (),
	destroy: () -> (),
}

-- Paste sound ids here. Leave id = "" for silence.
local SOUND_SLOTS: { [SlotName]: SoundSpec } = {
	-- Puck struck by either mallet (volume/pitch scale with puck speed).
	malletHit = { id = "", volume = 0.85, pitch = 1.0, startOffset = 0 },
	-- Puck off a side rail, end wall or corner chamfer (speed scaled).
	wallHit = { id = "", volume = 0.75, pitch = 1.0, startOffset = 0 },
	-- Puck off a goalpost (speed scaled). If "", plays wallHit at 1.12x pitch.
	postHit = { id = "", volume = 0.85, pitch = 1.0, startOffset = 0 },
	-- The local player (side 1) scores.
	goalPlayer = { id = "", volume = 0.90, pitch = 1.0, startOffset = 0 },
	-- The bot (side 2) scores. If "", plays goalPlayer at 0.90x pitch.
	goalBot = { id = "", volume = 0.90, pitch = 1.0, startOffset = 0 },
	-- Match won by the local player.
	matchWin = { id = "", volume = 0.90, pitch = 1.0, startOffset = 0 },
	-- Match lost to the bot.
	matchLoss = { id = "", volume = 0.90, pitch = 1.0, startOffset = 0 },
}

local SLOT_ORDER: { SlotName } = { "malletHit", "wallHit", "postHit", "goalPlayer", "goalBot", "matchWin", "matchLoss" }
local VOICES_PER_SLOT = 4
local MIN_IMPACT_SPEED = 3 -- grazing contacts below this are silent
local SLOT_COOLDOWN = 0.03 -- seconds between two plays of the same slot
local POST_PITCH = 1.12 -- postHit fallback pitch on the wallHit clip
local GOAL_BOT_PITCH = 0.90 -- goalBot fallback pitch on the goalPlayer clip
local POST_SLACK = 0.25 -- studs beyond puckRadius that still count as a post hit

local TableAudio = {}

TableAudio.SOUND_SLOTS = SOUND_SLOTS

-- Raw "<digits>" or "rbxassetid://<digits>" -> "rbxassetid://<digits>"; "" -> nil.
-- Anything else is rejected (returns nil plus a reason) instead of guessed.
function TableAudio.normalizeId(raw: string): (string?, string?)
	local id = string.gsub(raw, "^%s+", "")
	id = string.gsub(id, "%s+$", "")
	if id == "" then
		return nil, nil
	end
	local digits = string.match(id, "^%d+$") or string.match(id, "^rbxassetid://(%d+)$")
	if digits == nil then
		return nil, `expected digits or rbxassetid://digits, got "{raw}"`
	end
	return "rbxassetid://" .. digits, nil
end

local function clamp01(n: number): number
	return math.clamp(n, 0, 1)
end

function TableAudio.new(config: Config?): TableAudio
	local cfg: Config = config or TableConfig
	local rng = Random.new()

	local folder = Instance.new("Folder")
	folder.Name = "TableAudio"

	-- Pools exist only for slots with a real id.
	local pools: { [SlotName]: { Sound } } = {}
	local toPreload: { Instance } = {}
	for _, slot in SLOT_ORDER do
		local spec = SOUND_SLOTS[slot]
		local assetId, problem = TableAudio.normalizeId(spec.id)
		if problem then
			warn(`TableAudio: slot {slot} ignored ({problem})`)
		end
		if assetId then
			local voices: { Sound } = {}
			for i = 1, VOICES_PER_SLOT do
				local sound = Instance.new("Sound")
				sound.Name = `{slot}{i}`
				sound.SoundId = assetId
				sound.Volume = spec.volume
				sound.PlaybackSpeed = spec.pitch
				sound.Looped = false
				sound.Parent = folder
				table.insert(voices, sound)
			end
			pools[slot] = voices
			table.insert(toPreload, voices[1])
		end
	end
	folder.Parent = SoundService

	if #toPreload > 0 then
		task.spawn(function()
			pcall(function()
				ContentProvider:PreloadAsync(toPreload)
			end)
		end)
	end

	-- Slot -> playable voices, the spec to use and an extra pitch factor,
	-- following the documented fallbacks. nil = silent.
	local function resolve(slot: SlotName): ({ Sound }?, SoundSpec, number)
		local voices = pools[slot]
		if voices then
			return voices, SOUND_SLOTS[slot], 1
		end
		if slot == "postHit" then
			return pools.wallHit, SOUND_SLOTS.wallHit, POST_PITCH
		elseif slot == "goalBot" then
			return pools.goalPlayer, SOUND_SLOTS.goalPlayer, GOAL_BOT_PITCH
		end
		return nil, SOUND_SLOTS[slot], 1
	end

	local function playVoice(voices: { Sound }, spec: SoundSpec, volume: number, speed: number)
		local voice: Sound? = nil
		for _, sound in voices do
			if not sound.IsPlaying then
				voice = sound
				break
			end
		end
		if voice == nil then
			-- Every voice busy: steal the one furthest along its clip.
			local furthest = voices[1]
			for _, sound in voices do
				if sound.TimePosition > furthest.TimePosition then
					furthest = sound
				end
			end
			furthest:Stop()
			voice = furthest
		end
		local sound = voice :: Sound
		sound.Volume = volume
		sound.PlaybackSpeed = speed
		sound.TimePosition = spec.startOffset
		sound:Play()
		if spec.startOffset > 0 then
			-- Play() can rewind on some clients: re-apply so the trim sticks.
			sound.TimePosition = spec.startOffset
		end
	end

	local lastPlayed: { [SlotName]: number } = {}
	local function readyToPlay(slot: SlotName): boolean
		local now = os.clock()
		local last = lastPlayed[slot]
		if last and now - last < SLOT_COOLDOWN then
			return false
		end
		lastPlayed[slot] = now
		return true
	end

	local function playImpact(slot: SlotName, speed: number)
		local voices, spec, pitchMul = resolve(slot)
		if voices == nil or not readyToPlay(slot) then
			return
		end
		local t = clamp01(speed / cfg.maxPuckSpeed)
		local volume = spec.volume * (0.18 + 0.82 * (t ^ 0.75))
		local pitch = spec.pitch * pitchMul * (0.92 + 0.18 * t + rng:NextNumber(-0.04, 0.04))
		playVoice(voices, spec, volume, pitch)
	end

	local function playCue(slot: SlotName)
		local voices, spec, pitchMul = resolve(slot)
		if voices == nil or not readyToPlay(slot) then
			return
		end
		playVoice(voices, spec, spec.volume, spec.pitch * pitchMul)
	end

	local halfL = cfg.length * 0.5
	local postX = cfg.goalWidth * 0.5
	local postReach2 = (cfg.puckRadius + POST_SLACK) ^ 2
	local function isPostHit(event: SimEvent): boolean
		local dx = math.abs(event.x) - postX
		local dz = math.abs(event.z) - halfL
		return dx * dx + dz * dz <= postReach2
	end

	-- One render frame's strongest impact per slot.
	local frameImpacts: { [SlotName]: number } = {}

	local function onEvents(simEvents: { SimEvent }, matchEvents: { MatchEvent })
		table.clear(frameImpacts)
		for _, event in simEvents do
			local slot: SlotName? = nil
			if event.kind == "malletHit" then
				slot = "malletHit"
			elseif event.kind == "wallHit" then
				slot = if isPostHit(event) then "postHit" else "wallHit"
			end
			if slot and event.speed >= MIN_IMPACT_SPEED then
				local best = frameImpacts[slot]
				if best == nil or event.speed > best then
					frameImpacts[slot] = event.speed
				end
			end
		end
		for _, slot in SLOT_ORDER do
			local speed = frameImpacts[slot]
			if speed then
				playImpact(slot, speed)
			end
		end

		for _, event in matchEvents do
			if event.kind == "goalScored" then
				playCue(if event.scorer == 1 then "goalPlayer" else "goalBot")
			elseif event.kind == "matchEnded" then
				playCue(if event.winner == 1 then "matchWin" else "matchLoss")
			end
		end
	end

	local destroyed = false
	local function destroy()
		if destroyed then
			return
		end
		destroyed = true
		table.clear(pools)
		folder:Destroy()
	end

	return {
		onEvents = onEvents,
		destroy = destroy,
	}
end

return TableAudio
