# Aurora Host window system standard

This is the authoritative window contract for every program and application
using the superseding `aurora/` host foundation. It supersedes app-local window
policies, including OpenCode Lite's earlier standards. The companion
[UI standard](UI-STANDARDS.md) governs controls and composition.

The accepted OpenCode Lite behavior is the shared baseline: the window and its
caption reach the final bounds immediately, the entire client is covered with
the app canvas, and live content settles smoothly without scaling. Applications
inherit this mechanism; they do not implement another window system.

Normative requirements below describe what every application must meet. They
are not a claim that every application, driver, DPI, or lifecycle case has
already been certified. Product evidence and unresolved cases stay in each
application's acceptance report.

## Ownership and defaults

- `aurora-d` owns native windows, renderer selection, exact pixel presentation,
  titlebar gestures, resize, work-area placement, and layout motion.
- `aurora-host-core` owns the common scene/runtime integration, caption,
  frame service, UI modules, diagnostics, and theme canvas.
- Applications own title, icon, palette, content, domain state, and product
  close/minimize actions. Use the standard scene/runtime and titlebar.
- Fix common behavior in the shared foundation. Do not copy window procedures,
  swapchain handling, drag loops, or frame policies into an application.
- Standard frameless host scenes use the shared background-first transition
  path by default. A decorated window or specialized embedder must meet the
  same visible outcome and declare any different mechanism.
- Hardware Vulkan is the production default. Software is an explicit diagnostic
  mode or a fallback with an actual, reported reason.

## Terms and measurements

**Client size** is logical UI size. **Framebuffer size** is physical pixel size.
Trace and compare both, including the display scale and physical outer bounds.

An **exact frame** is freshly rendered at the committed client pixel resolution.
During content motion, its layout may intentionally occupy a smaller area inside
the full-size canvas. It is not a stretched or cropped old window image.

For prepared Vulkan composition, **GPU queue time** and **visible commit time**
are different events. `queuedMicros` records the queue operation;
`stage=visible-commit` records the later source/bounds handoff. Never relabel a
previous queue operation as a new presentation call.

Measure click-to-bounds response, resize-to-visible-commit gap, first moving
frame, active frame intervals, source/scene dimensions, and actual desktop
updates. A fast resize trace alone does not establish a smooth interaction.

## Required behavior

| ID | Requirement | Acceptance evidence |
|---|---|---|
| W1 | Vulkan remains the normal rendering path. Fallback has a concrete reason and is visible in diagnostics. | Renderer/fallback state before and after interaction; fresh hardware frames after lifecycle transitions. |
| W2 | Maximize commits exactly one native bounds change to the monitor work area. | Resize trace and physical bounds. |
| W3 | The prepared target frame becomes visible less than **1 ms** after the resize event. Its GPU image is queued before the bounds commit. | Separate queue, resize, and visible-commit timestamps. |
| W4 | The first committed frame has the exact target framebuffer dimensions. | Actual source and scene viewport dimensions. |
| W5 | Maximize/restore presents no intermediate native widths or heights. | Every traced frame and desktop transition. |
| W6 | Content is freshly generated for the target viewport and intentional layout pose. No pre-resize image is presented as live. | Scene/source extents plus desktop pixel checks against fresh layout references. |
| W7 | Every target pixel is initialized. No black/white frame, desktop leak, wrong-color seam, or unfilled right/bottom edge appears. | Actual desktop frames and edge pixels. |
| W8 | Restore returns to the exact previous physical bounds, including fractional-DPI positions. | Both directions traced; physical bounds compared. |
| W9 | System borders, corner effects, and DWM size interpolation do not substitute for the host transition or flash white. | Desktop recording of maximize and restore. |
| W10 | Interactive resize reflows at every client size, with crisp text/cards and no release-time layout jump. | Actual resize recording and exact-size frames during drag. |
| W11 | Titlebar movement is owner-driven and stays live. No `WM_NCLBUTTONDOWN`/`HTCAPTION` modal move loop. | Static guard, repeated move test, desktop review. |
| W12 | Restored bounds fit the work area and leave resize edges reachable. | Normal, oversized persisted-state, and DPI checks. |
| W13 | Idle windows do not shift or repaint without a state/input reason. | Settled desktop/frame comparison with unrelated timers accounted for. |
| W14 | Warm host-window startup stays within 500 ms with Vulkan; retain any stricter app gate and report first complete UI readiness separately. | Delivered-package measurements and actual UI/frame readiness; Lite's current window-startup gate is a warm median at most 350 ms. |
| W15 | Visible controls, captions, menus, and dialogs fit and remain reachable. | Layout audit and actual UI review at minimum/default/large sizes. |
| W16 | Final bounds, opaque app canvas, and caption controls commit immediately; only live content reflows smoothly afterward. | Maximize and restore desktop recordings, fresh motion poses, fixed native bounds. |
| W17 | No long pause precedes or interrupts content motion. | Active frame gaps at most two refresh intervals, with a 60 Hz frame-time floor: `max(2 / refreshHz, 1 / 60)` seconds. Also report click-to-bounds latency. |
| W18 | A normal launch opens an interactive product window with normal taskbar/focus behavior. Background test flags do not leak into user launches. | Real launch/restore review, actual visible pixels, and foreground state when activation is permitted. |
| W19 | The delivered app includes every runtime dependency required by its scene. | Launch the delivered package, verify module loading, renderer state, and visible UI. |

The currently approved content motion is a 180 ms ease-out reflow. Caption
controls and their hit targets do not travel with that animation. A different
duration or curve is a measured shared policy change, not a per-app patch.
Intentional app canvas revealed during content motion is valid; uninitialized
pixels or an edge left outside the committed surface are not.

## Transition and lifecycle rules

1. Keep the current source live while preparing the next full target scene.
2. Clear the complete target with the app's opaque canvas color. Lay out and
   rasterize UI at native pixel resolution; do not scale the previous image.
3. Finish target GPU work and stage composition before committing native bounds.
4. Commit one target bounds change and its live source handoff. Caption controls
   already occupy their final positions in the first visible frame.
5. Reflow live content inside those fixed bounds. Retained glyph shaping may be
   reused when its geometry is still valid; text wrapping must remain correct.
6. Release the old source/resources only after the visibility switch and GPU
   ownership requirements are satisfied. Restore follows the same contract.

The Windows implementation renders Vulkan into fixed-capacity, cloaked source
windows on one device. DirectComposition wraps their live rasterization on a
fixed transparent composition canvas. One visual transaction changes content,
integer position and viewport clip. The ordinary HWND retains input, focus,
taskbar and exact native bounds, with no redirection bitmap to expose an old-size
GDI frame. No transform scales the UI. Source resources remain alive until both
composition ownership and Vulkan fences permit retirement. Internal sources and
the canvas do not acquire independent taskbar, activation or minimize state.

Minimize/restore, hide/show, DPI changes, occlusion, and fullscreen applications
must not leave the renderer permanently starved. An inactive or temporarily
occluded surface is not by itself proof of a failed GPU. Do not promote a generic
deferred-frame timeout to an accepted software-fallback policy. Keep the actual
reason and recovery behavior observable and test the failing lifecycle case.

## Launch and packaging

- Normal user launches show a visible, activatable window. `--no-activate` and
  `--start-minimized` belong only to explicitly requested background operation
  or isolated tests. In the current host, `--no-activate` also affects ongoing
  activation; it is not merely a startup delay.
- A user-requested open/restore is not confirmed from process existence or
  `IsWindowVisible` alone. Check actual desktop visibility. Do not claim a
  foreground handoff when another application has regained focus.
- Do not fight the user's active application with a focus loop or permanently
  pin the host above other windows to conceal a focus bug.
- Package every referenced UI-module DLL and asset beside the executable or at
  its declared bundled location. A zero-CRT executable is not necessarily a
  single-file application. Validate the actual bundle after copying it.
- Keep implementation/debug labels out of chrome. Renderer, source, module,
  and frame diagnostics belong in the control channel, logs, or diagnostics UI.

## Verification and release gate

The reference checks currently live in
[`apps/opencode-lite-v2/tests`](apps/opencode-lite-v2/tests). They exercise the
shared framework through a real host application; they are not app-private
implementations of the window policy.

| Check | Coverage |
|---|---|
| `run_frame_trace_test.py` | Vulkan, exact source/viewports, one bounds commit, no intermediate sizes, both timing directions. |
| `run_maximize_restore_test.py` | Settled images, work-area placement, exact restore bounds. |
| `run_drag_move_test.py` and `check_drag_standards.py` | Live owner-driven movement, retained visible frame, no modal move path. |
| `run_presentation_lifecycle_test.py` | Internal source minimize/restore and a required fresh Vulkan repaint afterward. |
| `run_presentation_backpressure_test.py` | Real Win32 surface unavailability beyond 180 deferred frames, reported reason, Vulkan retention, and fresh hardware frames after recovery. |
| `run_ui_standards_test.py` and `run_visual_standards_test.py` | Cursor/interaction semantics and visible-control clipping. |
| `run_desktop_transition_test.py` and `run_w16_transition_test.py` | Real desktop pixels, crisp live reflow, full edges, fixed bounds, active cadence, both directions. |
| Lite `verify.py --full` | Functional regressions, module generations, package/import/icon/startup checks, frame and lifecycle checks. |

Run the relevant checks for a framework change and the affected application's
smoke/interaction tests. Run the full foundation gate from `aurora/` for a
foundation release; the Lite release gate is also independently runnable:

```text
python -B verify.py
python -B apps/opencode-lite-v2/verify.py --full
```

Desktop transition checks run separately from minimized/background CI. Record
the exact executable hash, scene, package, renderer/reason, resolution, refresh,
DPI, work area, physical before/after bounds, raw update metadata, and outcomes.
DXGI captures with missed updates or external occlusion are rejected. Preserve
native timestamps and every captured frame through lossless encoding. Do not
invent duplicate frames across gaps. Replay references after capture so reference
generation does not distort the measured input/animation path.

No success claim may rest only on source assertions, node/generation counts,
compilation, a settled screenshot, or app-level traces. Headless checks do not
certify DWM behavior. Cover resize, movement, both maximize directions, normal
launch, minimize/restore, and occlusion recovery on the target display setups.

For every window-system change: name the W expectation, reproduce it, add or
tighten its check, change the shared mechanism, compare before/after traces and
desktop evidence, and retain known failures. Do not disable tests, weaken their
limits, force software, or adopt an old-frame proxy to obtain a pass.

## Current evidence and limits

The reference implementation and measured history are in the
[Lite acceptance report](apps/opencode-lite-v2/WINDOW-SYSTEM-EXPECTATIONS.md) and
[investigation](apps/opencode-lite-v2/WINDOW-TRANSITION-INVESTIGATION.md).
They prove the recorded foreground transitions, not universal certification.
Interactive W10 and broader monitor/DPI coverage remain incomplete. The earlier
180-deferred-paint fallback and zero-extent exception were reproduced and
removed: a four-second native-source unavailability test now remains on Vulkan
through more than 600 deferrals and resumes fresh hardware frames. This covers
the measured WSI recovery case; broader exclusive-fullscreen/driver occlusion
coverage remains incomplete. Actual GPU errors still have reported fallback.
The earlier thumbnail/owned-view recordings retained first-frame caption and
empty-backing failures. The DirectComposition implementation passes repeated
actual maximize/restore recordings, including the packaged Lite release, its
live controller bundle and a separately generated native application. Recorded
profiles include 100% and 125% DPI on this Windows desktop. Failed captures with
missed DXGI updates remain rejected. See the acceptance reports for exact hashes,
display profiles and limits; these results are not universal driver certification.

Existing and new applications adopt this contract through shared host code.
Adoption of the approved baseline does not require inventing an app-specific
alternative. An application's acceptance report must list its remaining gaps.
