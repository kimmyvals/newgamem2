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
	-- Free-positioning tracking speed (kinematic follow of the input target).
	maxMalletMoveSpeed: number,
	-- Caps only the rolling mallet velocity fed into puck impact impulses.
	maxMalletStrikeSpeed: number,

	-- Restitution / transfer
	wallRestitution: number,
	pocketRestitution: number,
	-- Single linear hard-plastic restitution for every mallet impact.
	malletRestitution: number,
	malletTangentialTransfer: number,

	-- Exponential surface drag coefficient (1/s): v *= exp(-surfaceDrag * dt)
	surfaceDrag: number,

	-- Integration
	substepDt: number,
	velocityWindowSec: number,
	-- After a mallet hit banks forward off a flat side rail, that mallet's
	-- follow-through cannot re-trap the puck for this long.
	railGraceSec: number,

	-- Hard-blocker pinch: bounded tangential puck slide along a wall
	pinchMinSpeed: number,
	pinchMaxSpeed: number,

	-- Solo wall-rally mode (Session 1; kept as a test flag)
	wallRallyMode: boolean,
	stallSpeed: number,
	stallSeconds: number,
	serveSpeed: number,
}

local config: Config = {
	width = 16,
	length = 28,
	surfaceY = 4,
	railThickness = 0.8,
	railHeight = 0.7,
	goalWidth = 6.2,
	cornerChamfer = 2.0, -- 45° corner cut, measured along each rail
	goalPocketDepth = 1.6, -- recessed pocket behind each goal line

	puckRadius = 0.78,
	puckHeight = 0.25,
	malletRadius = 1.05,
	malletHeight = 0.45,
	malletHandleHeight = 0.7,

	maxPuckSpeed = 66, -- hardest real-table slap shots
	maxMalletMoveSpeed = 76, -- snappy finger/cursor tracking without overshooting slow pucks
	maxMalletStrikeSpeed = 42, -- full-arm swing: the most a mallet can transfer into the puck

	wallRestitution = 0.88, -- lively rails so bank shots hold speed
	pocketRestitution = 0.15, -- goal pocket back wall swallows the puck
	-- vnOut = vMallet + e * (vMallet - vPuck): a still block returns a 50 shot at
	-- ~32, a retreating mallet traps it, 15/28/42 swings leave at ~25/~46/cap.
	malletRestitution = 0.64,
	malletTangentialTransfer = 0.14, -- subtle diagonal cut-shot transfer

	surfaceDrag = 0.18, -- crisp glide without runaway chains

	substepDt = 1 / 120,
	velocityWindowSec = 0.020, -- exactly 2 substeps = one 60Hz frame: no 60-in-120Hz sawtooth
	railGraceSec = 0.045,

	pinchMinSpeed = 3,
	pinchMaxSpeed = 18,

	wallRallyMode = false,
	stallSpeed = 1.5,
	stallSeconds = 1.5,
	serveSpeed = 14,
}

return table.freeze(config)
