--!strict
-- Tilted, low-FOV camera behind +Z looking toward -Z. Distance is solved from
-- ViewportSize and FieldOfView so all table corners stay framed with a ~6%
-- margin on any aspect ratio.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local TableConfig = require(ReplicatedStorage.Shared.Sim.TableConfig)

type Config = TableConfig.Config

export type TableCamera = {
	update: () -> (),
	destroy: () -> (),
}

local FIELD_OF_VIEW = 40
local PITCH = math.rad(56) -- downward tilt from horizontal
local MARGIN = 0.06 -- fraction of viewport on each edge
local SEARCH_ITERATIONS = 40
local CENTERING_PASSES = 6
local POCKET_WALL = 0.3 -- matches TableView's pocket wall thickness

local TableCamera = {}

local function solveLocalCFrame(viewport: Vector2, cfg: Config): CFrame
	local aspect = viewport.X / viewport.Y
	local tanV = math.tan(math.rad(FIELD_OF_VIEW) * 0.5)
	local tanH = tanV * aspect
	local limit = 1 - MARGIN * 2

	local forward = Vector3.new(0, -math.sin(PITCH), -math.cos(PITCH))
	local right = Vector3.new(1, 0, 0)
	local up = right:Cross(forward)

	local outerW = cfg.width * 0.5 + cfg.railThickness
	local outerL = cfg.length * 0.5 + cfg.railThickness
	local points: { Vector3 } = {}
	for _, sx in { -1, 1 } do
		for _, sz in { -1, 1 } do
			table.insert(points, Vector3.new(sx * outerW, 0, sz * outerL))
			table.insert(points, Vector3.new(sx * outerW, cfg.railHeight, sz * outerL))
			-- Shallow goal pockets poke slightly past the end rails.
			local pocketX = sx * (cfg.goalWidth * 0.5 + POCKET_WALL)
			local pocketZ = sz * (cfg.length * 0.5 + cfg.goalPocketDepth + POCKET_WALL)
			table.insert(points, Vector3.new(pocketX, 0, pocketZ))
			table.insert(points, Vector3.new(pocketX, cfg.railHeight * 0.6, pocketZ))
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
			if math.abs(ndcX) > limit or math.abs(ndcY) > limit then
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

	-- Re-aim along the table so the framed content is vertically centered.
	local targetZ = 0
	local distance = solveDistance(Vector3.zero)
	for _ = 1, CENTERING_PASSES do
		local _, minY, maxY = evaluate(Vector3.new(0, 0, targetZ), distance)
		targetZ -= (minY + maxY) * 0.5 * outerL * 0.5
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
