# Air Hockey (Roblox / Rojo)

## Architecture (3 layers)
1. `src/shared/Sim/` — pure Luau, ZERO Roblox globals (no `game`, `workspace`, `Instance`,
   `RunService`, `Vector3`, `CFrame`) and no `math.random`. Sibling string requires only
   (`require("./TableConfig")`) so it runs identically in Roblox and Lune.
   - `TableConfig`: every size/tuning constant. `TableSim`: physics only (walls, 45° chamfers,
     goalposts, open goals + pockets, swept mallet impacts, hard-blocker pinch, rail grace). Mallets
     track input at `maxMalletMoveSpeed` (76); only the one-frame rolling strike velocity fed into
     puck impacts is clamped to `maxMalletStrikeSpeed` (42), with one linear `malletRestitution`.
     Residual mallet-puck overlap moves only the mallet (path backoff, then push-out); a substep
     where that pushback moved it sets `mallet.blocked`. Rail grace opens only off a flat side rail
     with the puck heading forward for the striker, and never ghosts a puck coming back at them.
   - `MatchRules`: first-to-7 phases (`kickoff`/`playing`/`goalPause` 0.65s/`matchOver`), serves,
     score; `step(match, p1, p2, dt) -> (simEvents, matchEvents)`.
   - `BotBrain`: deterministic bot (seeded LCG). `BotProfile` is pure data; `ROSTER` = 5-bot ladder
     `1 CHASER`..`5 SHARK` (`getProfile`, `setProfile`, `bankWallZ` exact 1-rail math);
     `computeInput(bot, sim, match, side, dt)` plays either side. Bot hands have inertia
     (`accel`, braking on arrival) and SHARK misreads fast banks smoothly (`bankReadSoftSpeed`..`Max`).
2. `src/client/` — view/input/camera/runner that read and drive the sim (`TableView`,
   `TableCamera`, `TableInput`, `LocalRunner` = player vs `BotBrain` via `MatchRules`,
   `TableAudio` = event-driven sounds, every `SOUND_SLOTS` id `""` (silent) until real ids are pasted,
   `init.client.luau` = barebones right-margin HUD + `BOT:` cycle). Snap interpolation on `sim.teleportCount`;
   PAD input and the runner re-anchor on the mallet while `blocked` (no deadzone behind a held puck).
3. `src/server/` — future authority (match/table sim, DataStore, ELO). Placeholder for now.

## Coordinates (table-local XZ plane)
Table centered at (0, 0). `+X` right, `-Z` far end (side 2), `+Z` near end (side 1 / player).
Side 1 mallet: `z in [malletR, halfL - malletR]`; side 2 mirrors on `z <= -malletR`.
Corners: `|x| + |z| <= halfW + halfL - cornerChamfer - r*sqrt(2)`. Side 1 scores into `-Z`.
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
