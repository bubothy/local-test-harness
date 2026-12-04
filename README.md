# Local Test Harness

A single-file panel for poking at your own Roblox place while you test it. One paste into Delta gives you a window with character tuning, a part overlay and crosshair teleport. Unload puts everything back.

Built for debugging your own experiences. It changes your client's character and draws local geometry — no remotes, no server calls, nothing aimed at other players' games.

## Load

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/bubothy/local-test-harness/main/loader.lua"))()
```

Or paste [`loader.lua`](loader.lua). It downloads `harness.lua` and runs it; re-running it replaces the open panel instead of stacking a second one.

## What's in the panel

- **Character** — walk speed, jump height, infinite jump, noclip. Nothing is applied until you move a control. Values survive respawns and Unload restores the place's originals.
- **Geometry** — wireframe boxes around parts (capped at 600) to spot colliders, holes and unreachable ledges.
- **Movement** — teleport to the surface under the crosshair (500 stud ray) or to spawn.
- **Log** — what the harness and its modules reported this session.

Slider values are saved to `local_test_harness.settings.json` when the executor exposes `writefile` and `JSONEncode`. Toggles always start off, on purpose: a saved noclip shouldn't fire the moment you load.

Header controls: `−` collapses the panel to its title bar, `Unload` disconnects everything, destroys the GUI and restores character state. Dragging is clamped to the viewport, and the panel shrinks to fit narrow screens.

## Adding a module

Register before or after boot — the tab and controls are generated for you.

```lua
local Harness = getgenv().__LocalTestHarness

Harness:RegisterModule({
    id = "fps",
    name = "FPS",
    summary = "Frame counter you can size.",
    controls = {
        { type = "toggle", id = "on", label = "Show counter" },
        { type = "slider", id = "size", label = "Text size", min = 12, max = 48, step = 2, default = 18 },
        { type = "button", id = "reset", label = "Reset" },
    },
    onStart = function(ctx) end,
    onChange = function(controlId, value, ctx) end,
    onStop = function(ctx) end,
})
```

Inside a module: `ctx:get(id)`, `ctx:set(id, value)`, `ctx:connect(signal, handler)`, `ctx:log(...)`. Every callback runs under `pcall`, and every connection is dropped on unload.

## If nothing shows up

Run it while a playtest is loaded, not from the executor's home screen. The loader reports each stage — download, compile, startup, render — and draws the reason in a small panel when one fails, so a silent launch is a bug you can read. The same line goes to the executor console.

## Requirements

- `Instance` and `loadstring`, plus a writable GUI parent — `gethui()` is preferred, then CoreGui, then PlayerGui. The loader also needs `HttpGet`.
- `writefile` / `JSONEncode` are optional; without them settings simply don't persist.

## Verification

`luau-compile -O1` passes clean. The boot path, every control, tab switching, minimize, and unload are exercised against a mock Roblox API, not inside Roblox itself — layout and executor-specific behaviour (CoreGui access, file APIs) haven't been seen running.
