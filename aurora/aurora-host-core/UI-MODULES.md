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

## Shared module controls

Use the helpers from Host Core directly in the DLL. They need no new entries
in the ABI. Compile with `-i` and the Host Core source import path.

| Need | API | Lifetime |
|---|---|---|
| Hit regions, hover, tokens and dispatch | [`mixin ModuleControls;`](source/aurorahost/module_ui.d) | Clear `hits` before painting. Register targets with `addHit` in paint order. Return `updateCursor(x, y)` on pointer moves. |
| Filterable keyboard list | `ListCursor.navigate` and `reveal` | Clamp the current row and first visible row together after a filter or resize. |
| Popup line editing | `ModuleLineEdit` | Keep one per field or reset on focus changes. Supports cursor movement, Ctrl+A, Ctrl+V and deletion at UTF-8 boundaries. Use scene editors for full document editing. |
| Measured labels and long rows | `fitText`, `TextMetricsCache`, [`RowLayout`](source/aurorahost/rows.d) | Invalidate from the first changed row. Clear measurements when font or scale inputs change. Per-cache limits are 4,096 entries and 512 KiB of key text. |
| Markdown views | [`markdownBlocks`, `parseInline`, `tableCells`, `fencedCode`](source/aurorahost/module_markdown.d) | Parse paragraphs, headings, bullets, quotes, rules, tables, code and inline runs. The widget controls styling and decides which link targets to open. |
| Background reads | [`BackgroundTask!T` and `FileSnapshot!T`](source/aurorahost/background.d) | Poll from the owner thread. Decode plain values in the worker. Only the owner calls UI callbacks. Finish outstanding snapshot jobs before retiring a module. |
| Complete document writes | [`publishFile(path, contents, replaceExisting)`](source/aurorahost/atomic_file.d) | Stage alongside the target. Pass false when creating a new file. Serialize read-modify-write operations in the owner. |

A popup can opt into reuse by exporting
`extern(C) void aurora_ui_module_popup_reset()`. On dismissal the host
detaches the overlay, calls reset and retains one popup instance per anchor.
Clear transient input, secrets, hover and selection there. Each reopening
receives the new initial state through `restore`. Reload persisted settings
there if they may have changed. Older modules keep the fresh-instance behavior.
See [Commands](../apps/opencode-lite-v2/source/commands_module.d) and
[Settings](../apps/opencode-lite-v2/source/settings_module.d).

### Opting in to safe unloading

For an independently linked DMD/MSVCRT DLL, initialize its private runtime
on the UI thread. Export the retirement hook once per DLL. The example
assumes all workers are joined and native callbacks have been removed by
the end of shutdown.

```d
import aurorahost.module_runtime : initializeModuleRuntime, releaseModuleMemory,
    RetirableModule;

mixin RetirableModule;

export extern(C) int aurora_ui_module_init(const(HostApi)* api)
{
    if (!initializeModuleRuntime()) return 1;
    host = api;
    return 0;
}

export extern(C) void aurora_ui_module_shutdown()
{
    snapshot.finish(); // also safe if initialization did not start a worker
    host = null;
    releaseModuleMemory();
}
```

Use [WorkerGroup](source/aurorahost/background.d) for jobs that can outlive
their original caller. Cancellation is a request. Wait for `idle()` to
join completed workers before replacing their owner. For document handoff,
pair `publishFile` with `readPublishedText` from
[atomic_file](source/aurorahost/atomic_file.d) so a Windows reader can finish
reading an old revision while a new one is published.

Catch exceptions inside the DLL. `mixin ModuleInputHandler!handleInput;`
wraps a normal D input function with the ABI entry point and logs exceptions
through `ModuleControls`. Copy all borrowed strings before returning. Release
window procedures, timers and any other native callbacks before retirement.
A DLL that can fail to unregister callbacks should provide its own retirement
function and return zero if it is still referenced. See the
[owned dialog](../apps/live-basic/owned_dialog_module.d).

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

1. [ReloadSource](source/aurorahost/live_library.d) prepares one private
   image per widget or controller at a time. On a watched or control reload
   a worker copies the file and opens it for reading. The prior generation
   keeps handling input. A newer timestamp supersedes the pending copy.
   Initial construction remains synchronous.
2. On the UI thread Host loads the image, captures current state, checks the
   ABI, calls `init` and restores that state. Input during preparation counts.
3. It publishes the new function table, then retires the old instance on
   the UI thread. A nested message loop or popup dismissal cannot unmap
   code still on the stack. The last Host call must return first.
4. [LiveLibrary](source/aurorahost/live_library.d) calls `shutdown` once for
   each started instance, including partial initialization failures. The
   optional C export `int aurora_module_retire()` runs next. The D mixin
   calls `rt_term` here, outside the Windows loader lock.
5. A return value of 1 authorizes `FreeLibrary`. Repeated requests for
   the same revision can leave one unmapped file beside the live image.
   The worker checks every byte against the source before reusing it and
   keeps the file read-locked through loading. Reuse always creates a new
   runtime. Disposal removes the spare. New builds shed the previous image.
   A legacy DLL without the export or a DLL refusing retirement stays
   mapped and logs its path. Repeated replacement of such DLLs still grows
   memory. A module rejected before init can be discarded immediately.

Scene reconciliation disposes removed instances and their popup children
on the UI thread. Each retained popup owns a separate generation. ABI v3
and the state format are unchanged. Existing running executables need the
new Host loader on their next launch to use this extension.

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

A `moduleReload` reply waits for activation or rejection. Other requests can
run while the file is prepared. A second explicit request for the same widget
during that interval receives a pending error. Successful replies and
`moduleState` include the following details for the active generation.

| Field | Meaning |
|---|---|
| `prepareMicros` | File preparation, including comparison or copying and first read |
| `commitMicros` | UI-thread load, state transfer and retirement of the previous image |
| `watchedReload` | Automatic activation without an explicit request |
| `reusedFile` | Verified spare file used for this generation |
| `popupRect` | Logical bounds while this anchor has an open popup |

The timers exclude source compilation, watcher delay and presentation.
Publish completed builds atomically with a new modification time. Use
`moduleReload` when a tool preserves timestamps.

## Incremental source builds

Use [`LiveModuleBuilder`](../aurora-host/tools/build_ui_module.py) from a
long-running watcher. Give each entry point its own temporary directory,
absolute source path and the paths of its direct local D imports. Pass the
same version flags as a clean build. For example, with `aurora-host/tools`
on the Python import path, a watcher can prepare an object before accepting
the first edit.

```python
from pathlib import Path
from tempfile import TemporaryDirectory
from build_ui_module import LiveModuleBuilder, Superseded

with TemporaryDirectory() as scratch:
    builder = LiveModuleBuilder(Path(scratch), entry, imports)
    builder.prepare()
    for change in saves:
        try:
            builder.build(output)
        except Superseded:
            continue
```

For a watched build, pass a short callback to `builder.build(output,
on_start=snapshot)` to read the current generation or signal build status
while the compiler runs. The callback runs synchronously on the caller's
thread, once per build even with a clean retry. Avoid waiting for
the *new* generation here because publication follows the callback.

When a save affects several independent widgets, use the same builders
with `build_batch` from `build_ui_module`. Each needs a unique output and
a separate scratch directory. Call `prewarm([view, rail])` during watcher
startup to compile both support objects together. A failed precompile
leaves normal clean-build recovery available on the next save.
The caller supplies an optional revision
check covering the source tree, including changes to the import graph.

```python
build_batch([(view, view_dll), (rail, rail_dll)],
            on_start=snapshot,
            is_current=lambda: source_stamp(roots) == saved_stamp)
```

At most two compiler processes run concurrently. Host waits until all
candidates succeed, then rechecks the entry points and cached dependencies.
A failed compile or superseding save discards all staged candidates.
Handle `Superseded` by rescanning immediately. Each DLL is renamed and
activated separately. A filesystem error during the rename sequence can
leave a partially published group. Maintain ABI compatibility across
widgets and check each generation independently.

After atomic publication, send `moduleState` with `"published": true` on
the first generation check to start background preparation immediately.
This hint returns the currently active generation. Poll for advancement
as usual. Repeated hints leave pending work intact and respect the normal
timestamp and failure retry rules. Older hosts continue to poll for changes.

Recreate the builder when the direct imports, compiler or flags change.
[Lite's watcher](../apps/opencode-lite-v2/tools/live_dev.py) demonstrates
this with its dependency graph. DMD records transitive inputs in a make
dependency file. The builder checks local module content and toolchain
metadata before reuse and again before publication. Keep the entry file
independent of its imports so it can be recompiled separately. Put expensive
imports inside the functions that use them when their types need not appear
in the public interface. The entry is still compiled and linked on every save.
A compiler that cannot split the build falls back to whole-module compilation.
One-shot and portable builds always take the full path.

## Building a module

From the Aurora directory, build with the [shared publisher](../aurora-host/tools/build_ui_module.py).

```text
python -B aurora-host/tools/build_ui_module.py app/source/timeline.d --out app/build/timeline.dll
```

It compiles in a private staging directory and replaces the target after
success. Brief Windows reader locks are retried. The last working file
remains available if compilation or publication fails.

For a direct DMD build on Windows, include the host CRT shim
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
