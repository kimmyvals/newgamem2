# Air Hockey (Roblox / Rojo)

## Architecture (3 layers)
1. `src/shared/Sim/` — pure Luau 2D sim (`TableConfig`, `TableSim`). ZERO Roblox globals
   (no `game`, `workspace`, `Instance`, `RunService`, `Vector3`, `CFrame`). Sibling string
   requires only (`require("./TableConfig")`) so it runs identically in Roblox and Lune.
2. `src/client/` — view/input/camera/runner that read and drive the sim (`TableView`,
   `TableCamera`, `TableInput`, `LocalRunner`, `init.client.luau`).
3. `src/server/` — future authority (match/table sim, DataStore, ELO). Placeholder for now.

## Coordinates (table-local XZ plane)
Table centered at (0, 0). `+X` right, `-Z` far end (side 2), `+Z` near end (side 1 / player).
Side 1 mallet: `z in [malletR, halfL - malletR]`; side 2 mirrors on `z <= -malletR`.
World = `tableCFrame:ToWorldSpace(...)`. `TableConfig` is the single source of sizes.

## Verify
`./scripts/check.sh` — `selene src`, `lune run tests/sim.luau`, `rojo build -o build.rbxl`.
Add a sim invariant test in `tests/sim.luau` for every physics change.

## Luau / Roblox rules
- `--!strict` at the top of every `.luau` file.
- Timing: `task.wait/spawn/defer/delay`, `RunService.PreRender` / `PostSimulation`.
  Never `wait()`, `spawn()`, `delay()`, `RenderStepped`, `Heartbeat`.
- Input/UI: `UserInputService` (`InputBegan/Changed/Ended`, `PreferredInput`); never
  `player:GetMouse()`. ScreenGuis: `ResetOnSpawn = false`,
  `ScreenInsets = Enum.ScreenInsets.CoreUISafeInsets`.
- Math/instances: `CFrame.lookAt`, `UDim2.fromScale/fromOffset`, `workspace:Raycast`,
  `Instance.new(className)` then set `.Parent` last. Never 2-arg `Instance.new`,
  `CFrame.new(pos, lookAt)`, `FindPartOnRay`.
- `Workspace.SignalBehavior = Deferred`: never assume a handler runs synchronously.
- Chat: `TextChatService` only (`TextChatCommands`, `TextChannel:DisplaySystemMessage`).

## Hard bans
- Roblox physics on gameplay objects: `LinearVelocity`, `AlignPosition`, `BodyVelocity`,
  `BodyPosition`, `Touched`, `SetNetworkOwner`. Table/puck/mallet Parts are
  `Anchored = true`, `CanCollide = false`; the sim owns all motion.
- Legacy chat: `Chat` service, `Player.Chatted`, `SetCore("ChatMakeSystemMessage")`.
- Unverified `rbxassetid://` strings (audio, images, meshes). Don't invent asset IDs.
