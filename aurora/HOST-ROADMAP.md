# Aurora Host improvement plan

The first acceptance test for Aurora is a person editing a working program.
They should be able to change its layout, behavior and custom drawing while
a draft, selection and active task survive in the same window. A failed
edit should explain what happened and leave the program usable.

## Choose the smallest working project

| Need | Start here | What stays live |
|---|---|---|
| A mockup or a small interactive tool | [Host editor and export](aurora-host/LIVE-BUILDING.md) | Scene, tokens, styles and local actions |
| Persistent data, networking or domain logic | [Generated app](apps/host-template/README.md) | Scene and controller code with JSON state |
| A custom timeline, canvas or large list | [Host Core](aurora-host-core/README.md) and [UI modules](aurora-host-core/UI-MODULES.md) | Drawing, interaction and explicitly serialized module state |
| A renderer in another process | [Shared surface sample](aurora-host/tools/drive_surface.py) | The producer and shared surface updates |

Keep platform behavior in Host Core, the editor and commands in the Host
workflow, and domain decisions in the application. Treat Lite as an integration
test. Pro's [long reply investigation](../aurora-opencode-pro/docs/long-reply-rendering.md)
provides useful workloads for clipping, selection and scrolling. Its product
features and agent machinery are outside the shared GUI contract.

## Findings and changes in this pass

| Failure or cost | Change | Regression check |
|---|---|---|
| The editor covered the preview. Opening a scene could rewrite it, and disk edits could conflict with a draft. | Split the workspace where it fits, support browsing, protect existing files, check disk contents before saving and open broken scenes for repair. | [Project test](aurora-host/tools/project_test.py) |
| The first build and reload used divergent widget construction paths. A bad component could disturb the working tree. | Share widget reconciliation. Prepare replacement components before mutating the registry. Reset retained drafts when opening another project. | [Reload contract](aurora-host/tools/reload_contract_test.py) |
| An interaction as small as changing a title needed a controller. Distribution required separate assembly. | Add validated local actions, one [interactive starter](aurora-host-core/assets/starter.scene.json) and a relocatable Windows scene export. | Test actions after moving the export, including relative image assets and failed publication. |
| One client could accept another client's reply. A slow reader could block the UI. | Send replies to the requesting channel. Broadcast events through bounded TCP queues with independent writers. Expose scene path, generation, error and poll count. | [Live workflow](aurora-host/tools/live_workflow_contract_test.py) and [Lite watch](apps/opencode-lite-v2/tests/run_run_live_watch_test.py) |
| Failed controller edits could alter saved state or stop development. | Validate callbacks, stage JSON state, recover the previous view after failed restore, allow one controller per project and reconnect after controller loss. | [Template test](apps/host-template/verify.py) |
| Watchers performed file checks at rendering or input frequency. | Bound polling by elapsed time. Retry incomplete writes twice before waiting for a changed timestamp. A rejected DLL leaves the working generation running. | [Module test](aurora-host/tools/ui_module_test.py) and live workflow |
| Lite remeasured the entire transcript on each paint and could display the previous session after a switch. | Retain measured row heights, seek to visible rows, invalidate changed suffixes, honor the store's selection and retain complete snapshots while a write is incomplete. | [Row layout](apps/opencode-lite-v2/tools/row_layout_test.py) and [session selection](apps/opencode-lite-v2/tests/run_sessions_module_test.py) |

### Lite as a working Host example

[Lite](apps/opencode-lite-v2/README.md) now uses one session rail, one command
palette, one connection card and one composer. Follow the [shared module
controls](aurora-host-core/UI-MODULES.md#shared-module-controls) for hover,
keyboard editing, list navigation, measured text, background snapshots and
popup reuse. The DLLs retain an active transcript or compact rail summaries.
Both still decode the complete store in separate workers. Stale results are
discarded before reaching the UI. The controller batches streaming writes
at 100 ms intervals and flushes on completion, failure and tool activity.
It still serializes the whole store on the controller thread.

The [showcase test](apps/opencode-lite-v2/tests/run_showcase_test.py) holds
a loopback provider open to verify first-delta delivery, immediate Stop,
nonblocking model discovery, queued prompt isolation and draft recovery.
It exercises controller replacement during a reply on hosts with the new
loader guard. On an older running host, wait for the reply to finish before
rebuilding the controller. Opening and dismissing Commands and Settings
ten times each on the updated Host used one popup image per anchor.

### What the performance test measures

The same 500 assistant messages were drawn through the original and updated
conversation DLLs. The 800 × 480 mock canvas counts calls across the module
boundary. Seven repeated paints follow one initial paint.

| Measurements per paint | Original | Retained rows | Rows and cached metrics |
|---|---:|---:|---:|
| Initial layout | 10,060 | 5,060 | 505 |
| Unchanged viewport | 10,060 | 60 | 0 |

Repeated paints still draw visible text. The counts measure calls to the
host text measurement callback. The mock also checks a 12,000-character
code line, stale file revisions, Unicode deletion and viewport navigation.

### Windows measurements

The following runs used Vulkan at 125% scaling on this desktop. Each had
30 control-channel composer edits, six session switches, mixed Unicode
and a 12,000-character code line. The frame timer starts at the control
request and stops at the next observed frame counter increment. The switch
timer includes the conversation module reporting the new active ID.
These are local observations. They exclude physical keyboard and display
latency. With six switches the nearest-rank p95 is the slowest sample.

| Build and fixture | Edit to next frame, median / p95 | Session switch, median / worst |
|---|---:|---:|
| Extracted Windows ZIP, 500 messages | 2.82 / 4.04 ms | 53.88 / 90.63 ms |
| Release host with live controller, 500 messages | 3.04 / 4.63 ms | 57.13 / 75.21 ms |
| Release host with live controller, 2,500 messages | 3.01 / 4.34 ms | 74.42 / 161.53 ms |

### Native DLL retirement

The earlier 500-message run grew from 318.93 to 537.00 MiB working set and
418 to 552 handles. [LiveLibrary](aurora-host-core/source/aurorahost/live_library.d)
now owns the cache file and loaded image for both widgets and controllers.
The last callback returns before shutdown. Modules that implement the
[retirement contract](aurora-host-core/UI-MODULES.md#opting-in-to-safe-unloading)
release their runtime before Host unmaps the image. Legacy modules and
modules that cannot release a native callback stay mapped. The
[Host regression test](aurora-host/tools/ui_module_test.py) covers a broken
image, partial initialization, legacy refusal, recovery and scene removal.

Two local Vulkan runs used a disposable copy of the development Host at
125% display scale with 500 messages. The table gives private memory and
handles at swap 25 and at the final swap in each phase. File and image
counts are independent checks of the isolated cache and Windows mappings.

| Phase | Private MiB | Handles | Loaded images / files |
|---|---:|---:|---:|
| 100 valid and 100 damaged transcript replacements | 347.07 → 347.09 | 417 → 415 | 5 / 5 |
| 1,000 UI replacements during one loopback reply | 359.29 → 359.21 | 516 → 490 | 7 / 7 |
| 50 idle controller replacements after that reply | 359.01 → 359.01 | 480 → 480 | 7 / 7 |

The stream run alternated three transcript reloads with one rail reload.
Two previously opened popups accounted for the other images. The editor
retained its draft and selection. The controller replacement requested
during the reply waited for completion. The final text matched all 2,865
numbered Unicode chunks in order. Across 40 samples from reload 25 through
1,000, private memory ranged from 358.92 to 359.39 MiB. The tests reload
copies of the built DLLs and use a local provider. They exercise the full
loader and cache lifecycle without measuring compiler or external network
latency.

A Windows reader holding a session file open could also cause an exception
to escape the controller DLL during a switch. Shared document readers now
allow atomic replacement. A deliberate external lock verified that the
controller retained an unsaved draft, retried the write and delayed its
own replacement until the write succeeded.

### Reload latency while streaming

The previous 1,000 explicit reloads took 124.75 ms median, 171.83 ms p95
and 227.84 ms worst per synchronous control request. The most expensive
part of preparing a fresh private DLL on this Windows machine was its first
read. [Host Core](aurora-host-core/source/aurorahost/live_library.d)
now stages files on a worker, wakes the UI and transfers state at activation.
Repeated reloads of an unchanged build can reuse a byte-verified, unmapped
file. Every swap still initializes a new generation and retires its predecessor.

The first [Lite latency run](apps/opencode-lite-v2/tests/run_showcase_test.py)
used a disposable development Host, Vulkan at 125%, 500 messages and one
continuous loopback reply. The watched phase alternated two precompiled
transcript builds and verified the loaded bytes after every publication.

| Measurement in ms | Median | p95 | Worst |
|---|---:|---:|---:|
| 100 publications to observed generation | 115.79 | 137.89 | 215.92 |
| Background file preparation | 90.85 | 116.18 | 182.65 |
| UI-thread activation of those builds | 3.19 | 5.72 | 10.57 |
| Editor change to next frame counter increment | 10.71 | 19.93 | 31.52 |
| 1,000 explicit reloads, same compiled files | 4.95 | 15.22 | 115.19 |
| UI-thread activation in those explicit reloads | 1.59 | 5.16 | 13.22 |

The editor and unsaved Settings toggle survived the watched phase. The
stream finished with all 540 numbered Unicode chunks in order. Seven
DLLs stayed mapped. Two extra files were unmapped spares for the rail and
transcript after 998 verified reuses. The private cache was empty on exit.
Private memory from swap 25 to the end of each phase was 386.53 → 387.57 MiB
for watched edits, 380.52 → 380.29 MiB for explicit requests and
387.69 → 387.70 MiB for 50 idle controller swaps. The explicit phase ranged
from 380.00 to 387.70 MiB with 497–498 handles after warmup.

A repeat with `--watch-swaps 200` delivered all 997 chunks. Publication to
observed generation took 154.34 ms median and 200.46 ms p95. Activation took
4.42 ms median, 8.39 ms p95 and 62.21 ms worst. Editor changes reached the
next frame counter increment in 17.08 ms median and 31.24 ms p95. The next
1,000 explicit requests took 4.29 ms median and 16.87 ms p95. Private memory
was 380.60 MiB at request 25 and 380.48 MiB at request 1,000. The seven mapped
DLLs stayed constant through all three phases. The 50 controller replacements
ended at 387.72 MiB, up 0.01 MiB from replacement 25.

The long, unbroken multilingual stream initially exceeded the memory budget
even with a constant DLL count. [Text layout](aurora-d/source/aurora/text/layout.d)
now reuses one wrapped layout across measure and paint, with bounded tail
reflow for simple left-to-right appends up to 32,768 code points. Complex
paragraphs use full shaping. The parity tests compare glyphs, runs, lines,
visual clusters and carets against a cold layout.

A separate local check edited a temporary copy of `conversation_module.d`
12 times during a reply, alternating the probe and normal version branches.
The live watcher selected only the transcript. Save to observed generation
took 886 ms median, including 650 ms in the compiler and publisher. This
includes source compilation, which the table above excludes. Frame counters
measure submission and do not establish physical display latency.

### Source edits during a streaming reply

The [Host module builder](aurora-host/tools/build_ui_module.py) now compiles
local imports and the CRT shim into one replaceable object per widget in
the watcher's temporary directory. Each save still compiles the edited D
entry point and links an independent DLL. A change to a transitive import,
the ABI or build flags invalidates the object. [Native build tests](aurora-host/tools/live_module_build_test.py)
compare a clean build with the incremental result and exercise deleted
dependencies, invalid syntax, preserved timestamps and a save during a build.
One-shot and portable builds still compile from scratch.

Lite keeps file, settings and JSON code behind the [transcript reader](apps/opencode-lite-v2/source/opencodelite/transcript.d).
[Host Markdown helpers](aurora-host-core/source/aurorahost/module_markdown.d)
handle inline formatting and fenced code. The watcher maintains the import
graph, waits 8 ms to combine save notifications and reuses a single control
connection. Opening a connection per poll had caused handle growth. During
synchronous paint, the text engine can reuse exclusive buffers for simple
wrapped appends. Layouts handed to retaining callers stay immutable.

The first complete run compiled 125 distinct changes to a paint instruction
in a disposable Lite project. It used the staged development Host, Vulkan at
100% scale, 500 messages and one loopback SSE reply. Watcher startup took
940 ms including precompilation. All 125 saves reused the support object.
The benchmark verified the bytes mapped by Host and a revision marker set
only when the new code drew the populated transcript. Save-to-paint includes
polling. The benchmark cannot measure physical display latency.

| Measurement in ms | Median | p95 | Worst |
|---|---:|---:|---:|
| Save to start of build | 41.66 | 60.31 | 70.65 |
| Compile, link and publish | 234.71 | 303.70 | 341.17 |
| Publication to observed generation | 144.18 | 188.03 | 236.40 |
| Background DLL preparation | 120.86 | 161.01 | 185.87 |
| UI-thread activation of the new DLL | 4.48 | 7.59 | 23.67 |
| Save to observed generation | 423.40 | 539.91 | 573.32 |
| Save to observed paint | 447.18 | 575.27 | 622.25 |
| Editor change to next frame counter increment | 14.84 | 25.55 | 37.08 |

The median save to generation fell 52% from the earlier 886 ms sample.
The two samples used different runs and loads. After warmup, private
memory at edits 25 and 125 was 341.37 and 341.16 MiB. Samples ranged from
341.11 to 348.43 MiB with 499–507 handles and seven mapped private DLLs.
The Settings draft and editor survived. The same reply continued through
300 explicit reloads and finished with all 1,389 numbered Unicode chunks
in order. Private memory ranged from 333.80 to 341.08 MiB after warmup in
that phase. The subsequent 50 idle controller swaps ended at 340.96 MiB,
up 0.01 MiB from swap 25. All three phases kept seven images mapped.

A second run added selection checks after every changed paint and verified
that the persisted reply advanced at each 25-edit checkpoint. Its 175 source
edits reused one support object. Startup took 933 ms and the first save
reached observed paint in 414 ms. Median save to generation was 437.85 ms.
Save to observed paint took 462.42 ms median, 574.92 ms p95 and 627.94 ms
worst. Median activation took 5.54 ms. The two main remaining costs were
compilation and publication at 239.01 ms and DLL preparation at 123.21 ms.

Private memory was 341.60 MiB at edit 25 and 341.25 MiB at edit 175, with
a high of 348.27 MiB in those samples. Handle count went from 507 to 498.
The same stream continued for 400 explicit reloads and delivered all 1,979
chunks in order. The 50 idle controller swaps ended at 341.05 MiB. Seven
private images stayed mapped across all the checkpoints. These are bounded
stress runs on one Windows machine. They do not establish a lifetime limit.

### Reducing save-to-paint time

The [Host compiler](aurora-host/tools/build_ui_module.py) lets a watcher
read the previous generation while DMD compiles a widget. The result is
available before publication. Host module controls and row layout now keep
expensive imports local to the compiled helper functions. The Lite transcript
uses the shared pixel and index comparisons. A successful atomic rename can
immediately start [background preparation](aurora-host-core/source/aurorahost/live_library.d)
via a [publication hint](aurora-host-core/UI-MODULES.md#incremental-source-builds).
Pending work is shared. Independent file polling still handles other tools.

An experiment with private hard links reduced the reported preparation
median to 1.04 ms, but UI activation rose to 72.36 ms and save to paint
reached 696.14 ms. Loading a new image could still stall the UI. Host
keeps separate private files and does the first read on the worker.

The repeat ran the staged Host offscreen with Vulkan at 100%, 500 messages,
175 distinct D saves and 400 additional explicit swaps during one loopback
stream. The window remained drawable throughout. The test read the paint
marker after every edit. Startup took 802.66 ms and the first save reached
paint in 339.25 ms. All saves reused one support object.

| Measurement in ms | Previous median | New median | New p95 | New worst |
|---|---:|---:|---:|---:|
| Save to build start | 45.42 | 31.98 | 43.10 | 54.41 |
| Compile and publish | 239.01 | 189.82 | 232.62 | 309.81 |
| DLL preparation | 123.21 | 115.62 | 149.22 | 193.77 |
| UI activation | 5.54 | 5.27 | 8.51 | 53.27 |
| Save to generation | 437.85 | 363.48 | 447.66 | 573.46 |
| Save to observed paint | 462.42 | 393.38 | 505.59 | 612.20 |
| Editor change to next frame counter increment | 17.59 | 19.16 | 31.87 | 40.45 |

These are separate runs with varying machine load. The hint reduces
waiting before preparation. First read remains expensive and the small
change in preparation time may be run-to-run variation. Private memory at
edits 25 and 175 was 342.12 and 341.22 MiB, peaking at 348.59 MiB in those
samples. Handles went from 507 to 498. The stream delivered all 1,728
chunks in order. Settings, draft and selection checks passed. Seven private
images stayed mapped through the final 50 idle controller swaps, which
ended at 340.83 MiB.

### Rapid saves across two widgets

The [rail view](apps/opencode-lite-v2/source/sessions_module.d) imports
compact row records and a [session source](apps/opencode-lite-v2/source/opencodelite/rail.d).
Storage, JSON, background work, filtering and mutations compile into the
support object. One local DMD compile-only probe reported 479 template
statistics lines and took 424 ms before the split. Afterwards the same
entry produced 30 lines and took 73 ms median across five builds. The
DLL grew from 1,118,208 to 1,121,280 bytes. This change saves compiler
work without shrinking the file. The rail test covers selection, pin,
archive, rename, duplicate and delete with undo after an intervening edit.

[Host batch builds](aurora-host-core/UI-MODULES.md#incremental-source-builds)
stage independent widgets in parallel and check all candidates before
publication. A bad second widget leaves the first untouched. A superseding
save prompts an immediate rescan. Each DLL retains its own activation and
rollback. The controller still waits for the stream to finish.

The first run exercised 125 pairs, 25 superseded saves, 300 explicit
reloads and 50 idle controller swaps. All 1,769 chunks arrived in order.
Both changes were observed after 511 ms median for ordinary warm pairs
and 678 ms after the final save of a burst. Private memory went from
347.88 MiB at round 25 to 340.95 MiB at round 125. Seven images remained
mapped. These timings include two compilations and two independent paints.

In the next 100-pair run, waiting until the first rail edit to build
its imports cost 1,256.92 ms from the first save to both paints. The auto
watcher now precompiles both visible widgets concurrently. In a repeat,
startup took 1,082.29 ms compared with 1,051.94 ms, and the first pair
painted in 456.57 ms. These are individual observations on the same
machine with varying load. Both support objects were reused 100 times.

| Final paired run in ms | Median | p95 | Worst |
|---|---:|---:|---:|
| Ordinary pairs after the first save | 500.14 | 640.27 | 719.77 |
| Final save in 20 bursts to both paints | 629.47 | 809.53 | 844.30 |
| All 100 pairs to both paints | 516.24 | 751.00 | 844.30 |
| Composer edit to next frame counter increment | 15.45 | 27.72 | 41.89 |

The offscreen Vulkan fixture at 100% received 1,397 numbered chunks
during the paired edits and 400 additional reloads. Every paint marker,
mapped image, selection and Settings draft check passed. Private memory
at rounds 25 and 100 was 340.84 and 333.23 MiB, with a sampled high of
347.79 MiB after warmup. Handles dropped from 505 to 497. The 50 idle
controller swaps ended at 340.70 MiB. Seven images remained mapped.

## Next work in priority order

1. **Reduce the cost of rapid saves.** Measure the time spent completing
   superseded builds before the newest edit can start. Compare burst timing
   with the single-widget benchmark and repeat the paired test at 125% DPI.
   Keep state transfer on the UI thread and preserve retirement and rollback.
   Test whether smaller linked images reduce first-read time.
2. **Reduce session-switch stalls.** Profile whole-store encoding, duplicate
   decoding and cold Markdown shaping separately. Publish incremental
   revisions and retain prior measured rows across session changes under a
   memory limit. Repeat scroll and stream workloads at 100% and 125% DPI and
   measure input through presentation, including worst pauses.
3. **Make the central editor useful for larger designs.** Add selection
   from the preview to the corresponding source range, diagnostics with
   line and column, undoable property edits, and saved viewport sizes.
   Start with one form, one master/detail view and one dense keyboard-driven
   tool. Require keyboard traversal, resizing and draft continuity for each.
   The current schema allows 256 nodes and 16 levels. Keep long collections
   in virtualized controls while evaluating those limits with real designs.
4. **Extend app distribution.** The Host [packager](aurora-host/tools/package_host.py)
   now stages a Windows executable, explicit module list, metadata, notices
   and checksums. Lite verifies the extracted archive from a temporary
   directory using its embedded scene and controller. Test a clean Windows
   account without the checkout or build tools. Add support for external
   controller entry points, dependency versions and shared surface producers.
5. **Promote only measured releases.** Run the full Lite standalone gate,
   desktop transition recordings and the [shared window](WINDOW-SYSTEM-EXPECTATIONS.md)
   and [UI](UI-STANDARDS.md) checks against the exact release binaries.
   Keep the historical baseline intact until those checks pass.

## Repeat the focused checks

From the repository root, use a disposable test session. Leave existing
development windows attached to their own runtimes.

```text
python -B aurora/aurora-host/tools/verify_host.py
python -B aurora/aurora-host/tools/live_workflow_contract_test.py
python -B aurora/apps/host-template/verify.py
python -B aurora/scripts/new_app_test.py
```

With the [Lite build targets](apps/opencode-lite-v2/README.md) current,
run these from `aurora/apps/opencode-lite-v2`. To reproduce the release-host
measurements pass `--host build/aurora-opencode-lite-v2-standalone.exe` to
the showcase test. The tests below use disposable data. The watcher tests
also replace development DLLs, so run those between replies.

```text
python -B tools/row_layout_test.py
python -B tests/run_sessions_module_test.py
python -B tests/run_showcase_test.py --messages 2500 --swaps 6 --check-controller --check-popups
python -B tools/run_live.py --stage-host
python -B tests/run_showcase_test.py --messages 500 --swaps 100 --reject-every 1 --check-controller --check-popups
python -B tests/run_showcase_test.py --check-popups --watch-swaps 100 --stream-swaps 1000 --controller-swaps 50
python -B tests/run_showcase_test.py --check-popups --source-edits 175 --stream-swaps 400 --controller-swaps 50
python -B tests/run_showcase_test.py --check-popups --source-edits 100 --paired --stream-swaps 400 --controller-swaps 50
python -B tests/run_live_dev_targets_test.py
python -B tests/run_run_live_watch_test.py
```
