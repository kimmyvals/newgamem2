--!strict
-- Single source of truth for simulation and visual sizing.
-- Units are studs (table-local XZ plane). Pure data: no Roblox globals.

export type Config = {
	-- Table geometry
	width: number,
	length: number,
	surfaceY: number,
	railThickness: number,
	railHeight: number,
	goalWidth: number,

	-- Bodies
	puckRadius: number,
	puckHeight: number,
	malletRadius: number,
	malletHeight: number,
	malletHandleHeight: number,

	-- Speeds
	maxPuckSpeed: number,
	maxMalletSpeed: number,

	-- Restitution
	wallRestitution: number,
	malletCatchRestitution: number,
	malletStrikeRestitution: number,
	-- Mallet approach speed (above the 2 stud/s catch threshold) at which
	-- restitution reaches malletStrikeRestitution.
	strikeRampSpeed: number,

	-- Exponential surface drag coefficient (1/s): v *= exp(-surfaceDrag * dt)
	surfaceDrag: number,

	-- Integration
	substepDt: number,
	velocityWindowSec: number,

	-- Rail pinch: tangential slide speed bounds
	pinchMinSpeed: number,
	pinchMaxSpeed: number,

	-- Solo wall-rally mode (Session 1)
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

	puckRadius = 0.65,
	puckHeight = 0.25,
	malletRadius = 0.95,
	malletHeight = 0.45,
	malletHandleHeight = 0.7,

	maxPuckSpeed = 95,
	maxMalletSpeed = 78,

	wallRestitution = 0.88,
	malletCatchRestitution = 0.55,
	malletStrikeRestitution = 0.92,
	strikeRampSpeed = 14,

	surfaceDrag = 0.12,

	substepDt = 1 / 120,
	velocityWindowSec = 0.04,

	pinchMinSpeed = 4,
	pinchMaxSpeed = 38,

	wallRallyMode = true,
	stallSpeed = 1.5,
	stallSeconds = 1.5,
	serveSpeed = 14,
}

return table.freeze(config)
