--!strict
-- Client entry: Session 1 solo wall-rally prototype.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local StarterGui = game:GetService("StarterGui")

local TableConfig = require(ReplicatedStorage.Shared.Sim.TableConfig)
local TableSim = require(ReplicatedStorage.Shared.Sim.TableSim)
local LocalRunner = require(script.LocalRunner)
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
local state = TableSim.createState(TableConfig)
local view = TableView.new(tableCFrame, TableConfig)
local camera = TableCamera.new(tableCFrame, TableConfig)
local input = TableInput.new(tableCFrame, TableConfig)

-- Minimal top-right dev HUD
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

local function modeText(): string
	return "MODE: " .. input.getMode()
end

local modeButton = makeButton("ModeButton", modeText(), 1)
local resetButton = makeButton("ResetButton", "RESET", 2)

local speedLabel = Instance.new("TextLabel")
speedLabel.Name = "SpeedReadout"
speedLabel.LayoutOrder = 3
speedLabel.Size = UDim2.fromOffset(HUD_WIDTH, 22)
speedLabel.BackgroundTransparency = 1
speedLabel.Font = MONO
speedLabel.TextSize = 15
speedLabel.TextColor3 = Color3.fromRGB(0, 220, 255)
speedLabel.TextXAlignment = Enum.TextXAlignment.Right
speedLabel.Text = "SPD 00"
speedLabel.Parent = panel

modeButton.Activated:Connect(function()
	input.setMode(if input.getMode() == "DIRECT" then "PAD" else "DIRECT")
	modeButton.Text = modeText()
end)

resetButton.Activated:Connect(function()
	TableSim.resetPuck(state)
end)

gui.Parent = player:WaitForChild("PlayerGui")

local shownSpeed = -1
LocalRunner.start({
	state = state,
	input = input,
	view = view,
	camera = camera,
	onFrame = function(simState: TableSim.SimState)
		local speed = math.floor(TableSim.puckSpeed(simState) + 0.5)
		if speed ~= shownSpeed then
			shownSpeed = speed
			speedLabel.Text = string.format("SPD %02d", speed)
		end
	end,
})
