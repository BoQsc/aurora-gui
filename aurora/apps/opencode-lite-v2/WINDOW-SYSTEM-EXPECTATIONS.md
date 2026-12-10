# Window system expectations

This document defines the required behavior of Aurora host windows. It replaces
ad-hoc “make it feel smooth” patches with named, measurable expectations.

## Scope

Applies to frameless top-level Aurora windows, their titlebar, resize edges,
maximize/restore, drag, DWM frame, and presentation path. Applies to OpenCode
Lite and any other Aurora host UI using the same window stack.

## Definitions

- **Bounds change**: a native `SetWindowPos`/`WM_SIZE` changes the outer or
  client rectangle.
- **Present**: a complete client frame is submitted to the native window.
- **Exact frame**: a scene rendered at the current client pixel resolution;
  W16 may animate live layout geometry inside that full-size viewport.
- **Stale frame**: any presented image rendered for a different client size,
  including a compositor-scaled old frame.
- **Intermediate size**: any size between the restored size and the target size.
- **Resize-to-present gap**: time from the `WM_SIZE` trace event to the first
  visible frame commit at that new size. A prepared composition frame is queued
  before the resize; `queuedMicros` reports that earlier GPU queue operation,
  and `stage=visible-commit` identifies its subsequent visibility commit.
- **Compositor artifact**: a visible transition frame not produced by Aurora's
  present path; it must be proven with an external recording, not assumed.

## Ownership

| Concern | Owner |
|---|---|
| Window bounds | Aurora app |
| Layout and exact frame | Aurora app |
| Maximize/restore state | Aurora app |
| Drag | Aurora owner-driven |
| Interactive resize loop | Win32 sizing loop + Aurora exact reflow |
| Final composition on screen | Windows DWM |
| Crossfade/scale transitions | Not allowed as a substitute for exact frames |
| Background coverage and UI layout motion | Aurora app: full-size opaque Vulkan scene plus live layout reflow |

Aurora never uses the Win32 modal move loop for host windows.

## Maximize/restore state machine

1. **Idle restored** — displayed frame matches the restored client size.
2. **Prepare target** — generate the scene with target logical and framebuffer
   viewports. On supporting Vulkan drivers, create/acquire/draw the target
   swapchain image and finish GPU work before changing native bounds.
3. **Commit bounds** — one native bounds change to the target.
4. **Visible commit** — switch to the already queued live composition source
   inside `WM_SIZE`; caption controls have their final bounds immediately.
5. **GPU continuation** — freshly reflow content inside the fixed target
   viewport. Diagnostic/software paths keep reporting their fallback reason.
6. **Idle maximized** — displayed frame matches the maximized client size.
7. **Restore** — symmetrical steps 2–5 back to the restored bounds.

No DWM maximize interpolation, border, or rounded-corner transition is allowed
to substitute for steps 2–4.

## Expectations

| ID | Expectation | Measurement | Current status |
|---|---|---|---|
| W1 | Production host renders with hardware Vulkan by default; software is fallback only. | `status.renderer`, `rendererFallbackReason`; source minimize/restore + fresh Vulkan repaint | Pass; internal composition sources reject shell minimize requests |
| W2 | Maximize issues exactly one bounds change to the target. | resize trace | Pass |
| W3 | First visible frame commits within **1 ms** of the resize event; its GPU image is already queued. | separate GPU queue and visible-commit timestamps + resize trace | Pass: latest full gate 0.118 ms maximize / 0.416 ms restore |
| W4 | First present has the exact new client size. | frame trace | Pass |
| W5 | No present occurs at an intermediate size. | frame trace widths | Pass |
| W6 | First present content is generated for the new size, not an old-size image. | actual source and scene extents + prepared pixels | Pass: freshly rendered target viewport; live layout motion is intentional |
| W7 | No black, white, or desktop-colored strip appears at any edge of the committed window. | external transition recording / edge pixels | Pass in two accepted recordings: 56 and 60 updates, zero missed updates |
| W8 | Restore mirrors maximize and returns to the exact prior bounds. | frame + resize trace | Pass |
| W9 | DWM border, corner, and transition artifacts are disabled for frameless windows. | native implementation + recording | Pass in accepted W16 desktop recording |
| W10 | Interactive resize reflows exact layout for every size; no stretch proxy. | resize trace with `resizing=true` | **Unverified in automation** |
| W11 | Window drag never uses the OS modal move loop. | static guard + move test | Pass |
| W12 | Restored window stays inside the work area with reachable resize edges. | oversized-state test | Pass |
| W13 | Idle windows do not repaint or shift without input/state change. | two-frame hash comparison | Pass in diagnostic, not in gate |
| W14 | Startup with Vulkan initialization stays under 500 ms. | standalone startup measurement | Pass: 348.9 ms median; also below the stricter 350 ms full-gate limit |
| W15 | No hidden chrome or clipped visible nodes. | layout audit | Pass |
| W16 | Maximize fills the final desktop bounds with the app background immediately; live UI elements settle smoothly within those fixed bounds. Restore mirrors the behavior. Every animation frame is freshly rendered and crisp; no whole-window image scaling or old-frame proxy. | Desktop recording of background coverage, live element positions and settled layout | Implemented; accepted recording shows 21 maximize poses and 10 restore poses, with zero glyph/edge mismatch |
| W17 | Caption controls take their final positions immediately; live content motion has no long startup or mid-animation pause. | Actual desktop updates plus active-frame intervals; limit is two refreshes with a 60 Hz frame-time floor | Baseline failed at 34.979 ms; updated host passes at 13.503 ms maximum, about 7 ms median |

## Acceptance protocol

### Automated

- `run_frame_trace_test.py`: W2–W6, W8, W1; records actual source/scene dimensions
  and presentation API rather than labelling every client-sized trace exact.
- `run_maximize_restore_test.py`: W2, W4, W8, W12.
- `run_drag_move_test.py`: W11, W12.
- `run_ui_standards_test.py`: cursor and interaction semantics.
- `run_visual_standards_test.py`: W15.
- Full `verify.py --full`: W1, W14 and regression coverage.
- `run_presentation_lifecycle_test.py`: W1 source lifecycle through the host
  control channel, followed by a required fresh Vulkan queue-present.
- `run_desktop_transition_test.py` and `run_w16_transition_test.py`: separate
  visible-fixture checks for W6/W7/W9/W16. Native DXGI Desktop Duplication
  captures actual desktop updates and reports `AccumulatedFrames`. Every
  captured update must survive offline lossless RGB encoding; any accumulated
  missed update rejects the recording. Idle time between unchanged desktop
  images is not filled with invented frames. Legacy fixed-rate captures still
  reject cadence gaps. Requires Pillow and FFmpeg.
  It does not belong in the minimized dev gate.

### External transition review

W6, W7, W9 and interactive W10 require a real desktop transition recording
because DWM composition is outside Aurora's frame trace. Review at the
recording's native frame rate and record:

- frame number
- visible window rectangle
- whether any old-size frame, edge strip, border, or black/white frame is visible
- whether the artifact originates before or after Aurora's first present

Do not patch the app for a W7/W9 failure until the recording distinguishes:

1. app present path (fix in Aurora), or
2. DWM composition/frame (fix in window-frame policy or accept a documented
   platform limitation).

## Change protocol

For every window-system change:

1. Name the expectation ID.
2. Reproduce the failure with a trace or recording.
3. Add or tighten the automated check first.
4. Make the smallest implementation change that moves that check.
5. Report before/after trace numbers.
6. Revert experiments that do not move a metric.

No additional maximize “feel” changes without a named W expectation and
evidence.

## W16 implementation and evidence

The 2026-12-10 investigation is in
[WINDOW-TRANSITION-INVESTIGATION.md](WINDOW-TRANSITION-INVESTIGATION.md).
The old sub-millisecond trace was not proof of an exact-size first image:
software rasterization silently resized the prepared surface to the old scene
viewport. That bug is corrected. Vulkan now prepares the new image before the
bounds change on supporting drivers, avoiding the CPU-to-Vulkan handoff there.

The host now separates its input/taskbar HWND from fixed-size Vulkan composition
sources. The next source is rendered on the same Vulkan device and made ready
for DWM before the main bounds change. A one-to-one live DWM composition view
switches to that source inside the native resize transaction. The old source
stays live until the switch; its GPU resources and native window retire afterward.
Source/destination rectangles have identical pixel dimensions. No image scaling,
software snapshot, native maximize animation, or new Vulkan device is involved.

Each new scene clears the full target background. Fresh UI layout eases into
place over 180 ms at native pixel resolution. The caption and its hit targets
take their final positions in the prepared first frame. Restore starts with a fitted
layout inset so controls remain inside the smaller window throughout motion.

Accepted evidence: `build/w16-acceptance-1` and `build/w16-acceptance-4`, each
with `desktop-lossless.mkv`, `recording.json`, and `w16-results.json`. These
1920x1080, 144 Hz, 125% DPI runs contain 56 and 60 actual desktop updates,
respectively, with zero missed updates and zero glyph/edge
mismatch, exact physical restore bounds, and no intermediate native sizes.
Later repetitions also have clean inspected pixels, but captures reporting
missed DXGI updates are rejected rather than promoted to acceptance evidence.
Acceptance is scoped to this display/run; interactive W10 remains separately
unverified. Rejected native-maximize, independent-child, copy-bits, and region
experiments are documented in the investigation and removed from the active path.

Responsiveness follow-up: `build/w16-motion-baseline` reproduces the startup
pause; `build/w16-motion-final` passes the stricter W17 check with 60 native
desktop updates, zero missed updates, and zero glyph/edge mismatch. Its maximum
active frame intervals are 13.503 ms maximize and 8.311 ms restore. No animation
duration or pixel-accuracy threshold was weakened. Short wrapped labels reuse
their unwrapped shaping only when they still fit; narrower and multiline text
continues to reflow normally.
