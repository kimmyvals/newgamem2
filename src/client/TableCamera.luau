--!strict
-- Tilted, low-FOV camera behind +Z looking toward -Z. Distance is solved from
-- ViewportSize and FieldOfView so the playing surface (+-halfW, +-halfL) fills
-- the screen on any aspect ratio. The goal pockets are deliberately NOT framed.
-- Margins are asymmetric: tight at the top, with extra room at the bottom so a
-- touch-DIRECT finger (ray lifted 0.045 * ViewportSize.Y) can still reach the
-- near goal line.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local TableConfig = require(ReplicatedStorage.Shared.Sim.TableConfig)

type Config = TableConfig.Config

export type TableCamera = {
	update: () -> (),
	destroy: () -> (),
}

local FIELD_OF_VIEW = 40
local PITCH = math.rad(56) -- downward tilt from horizontal
-- Fractions of the viewport left empty on each edge.
local MARGIN_TOP = 0.02
local MARGIN_BOTTOM = 0.06
local MARGIN_SIDE = 0.025
local SEARCH_ITERATIONS = 40
local CENTERING_PASSES = 12

local TableCamera = {}

local function solveLocalCFrame(viewport: Vector2, cfg: Config): CFrame
	local aspect = viewport.X / viewport.Y
	local tanV = math.tan(math.rad(FIELD_OF_VIEW) * 0.5)
	local tanH = tanV * aspect
	-- Allowed NDC window ([-1, 1] spans the viewport, so a fraction f is 2f).
	local limitX = 1 - MARGIN_SIDE * 2
	local minLimitY = -1 + MARGIN_BOTTOM * 2
	local maxLimitY = 1 - MARGIN_TOP * 2

	local forward = Vector3.new(0, -math.sin(PITCH), -math.cos(PITCH))
	local right = Vector3.new(1, 0, 0)
	local up = right:Cross(forward)

	local halfW = cfg.width * 0.5
	local halfL = cfg.length * 0.5
	local points: { Vector3 } = {}
	for _, sx in { -1, 1 } do
		for _, sz in { -1, 1 } do
			table.insert(points, Vector3.new(sx * halfW, 0, sz * halfL))
		end
	end

	-- Returns (fits, minNdcY, maxNdcY)
	local function evaluate(target: Vector3, distance: number): (boolean, number, number)
		local eye = target - forward * distance
		local fits = true
		local minY, maxY = math.huge, -math.huge
		for _, point in points do
			local rel = point - eye
			local depth = rel:Dot(forward)
			if depth <= 0.1 then
				return false, -1, 1
			end
			local ndcX = rel:Dot(right) / (depth * tanH)
			local ndcY = rel:Dot(up) / (depth * tanV)
			minY = math.min(minY, ndcY)
			maxY = math.max(maxY, ndcY)
			if math.abs(ndcX) > limitX or ndcY < minLimitY or ndcY > maxLimitY then
				fits = false
			end
		end
		return fits, minY, maxY
	end

	local function solveDistance(target: Vector3): number
		local lo, hi = 1, 2000
		for _ = 1, SEARCH_ITERATIONS do
			local mid = (lo + hi) * 0.5
			if evaluate(target, mid) then
				hi = mid
			else
				lo = mid
			end
		end
		return hi
	end

	-- Re-aim along the table so the surface is centered inside the (asymmetric)
	-- vertical window, which leaves the larger margin at the bottom.
	local windowCenterY = (minLimitY + maxLimitY) * 0.5
	local targetZ = 0
	local distance = solveDistance(Vector3.zero)
	for _ = 1, CENTERING_PASSES do
		local _, minY, maxY = evaluate(Vector3.new(0, 0, targetZ), distance)
		targetZ -= ((minY + maxY) * 0.5 - windowCenterY) * halfL * 0.5
		distance = solveDistance(Vector3.new(0, 0, targetZ))
	end

	local target = Vector3.new(0, 0, targetZ)
	return CFrame.lookAt(target - forward * distance, target)
end

function TableCamera.new(tableCFrame: CFrame, config: Config?): TableCamera
	local cfg: Config = config or TableConfig
	local cameraConnections: { RBXScriptConnection } = {}
	local currentCamera: Camera? = nil
	local cameraCFrame = tableCFrame

	local function disconnectCamera()
		for _, connection in cameraConnections do
			connection:Disconnect()
		end
		table.clear(cameraConnections)
	end

	local function reframe()
		local camera = currentCamera
		if camera == nil then
			return
		end
		local viewport = camera.ViewportSize
		if viewport.X < 1 or viewport.Y < 1 then
			return
		end
		cameraCFrame = tableCFrame:ToWorldSpace(solveLocalCFrame(viewport, cfg))
		camera.CFrame = cameraCFrame
	end

	local function bind(camera: Camera?)
		disconnectCamera()
		currentCamera = camera
		if camera == nil then
			return
		end
		camera.CameraType = Enum.CameraType.Scriptable
		camera.FieldOfView = FIELD_OF_VIEW
		-- CameraModule may try to reclaim the camera on join; re-enforce.
		table.insert(
			cameraConnections,
			camera:GetPropertyChangedSignal("CameraType"):Connect(function()
				if camera.CameraType ~= Enum.CameraType.Scriptable then
					camera.CameraType = Enum.CameraType.Scriptable
				end
			end)
		)
		table.insert(
			cameraConnections,
			camera:GetPropertyChangedSignal("FieldOfView"):Connect(function()
				if camera.FieldOfView ~= FIELD_OF_VIEW then
					camera.FieldOfView = FIELD_OF_VIEW
				end
			end)
		)
		table.insert(cameraConnections, camera:GetPropertyChangedSignal("ViewportSize"):Connect(reframe))
		reframe()
	end

	local currentCameraConnection = workspace:GetPropertyChangedSignal("CurrentCamera"):Connect(function()
		bind(workspace.CurrentCamera)
	end)
	bind(workspace.CurrentCamera)

	return {
		update = function()
			local camera = currentCamera
			if camera then
				camera.CFrame = cameraCFrame
			end
		end,
		destroy = function()
			currentCameraConnection:Disconnect()
			disconnectCamera()
		end,
	}
end

return TableCamera
