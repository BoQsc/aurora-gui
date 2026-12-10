# OpenCode Lite window acceptance

The authoritative contract for every host-based Aurora application is
[the shared window system standard](../../WINDOW-SYSTEM-EXPECTATIONS.md), with
the companion [UI standard](../../UI-STANDARDS.md). W1-W19 come from that contract.
Lite inherits the common host mechanism; it has no private maximize/resize policy.

This file records product evidence and limits. It supersedes the older Lite-only
copy of the common rules. Historical findings remain in the
[investigation](WINDOW-TRANSITION-INVESTIGATION.md).

## Current acceptance status

The DirectComposition handoff replaces the experimental native-view visibility
switch. Three repeated two-cycle desktop recordings passed, followed by the
packaged release and exact live controller/DLL bundle. All use Vulkan, retain
every desktop update and pass glyph, edge, caption, exact-bounds and motion checks.
The live app was updated through a controlled restart with its draft and selection
preserved and all four UI modules loaded. The core scene-reload preservation
follow-up is verified through the canonical/generated starter and included in
the final optimized live bundle. See the [baseline manifest](../../HOST-BASELINE.json).

| Accepted recording | Native updates | Resize-to-commit gaps |
|---|---:|---|
| `w7-final-desktop-1` | 49 | 0.249–0.323 ms |
| `w7-final-desktop-2` | 101 | 0.218–0.347 ms |
| `w7-final-desktop-3` | 83 | 0.248–0.296 ms |
| `w7-release-desktop` | 90 | 0.311–0.396 ms |
| `w7-live-bundle-desktop` | 78 | 0.276–0.414 ms |
| `generated-host-desktop-3` | 92 | 0.277–0.341 ms |
| `authoritative-release-desktop-1` | 72 | 0.306–0.338 ms |
| `optimized-live-desktop-3` | 71 | 0.290–0.489 ms |
| `optimized-starter-desktop-1` | 72 | 0.263–0.283 ms |

The first five Lite captures use 100% DPI/60 Hz. The generated app and the final
three captures use 125% DPI/144 Hz. All are 1920x1080 desktop recordings with zero missed updates. The
recorded application-level gaps measure transaction submission, not display
scanout. Desktop frames establish coherent visible transitions independently.
The Lite full release gate passed with a 324.0 ms warm startup median and a
6,073,443-byte zero-CRT package. The detailed history, rejected candidates and
additional foundation results remain in the
[investigation](WINDOW-TRANSITION-INVESTIGATION.md#w7-directcomposition-acceptance).
The final foundation gate, including Lite full verification, passes at a
323.2 ms startup median with a 6,073,955-byte package. The exact optimized bundle
is running live; draft/selection and all four loaded modules were checked after
the controlled restart. Its physical height honors the current 125% DPI minimum.

## Historical W16 baseline

The shared host uses fixed-size Vulkan composition sources on one device, queues
the next full opaque target before the bounds commit, switches live composition
inside WM_SIZE, and retires the old source afterward. Source/destination pixel
rectangles match. The caption reaches its final bounds immediately; only fresh
content layout eases into place over 180 ms. No stretched image or window snapshot
is used as live UI.

| Measurement | Recorded result |
|---|---|
| W3, historical full gate | 0.118 ms maximize / 0.416 ms restore to visible commit; GPU queue time is separate. |
| W4-W8 | Exact source/viewports and physical restore; no intermediate native sizes. |
| W16/W17 baseline pause | 34.979 ms to the first moving frame. |
| W16/W17 updated host | 13.458 ms first moving frame; 13.503 ms maximum active interval on maximize; 8.311 ms maximum on restore. |
| Active frame spacing | About 7 ms median on the recorded 144 Hz desktop. |
| Accepted updated desktop capture | `build/w16-motion-final`: 60 real updates, zero missed updates, zero glyph/edge mismatch, Vulkan in both directions. |
| Source lifecycle | Host and packaged-release probes retain a drawable source and require a fresh Vulkan queue-present after minimize/restore. |
| UI/visual checks | Cursor/interaction checks and visible-control clipping audits pass. |
| Full Lite gate | `verify.py --full` passes in an isolated source snapshot. |
| Delivered build | 6,040,163 bytes, WINDOWS subsystem, icons, OS-only imports, four UI-module DLLs. |
| Startup | Warm median 348.9 ms, within the unchanged 350 ms gate. |

The like-for-like motion captures used a 1920x1080 desktop, 144 Hz, and 125% DPI.
The packaged release also passes the lifecycle test at 100% DPI. Its separate
`build/w16-motion-release` capture is rejected: it contains missed DXGI updates
and external fullscreen occlusion. Its faster partial timing is not used as a
like-for-like improvement claim.

Local recordings/logs live under ignored `build/` directories; committed test
and recording tools allow them to be reproduced. The investigation records the
full commands, history, and provenance. These results certify the recorded cases.

## Coverage limits

- **W7/W16 passes for the recorded profiles above.** The earlier caption and
  empty-frame failures remain preserved as rejected evidence, including
  `w1-checks/desktop-before`, `desktop-after`, `w7-owner-order-2` and
  `w7-live-offscreen-3`. They do not describe the accepted compositor path.
- **W1 broader occlusion coverage remains open.** The 180-paint fallback and
  zero-drawable-extent exception are fixed in the shared renderer. The real-WSI
  backpressure check keeps Vulkan through four seconds of native source
  unavailability, over 600 deferred frames, and a required fresh repaint after
  recovery. Genuine backend errors still report fallback. This does not certify
  every exclusive-fullscreen, driver, or DWM occlusion case.
- **W10 interactive resize** still requires complete desktop verification.
- **W13 idle stability** has diagnostic evidence but is not a full release gate.
- **W18 focus/visibility** must be checked from actual desktop pixels. A background
  no-activate launch and a fullscreen app retaking focus both defeated process-only
  restore checks during handoff. Normal user launches must use normal activation.
- Other monitor arrangements, DPI transitions, and driver/occlusion combinations
  require their own evidence. No universal compositor certification is claimed.

## Reproduction and change policy

Use the checks and no-proxy/no-test-weakening change protocol in the shared
standard. Run `python -B verify.py --full` from this app directory for the Lite
release gate. Run desktop transition checks separately from background CI and
keep failed/occluded captures. Preserve the running host and use isolated output,
instance groups, state directories, and ports during development.
