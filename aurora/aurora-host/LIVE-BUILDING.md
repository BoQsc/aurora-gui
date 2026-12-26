# Live scene building

This is the tight loop for building a scene with an assistant while the host
window stays open.

## The single executable

Copy `aurora-host.exe` anywhere and run:

```text
aurora-host.exe --dev
```

Run this in a writable folder. The host opens `aurora-scene.json` and creates
it from the embedded [scratchpad](../aurora-host-core/assets/starter.scene.json)
if missing. To work on another scene use `aurora-host.exe --dev my.scene.json`.

If the file already contains a syntax or component error, the editor opens
with the original text, an error and a paused preview. The first valid
apply starts the preview in the same window.

Try renaming the preview page with Enter. Edit a color or a caption in
**Source**, or use **Styles** to edit tokens. The preview sits beside the
editor when the window has room. On narrow windows the panel floats over
the scene. **Hide** gives the preview the full width.

- **Live** watches disk saves and applies panel edits after a 250 ms pause.
  Turn it off to pause both. **Reload** applies and saves the panel text.
- **Save** validates and writes the source without forcing an apply.
  **Save As** switches to a new path. **New** creates a fresh scratchpad
  at an unused path. Changing projects clears the previous project's drafts.
- **Browse** fills the path field. **Open** loads the file without writing
  to it and discards any pending panel edits. If disk and editor both
  change, use **Save As** to keep your draft or **Open** to accept disk.
- Parsing, action checks and component preparation precede live publication.
  Invalid edits stay visible for correction while the previous view runs.
  A same-directory rename publishes valid edits. Keep stable node IDs
  to retain focus, drafts and selection across structural changes.

### Take a scene with you

**Export scene** uses the panel text and creates a new sibling folder ending
in `-portable`. The command-line form takes a saved scene and a new folder.

```text
aurora-host.exe --export aurora-scene.json --out MyApp
MyApp\MyApp.exe
```

Move the folder as a unit. The windowed executable starts its matching
`MyApp.scene.json` without arguments. Use `--app` when adding options such
as `--watch`. Without a matching scene, double-click opens the developer
panel. The exporter stages the executable, scene, relative image and canvas
assets and declared `host.module` DLLs. Module paths beginning with `@exe/`
resolve beside the source executable. An existing output folder is never
replaced. The package excludes Python controllers, runtime state, indirect
DLL dependencies and module-specific data. Shared surfaces require a
separate producer and cannot be exported this way.

### Control a running editor

```text
aurora-host.exe --dev my.scene.json --listen 8795
python -B tools/live_cli.py --port 8795 status
```

Use the existing port if a window is already running. The host supports
multiple loopback connections. Each `RESPONSE` returns to the submitting
channel with its request ID. `EVENT` messages reach every subscriber.
Slow TCP observers can be disconnected when their output queue fills.
`status` includes `scenePath`, `sceneGeneration`, `sceneChecks` and
`reloadError`. For `--run --watch`, `{"command":"reload","ifChanged":true}`
skips a revision accepted by the file watcher.

The panel exposes `aurora.dev.source`, `aurora.dev.path`, `aurora.dev.browse`,
`aurora.dev.new`, `aurora.dev.open`, `aurora.dev.save`, `aurora.dev.saveas`,
`aurora.dev.reload` and `aurora.dev.export` through the same protocol.
Use `--control` for standard input/output.

### Current limits

- The package target is Windows 10/11 x64. Do not claim other hosts without a
  separate port and verification.
- A live apply reconciles the retained widgets by node id and type: unchanged
  widgets are updated in place and child lists are reconciled by key through
  `reconcileChildren`. Keyed runtime state survives reloads, node removals and
  type changes: text-field/text-area drafts, selection, focus and scroll;
  runtime label/button text; visible/enabled/height overrides; canvas
  commands/tick; tab items; menu items; and chrome overrides (`setChrome` style,
  icon, active, colors, font size). Explicit new scene values and controller
  `onAfterApply` assignments still win over preserved runtime values. Image,
  separator, component and surface widgets are reused in place while their
  type/component/props/surface-spec identity is compatible; changing that
  identity recreates the widget and restores generic keyed state. Nested
  containers auto-size from their measured children when no explicit main-axis
  size is set, and nested child tooltips are re-registered on reload with any
  open tooltip overlay cleared.
- Custom D widgets and host components still require a host rebuild. Apps that
  need live UI code should use a `host.module` component instead; it draws
  through a stable C ABI and swaps generations without closing the window. See
  [aurora-host-core/UI-MODULES.md](../aurora-host-core/UI-MODULES.md).

## Pieces

- `--listen <port>` is the supported host-native automation transport.
- `tools/live_bridge.py` is legacy tooling that owns a visible host
  (`--control --watch`) and
  exposes a loopback JSON-lines socket.
- `tools/live_cli.py` sends one command and prints the response.
- `samples/live-lab.scene.json` is the scene currently being edited.

## Start

Build the windowed host once:

```text
dub build --config=host --build=release --dest=build/live-harness/host
```

Start the host directly with its native socket:

```text
aurora-host.exe --dev samples/live-lab.scene.json --listen 8791
```

Check it:

```text
python -B tools/live_cli.py --port 8791 '{"command":"ping"}'
```

The bridge is legacy tooling; use it only when you need its PNG conversion or
combined layout snapshot:

```text
python -B tools/live_bridge.py --daemon --port 8792
python -B tools/live_cli.py --port 8792 '{"command":"ping"}'
```

Capture the live window as a PNG:

```text
python -B tools/live_cli.py '{"command":"screenshot","path":"build/live-harness/shots/now.png"}'
```

Read the tree and every node's global rectangle:

```text
python -B tools/live_cli.py '{"command":"snapshot"}'
```

Stop the bridge and host cleanly:

```text
python -B tools/live_cli.py '{"command":"shutdown"}'
```

## Two speeds

1. **State-preserving changes** go through the control channel: `setText`,
   `setCanvas`, `setChrome`, `setMenu`, `setTabs`, `setEditorView`, `click`,
   `pointer`, and `key`. These do not reload the scene, so focus, selection, and
   editor state stay put.
2. **Structural changes** edit `samples/live-lab.scene.json` and then reload:

   ```text
   python -B tools/live_cli.py '{"command":"reload"}'
   ```

   The window and control session stay alive. Live runtime state is preserved by
   node id for unrelated edits (editor drafts/selection/focus/scroll, runtime
   text, canvas commands/tick, tabs, visible/enabled/height overrides); explicit
   scene edits win for the nodes they change. Failed or partial writes are
   retried within a short bounded window without advancing the accepted timestamp,
   and an invalid scene leaves the previous tree visible. Successful reloads emit
   `EVENT {"event":"sceneReloaded"}`; `live_scene_app` calls
   `on_scene_reloaded(host, state)` when the app defines it, otherwise
   `restore(host, state)`. `--watch` also reloads on a file mtime change; send
   `reload` explicitly when a deterministic checkpoint is wanted after an edit.

## What the bridge adds

- `screenshot` converts the host's PPM capture to PNG and returns the path.
- `snapshot` returns the tree plus each node's global rectangle, so layout and
  clipping can be checked without guessing from pixels.
- `events` drains button/action and editor events.
- `shutdown` closes the host and removes the pid file.
- `BRIDGE_DAEMON` launches a detached copy, so a tool turn cannot kill the
  window.

## Notes and limits

- The socket binds to `127.0.0.1` only. This is a local development tool, not a
  security boundary.
- Socket and stdin commands use the same UI-thread queue. Socket writers run
  independently of the rendering thread.
- The bridge copies the executable into `build/live-harness/run/<stamp>/` so the
  build output stays unlocked.
- The scene is tracked; screenshots, logs, pid file, and run copies live under
  the ignored `build/live-harness/`.
- A reload reconciles the retained widget tree incrementally by key and reuses
  same-type widgets; a type change creates a new widget and restores saved keyed
  state by node id, and a removed node keeps its state in the keyed cache for a
  later re-add. Menu and chrome overrides are keyed too. A custom component whose
  name/props change (or a surface whose spec/path changes) gets a new widget
  instance, so component-internal or mapping state outside the generic keyed
  state is not retained across that identity change.
- Hover tooltips are re-registered on reload and any open tooltip overlay is
  cleared before the reconciled scene is presented. Nested container intrinsic
  sizing and nested tooltip hover/reload behavior are covered by the reload
  contract.
