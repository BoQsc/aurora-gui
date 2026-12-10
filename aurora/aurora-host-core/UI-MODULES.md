# Live UI modules

A UI module is the one-process answer to fully live app development. The host
owns the window, input, font stack, scene engine, and renderer. App-specific UI
code lives behind a stable C ABI and can be replaced as a generation while the
window stays open.

This is deliberately not a dynamic D widget ABI. No host-owned D class, Widget,
or GC reference crosses the boundary: the module draws through callbacks and
receives only C data.

## Contract

- Component name: `host.module`
- Props: `{"path": "relative/or/absolute/module.dll"}`
- ABI: [`source/aurorahost/ui_module_abi.d`](source/aurorahost/ui_module_abi.d),
  version `3`
- Colors: `0xAARRGGBB`
- Text alignment: `0` left, `1` center, `2` right
- Input kinds: `1` move, `2` pointer down, `3` pointer up, `4` wheel,
  `5`/`6` key down/up
- Mouse buttons: `1` left, `2` middle, `3` right

The module exports:

```text
aurora_ui_module_version() -> int
aurora_ui_module_init(const HostApi*) -> int
aurora_ui_module_shutdown()
aurora_ui_module_paint(const CanvasApi*, int width, int height)
aurora_ui_module_tick(double) -> int
aurora_ui_module_input(kind, x, y, button, wheel, width, height, key,
                       modifiers) -> int
aurora_ui_module_state() -> const(char)*
aurora_ui_module_restore(const(char)* state)
```

`HostApi` supplies log, clipboard, design-token color, action-dispatch, and
popup open/close callbacks. A module can open another module instance in a host
popup: the popup module receives the supplied state and can close itself through
`popupClose`. Module cache paths are unique per instance, so a button and its
popup can load the same DLL safely. `CanvasApi`
supplies `fillRect`, `roundedRect`, aligned/wrapped text, and text measurement;
the host shapes and paints the text with its own font system. A tick callback
lets the module invalidate itself when its store changes. Input carries pointer,
wheel, and key/modifier state.

`HostApi.setCursor` is mandatory for interactive module UI: call it on pointer
moves with arrow `0`, hand `1`, or text `2` (the host `CursorKind` values).
Lite's `UI-STANDARDS.md` and `run_ui_standards_test.py` enforce this for action
targets, text fields, and static chrome.

`state` returns a null-terminated JSON string owned by the module. The host
copies it immediately. `restore` receives the previous generation's state before
the new generation starts drawing.

## Scene example

```json
{
  "id": "conversation",
  "type": "component",
  "component": "host.module",
  "flex": 1,
  "props": { "path": "conversation.dll" }
}
```

The node's `width`, `height`, `flex`, and padding still come from the scene.
The module paints inside those bounds and receives local pointer coordinates.

## Generation lifecycle

1. The host copies the module DLL to a unique cache path.
2. It loads the generation, checks ABI version, calls `init`, and restores the
   previous state.
3. It swaps the active function table and invalidates the widget.
4. It calls the old generation's `shutdown`.
5. The old module remains mapped but inert. D runtime state is never unloaded;
   this is the deliberate no-restart tradeoff. Old generations leak code and
   module statics for the lifetime of the host process.

A generation that fails to load is rejected before the swap. The previous
function table stays active, its state is untouched, and the live frame keeps
painting while the error is reported.

Module DLLs are native trusted code. `props.path` is therefore a trust boundary:
only load modules the user or developer intends to execute.

A generation can be advanced explicitly:

```text
moduleReload { "node": "conversation" }
```

or automatically: the widget watches `props.path` and reloads after the file
changes. `moduleState` reports the active generation and state:

```text
moduleState { "node": "conversation" }
=> { "ok": true, "generation": 3, "state": "{\"count\":1}" }
```

## Building a module

The module compiles against the ABI only. On Windows, include the host CRT shim
so the D runtime links against the system msvcrt:

```text
dmd -shared -I aurora-host-core/source -mscrtlib=msvcrt ^
    -of=conversation.dll conversation.d ^
    aurora-host-core/source/aurorahost/crt/msvcrt_shim.d ^
    kernel32.lib advapi32.lib user32.lib gdi32.lib ole32.lib shell32.lib ^
    winmm.lib avrt.lib msvcrt.lib oldnames.lib
```

[`samples/ui-module/module.d`](../aurora-host/samples/ui-module/module.d) is a
complete demo. `tools/ui_module_test.py` builds two generations, swaps them,
verifies pixels and state, and proves the host process survives.

Lite uses the same ABI for its conversation surface:
`apps/opencode-lite-v2/source/conversation_module.d`, built by
`apps/opencode-lite-v2/tools/build_conversation_module.py`. It reads the Lite
session store, owns scroll/expanded state, and swaps without closing the app.

## Rules

- Keep module state in the JSON export/import contract; do not rely on module
  statics surviving a generation swap.
- Do not pass host pointers, objects, or callbacks back to the module beyond the
  provided `HostApi`/`CanvasApi`.
- Stop module-owned threads and timers in `shutdown`.
- Do not call old-generation functions after a swap; the host will not.
- A host-platform change (window, renderer, scene engine, input, fonts) is a
  host update, not a module swap. That is the immutable layer.
