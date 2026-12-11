--!strict
-- Client entry: first-to-7 match vs the BotBrain.ROSTER ladder (client-local).

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local StarterGui = game:GetService("StarterGui")

local BotBrain = require(ReplicatedStorage.Shared.Sim.BotBrain)
local MatchRules = require(ReplicatedStorage.Shared.Sim.MatchRules)
local TableConfig = require(ReplicatedStorage.Shared.Sim.TableConfig)
local TableSim = require(ReplicatedStorage.Shared.Sim.TableSim)
local LocalRunner = require(script.LocalRunner)
local TableAudio = require(script.TableAudio)
local TableCamera = require(script.TableCamera)
local TableInput = require(script.TableInput)
local TableView = require(script.TableView)

local player = Players.LocalPlayer

-- Hide CoreGui we don't need; TextChatService chat stays enabled.
StarterGui:SetCoreGuiEnabled(Enum.CoreGuiType.Backpack, false)
StarterGui:SetCoreGuiEnabled(Enum.CoreGuiType.Health, false)
StarterGui:SetCoreGuiEnabled(Enum.CoreGuiType.EmotesMenu, false)

-- Optional: disable default character controls if PlayerModule exists.
task.spawn(function()
	pcall(function()
		local playerScripts = player:WaitForChild("PlayerScripts", 5)
		local playerModuleScript = if playerScripts then playerScripts:WaitForChild("PlayerModule", 5) else nil
		if playerModuleScript and playerModuleScript:IsA("ModuleScript") then
			local playerModule = (require :: any)(playerModuleScript)
			playerModule:GetControls():Disable()
		end
	end)
end)

local tableCFrame = CFrame.new(0, TableConfig.surfaceY, 0)

TableView.applyLighting()
local match = MatchRules.createMatch(TableConfig)
local botIndex = 1
local bot = BotBrain.create(BotBrain.ROSTER[botIndex], os.time())
local view = TableView.new(tableCFrame, TableConfig)
local camera = TableCamera.new(tableCFrame, TableConfig)
local input = TableInput.new(tableCFrame, TableConfig, match.sim)
local audio = TableAudio.new(match.sim.config)

-- Minimal top-right dev HUD (right margin only, no cards)
local MONO = Enum.Font.RobotoMono
local HUD_WIDTH = 132
local ROW_HEIGHT = 30

local function styleCorner(parent: Instance)
	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, 4)
	corner.Parent = parent
end

local gui = Instance.new("ScreenGui")
gui.Name = "DevHud"
gui.ResetOnSpawn = false
gui.ScreenInsets = Enum.ScreenInsets.CoreUISafeInsets
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling

local panel = Instance.new("Frame")
panel.Name = "Panel"
panel.AnchorPoint = Vector2.new(1, 0)
panel.Position = UDim2.fromScale(1, 0) + UDim2.fromOffset(-8, 8)
panel.Size = UDim2.fromOffset(HUD_WIDTH, 0)
panel.AutomaticSize = Enum.AutomaticSize.Y
panel.BackgroundTransparency = 1
panel.Parent = gui

local layout = Instance.new("UIListLayout")
layout.FillDirection = Enum.FillDirection.Vertical
layout.HorizontalAlignment = Enum.HorizontalAlignment.Right
layout.SortOrder = Enum.SortOrder.LayoutOrder
layout.Padding = UDim.new(0, 6)
layout.Parent = panel

local function makeButton(name: string, text: string, order: number): TextButton
	local button = Instance.new("TextButton")
	button.Name = name
	button.LayoutOrder = order
	button.Size = UDim2.fromOffset(HUD_WIDTH, ROW_HEIGHT)
	button.BackgroundColor3 = Color3.fromRGB(32, 36, 44)
	button.BackgroundTransparency = 0.1
	button.BorderSizePixel = 0
	button.AutoButtonColor = true
	button.Font = MONO
	button.TextSize = 15
	button.TextColor3 = Color3.fromRGB(235, 240, 245)
	button.Text = text
	styleCorner(button)
	button.Parent = panel
	return button
end

local TEXT_COLOR = Color3.fromRGB(235, 240, 245)

local function toHex(color: Color3): string
	return color:ToHex()
end

local scoreLabel = Instance.new("TextLabel")
scoreLabel.Name = "ScoreReadout"
scoreLabel.LayoutOrder = 0
scoreLabel.Size = UDim2.fromOffset(HUD_WIDTH, 26)
scoreLabel.BackgroundTransparency = 1
scoreLabel.Font = MONO
scoreLabel.TextSize = 20
scoreLabel.TextColor3 = TEXT_COLOR
scoreLabel.TextXAlignment = Enum.TextXAlignment.Right
scoreLabel.RichText = true
scoreLabel.Parent = panel

local P1_HEX = toHex(TableView.sideColor(1))
local P2_HEX = toHex(TableView.sideColor(2))
local function scoreText(p1: number, p2: number): string
	return string.format('<font color="#%s">%d</font> - <font color="#%s">%d</font>', P1_HEX, p1, P2_HEX, p2)
end
scoreLabel.Text = scoreText(0, 0)

local function modeText(): string
	return "MODE: " .. input.getMode()
end

local function botText(): string
	return "BOT: " .. BotBrain.ROSTER[botIndex].name
end

local modeButton = makeButton("ModeButton", modeText(), 1)
local botButton = makeButton("BotButton", botText(), 2)
local resetButton = makeButton("ResetButton", "RESET", 3)

local speedLabel = Instance.new("TextLabel")
speedLabel.Name = "SpeedReadout"
speedLabel.LayoutOrder = 4
speedLabel.Size = UDim2.fromOffset(HUD_WIDTH, 22)
speedLabel.BackgroundTransparency = 1
speedLabel.Font = MONO
speedLabel.TextSize = 15
speedLabel.TextColor3 = Color3.fromRGB(0, 220, 255)
speedLabel.TextXAlignment = Enum.TextXAlignment.Right
speedLabel.Text = "SPD 00"
speedLabel.Parent = panel

-- Shown only once the match is over, directly below SPD.
local resultLabel = Instance.new("TextLabel")
resultLabel.Name = "ResultReadout"
resultLabel.LayoutOrder = 5
resultLabel.Size = UDim2.fromOffset(HUD_WIDTH, 22)
resultLabel.BackgroundTransparency = 1
resultLabel.Font = MONO
resultLabel.TextSize = 15
resultLabel.TextColor3 = TEXT_COLOR
resultLabel.TextXAlignment = Enum.TextXAlignment.Right
resultLabel.Text = ""
resultLabel.Visible = false
resultLabel.Parent = panel

local rematchButton = makeButton("RematchButton", "REMATCH", 6)
rematchButton.Visible = false

modeButton.Activated:Connect(function()
	input.setMode(if input.getMode() == "DIRECT" then "PAD" else "DIRECT")
	modeButton.Text = modeText()
end)

local function restartMatch()
	MatchRules.resetMatch(match)
end

-- Cycle the opponent: 1 CHASER -> ... -> 5 SHARK -> 1 CHASER, fresh match.
botButton.Activated:Connect(function()
	botIndex = botIndex % #BotBrain.ROSTER + 1
	BotBrain.setProfile(bot, BotBrain.ROSTER[botIndex])
	botButton.Text = botText()
	restartMatch()
end)

resetButton.Activated:Connect(restartMatch)
rematchButton.Activated:Connect(restartMatch)

gui.Parent = player:WaitForChild("PlayerGui")

local shownSpeed = -1
local shownP1, shownP2 = 0, 0
local shownOver = false
LocalRunner.start({
	match = match,
	input = input,
	bot = bot,
	view = view,
	camera = camera,
	onFrame = function(
		matchState: MatchRules.MatchState,
		simEvents: { TableSim.SimEvent },
		matchEvents: { MatchRules.MatchEvent }
	)
		audio.onEvents(simEvents, matchEvents)
		local speed = math.floor(TableSim.puckSpeed(matchState.sim) + 0.5)
		if speed ~= shownSpeed then
			shownSpeed = speed
			speedLabel.Text = string.format("SPD %02d", speed)
		end
		if matchState.p1Score ~= shownP1 or matchState.p2Score ~= shownP2 then
			shownP1, shownP2 = matchState.p1Score, matchState.p2Score
			scoreLabel.Text = scoreText(shownP1, shownP2)
		end
		local over = matchState.phase == "matchOver"
		if over ~= shownOver then
			shownOver = over
			resultLabel.Text = if matchState.winner == 1 then "WIN" else "LOSS"
			resultLabel.Visible = over
			rematchButton.Visible = over
		end
	end,
})
