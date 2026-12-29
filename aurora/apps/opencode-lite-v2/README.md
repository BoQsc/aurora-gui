# Aurora OpenCode Lite V2

Read the [quick start](QUICKSTART.md) for provider setup, shortcuts, the project workflow and the limits of each permission. The same guide ships inside the portable ZIP.

## Live showcase

The [Host roadmap](../../HOST-ROADMAP.md) tracks the integration tests and
remaining performance work. For a built checkout, run
`python -B tools/live_v2_check.py` first. Use `python -B tools/run_live.py --watch`
once to start Lite or attach a watcher to the existing host. Leave a working
watcher attached. Scene edits, four UI DLLs and the controller can change in
place. The current launcher leaves the window running when its watcher exits.

The controller saves drafts after editing settles and immediately before
switching chats or closing. Enter sends or queues up to 12 items while busy.
Stop, failure, a chat switch or a restart pauses pending items in their source
chat. The development host defers controller replacement during replies.

Use `python -B tools/run_live.py --stage-host` to compile the native loader
while the current executable is locked. The showcase test selects the newer
build. On a fresh launch, the launcher promotes a newer staged image beside
the normal DLLs. Attaching to a running Host leaves its executable untouched.

All four widget DLLs and the controller use Host's
[retirement contract](../../aurora-host-core/UI-MODULES.md#opting-in-to-safe-unloading).
The controller waits for reply completion, cancelled workers, model lookups,
project and usage reads, developer builds and pending saves. UI DLLs remain
replaceable throughout a reply.

## Features

Lite is a single-window OpenAI-compatible workspace client. A 48 px project
selector expands to 150 px for names. The adjacent chat list has a draggable
divider. The caption groups Commands, Checkpoint, Profile, Settings, Update and
provider status. A developer checkout also shows Rebuild. The bottom of the
window holds the chat goal, composer, model, context, reasoning, Tools, Plan
and send action. A compact menu keeps secondary actions accessible at 980 × 680.

- Reorder projects, create a sandbox or add a folder. Drag a chat to pin it,
  move it to another project or attach it to the draft. Search, archive and
  restore chats. Each chat has a draft, queue, goal and reminder.
- OpenCode, CommandCode, OpenAI, custom and local endpoints. Discover models,
  test the connection, choose reasoning effort and inspect provider usage.
- Streaming Markdown, collapsible thinking and tool output, in-chat Find
  (Ctrl+F), text selection across messages and code copy. Edit or regenerate
  in a branch, retry, continue or shorten context.
- File and screenshot attachments, read-only plans, progress, multi-file
  patch review, undo, saved checkpoints, command output and verification.
- Approved web search and page lookup, Markdown export and import,
  and selected Pro conversation import without executable state.
- A searchable command palette, an in-app keyboard guide and a CLI.
  The portable app embeds the controller. Development also supports a
  reloadable plugin or a supervised external controller.

On the first normal launch Lite can seed its local project list from Pro.
Pro chat titles come from the local index. Opening a title imports the
selected conversation into Lite. No Pro file is edited. The two clients can
work on the same folders. A separate `--state-dir` disables automatic Pro
lookup. Integration fixtures use `AURORA_LITE_PRO_DIR` to point at a
disposable catalogue. This override cannot import a provider key.

UI behavior follows [UI-STANDARDS.md](UI-STANDARDS.md). Pointer semantics,
hover/press/focus, popup behavior, spacing, type, contrast, and module-state
continuity are enforced by the full gate, including real hover-cursor checks.
Window behavior follows [WINDOW-SYSTEM-EXPECTATIONS.md](WINDOW-SYSTEM-EXPECTATIONS.md).
Exact maximize/restore frames, resize-to-present budgets, drag ownership and
renderer requirements are named and measured.
The app controls window movement to prevent black or stale frames.

## Conversation and session list regression check

Run `python -B tests/run_projects_test.py` for project switching, drag targets,
title-only Pro indexing, copying a thread, layout persistence and folder
isolation. `python -B tests/run_compact_workflows_test.py` exercises the full
conversation, tool review, approval, profile and checkpoint flow against a
loopback service. `python -B tests/run_large_history_test.py` exercises a
larger local store. `python -B tests/run_linked_history_test.py --large`
copies an active branch from 30,001 Pro records into a disposable profile,
finds text in the last reply and continues with a local test provider.

Build the UI modules, then run `python -B tools/row_layout_test.py`.
It exercises the actual DLLs with a deterministic 800 × 480 mock canvas,
checks that only nearby rows need exact text measurements and covers width changes, streaming, scrolling,
expanded reasoning, switching sessions, search and incomplete store writes.
The mock also covers stale background reads, a 12,000-character code line,
right-click dismissal, palette scrolling, Unicode selection and deletion.

For a real Vulkan run use
`python -B tests/run_showcase_test.py --messages 2500 --check-controller --check-popups`
with an updated host. It uses a disposable state folder and a loopback
provider. The live window stays open. Reports and captures go to `build/`.

For a longer development run with an active loopback stream, use

```text
python -B tests/run_showcase_test.py --check-popups --watch-swaps 100 --stream-swaps 1000 --controller-swaps 50
```

To include the compiler and actual source watcher, run the following variant.

```text
python -B tests/run_showcase_test.py --check-popups --source-edits 125 --stream-swaps 300 --controller-swaps 50
```

The test keeps a disposable Vulkan window offscreen and edits a temporary
copy of `conversation_module.d` during one loopback stream. Every save changes a paint instruction and exports a unique
revision in the test module's state. The test verifies the revision, mapped
DLL bytes, editor draft and selection after each paint. It checks reply
progress and the Settings popup every 25 saves, then compares the toggle
pixels and complete reply. Watcher startup and the first save are reported
separately. Save-to-paint measures when the test can observe the new draw
operation and excludes physical display latency. Results go to `build/showcase-stream-300-source-125.json`.

To change the transcript and session rail together, add `--paired`.

```text
python -B tests/run_showcase_test.py --check-popups --source-edits 100 --paired --stream-swaps 400 --controller-swaps 50
```

Each round saves two distinct D paint changes. Every fifth round also
starts a transcript compile and supersedes it with the pair. Both widgets
must advance by exactly one generation. The test verifies both draw markers
and both mapped images. The paired report separates the first pair of edits,
ordinary warm rounds and time from the final save in each burst to observing
both paints. The single-widget and paired reports have different filenames.

The watched phase of the prebuilt test publishes two different transcript DLLs in
alternation, checks the actual mapped bytes and types into the editor while
an unsaved Settings toggle stays open. It reports publication to observed
generation, background preparation, UI activation and edit to next frame.
The following explicit reloads exercise the same compiled files. An
unmapped, byte-checked spare per widget avoids repeated first reads. All
generations still initialize, restore and retire. The timings exclude compilation.

The test holds a session file open across a save, then checks that the
controller retires after the write succeeds. It requests a second controller
replacement during a continuous numbered Unicode reply. It checks draft,
selection, transcript progress and final text, then repeats idle controller
swaps. Resource samples compare Windows image mappings to the private cache
and record private bytes, working set and handle count. After 25 swaps, a
rise over 24 MiB of private memory or eight handles fails the run. The same
image count is required throughout each phase.

## Portable Windows build

```text
python -B tools/build_standalone.py
python -B tools/package_lite.py
python -B tests/run_showcase_test.py --package build/Aurora-OpenCode-Lite-windows-x64.zip --check-popups
```

The [shared packager](../../aurora-host/tools/package_host.py) stages the
embedded executable and the four named DLLs with notices, a file manifest
and checksums. The ZIP excludes chat logs, credentials and development
tools. Extract it before opening `Aurora OpenCode Lite.exe`. The app uses
the current Windows account’s normal Lite data directory unless you supply
`--state-dir`. Only test archives you trust. The verification command
executes the extracted application from a temporary folder.

## Architecture

The standard GUI belongs to `aurora-host-core`, not this app:

- the host scene defines the title, layout, fields, buttons, status, and
  transcript;
- the host runtime owns the window, scene application, live reload, and input;
- the app controller owns only chat/session/settings/network policy and updates
  host scene nodes by id.

### Design tokens

Lite styling is token-driven. `assets/lite.scene.json` declares the palette in
`design.colors` and reuses it through `design.styles` (`page`, `panel`, `rail`,
`title`, `muted`, `faint`, and the other presets). Custom components resolve the
same palette through `LitePalette.fromContext` in
`source/opencodelite/design.d`; message, Markdown, plan, settings, and universal
widgets no longer hard-code palette colors. `verify.py` rejects raw `#` scene
colors and missing tokens, so new UI should add a token and use it.

The final product is a zero-CRT host EXE with an embedded default scene and the
`conversation.dll` UI-module sidecar. On first launch it materializes that scene at
`%LOCALAPPDATA%\AuroraOpenCodeLiteV2\lite.scene.json` and watches it, so the
default portable launch is live-editable. Delete the file to restore the
embedded default. Pass `--scene <file>` to use another live scene. The
controller survives reloads, so an in-flight stream and its transcript survive
too.

### Live conversation module

The conversation surface, session rail, commands palette, and settings modal are
`host.module` generations loaded from `conversation.dll`, `sessions.dll`,
`commands.dll`, and `settings.dll` next to the executable. The
conversation module reads `sessions.json`, renders messages and Markdown, owns
scrolling/expanded-thinking state, and reports that state back to the host
before a generation swap. The session module renders sections, search results,
selection, and its context actions, then dispatches the same controller actions
as before. The commands module renders the header button and its searchable
popup, then dispatches controller commands. The settings module renders the
settings button and connection/workspace form, saves directly, and dispatches
`settings-changed`. Rebuild them with:

```text
python -B tools/build_conversation_module.py
python -B tools/build_sessions_module.py
python -B tools/build_commands_module.py
python -B tools/build_settings_module.py
```

The running host watches the DLL and swaps the next generation without closing
the window. The standalone product is now the host EXE plus those four module sidecars;
`tools/build_standalone.py` builds all of them.

### Automatic live loop

Run the source watcher while the host is open:

```text
python -B tools/live_dev.py
```

Windows directory notifications wake the watcher on edits. A periodic scan
covers missed notifications. After an 8 ms debounce, the watcher reuses
unchanged import information, overlaps generation queries with compilation
and signals Host after publication. For multi-widget edits it uses the
[Host batch builder](../../aurora-host-core/UI-MODULES.md#incremental-source-builds)
to compile up to two widgets concurrently. It writes
`build/live-status.json`. By default the target is
`auto`: the watcher follows local `import` statements and rebuilds only the
targets affected by the files that changed (for example, a
`conversation_module.d` edit rebuilds only `conversation.dll`, while a shared
`opencodelite/store.d` edit rebuilds `conversation`, `sessions`, and the
controller). It also watches `aurora-host-core/source`, `aurora-d/source`, and
`aurora-standard/source`; changes that the host executable compiles are
reported as `host rebuild required` in the console and in `live-status.json`'s
`host_rebuild` list rather than silently ignored.
At startup the auto watcher prepares private support objects for the
transcript and session rail together. It compiles each changed view on
every save and links it with its own object. A support or ABI change
invalidates the affected object. Popups prepare their imports on first use. All release and `--once` builds are clean.
See [Host's incremental build contract](../../aurora-host-core/UI-MODULES.md#incremental-source-builds).

The `live-status` scene label updates to `live · building`, `live · gen N`, or
`live · error`. A failed build leaves the previous DLL and generation in place.
`--once` builds without watching (with `--changed <path>` for auto selection, or
`--target conversation|sessions|commands|settings|controller|all` to pick
targets explicitly). The controller swaps live only when the host was started
with `--plugin`. When the watcher starts in `auto` mode it first rebuilds any
target whose DLL is missing or older than one of its sources, so a watcher
started after edits catches up immediately. Edits to the watched scene file
are reloaded through the host control `reload` command: success shows
`live · scene`, an invalid scene shows `live · scene error` in the label and
`live-status.json` while the previous tree stays visible, and the next valid
scene recovers.

For the canonical live-controller session, launch through:

```text
python -B tools/run_live.py
```

It starts the host with the controller plugin and the four UI sidecars, so both
controller and UI source changes can swap without restarting. Sidecar
distribution is the chosen packaging model; `tools/build_standalone.py` emits
the host EXE plus the module DLLs.

Add `--watch` to run the source watcher in the same command:

```text
python -B tools/run_live.py --watch
```

If a live host is already running on the control port, `--watch` attaches the
watcher to that host instead of opening another window:

```text
python -B tools/run_live.py --watch --control-port 8792
```

Lite uses an OpenAI-compatible `/chat/completions` endpoint with up to 12
tool rounds per request. With Tools enabled it can read and search a project,
inspect images, recall earlier turns and maintain a checklist. Web queries
and page requests require approval. Edits and multi-file patches require
Writes and a review. Commands and verification require Commands, a project
folder and approval for each run. They have a 1–120 second timeout. Stop
cancels a running process tree. Plan blocks file changes and commands.

Lite handles `reasoning`, `reasoning_content`, SSE errors and non-streaming
JSON chat completions. Desktop automation, subagents, persistent terminals
and unattended command execution stay outside Lite.

## Connection settings

Open **Settings** in the header or via Commands. A blank key field keeps
the saved key for that destination. Changing providers switches keys.
**Clear key** removes the current key. On first use the default OpenCode profile can reuse a matching
legacy key. **Use Pro key** imports a matching OpenCode or CommandCode key.
An isolated state directory skips legacy lookup. Click the provider status
in the caption for connection testing and model filtering. Model discovery
and connection tests run in the background.
A configured provider is labeled connected only after a successful lookup.

## Sessions

The controller owns `sessions.json`. The chat list and transcript read the
same file. Each session has structured messages, so Markdown
and code render without reparsing a flat transcript. The active session, workspace,
model for its provider, reasoning effort, Plan mode, goal, reminder and queue are restored
on launch. The store also maintains an optional inline index. Unopened message
arrays and provider histories can be copied directly on save. Plain JSON files
without that index still load. Attachment snapshots live beside the store. Legacy three-slot
`workspace.json` data is imported only when no session store exists.

The old direct-window `source/app.d`/`LiteShell` path remains only as the
explicit `direct-prototype` configuration. It is not the default and is not a
template for future apps.

## Live-first development

Keep the live host running (standalone, the default build, or the
`run_live.py` host). While it is open:

```bat
python verify.py
```

This automatically selects the live check: it rebuilds the controller DLL and
validates the scene, but never rebuilds the locked standalone EXE or restarts
the host. The default is intentionally live-first: with no host running,
`python verify.py` stops at the preflight and tells you to start one with
`python -B tools/run_live.py --watch` instead of rebuilding artifacts.
Set `AURORA_LITE_CONTROL_PORT` to validate an isolated host on another
control port. The dev gate skips relinking
`build/aurora-opencode-lite-v2-host.exe` while a live host is using it; plugin
and UI-module DLLs are safe to rebuild because the host loads temporary copies.
To run the live or dev gate without touching the visible host, use the
disposable isolated runner (it launches one minimized host on a free port and
closes it through control `close`):

```bat
python -B tools/verify_isolated.py -- --live
python -B tools/verify_isolated.py -- --dev
```

The full gate is opt-in and requires the host to be stopped at an explicit
restart point:

```bat
python verify.py --full
```

Running `--full` while the host is open is refused. `tools/build_standalone.py`
also refuses to rebuild while the standalone is running. Do not kill or
relaunch the host just to apply scene/controller changes.

### Live-development rule

During development, never call `Stop-Process` on a healthy host to apply a
scene, controller, or policy change. A stopped host that is launched again is a
new process and a new window; that is the duplicate-window/closed-window
workflow failure.

- Scene changes: use live reload.
- Controller changes: rebuild the controller and restart only the controller,
  or use the in-process plugin reload.
- Verification: use `verify.py` live mode while the host is open.
- Host-core or framework (`aurora-d`, `aurora-standard`) changes: use one
  explicitly announced, controlled relaunch. Do not quietly replace the live
  window.
- Tests that need separate hosts: use a distinct `--instance-group`,
  `--state-dir`, free `--control-port`, `--no-activate`, and
  `--start-minimized`; never the live-development group `lite-live` or port
  8792.

### Agent / automation preflight

- First check for a running live host without opening a window:
  `python -B tools/live_v2_check.py` (control port 8792) or send a control
  `ping`. If it is running, attach to it and keep its PID/window alive.
- If none is running, announce **one** launch and start it once in the
  background (`background=true`, `allowSourceBackground=true`) with
  `python -B tools/run_live.py --watch`, or keep the user's single-instance host
  open. That visible window on port 8792 is the canonical live-development host
  and is the exception to the isolated test-host rules in
  `EXPECTATIONS.md`. Do not pass `--no-single-instance`,
  `--allow-duplicate-instance`, `--no-activate`, or `--start-minimized` for
  it, do not fall back to isolated test hosts as a substitute for live
  development, and do not launch `build/aurora-opencode-lite-v2-host.exe`
  directly for each check. If live artifacts are missing, build host-lite, the
  plugin, and the four modules once before launching.
- Iterate while that window stays open: scene edits reload live; rebuild only
  the changed UI DLL or controller plugin, or run `tools/live_dev.py` to watch
  and rebuild automatically.
- Inspect through the control channel (`tree`, `getBounds`, `moduleState`,
  `screenshot` to a PPM path) or `verify.py` live mode, not desktop captures of
  a foreground window. Never terminate a healthy host; use control `close` only
  at an explicit restart point. Build `tools/build_standalone.py` and run
  `verify.py --full` once at delivery, not during iteration.

## Live code development

For controller-code iteration, run the host without its embedded controller:

```bat
build\aurora-opencode-lite-v2-host.exe --external-controller --listen 8792
```

Then build and attach the separately restartable controller:

```bat
dub build --config=controller --compiler=dmd
build\aurora-opencode-lite-v2-controller.exe --port 8792
```

The controller talks to the host over its TCP control channel. Edit, rebuild,
and restart the controller without closing the host window. The host PID and
scene stay alive.

Pressing Enter in the message field submits it through the same `send` action
as the Send button; it does not insert a newline.

## Command-line host control

`aurora-opencode-lite-v2-cli.exe` connects to the running host and requires no
cursor, focus, restore, or visible window:

```bat
build\aurora-opencode-lite-v2-cli.exe --port 8792 list
build\aurora-opencode-lite-v2-cli.exe --port 8792 get lite-input
build\aurora-opencode-lite-v2-cli.exe --port 8792 set lite-input "hello"
build\aurora-opencode-lite-v2-cli.exe --port 8792 trigger profile-menu preset-openai
```

The CLI uses the host control protocol, so it works while the app is minimized
or behind other windows. It never creates another app window.

Host-core supports optional `commandLine` menus that list active scene controls
and dispatch their actions without pointer geometry. The app does not show this
menu by default; the command-menu test injects it into a temporary test scene.

The standalone defaults to this process-isolated controller when
`aurora-opencode-lite-v2-controller.exe` is beside it. A native fault in the
controller or one of its network workers therefore leaves the host window alive.
The host can reconnect a restarted controller. In-process plugins are an
explicit `--plugin` live-development opt-in, not the production default.

The reusable supervisor lives in
`aurorahost.controller_supervisor.ControllerSupervisor` in host-core. Hostlite
supplies only the executable, port, retry limit, and logging callback. If the
controller exits, the host relaunches it without restarting the window, up to a
bounded number of consecutive exits. `--controller-port <port>` isolates
parallel test hosts and their controllers. The controller is a D executable and
is spawned with its console suppressed, so only the app window is visible.

## Single-window policy

The host is a single-window application. `hostlite` acquires
`aurorahost.single_instance.HostInstance` before creating the window. A second
launch finds the running window by title, activates it, and exits without
creating another window. Start with `--no-single-instance` only for isolated
tests.

Intentional parallel instances are explicit: give each test process a distinct
`--instance-group <name>` (for example, `--instance-group test-a` and
`--instance-group test-b`). `--allow-duplicate-instance` is the deliberate
escape hatch. The default app launch has neither and remains single-instance.

Each run writes `run-state.json` under the app's local data directory. A normal
window close records `closed`; an unexpected process exit leaves
`running`/`failed`, which the next launch reports as an unclean shutdown. This
keeps host diagnostics from disappearing with the window.

Future host apps should use the same host-core module:

```d
HostInstance instance;
if (!instance.acquire("MyApp|" ~ scene.window.title))
{
    activateWindow(scene.window.title);
    return 0;
}
```

Live development should reuse the running instance and validator checks should
use the live path. Do not repeatedly launch the standalone while iterating.

This external-controller path is the safe isolation boundary. A controller
process can crash, hang, or hit a native access violation without taking down
the host window; restart it and reconnect.

For in-process controller reloads, build the optional controller DLL:

```bat
dub build --config=plugin --compiler=dmd
```

The host automatically loads `opencode-lite-v2-controller.dll` from beside the EXE
and watches it. Pass `--plugin <dll>` to select another path, or `--no-plugin`
to disable in-process loading. Replacing the DLL reinitializes the controller
without closing the host. The standalone EXE still contains the embedded
controller when no plugin is present.

In-process plugins are **not** process-isolated. A native access violation or
a deliberately blocking plugin can still affect the host process. Use the
external controller when process isolation is required.

## Dependency boundary

- Standard GUI and scene runtime: `aurora-host-core`;
- framework: `aurora-d` and `aurora-standard`;
- single-file runtime: `aurora-exp-win32-crt` and `aurora-exp-coff`;
- OS network API: WinHTTP.

No parent application code, `vendor/` framework copy, or
`aurora-opencode-core` is used. The app never depends on the `aurora-host`
CLI package; it depends on `aurora-host-core`.

If a needed feature is generic, add it to host-core with tests. Do not recreate
it as app-specific GUI code.

## Build

Primary host-scene build:

```bat
dub build --config=host-lite --compiler=dmd
```

Standalone release:

```bat
python -B tools/build_standalone.py
```

Output: `build/aurora-opencode-lite-v2-standalone.exe` plus
`build/conversation.dll`.

## Verify

```bat
python -B verify.py
```

`python -B verify.py` is the live check: it builds the controller plugin and
validates the running window without opening another one. `python -B verify.py
--dev` runs the minimized, isolated behavior matrix and verifies the live host
is still present before and after. `--full` adds the release-only
single-instance, crash-journal, and standalone packaging checks.

The gate builds the host-scene app and controller, then exercises HTTP
cancellation, session streaming, real session create/select/persistence,
failed-send isolation, Enter-to-send, CLI control, single-instance and run
journal behavior, controller supervision/restart, and a host-painted
screenshot. It finishes by building the standalone EXE and checking OS-only
imports, subsystem, icon, size, and startup.

The standalone executable must fit in 8 MiB and reach a median warm startup
of at most 350 ms. Lite opts into parallel renderer startup. A temporary
software renderer can paint while Vulkan initializes. Presentation tests wait
for initialization to finish and require the expected hardware renderer.

For faster targeted checks run `python -B tests/run_compact_contracts.py` and
`python -B tests/run_compact_workflows_test.py`. The latter runs a disposable
host with a loopback provider. You can point it at a staged image via
`AURORA_LITE_TEST_HOST` and an optional scene via `AURORA_LITE_TEST_SCENE`.
It captures review, queue and plan screenshots under `build/`.

Run `python -B tests/run_large_history_test.py` for a 40-chat, 8,000-message
store with synthetic tool output. It times switching, filtering, typing,
queuing and stopping while checking that unopened chats survive unchanged.

## Expectations and development workflow

The product contract and the live-development rules are in
[EXPECTATIONS.md](EXPECTATIONS.md). In particular: never close or relaunch the
live host to apply a scene/controller change; when no live host is running,
launch one with `python -B tools/run_live.py --watch` and keep it open; run
isolated test hosts with a distinct instance group, state directory, free
control port, `--start-minimized`, and `--no-activate`; and use the control
channel rather than desktop input.
