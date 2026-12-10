--!strict
-- Single-touch + mouse collector producing TableSim.MalletInput.
--   DIRECT: mallet target = pointer projected onto the table plane.
--   PAD:    relative drag; 0.45 * ViewportSize.Y of drag spans half the table.

local GuiService = game:GetService("GuiService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

local TableConfig = require(ReplicatedStorage.Shared.Sim.TableConfig)
local TableSim = require(ReplicatedStorage.Shared.Sim.TableSim)

type Config = TableConfig.Config
type MalletInput = TableSim.MalletInput

export type Mode = "DIRECT" | "PAD"

export type TableInput = {
	getInput: () -> MalletInput?,
	getMode: () -> Mode,
	setMode: (mode: Mode) -> (),
	destroy: () -> (),
}

local PAD_VIEWPORT_FRACTION = 0.45

local TableInput = {}

function TableInput.new(tableCFrame: CFrame, config: Config?): TableInput
	local cfg: Config = config or TableConfig
	local mode: Mode = "DIRECT"

	local activeTouch: InputObject? = nil
	local lastTouchPos: Vector2? = nil
	local mouseDragging = false
	local lastMousePos: Vector2? = nil
	local mouseSeen = false

	local hasTarget = false
	local targetX, targetZ = 0, 0
	local padDX, padDZ = 0, 0

	local connections: { RBXScriptConnection } = {}

	-- InputObject positions exclude the top-bar inset; ViewportPointToRay
	-- expects full viewport coordinates.
	local function toViewport(position: Vector3): Vector2
		local inset = GuiService:GetGuiInset()
		return Vector2.new(position.X + inset.X, position.Y + inset.Y)
	end

	local function setDirectTarget(viewportPos: Vector2)
		local camera = workspace.CurrentCamera
		if camera == nil then
			return
		end
		local ray = camera:ViewportPointToRay(viewportPos.X, viewportPos.Y)
		local normal = tableCFrame.UpVector
		local denom = ray.Direction:Dot(normal)
		if math.abs(denom) < 1e-6 then
			return
		end
		local t = (tableCFrame.Position - ray.Origin):Dot(normal) / denom
		if t < 0 then
			return
		end
		local localPos = tableCFrame:PointToObjectSpace(ray.Origin + ray.Direction * t)
		targetX = localPos.X
		targetZ = localPos.Z
		hasTarget = true
	end

	local function addPadDelta(deltaPx: Vector2)
		local camera = workspace.CurrentCamera
		if camera == nil or camera.ViewportSize.Y < 1 then
			return
		end
		-- Uniform scale: screen right = +X, screen down (+Y) = +Z (toward player).
		local scale = (cfg.length * 0.5) / (PAD_VIEWPORT_FRACTION * camera.ViewportSize.Y)
		padDX += deltaPx.X * scale
		padDZ += deltaPx.Y * scale
	end

	local function clearTouch()
		activeTouch = nil
		lastTouchPos = nil
	end

	table.insert(
		connections,
		UserInputService.InputBegan:Connect(function(input: InputObject, gameProcessed: boolean)
			if gameProcessed then
				return
			end
			local inputType = input.UserInputType
			if inputType == Enum.UserInputType.Touch then
				if activeTouch == nil then
					activeTouch = input
					local pos = toViewport(input.Position)
					lastTouchPos = pos
					if mode == "DIRECT" then
						setDirectTarget(pos)
					end
				end
			elseif inputType == Enum.UserInputType.MouseButton1 then
				mouseDragging = true
				lastMousePos = toViewport(input.Position)
			end
		end)
	)

	table.insert(
		connections,
		UserInputService.InputChanged:Connect(function(input: InputObject)
			if activeTouch ~= nil and input == activeTouch then
				local pos = toViewport(input.Position)
				if mode == "DIRECT" then
					setDirectTarget(pos)
				elseif lastTouchPos then
					addPadDelta(pos - lastTouchPos)
				end
				lastTouchPos = pos
			elseif input.UserInputType == Enum.UserInputType.MouseMovement and activeTouch == nil then
				mouseSeen = true
				local pos = toViewport(input.Position)
				if mode == "PAD" and mouseDragging and lastMousePos then
					addPadDelta(pos - lastMousePos)
				end
				lastMousePos = pos
			end
		end)
	)

	table.insert(
		connections,
		UserInputService.InputEnded:Connect(function(input: InputObject)
			if activeTouch ~= nil and input == activeTouch then
				clearTouch()
			elseif input.UserInputType == Enum.UserInputType.MouseButton1 then
				mouseDragging = false
			end
		end)
	)

	table.insert(
		connections,
		UserInputService.TouchEnded:Connect(function(touch: InputObject)
			if activeTouch ~= nil and touch == activeTouch then
				clearTouch()
			end
		end)
	)

	table.insert(
		connections,
		UserInputService.WindowFocusReleased:Connect(function()
			clearTouch()
			mouseDragging = false
		end)
	)

	local function usesMouse(): boolean
		return activeTouch == nil
			and (mouseSeen or UserInputService.PreferredInput == Enum.PreferredInput.KeyboardAndMouse)
	end

	return {
		getInput = function(): MalletInput?
			if mode == "PAD" then
				local dx, dz = padDX, padDZ
				padDX, padDZ = 0, 0
				return { mode = "pad", deltaX = dx, deltaZ = dz }
			end
			if usesMouse() then
				-- GetMouseLocation is already in viewport coordinates.
				setDirectTarget(UserInputService:GetMouseLocation())
			end
			if hasTarget then
				return { mode = "direct", targetX = targetX, targetZ = targetZ }
			end
			return nil
		end,
		getMode = function(): Mode
			return mode
		end,
		setMode = function(newMode: Mode)
			mode = newMode
			padDX, padDZ = 0, 0
			local touch = activeTouch
			lastTouchPos = if touch then toViewport(touch.Position) else nil
		end,
		destroy = function()
			for _, connection in connections do
				connection:Disconnect()
			end
			table.clear(connections)
			clearTouch()
		end,
	}
end

return TableInput
