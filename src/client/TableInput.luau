--!strict
-- Single-touch + mouse collector producing TableSim.MalletInput.
--   DIRECT: mallet target = pointer projected onto the table plane. Touch only:
--           the ray is cast TOUCH_LIFT_FRACTION * ViewportSize.Y above the
--           finger so the mallet stays visible; the mouse is exact.
--   PAD:    relative drag into a persistent, clamped table target (never a
--           per-frame delta, so fast swipes can't drop distance). The drag is
--           scaled by the live camera projection of the player's half of the
--           table, so N px of drag moves the mallet N px on screen, exactly
--           like DIRECT, at any aspect ratio.

local GuiService = game:GetService("GuiService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

local TableConfig = require(ReplicatedStorage.Shared.Sim.TableConfig)
local TableSim = require(ReplicatedStorage.Shared.Sim.TableSim)

type Config = TableConfig.Config
type MalletInput = TableSim.MalletInput
type SimState = TableSim.SimState

export type Mode = "DIRECT" | "PAD"

export type TableInput = {
	getInput: () -> MalletInput?,
	getMode: () -> Mode,
	setMode: (mode: Mode) -> (),
	destroy: () -> (),
}

local TOUCH_LIFT_FRACTION = 0.045 -- constant upward ray offset for touch DIRECT
local PLAYER_SIDE = 1

local TableInput = {}

-- `sim` is read (never written) for the player mallet's position and teleportCount.
function TableInput.new(tableCFrame: CFrame, config: Config?, sim: SimState): TableInput
	local cfg: Config = config or TableConfig
	local mode: Mode = "DIRECT"

	local activeTouch: InputObject? = nil
	local lastTouchPos: Vector2? = nil
	local mouseDragging = false
	local lastMousePos: Vector2? = nil
	local mouseSeen = false

	local hasTarget = false
	local targetX, targetZ = 0, 0

	-- Persistent PAD target in table-local studs, always inside the player's bounds.
	local padTargetX, padTargetZ = 0, 0
	local seenTeleport = sim.teleportCount

	local function syncPadToMallet()
		local mallet = sim.mallets[PLAYER_SIDE]
		padTargetX, padTargetZ = mallet.x, mallet.z
		seenTeleport = sim.teleportCount
	end
	syncPadToMallet()

	local connections: { RBXScriptConnection } = {}

	-- InputObject positions exclude the top-bar inset; ViewportPointToRay
	-- expects full viewport coordinates.
	local function toViewport(position: Vector3): Vector2
		local inset = GuiService:GetGuiInset()
		return Vector2.new(position.X + inset.X, position.Y + inset.Y)
	end

	local function setDirectTarget(viewportPos: Vector2, isTouch: boolean)
		local camera = workspace.CurrentCamera
		if camera == nil then
			return
		end
		local y = viewportPos.Y
		if isTouch then
			y -= TOUCH_LIFT_FRACTION * camera.ViewportSize.Y
		end
		local ray = camera:ViewportPointToRay(viewportPos.X, y)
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
		if camera == nil then
			return
		end
		-- Screen px per table stud on the player's half (side 1, z >= 0):
		-- horizontally across the table at mid-half, vertically from the
		-- center line to the player's goal line. Screen right = +X, screen
		-- down (+Y) = +Z (toward player).
		local halfW = cfg.width * 0.5
		local halfL = cfg.length * 0.5
		local pLeft = camera:WorldToViewportPoint(tableCFrame:PointToWorldSpace(Vector3.new(-halfW, 0, halfL * 0.5)))
		local pRight = camera:WorldToViewportPoint(tableCFrame:PointToWorldSpace(Vector3.new(halfW, 0, halfL * 0.5)))
		local pMid = camera:WorldToViewportPoint(tableCFrame:PointToWorldSpace(Vector3.new(0, 0, 0)))
		local pNear = camera:WorldToViewportPoint(tableCFrame:PointToWorldSpace(Vector3.new(0, 0, halfL)))
		local pxPerStudX = math.abs(pRight.X - pLeft.X) / cfg.width
		local pxPerStudZ = math.abs(pNear.Y - pMid.Y) / halfL
		if pxPerStudX >= 1 and pxPerStudZ >= 1 then
			padTargetX, padTargetZ = TableSim.clampMalletTarget(
				sim,
				PLAYER_SIDE,
				padTargetX + deltaPx.X / pxPerStudX,
				padTargetZ + deltaPx.Y / pxPerStudZ
			)
		end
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
					syncPadToMallet()
					if mode == "DIRECT" then
						setDirectTarget(pos, true)
					end
				end
			elseif inputType == Enum.UserInputType.MouseButton1 then
				mouseDragging = true
				lastMousePos = toViewport(input.Position)
				syncPadToMallet()
			end
		end)
	)

	table.insert(
		connections,
		UserInputService.InputChanged:Connect(function(input: InputObject)
			if activeTouch ~= nil and input == activeTouch then
				local pos = toViewport(input.Position)
				if mode == "DIRECT" then
					setDirectTarget(pos, true)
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
			if sim.teleportCount ~= seenTeleport then
				-- Serve/rematch snapped the mallets: don't drag the old target along,
				-- and drop a stale DIRECT tap so the mallet isn't pulled back to it.
				syncPadToMallet()
				if activeTouch == nil then
					hasTarget = false
				end
			end
			if mode == "PAD" then
				return { mode = "direct", targetX = padTargetX, targetZ = padTargetZ }
			end
			if usesMouse() then
				-- GetMouseLocation is already in viewport coordinates; the mouse is exact.
				setDirectTarget(UserInputService:GetMouseLocation(), false)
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
			syncPadToMallet()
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
