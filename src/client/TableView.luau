--!strict
-- Greybox table visuals built procedurally from TableConfig.
-- All Parts: Anchored, CanCollide = false, SmoothPlastic. Sim (x, z) maps to
-- world through tableCFrame:ToWorldSpace(...).

local Lighting = game:GetService("Lighting")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local TableConfig = require(ReplicatedStorage.Shared.Sim.TableConfig)

type Config = TableConfig.Config

export type TableView = {
	model: Model,
	tableCFrame: CFrame,
	setPuck: (x: number, z: number) -> (),
	setMallet: (side: number, x: number, z: number) -> (),
	flush: () -> (),
	destroy: () -> (),
}

local COLORS = {
	floor = Color3.fromRGB(34, 38, 46),
	body = Color3.fromRGB(44, 48, 56),
	surface = Color3.fromRGB(24, 28, 34),
	line = Color3.fromRGB(235, 240, 245),
	goalMarker = Color3.fromRGB(255, 176, 46),
	goalMouth = Color3.fromRGB(14, 16, 20),
	rail = Color3.fromRGB(128, 134, 142),
	puck = Color3.fromRGB(0, 220, 255),
	mallet1 = Color3.fromRGB(235, 40, 50),
	mallet1Handle = Color3.fromRGB(170, 24, 32),
	mallet2 = Color3.fromRGB(60, 120, 255),
	mallet2Handle = Color3.fromRGB(34, 74, 180),
}

local LINE_WIDTH = 0.14
local LINE_HEIGHT = 0.02
local LINE_Y = 0.015
local VERTICAL_CYLINDER = CFrame.Angles(0, 0, math.pi * 0.5)

local TableView = {}

local function makePart(
	name: string,
	size: Vector3,
	cframe: CFrame,
	color: Color3,
	parent: Instance,
	shape: Enum.PartType?,
	castShadow: boolean?
): Part
	local part = Instance.new("Part")
	part.Name = name
	part.Anchored = true
	part.CanCollide = false
	part.CanTouch = false
	part.CanQuery = false
	part.CastShadow = castShadow == true
	part.Material = Enum.Material.SmoothPlastic
	part.TopSurface = Enum.SurfaceType.Smooth
	part.BottomSurface = Enum.SurfaceType.Smooth
	if shape then
		part.Shape = shape
	end
	part.Size = size
	part.CFrame = cframe
	part.Color = color
	part.Parent = parent
	return part
end

local function addSegment(parent: Instance, tableCFrame: CFrame, ax: number, az: number, bx: number, bz: number, name: string)
	local a = Vector3.new(ax, LINE_Y, az)
	local b = Vector3.new(bx, LINE_Y, bz)
	local mid = (a + b) * 0.5
	local length = (b - a).Magnitude
	local localCFrame = CFrame.lookAt(mid, b)
	makePart(
		name,
		Vector3.new(LINE_WIDTH, LINE_HEIGHT, length + LINE_WIDTH * 0.5),
		tableCFrame:ToWorldSpace(localCFrame),
		COLORS.line,
		parent
	)
end

local function addArc(
	parent: Instance,
	tableCFrame: CFrame,
	cx: number,
	cz: number,
	radius: number,
	fromAngle: number,
	toAngle: number,
	segments: number,
	name: string
)
	for i = 1, segments do
		local a0 = fromAngle + (toAngle - fromAngle) * (i - 1) / segments
		local a1 = fromAngle + (toAngle - fromAngle) * i / segments
		addSegment(
			parent,
			tableCFrame,
			cx + math.cos(a0) * radius,
			cz + math.sin(a0) * radius,
			cx + math.cos(a1) * radius,
			cz + math.sin(a1) * radius,
			name
		)
	end
end

-- Clean neutral lighting: no washed-out bloom, no pitch-black shadows.
function TableView.applyLighting()
	Lighting.Ambient = Color3.fromRGB(88, 90, 98)
	Lighting.OutdoorAmbient = Color3.fromRGB(128, 128, 134)
	Lighting.Brightness = 2.2
	Lighting.ClockTime = 13.5
	Lighting.ExposureCompensation = 0
	Lighting.EnvironmentDiffuseScale = 0.6
	Lighting.EnvironmentSpecularScale = 0.4
	Lighting.ShadowSoftness = 0.35
	for _, child in Lighting:GetChildren() do
		if child:IsA("BloomEffect") or child:IsA("SunRaysEffect") or child:IsA("BlurEffect") then
			child.Enabled = false
		end
	end
end

function TableView.new(tableCFrame: CFrame, config: Config?): TableView
	local cfg: Config = config or TableConfig
	local halfW = cfg.width * 0.5
	local halfL = cfg.length * 0.5
	local rail = cfg.railThickness
	local railH = cfg.railHeight

	local model = Instance.new("Model")
	model.Name = "AirHockeyTable"

	local function at(x: number, y: number, z: number): CFrame
		return tableCFrame:ToWorldSpace(CFrame.new(x, y, z))
	end

	-- Floor, body, playing surface
	makePart("Floor", Vector3.new(240, 1, 240), at(0, -cfg.surfaceY - 0.5, 0), COLORS.floor, model)
	makePart(
		"Body",
		Vector3.new(cfg.width + rail * 2, 2.5, cfg.length + rail * 2),
		at(0, -1.75, 0),
		COLORS.body,
		model,
		nil,
		true
	)
	makePart("Surface", Vector3.new(cfg.width, 1, cfg.length), at(0, -0.5, 0), COLORS.surface, model)

	-- Rails: full side rails, end rails split around the goal slot.
	for _, sign in { -1, 1 } do
		makePart(
			"SideRail",
			Vector3.new(rail, railH, cfg.length + rail * 2),
			at(sign * (halfW + rail * 0.5), railH * 0.5, 0),
			COLORS.rail,
			model,
			nil,
			true
		)
	end
	local endSegmentWidth = (cfg.width - cfg.goalWidth) * 0.5 + rail
	for _, zSign in { -1, 1 } do
		local railZ = zSign * (halfL + rail * 0.5)
		for _, xSign in { -1, 1 } do
			makePart(
				"EndRail",
				Vector3.new(endSegmentWidth, railH, rail),
				at(xSign * (cfg.goalWidth * 0.5 + endSegmentWidth * 0.5), railH * 0.5, railZ),
				COLORS.rail,
				model,
				nil,
				true
			)
		end
		makePart(
			"GoalMouth",
			Vector3.new(cfg.goalWidth, railH * 0.5, rail),
			at(0, railH * 0.25, railZ),
			COLORS.goalMouth,
			model
		)
		-- Goal-slot floor marker
		makePart(
			"GoalMarker",
			Vector3.new(cfg.goalWidth, LINE_HEIGHT, 0.45),
			at(0, LINE_Y, zSign * (halfL - 0.225)),
			COLORS.goalMarker,
			model
		)
	end

	-- Markings: center line, center circle, goal creases.
	makePart("CenterLine", Vector3.new(cfg.width, LINE_HEIGHT, LINE_WIDTH), at(0, LINE_Y, 0), COLORS.line, model)
	addArc(model, tableCFrame, 0, 0, 2.2, 0, math.pi * 2, 28, "CenterCircle")
	local creaseRadius = cfg.goalWidth * 0.55
	addArc(model, tableCFrame, 0, halfL, creaseRadius, math.pi, math.pi * 2, 14, "Crease")
	addArc(model, tableCFrame, 0, -halfL, creaseRadius, 0, math.pi, 14, "Crease")

	-- Dynamic bodies
	local puckY = cfg.puckHeight * 0.5 + 0.01
	local puck = makePart(
		"Puck",
		Vector3.new(cfg.puckHeight, cfg.puckRadius * 2, cfg.puckRadius * 2),
		at(0, puckY, 0) * VERTICAL_CYLINDER,
		COLORS.puck,
		model,
		Enum.PartType.Cylinder,
		true
	)

	local baseY = cfg.malletHeight * 0.5 + 0.01
	local handleY = cfg.malletHeight + cfg.malletHandleHeight * 0.5
	local handleDiameter = cfg.malletRadius * 0.9

	local movingParts: { BasePart } = { puck }
	local movingCFrames: { CFrame } = { puck.CFrame }
	local malletSlots: { [number]: number } = {}

	local function addMallet(side: number, color: Color3, handleColor: Color3)
		local base = makePart(
			"Mallet" .. side,
			Vector3.new(cfg.malletHeight, cfg.malletRadius * 2, cfg.malletRadius * 2),
			at(0, baseY, 0) * VERTICAL_CYLINDER,
			color,
			model,
			Enum.PartType.Cylinder,
			true
		)
		local handle = makePart(
			"MalletHandle" .. side,
			Vector3.new(cfg.malletHandleHeight, handleDiameter, handleDiameter),
			at(0, handleY, 0) * VERTICAL_CYLINDER,
			handleColor,
			model,
			Enum.PartType.Cylinder,
			true
		)
		table.insert(movingParts, base)
		table.insert(movingCFrames, base.CFrame)
		malletSlots[side] = #movingParts
		table.insert(movingParts, handle)
		table.insert(movingCFrames, handle.CFrame)
	end

	addMallet(1, COLORS.mallet1, COLORS.mallet1Handle)
	if not cfg.wallRallyMode then
		addMallet(2, COLORS.mallet2, COLORS.mallet2Handle)
	end

	model.Parent = workspace

	local view: TableView = {
		model = model,
		tableCFrame = tableCFrame,
		setPuck = function(x: number, z: number)
			movingCFrames[1] = at(x, puckY, z) * VERTICAL_CYLINDER
		end,
		setMallet = function(side: number, x: number, z: number)
			local slot = malletSlots[side]
			if slot then
				movingCFrames[slot] = at(x, baseY, z) * VERTICAL_CYLINDER
				movingCFrames[slot + 1] = at(x, handleY, z) * VERTICAL_CYLINDER
			end
		end,
		flush = function()
			workspace:BulkMoveTo(movingParts, movingCFrames, Enum.BulkMoveMode.FireCFrameChanged)
		end,
		destroy = function()
			model:Destroy()
		end,
	}
	return view
end

return TableView
