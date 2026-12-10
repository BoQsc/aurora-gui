# OpenCode Lite window acceptance

The authoritative contract for every host-based Aurora application is
[the shared window system standard](../../WINDOW-SYSTEM-EXPECTATIONS.md), with
the companion [UI standard](../../UI-STANDARDS.md). W1-W19 come from that contract.
Lite inherits the common host mechanism; it has no private maximize/resize policy.

This file records product evidence and limits. It supersedes the older Lite-only
copy of the common rules. Historical findings remain in the
[investigation](WINDOW-TRANSITION-INVESTIGATION.md).

## Verified baseline

The shared host uses fixed-size Vulkan composition sources on one device, queues
the next full opaque target before the bounds commit, switches live composition
inside WM_SIZE, and retires the old source afterward. Source/destination pixel
rectangles match. The caption reaches its final bounds immediately; only fresh
content layout eases into place over 180 ms. No stretched image or window snapshot
is used as live UI.

| Measurement | Recorded result |
|---|---|
| W3, latest full gate | 0.118 ms maximize / 0.416 ms restore to visible commit; GPU queue time is separate. |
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

## Open acceptance gaps

- **W1 occlusion recovery remains open.** Prolonged hiding/fullscreen focus changes
  have still caused `the hardware renderer produced no frame for 180 paints` and
  a software fallback. The internal-source minimize fix does not certify every
  occlusion case. Foreground Vulkan and the lifecycle probe pass; broader W1
  compliance is partial.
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
