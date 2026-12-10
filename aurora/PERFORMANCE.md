# Shared foundation performance

Measured on Windows on 2026-12-10, starting from `2bf3294`. These changes belong
to the shared `aurora-d` and `aurora-host-core` paths, so host applications
inherit them. They do not change the W16 transition geometry, motion curve,
renderer selection, or native window behavior.

## Changes and ownership

- Recycle CPU geometry and image-command storage when the host rebuilds an
  owned draw list. `DrawList.resetForReuse` explicitly ends the lifetime of
  borrowed array views. Vulkan copies these arrays into versioned GPU buffers
  during submission; software consumes them synchronously. Do not recycle them
  while another CPU consumer still owns a view. Public `reset` retains its
  previous behavior for callers retaining old array contents. Reusable buffers
  retain their peak capacity until their owner is discarded.
- Clear obsolete image-command references before reusing storage, including
  when the next frame has fewer or no images.
- Draw an untruncated label from its existing const text slice. Allocate a new
  string only when truncation actually constructs a shortened label.
- Wake the UI service when TCP commands arrive, as the stdin transport already
  did. Coalesce pending commands into one notification per queue batch. Capture
  the native wake delegate on the UI thread before starting transport workers.
- Expose `frameStats` through the diagnostic control channel: native ticks,
  frames/deferrals, uploads, compositor builds, latest phase timings, and actual
  renderer/fallback state. These are not scanout measurements.

## Measurements

The label benchmark warms 500 frames, then measures five samples of 10,000
640x200 label-frame builds with DMD `-O -release`. The original executable was
built before the optimizations and retained for comparison.

| Work per 10,000 label frames | Before | After |
|---|---:|---:|
| Median elapsed build time | 270.343 ms | 174.495 ms |
| Allocated bytes on the benchmark thread | 95,040,416 | 416 |

This is **35.5% less frame-building time** in this workload and over 99.99% less
allocation. It is not a GPU throughput or whole-application CPU claim. Baseline
and candidate text images, including ellipsis and bidi text, have identical
SHA-256 hashes at both 96 and 120 DPI.

The command benchmark uses an isolated minimized Vulkan host, a persistent
loopback connection, and 50 requests/second for three seconds. Three alternating
A/B runs avoid measuring connection/thread creation as command processing.

| Warm command round-trip | Before | After |
|---|---:|---:|
| Run medians | 5.0385 / 4.1110 / 3.2767 ms | 0.2791 / 0.2954 / 0.3077 ms |
| Worst request across the three runs | 9.0327 ms | 1.3155 ms |

The median of run medians fell from 4.1110 to 0.2954 ms, about **93%**. No
frames were presented in this minimized workload. This measures transport and
UI service latency, not input-to-pixel latency or transition smoothness.

Two quiet startup samples from the package directory had medians of 348.40 and
348.20 ms. The initial two full Lite checks failed the unchanged 350 ms
startup gate at 359.8 and 654.3 ms. A subsequent matched
comparison from the app project directory measured 421.52 ms for the unchanged
baseline and 396.12 ms for the candidate. Startup is variable and currently
over budget in those samples; quiet samples do not waive failed runs. The later
W1 full-check result is recorded below.

## Regression checks and remaining limits

`drawlist-reuse-test`, included in the foundation verifier, checks public
borrowed-array lifetime, storage reuse, and actual pixel equality for 72 changing
frames containing text, RGB/RGBA images, geometry, and clips at 100/125/150% DPI.
Headless rendering, public API checks, and 19 text/layout unit-test modules pass.
Text integration with Calibri and Arial passes 47 checks; four optional CFF/CJK
fixture checks remain skipped because their fonts are unavailable. InterVariable
is not a suitable fixture for the test's required standard Latin ligatures.

Longer full-host CPU results are **not accepted as a performance improvement**.
One baseline run reproduced the known W1 failure under occlusion: after 180
deferred paints it switched to software with reason
`the hardware renderer produced no frame for 180 paints`. The benchmark saves
the failure and fails when any measured phase leaves Vulkan. The original
buffer/service changes did not resolve that lifecycle defect. The W1 follow-up
below addresses the reproduced availability failures.

Both full Lite runs pass the functional/module/UI/visual checks, owner-driven
drag, maximize/restore bounds, exact Vulkan frame trace, and source lifecycle
checks before failing startup. Maximize/restore visible-commit gaps were
0.224/0.077 ms in the first trace and 0.163/0.487 ms in the second. These are
application-level measurements.

**Desktop acceptance remains failed on both builds.** Actual DXGI recordings
and reviewed pixels show the same old-width caption in the first maximized
desktop image, with a 23.18% edge-region mismatch. The baseline recorded active
motion gaps of 29.349/20.845 ms and six acquisitions with missed updates. The
candidate recorded 20.827/13.916 ms and two acquisitions with missed updates.
Both recordings used Vulkan. These single rejected recordings cannot establish
a cadence improvement or smoothness pass. Keep W7/W16/W17 and the W1 occlusion
failure open. No running user host was rebuilt, stopped, or restarted.

Local raw evidence is retained under:

- `aurora-d/build/performance/text-baseline.jsonl` and `text-reuse.jsonl`, with
  the baseline/candidate PPMs in their sibling folders.
- `apps/opencode-lite-v2/build/performance/persistent-{baseline,candidate}-*.json`.
- `apps/opencode-lite-v2/build/performance/startup-comparison.json`.
- `apps/opencode-lite-v2/build/performance/startup-project-cwd.json` for the
  later matched project-directory comparison.
- `apps/opencode-lite-v2/build/performance/quiet-baseline-0.json` for the rejected
  software-fallback run. Earlier full-host runs overlapped compilation and are
  also unsuitable for a CPU improvement claim.
- `apps/opencode-lite-v2/build/performance/verification/aurora/apps/opencode-lite-v2/`
  for isolated full-verification logs and the compiled package.
- `apps/opencode-lite-v2/build/performance/desktop-candidate/` and its sibling
  log for the rejected desktop recording: 80 native updates, two missed-update
  acquisitions, a 20.827 ms active motion gap, and one stale-caption/edge frame.
  Its 0.362/0.161 ms app-level visible-commit gaps do not establish a desktop
  pass. `desktop-baseline/` and its sibling log retain the corresponding rejected
  unchanged-baseline recording, including the same first-frame caption defect.

## Repeating measurements

### W1 follow-up: preserve Vulkan during presentation backpressure

The new native-source test first reproduced an immediate fallback with
`The Vulkan surface has no drawable extent`. The zero-extent exception and
generic 180-paint fallback both incorrectly treated temporary availability as
GPU failure. The shared renderer now keeps the scene pending, reports the
availability reason/VkResult, and creates a drawable swapchain when the surface
returns. GPU/API failures still throw and trigger automatic fallback with the
actual error. No renderer result is faked and no test limit is weakened.

The first candidate run sustained **644 real WSI deferrals** across a four-second
native source pause, retained Vulkan, and required fresh Vulkan submissions
after recovery. Baseline/candidate raw reports are
`apps/opencode-lite-v2/build/performance/w1-before-unavailable.json` and
`w1-after-unavailable.json`. The test is now in the Lite verification gate.
This is availability-recovery evidence, not a DWM pixel or universal fullscreen
certification. Earlier desktop and startup failures remain recorded above.

The final W1 source snapshot passes **`verify.py --full`**, including all module,
interaction, frame, lifecycle, package, and startup checks. Startup median is
**340.5 ms** against the unchanged 350 ms limit; the five samples are
340.5/360.9/336.1/338.7/391.1 ms. The full-check maximize/restore visible-commit
gaps are **0.095/0.094 ms**. Its WSI test records 643 deferrals; an additional
test of the actual zero-CRT package records 639 and resumes fresh Vulkan frames.
The live app has been updated with the same shared fix, with its draft and state
preserved and the UI/controller watcher retained.

Full logs and raw data are in
`apps/opencode-lite-v2/build/performance/w1-checks/`. The matching before/after
desktop recordings remain rejected: both contain the first old-width caption
and 23.18% edge-region mismatch. The after recording also has a 17.770 ms active
motion gap. W1 recovery is improved; W7/W16 desktop acceptance is still open.

### Benchmark commands

Build the text benchmark from `aurora-d/`:

```text
dmd -O -release -i -Isource -of=build/interface-text-reset.exe tests/benchmark_interface_text.d
dmd -O -release -version=ReuseBuffers -i -Isource -of=build/interface-text-reuse.exe tests/benchmark_interface_text.d
build/interface-text-reset.exe build/performance/text-reset
build/interface-text-reuse.exe build/performance/text-reuse
dub run --config=drawlist-reuse-test --compiler=dmd
```

Both commands on current source include the const-text change. Comparing the
complete before/after change requires the original baseline source or saved
baseline executable; the versions above isolate the storage-reuse mechanism.

From `aurora/`, point the host benchmark at a complete isolated package:

```text
python -B scripts/benchmark_foundation.py --host <host.exe> --out <results.json>
python -B scripts/benchmark_foundation.py --host <host.exe> --out <service.json> --phases minimized-ping
```

The default workload measures minimized, restored idle, ping, and label-update
phases. It requires Vulkan throughout and records CPU time, counters, command
latencies, and frame-phase timing. Run A/B sequentially on the same display and
renderer without concurrent compilation. Investigate failed or contaminated
runs; do not lower acceptance limits or silently include software results.

## Rejected native handoff candidate and startup follow-up

The W7 native-owned-view candidate is not deployed or desktop-certified. Its
full isolated check passed the functional, module, UI, visual, drag, state,
frame-trace, lifecycle, and WSI recovery checks, then failed the unchanged
350 ms startup gate at **531.1 ms**. A sequential comparison measured medians
of **460.7 ms** for the previous W1 package and **442.3 ms** for the candidate;
both remain over budget. These runs do not establish an accepted startup gain.

Temporary instrumentation in an isolated debug build measured 205-320 ms for
Vulkan instance setup, another 77-117 ms for device creation, and 19-20 ms for
swapchain/pipeline creation. That locates time in the measured initialization
path; it does not identify a driver cause or certify release performance.
No diagnostic instrumentation was added to the live host.

The owned-view desktop checker caught intermittent empty first frames after
an initially passing recording. Later topology recordings were blocked before
capture by DuplicateOutput E_ACCESSDENIED (0x80070005). App trace gaps of
0.150/0.237 ms are therefore not evidence that the desktop artifact is fixed.
Raw data and the full log are under
`apps/opencode-lite-v2/build/performance/w7-*`; see the
[investigation](apps/opencode-lite-v2/WINDOW-TRANSITION-INVESTIGATION.md#w7w16-native-handoff-investigation-2026-12-10)
for the candidate and rejected-capture history. At that investigation stage the
live app retained the W1 build. The accepted replacement is recorded below.

## Accepted compositor and template

The fixed-canvas DirectComposition implementation passes repeated actual desktop
recordings of maximize and restore. Vulkan remains the renderer; one visual
transaction changes live content, integer position and exact viewport clip.
No old-size owner bitmap is exposed. Source/GPU retirement follows compositor
completion after motion rather than blocking its first frame.

Accepted evidence includes three repeated two-cycle debug recordings, the
zero-CRT release, the exact live controller/four-module bundle, and a separate
generated native host app at 125% DPI/144 Hz. All accepted captures contain zero
missed DXGI updates and pass glyph/edge/caption checks. Details and rejected
captures are retained in the
[acceptance report](apps/opencode-lite-v2/WINDOW-SYSTEM-EXPECTATIONS.md).

The first compositor Lite full gate passed at a 324.0 ms warm startup median.
A later foundation run passed the functional/window checks but failed startup
at 528.1 ms. Sequential samples also slowed on the previous compositor package
(573.4 ms) and the template-core package (549.8 ms), so that comparison does not
establish a template regression. Normal-close cleanup did not remove the slow
samples. No startup threshold, rendering path or measurement endpoint changed.

Temporary instrumentation in an isolated optimized diagnostic build measured
15–16 ms for fonts, 15–17 ms for native setup, 152–196 ms for Vulkan setup,
27–34 ms for scene/widget construction and 64–68 ms for the first complete
frame. The same final zero-CRT package subsequently measured a 315.4 ms warm
median with all five samples below 350 ms (299.7/324.2/315.4/303.5/342.9 ms).
These observations show variability; they are not an accepted startup speedup
or a diagnosed driver cause. Diagnostic instrumentation was confined to the
isolated build and was not deployed.

The native starter and a freshly generated application pass actual layout,
rendered control/focus contrast, state, actions, same-PID scene/controller edits,
selection preservation and syntax-error recovery, including clean runner exit.
Native field drafts now survive unrelated scene changes in shared host-core;
explicit authored/controller values take priority. The final foundation log and
delivered bundle are retained with the release evidence.

The final foundation gate passes on the same 139 native source files as the
delivered bundle: **323.2 ms** warm startup median
(348.8/343.2/318.5/323.2/307.4 ms), **6,073,955 bytes**, unchanged 350 ms limit.
Log: `apps/opencode-lite-v2/build/performance/authoritative-foundation-final.log`.
The shared starter runner now defaults to an optimized build while retaining
same-PID scene/controller reload. Its checks and the generator check pass.
Final optimized live/starter desktop recordings at 125% DPI/144 Hz contain
71/72 native updates, no missed acquisitions, and no glyph/edge/caption mismatch.
The [baseline manifest](HOST-BASELINE.json) records exact artifacts and scope.
