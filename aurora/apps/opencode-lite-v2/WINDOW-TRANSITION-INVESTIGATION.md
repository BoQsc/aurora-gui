# Window transition investigation — 2026-12-10

W16 is implemented and accepted on this desktop configuration. Both maximize
and restore pass actual desktop-pixel review; the full regression gate passes.
Changes remain uncommitted and the existing live host PID 2792 was preserved.
The candidate runs in a separate build. Earlier sections below preserve the
failed experiments; the final W16 section records the current result.

## Findings: W6 and W7

There were two independent problems.

1. `prepareResizeFrame` changed the root bounds but kept `_clientSize` and
   `_framebufferSize` at the old values. `ensureScene` therefore generated an
   old-size scene viewport. `SoftwareRenderer.renderSceneInto` resized the
   supposedly target-sized surface back to that viewport. The trace recorded
   the **window** dimensions and unconditionally marked the image exact.
   The first desktop capture shows content clipped at 1180x780 inside a
   committed 1920x1040 window, followed by a correct Vulkan image.
2. Correcting those viewports produces a correct prepared restore image, yet a
   desktop capture still shows the previous Vulkan layout clipped to the
   restored HWND before the new Vulkan image appears. GDI submission is not
   proof that DWM adopted those pixels. GPU preparation improves this handoff
   but does not make the HWND bounds change and compositor content atomic.

The retained fix generates the scene with temporary target logical/framebuffer
sizes before the native commit. On supporting Vulkan drivers it additionally
creates and renders the exact target swapchain image before committing bounds,
waits for that GPU work, and presents it from WM_SIZE. It uses surface maintenance
with `ONE_TO_ONE`, never a scaled old image. Unsupported preparation reports an
actual reason through `status.resizePreparationFallbackReason`; the selected
renderer and renderer fallback reason remain separately reported.

The Vulkan extension permits target extents before the window changes size;
it does not promise atomic HWND/DWM geometry changes. See the
[Khronos surface-maintenance proposal](https://docs.vulkan.org/features/latest/features/proposals/VK_EXT_surface_maintenance1.html).

## Frame trace check

`tests/run_frame_trace_test.py` **fails** the unchanged strict `< 1000 us` limit.
It now checks both dimensions, both resize events, every allowed size pair,
actual scene/source extents, the presentation API, and exact restored outer
bounds. The `exact` marker depends on the generated extents.

| Measurement | Maximize | Restore |
|---|---:|---:|
| Original baseline: claimed exact first present | 433 us | 539 us |
| Latest standalone trace of candidate | 963 us | 1044 us |
| Isolated full-gate trace of candidate | 1465 us | 1361 us |
| Native desktop recording run | 1092 us | 2745 us |

The original values copied an old-size prepared image and are **not comparable
as exact-frame success**. In the full-gate candidate measurement, 1452 us / 1355 us
of the gap was inside prepared Vulkan presentation. No intermediate client
width/height was submitted in the trace. The desktop can still show an old
surface despite that app-level result.

The full trace is saved locally in
`build/acceptance-snapshot/aurora/apps/opencode-lite-v2/full-verification.log`;
the standalone diagnostic is `build/transition-final-frame-trace.log`.

## Desktop transition check

`tests/run_desktop_transition_test.py` **fails**. It checks desktop pixels,
including edges, rather than host screenshots. `tools/record_window_transition.py`
owns an isolated visible fixture, sends only host control-channel input, and
records Desktop Duplication video alongside QPC-timestamped GDI desktop samples.

The decisive capture is
`build/transition-native-refresh/desktop-lossless.mkv`:

- NVIDIA GeForce RTX 4050 Laptop GPU, 1920x1080 desktop, 60 Hz display.
- Raw acquisition at 60 Hz, offline lossless encoding, 66 encoded frames.
- Frame 18: committed maximized rectangle displays the previous 1180x780 image
  at the new origin, exposing the underlying desktop on the right and bottom.
- Frame 20: the correct maximized image appears.
- Frame 47: the restored image appears; final bounds match the original.
- Frame 18 differs from the correct target over 26.18% of pixels, including
  38.68% of the top region and 26.89% of the bottom region.
- `video-failure-0018.png` preserves the failed window rectangle. `recording.json`
  contains app traces, capture intervals, and window rectangles.

The recording also contains a 34 ms sampling gap and timestamp adjustments.
The checker rejects those gaps. They prevent certification that every refresh
was observed; they do not erase the positive evidence of a captured bad frame.
Video PTS and app/QPC traces are separate clocks; the trace-start request in this
run has a 23.4 ms round-trip interval. Exact sub-millisecond DWM ordering is
therefore **not established** by this recording.

An earlier nominal 120 Hz recording had correct sampled images. A decoder
initially duplicated output frames, yielding an inflated 180-frame count.
Decoding without frame-rate conversion confirms 119 encoded frames, and the
cadence check exposes missing samples. That run cannot establish seamlessness.
The checker now preserves original frames and validates capture cadence.

## Maximize and restore check

`tests/run_maximize_restore_test.py`: **passed** settled image/size checks.
This check is not evidence that the intervening desktop transition is correct.
The final native recording and frame trace also confirm restored bounds
`(370,130,1180,780)`.

## Drag move check

`tests/run_drag_move_test.py`: **passed**, including 24 owner-driven moves and
the restored-size bound. Static modal-move guard also passed. This run checks
the settled moved image; continuous desktop movement and interactive resize
remain separate visual acceptance work. W10 remains unverified.

## UI standards check

`tests/run_ui_standards_test.py`: **passed** tested hover cursors for commands,
settings, sessions, composer, static text and settings-popup controls.

## Visual standards check

`tests/run_visual_standards_test.py`: **passed** layout/clipping audits at
1180x780 and 980x720. These audits do not prove transition correctness.

## Earlier full verification check

`verify.py --full`: **failed at W3**, after passing HTTP/session behavior,
features, Enter submission, live module swaps, UI/visual standards, CLI,
controller supervision/restart/recovery, drag, and settled maximize/restore.

It ran in a source snapshot under `build/acceptance-snapshot`, with its own
binaries and modules, because the production host executable is running.
No tests or limits were skipped or relaxed. An initial incomplete snapshot
missed the `image_io` helper; the corrected full run includes that dependency
and reaches the frame-trace assertion.

Release checks after that failing gate were run independently: single-instance
and crash-journal checks passed; standalone packaging built successfully.
The standalone is 6,006,883 bytes, WINDOWS subsystem 2, with icon resources and
OS-only imports. Five warm startup measurements were 270.8, 286.1, 314.3, 277.2,
283.4 ms; median **283.4 ms**, within both the 350 ms gate and W14's 500 ms budget.

## Earlier candidate and unresolved presentation handoff

The earlier candidate was **unaccepted**. The pre-render path corrected source
generation and avoids the normal CPU-to-Vulkan bridge on this device, but the
captured stale maximize frame remains. A monitor-sized backing allocation and
a staged GDI bridge did not improve the limiting measurements and were removed.
The original Vulkan selection, frame trace, DWM policies and owner-driven move
work were preserved.

That path did not guarantee a coherent desktop transition or `<1 ms`
presentation on this configuration. This observation does not establish an
unavoidable platform limitation, and the timing failure does not establish the
cause of the visual glitch. Native Windows maximize remains rejected by the
prior oversized bounds / 10.65 ms result. The expectations remain mandatory;
this document does not waive them or declare the flicker fixed.

## Transition-ownership follow-up

The user clarified the target: the background should reach the final desktop
bounds immediately, while the live UI moves smoothly into place. That is W16.
At this point the host had no app-owned maximize layout animation. Finishing a new
static frame sooner does not implement that behavior.

One specific native policy was tested instead of further speed tuning.
Frameless `WM_NCCALCSIZE` returns zero; Windows documents that this preserves
the old client image at the new upper-left corner. `SetWindowPos` also permits
saving/copying client bits unless `SWP_NOCOPYBITS` is specified. Sources:
[WM_NCCALCSIZE](https://learn.microsoft.com/en-us/windows/win32/winmsg/wm-nccalcsize),
[SetWindowPos](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-setwindowpos).

The experiment added only `SWP_NOCOPYBITS` to frameless `setWindowBounds`.
The first recording showed no stale rectangle despite slower Vulkan presents.
Repeated three-cycle recordings rejected it as a complete solution:

- Baseline: `build/preservation-baseline-correct-buttons`, 171 encoded frames;
  stale target-size images were captured at video frames 23, 86, 121 and 154.
- With the flag: `build/preservation-no-copybits-correct-buttons`, 192 encoded
  frames; video frame 55 still shows the old maximized layout clipped into
  restored bounds (18.35% mismatch), and a GDI sample catches an incomplete
  maximize image. The first run alone was not representative.
- Both captures have cadence gaps, so neither certifies every display refresh.
- The flag change was removed. It does not isolate a sole cause, and it does
  not justify either a speed diagnosis or a claim that Windows cannot do better.

The repeated test also exposed an input-fixture defect: after maximize, the old
restore-click x coordinate landed in the title area, relying on accidental
double-click behavior. Recorder, frame-trace and settled maximize tests now
query the moved caption button before every restore. The recorder supports
multiple full cycles and preserves microsecond video time bases.

A structural probe then moved Vulkan presentation to a child HWND while an
ordinary parent owned the background. Two early recordings were covered by
another application and are invalid; the recorder now detects occlusion. An
uncovered two-cycle capture (`build/background-host-probe-visible`, zero
occluded GDI samples) still failed: video frame 53 shows a clipped maximized
image at the old origin during restore, followed by the correct restored frame
54. It also has a 46 ms cadence gap. Independently resizing parent and child
did not establish a coherent visual transaction. That prototype and its
temporary visibility override were removed; no additional native window
behavior from these experiments remains in source.

Implementation direction: own the full background and content motion
explicitly. A valid animated frame has the final client extent and freshly
rendered controls at intentional positions. It is not a scaled/cropped
pre-resize window image. Introducing that motion will require animation-aware
pixel checks; the current static-scene checker must not simply be relaxed to
accept an arbitrary intermediate image.

## W16 implementation — current result

The accepted architecture separates the input/taskbar HWND from its Vulkan
composition source. A source is a fixed-size, nonactivating tool window with no
caption, taskbar entry, or input. It renders a live Vulkan scene. DWM's live
composition relationship maps identical source/destination pixel rectangles;
there is no image scaling or captured-window proxy.

For each transition, the renderer prepares the next source on the same Vulkan
device, queues the complete image, and lets DWM finish staging it while the old
source remains displayed. The resize transaction switches the live composition
source inside WM_SIZE. Old swapchains and source windows retire after the switch
and presentation fences. Newly revealed HWNDs and independent region/move
transactions had still shown blank or mismatched rectangles, so those paths
were rejected and removed.

Every scene clears the full committed target background. Fresh child layout
eases into place over 180 ms, including the caption. Restore begins with a fitted
inset so controls stay inside the smaller window. Fonts and cards are drawn at
native pixel resolution throughout. Window bounds never interpolate.

The trace distinguishes GPU queue time (`queuedMicros`) from the later
`stage=visible-commit` timestamp. The latter is a visibility handoff, not another
vkQueuePresentKHR call. This distinction prevents a pre-render architecture
from silently relabelling an earlier GPU operation as a new present.

### Desktop recordings

- `build/w16-acceptance-1`: **pass**, 56 actual desktop updates, zero missed
  updates, zero glyph/edge mismatch, 21 maximize poses and 10 restore poses.
- `build/w16-acceptance-4`: **pass**, final candidate and trace schema; see
  `recording.json`, `w16-results.json`, and `desktop-lossless.mkv`. All 60 native
  updates survived encoding, with zero missed updates, zero glyph/edge mismatch,
  17 maximize poses and 12 restore poses. Its visible-commit gaps are
  **0.389 ms / 0.092 ms**; full-gate timing is reported separately below.
- Captures 2 and 3 have clean inspected pixels but are **rejected** because DXGI
  reports accumulated missed updates. Their evidence remains on disk.

These are real DXGI Desktop Duplication images, encoded losslessly as RGB after
capture. Native update counts must match decoded video counts. Missed updates
reject the recording; unchanged desktop intervals require no invented frames.
The earlier fixed-rate capture's cadence check remains strict for old captures.
All accepted runs used 1920x1080, a 1920x1030 work area, 144 Hz, and 125% DPI.
Restore returned to physical bounds `[222,27,1475,975]` exactly.

### Frame trace check

Before: full gate **1.465 ms maximize / 1.361 ms restore**, plus actual stale
desktop frames. After: full gate **0.117 ms / 0.090 ms** to visible commit, with
GPU images queued before resize, exact target viewports, and no intermediate
native widths or heights. The desktop recordings provide the visual proof.

### Maximize and restore check

Pass: settled bounds/images, exact physical restore, reachable edges, and the
separate desktop transition checks above.

### Drag move check

Pass: 24 owner-driven moves retain a complete frame. The static modal-move
guard passes. W16 introduces no WM_NCLBUTTONDOWN/HTCAPTION move loop.

### UI standards check

Pass: existing cursor, interaction, field, popup, and hover checks.

### Visual standards check

Pass: existing visible-control clipping/layout audit at 1180x780 and 980x720.
The motion unit tests also cover growing, shrinking, and minimum-size layouts.

### Full verification check

`verify.py --full`: **pass** in the isolated source snapshot. No checks or
thresholds were disabled. Log:
`build/acceptance-snapshot/aurora/apps/opencode-lite-v2/full-verification-w16-final.log`.
The first W16 full run passed functional checks but exceeded the existing
350 ms startup threshold (378.5 ms median); that failure remains recorded.
The final complete run measured **338.2 ms** (325.8, 338.2, 393.5, 330.7, 345.4).
The standalone is **6,034,019 bytes**, WINDOWS subsystem 2, with icon resources
and OS-only imports. The accepted binary is copied to
`build/w16-candidate/aurora-opencode-lite-v2-standalone.exe`.

This verifies the recorded display configuration. Interactive resize W10 and
other DPI/monitor/driver combinations remain separate validation work; these
results do not claim universal compositor behavior. The live host was not
replaced or restarted.

Final preservation check: PID 2792 still owns its titled window and Windows
reports it responding. A read-only probe to its configured control port 8792
was refused; no live-host repair, restart, or deployment was attempted.

## Responsiveness follow-up — W1/W16/W17

The user's W16 preview later reported `renderer=Software`, with the reason
`the hardware renderer produced no frame for 180 paints`. A separate source
lifecycle reproduction showed that an internal presentation HWND accepted a
shell minimize request and ceased to be drawable. The source now rejects the
ordinary minimize command and immediately restores itself at the bottom of the
z-order if the shell minimizes it directly. The user-facing window still
minimizes normally. The software-fallback threshold remains unchanged.

The caption also moved with content for the full 180 ms, making the window look
as though maximization was still underway. Caption bounds and hit targets now
commit immediately; only content reflows. The 180 ms content duration is unchanged.

Painting short wrapped module labels repeatedly shaped text even when it still
fit on a single line. The host now reuses width-independent shaping in that case.
Narrow and multiline labels retain ordinary wrapping. Unit tests compare glyphs,
carets and measured dimensions against uncached layout across several widths,
including bidirectional and multiline text. No bitmap/text scaling was added.

### Frame timing and desktop recordings

The stricter W17 check rejects active-motion frame gaps longer than two refreshes
with a 60 Hz frame-time floor. It excludes idle frames after the first settled
frame, rather than misclassifying later hover/tooltip work as animation stalls.

| Capture | First moving frame | Maximum active interval | Result |
|---|---:|---:|---|
| `build/w16-motion-baseline` | 34.979 ms | 34.979 ms | Fails W17 |
| `build/w16-motion-final` maximize | 13.458 ms | 13.503 ms | Pass |
| `build/w16-motion-final` restore | 5.639 ms | 8.311 ms | Pass |

The accepted updated-host recording contains 60 real desktop updates, zero missed
updates, zero glyph/edge mismatch, and Vulkan throughout both transitions. These
captures use the same 125% DPI desktop geometry. The recorder no longer exports
prepared CPU images inside the click handler by default; `--capture-prepared`
is an explicit diagnostic option. Layout references are still generated after
recording, outside the measured transition.

The packaged release also passes the source lifecycle/repaint test. Its additional
`build/w16-motion-release` capture was at 100% DPI and measured first moving frames
of 4.019/3.894 ms, but it is **not accepted**: DXGI reports two missed updates and
a fullscreen application obscures frame 43. The untrimmed failed capture remains
on disk. These numbers are not used as a like-for-like improvement claim.

### Vulkan lifecycle check

`run_presentation_lifecycle_test.py` passes on both the updated host and packaged
release. It uses the host control channel to exercise only its own window/source
lifecycle and requires a fresh Vulkan queue-present after each probe. The initial
external-window version of the test was rejected by the unchanged desktop-input
guard; it was replaced with this host-owned probe, without relaxing that guard.

### Text layout check

The text-layout unit suite passes: 19 modules. Fitting-label cache reuse preserves
the uncached glyph/caret output; narrow and multiline examples still wrap.

### UI and visual standards checks

The full gate passes the cursor/interaction and visible-control clipping audits.
The caption controls remain reachable at their final edge throughout motion.

### Full verification check

`verify.py --full` passes, including the new lifecycle test, on the isolated source
snapshot. The build guard now checks exact executable paths and fails closed if
it cannot inspect a matching process, protecting the running preview while allowing
a separate snapshot build. No lock guard or test threshold was disabled.
Log: `build/acceptance-snapshot/aurora/apps/opencode-lite-v2/full-verification-w16-smooth-final.log`.
Latest visible-commit gaps are 0.118/0.416 ms; startup median is 348.9 ms. The package
is 6,040,163 bytes with OS-only imports, WINDOWS subsystem and icons.

### Preview handoff

After validation, an announced controlled restart replaced only the minimized W16
preview (PID 6884) through its graceful close command. Its existing state directory
was reused. PID 8620 now runs `build/w16-smooth-release` in the background with
Vulkan, no fallback reason, and all four UI modules loaded. No other application's
window was brought forward or closed. The package includes all four required DLLs
and an `acceptance.json` with binary/module hashes and verification references.

## Shared-standard promotion and remaining lifecycle case

The host implementation was committed as `47fafe5`. Its common contract is now
maintained in `aurora/WINDOW-SYSTEM-EXPECTATIONS.md` and `aurora/UI-STANDARDS.md`;
the Lite documents retain product evidence instead of a competing common policy.

Subsequent opening/visibility checks exposed a remaining W1 gap: prolonged hiding
and fullscreen focus changes still produced the 180-deferred-paint software
fallback in previews 8620 and 11472. The internal-source minimize regression
passing does not prove complete occlusion recovery. That case remains open and
must not be described as certified, silently accepted as a renderer failure, or
hidden by forcing software.

A background `--no-activate` launch also prevented ordinary activation/taskbar
behavior. A normal user launch must omit that diagnostic flag. Foreground PID
and actual desktop pixels, not process existence or a restored rectangle, are
required when confirming a user-requested open. A fullscreen application can
regain focus after a successful activation, so the final observed state matters.

The final visible preview handoff used a normal launch with all four DLLs while
the previous window remained visible, then gracefully closed the older preview.
It presented the UI and reported Vulkan. These observations preserve the measured
foreground baseline; they do not waive W1 occlusion recovery or claim every host
application and display configuration is already compliant.

## W7/W16 native handoff investigation, 2026-12-10

The reproduced failure is an old-width caption/edge in the first maximized
desktop image, despite a sub-millisecond application trace. The desktop checker
now independently compares the stable minimize and close glyphs. A missing
caption cannot disappear inside the whole-window pixel error budget. It also
checks the actual native hit-test result for an owned display view: the view
must return HTTRANSPARENT to leave input with the canonical owner. Merely
receiving a different HWND from WindowFromPoint does not establish interception.

Moving the thumbnail switch before SetWindowPos or into WM_WINDOWPOSCHANGING
was rejected: restore could display its smaller layout inside the old native
bounds. An alternative replaces thumbnails with untitled, disabled,
nonactivating Vulkan display windows owned by the canonical input/taskbar
window. The owner bounds and old/new view visibility are submitted in one
EndDeferWindowPos batch. This remains an experimental source change, not a
certified or deployed fix.

The first owned-view capture passed. Repeated captures exposed an intermittent
empty first frame. Finalizing staging visibility/region before rendering passed
two cycles in `build/performance/w7-stable-view`, but the repeat in
`build/performance/w7-checks/desktop` failed again. Preserve both recordings.
The later topology candidate explicitly preserves the owner group's z-order
and topmost state. Its recording attempts in `build/performance/w7-topology.log`
and `w7-topology-retry.log` stopped at DuplicateOutput with E_ACCESSDENIED
(0x80070005), before recording any transition. These are capture failures,
not pixel passes. No capture restriction was bypassed.

The isolated topology full check passed the functional/module/UI/visual tests,
owner-driven drag, maximize/restore state, exact Vulkan trace, source lifecycle,
and genuine WSI backpressure recovery. The trace gaps were 0.150/0.237 ms,
with no intermediate sizes. The canonical-HWND WSI fixture recorded 713 real
deferrals and required fresh Vulkan frames after recovery; owned display views
can remain WSI-drawable while hidden, so their lifecycle is tested separately.
The packaged zero-CRT build is 6,055,011 bytes. The full check **failed** its
unchanged 350 ms startup gate at 531.1 ms. Log:
`build/performance/w7-checks/full-verification-topology.log`.

A sequential startup comparison then measured 460.7 ms for the previous W1
package and 442.3 ms for the topology package; both fail the gate. Temporary
instrumentation confined to the isolated diagnostic build measured Vulkan
initialization, not a renderer replacement: instance setup took 205-320 ms,
device creation another 77-117 ms, and swapchain/pipeline creation 19-20 ms.
Those debug-build phases do not certify release startup or identify a driver
root cause. Raw results are `w7-startup-comparison.json`,
`w7-startup-profile.json`, and `w7-vulkan-profile.json` under `build/performance`.
No timing threshold was changed.

The user's live process remains on the previously applied W1 availability
build, with Vulkan, no fallback reason, and its existing session/draft. The
experimental W7 handoff has not been applied to that process. Deployment still
requires successful repeated desktop recordings in both directions, a passing
release gate, and one controlled restart that preserves state. The live watcher
continues handling UI/controller edits without a core restart.

## W7 DirectComposition acceptance

The early native-window batch was not a compositor transaction. Repeating its
recording exposed an empty 1180x780 owner backing at the new origin before the
1920x1040 target image appeared. Explicit z-order handling also reproduced
ERROR_ACCESS_DENIED when DeferWindowPos referenced a foreign window. Referring
only to the previous owned view fixed that rejection but did not eliminate the
empty frame. Visible offscreen staging and a post-bounds DwmFlush were also
rejected; the latter delayed the first trace commit by 14–19 ms. These failures
remain in `build/performance/w7-owner-order-2`, `w7-live-offscreen-3` and
`w7-composition-fence`.

The accepted shared implementation uses a fixed transparent composition canvas
and cloaked, fixed-capacity Vulkan source HWNDs on the same GPU device.
DirectComposition wraps the live top-level rasterization. Source content,
integer position and viewport clip change in a single visual transaction;
native owner bounds are retained for input, focus and the taskbar without an
old-size redirection bitmap. No visual transform or bitmap scaling is used.
The [DirectComposition transactional model](https://learn.microsoft.com/en-us/windows/win32/directcomp/basic-concepts#transactional-composition)
defines the frame-level grouping that a native HWND position batch lacked.
[Window wrappers](https://learn.microsoft.com/en-us/windows/win32/api/dcomp/nf-dcomp-idcompositionvisual-setcontent)
and [source cloaking](https://learn.microsoft.com/en-us/windows/win32/api/dcomp/nf-dcomp-idcompositiondevice-createsurfacefromhwnd)
keep the renderer source live without displaying another app window.

Property preparation precedes the native resize; only Commit remains after it.
Retirement waits for compositor ownership and Vulkan fences after active motion,
so resource cleanup does not stall the first moving frame. A new caption action
can interrupt motion and finish the earlier handoff before preparing its next
source. The rapid-transition regression requires eight alternating changes and
exact restored physical bounds. Rejected native commits cancel prepared state
and restore the previous layout/caption state rather than leaving target-sized
UI in old native bounds.

Three final debug-bundle recordings passed six maximize/restore cycles: 49,
101 and 83 native updates, zero missed acquisitions and zero glyph/edge/caption
mismatches. Transaction gaps were 0.218–0.347 ms. The packaged zero-CRT release
then passed 90 updates (0.311–0.396 ms), and the exact plugin/four-module live
bundle passed 78 updates (0.276–0.414 ms). These captures use 100% DPI, 60 Hz,
1920x1080. The independent generated native host app passed 92 desktop updates
at 125% DPI/144 Hz, with 0.277/0.341 ms gaps and no missed updates or glyph/edge/
caption mismatch. Captures rejected for missed updates remain rejected.

The Lite `verify.py --full` passed on the compositor snapshot: all functional,
module, UI, visual, drag, bounds, frame-trace, lifecycle and WSI checks, plus
OS-only imports/icons and startup. Warm median was 324.0 ms; the package was
6,073,443 bytes. Log: `build/performance/w7-compositor-full.log`.

The live update gracefully closed owned PID 21792 and launched PID 5052 from
the tested controller/DLL bundle. The existing session directory, draft and
selection were preserved, all four modules loaded, and fresh frames reported
Vulkan without fallback. Proof and hashes: `build/performance/w7-live-applied.json`.
The source watcher remained active. Further native field-state improvements
for the authoritative template are covered by its scene/code-reload tests and
the final foundation gate; their final bundle evidence is recorded separately.

The canonical native starter is `apps/host-template`; `scripts/new_app.py`
generates it by default. A separate generated app passed actions, state, scene
reload, controller reload and invalid-syntax recovery on one host PID. The shared
scene registry now preserves native field text/selection/scroll for unrelated
scene edits, while explicit authored/controller values take priority. Actual
starter pixels also meet the 3:1 control-boundary/focus contrast gate.

### Final template delivery

`build/performance/authoritative-foundation-final.log` passes the complete
foundation gate and Lite `verify.py --full`. Warm startup median is 323.2 ms
(348.8/343.2/318.5/323.2/307.4), within the unchanged 350 ms limit; the zero-CRT
package is 6,073,955 bytes. All 139 native source files are identical to the
verified snapshot. Optimized starter/generator checks also pass after selecting
release builds as the shared runner default.

Final desktop evidence uses 1920x1080, 125% DPI, 144 Hz:

| Recording | Native updates | Maximize / restore gap | Outcome |
|---|---:|---|---|
| `authoritative-release-desktop-1` | 72 | 0.306 / 0.338 ms | Accepted |
| `optimized-live-desktop-3` | 71 | 0.489 / 0.290 ms | Accepted |
| `optimized-starter-desktop-1` | 72 | 0.283 / 0.263 ms | Accepted |

Every accepted recording has zero missed acquisitions and zero glyph, edge and
caption mismatch. Both transitions retain fixed native bounds, exact target
first frames and fresh unscaled layout motion. Earlier debug/optimized captures
with missed DXGI updates remain rejected, even when their captured pixels pass.
These are compositor-submission gaps, not physical scanout measurements.

Owned live PID 5052 was gracefully replaced with PID 17724 from the exact
`optimized-live-desktop-3` executable/plugin/four-DLL bundle. Draft, selection,
session directory and watcher PID 8856 were preserved. All four modules loaded;
Vulkan reports no fallback. Desktop pixels confirm the app is visible. The old
host still reported 100% DPI; the replacement correctly uses 125%, so the prior
832-pixel physical height is clamped to the 850-pixel minimum (680 logical).
Position and width are preserved. Proof: `build/performance/authoritative-live-applied.json`.
The [baseline manifest](../../HOST-BASELINE.json) pins hashes and acceptance scope.
