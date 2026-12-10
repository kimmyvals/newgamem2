--!strict
-- Single source of truth for simulation and visual sizing.
-- Units are studs (table-local XZ plane), seconds, studs/s. Pure data: no Roblox globals.

export type Config = {
	-- Table geometry
	width: number,
	length: number,
	surfaceY: number,
	railThickness: number,
	railHeight: number,
	goalWidth: number,
	cornerChamfer: number,
	goalPocketDepth: number,

	-- Bodies
	puckRadius: number,
	puckHeight: number,
	malletRadius: number,
	malletHeight: number,
	malletHandleHeight: number,

	-- Speeds
	maxPuckSpeed: number,
	maxMalletSpeed: number,

	-- Restitution / transfer
	wallRestitution: number,
	pocketRestitution: number,
	malletBlockRestitution: number,
	malletDriveRestitution: number,
	blockApproachSpeed: number,
	driveRampSpeed: number,
	malletTangentialTransfer: number,

	-- Exponential surface drag coefficient (1/s): v *= exp(-surfaceDrag * dt)
	surfaceDrag: number,

	-- Integration
	substepDt: number,
	velocityWindowSec: number,

	-- Hard-blocker pinch: bounded tangential puck slide along a wall
	pinchMinSpeed: number,
	pinchMaxSpeed: number,

	-- Goal shockwave (TableSim.applyShockwave)
	shockwaveDuration: number,
	shockwaveStrength: number,
	shockwaveSoftening: number,
	shockwaveMinSpeed: number,
	shockwaveMaxSpeed: number,
	shockwaveDamping: number,

	-- Solo wall-rally mode (Session 1; kept as a test flag)
	wallRallyMode: boolean,
	stallSpeed: number,
	stallSeconds: number,
	serveSpeed: number,
}

local config: Config = {
	width = 16,
	length = 32,
	surfaceY = 4,
	railThickness = 0.8,
	railHeight = 0.7,
	goalWidth = 5.2,
	cornerChamfer = 1.8, -- 45° corner cut, measured along each rail
	goalPocketDepth = 1.6, -- recessed pocket behind each goal line

	puckRadius = 0.65,
	puckHeight = 0.25,
	malletRadius = 0.95,
	malletHeight = 0.45,
	malletHandleHeight = 0.7,

	maxPuckSpeed = 62, -- hardest real-table slap shots
	maxMalletSpeed = 52, -- full-arm swing

	wallRestitution = 0.88, -- lively rails so bank shots hold speed
	pocketRestitution = 0.15, -- goal pocket back wall swallows the puck
	malletBlockRestitution = 0.38, -- still/retreating mallet absorbs fast shots
	malletDriveRestitution = 0.5, -- active forward swing; no speed doubling on follow-through
	blockApproachSpeed = 1.5, -- mallet normal speed at/below which block restitution applies
	driveRampSpeed = 10, -- extra approach speed over which restitution blends to drive
	malletTangentialTransfer = 0.14, -- subtle diagonal cut-shot transfer

	surfaceDrag = 0.18, -- crisp glide without runaway chains

	substepDt = 1 / 120,
	velocityWindowSec = 0.04,

	pinchMinSpeed = 3,
	pinchMaxSpeed = 18,

	shockwaveDuration = 0.85, -- mallet input override after a goal
	shockwaveStrength = 260, -- knockback speed = strength / (distance + softening)
	shockwaveSoftening = 2,
	shockwaveMinSpeed = 12,
	shockwaveMaxSpeed = 60,
	shockwaveDamping = 4, -- exponential damping (1/s) of knockback velocity

	wallRallyMode = false,
	stallSpeed = 1.5,
	stallSeconds = 1.5,
	serveSpeed = 14,
}

return table.freeze(config)
