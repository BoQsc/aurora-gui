# Authoritative Aurora host template

Template revision 1 is [`apps/host-template`](apps/host-template/README.md).
[`scripts/new_app.py`](scripts/new_app.py) generates it by default. This is the
common application entry point for the superseding `aurora/` foundation.
[`HOST-BASELINE.json`](HOST-BASELINE.json) pins the accepted source fingerprint,
binary hashes, checks and desktop recordings for this revision.

```text
python -B aurora/scripts/new_app.py my-app --title "My App"
python -B aurora/apps/my-app/run.py
python -B aurora/apps/my-app/verify.py
```

## Ownership

- `aurora-d` owns native windows, Vulkan, the DirectComposition presentation
  transaction, exact pixels, text, controls and interaction.
- `aurora-host-core` owns scenes, shared chrome, runtime, control and reload.
- The application owns `scene.json`, actions and domain state in `app.py`.
  Generated apps contain no private window, compositor or renderer code.
- `aurora-host/tools/live_scene_app.py` supplies the common live runner. It
  builds an optimized, source-fingerprinted host in its own output directory and never
  overwrites a running binary. Native field drafts, selection and scroll survive
  unrelated scene changes. Explicit new scene/controller values take priority.
- Scene and controller edits retain the host PID. Invalid controller syntax
  retains the last good version and reports diagnostics outside product chrome.
  Host-core changes require a controlled, state-preserving restart; delivering
  that restart is part of development, not work handed to the user.

The [window contract](WINDOW-SYSTEM-EXPECTATIONS.md) and
[UI contract](UI-STANDARDS.md) are normative. Use native scene controls for app
text and UI. `new_app.py --surface` selects the separate Canvas/media producer;
its domain image can contain/letterbox, while app controls must still reflow.

## Release gate

Run the foundation verifier from an isolated checkout/output when a live host
would otherwise be overwritten:

```text
python -B aurora/verify.py
python -B aurora/apps/opencode-lite-v2/verify.py --full
python -B aurora/apps/host-template/verify.py
```

The generator check creates and runs a separate native app and retains coverage
of explicit surface/blank modes. The native starter verification exercises real
Vulkan UI, layout at minimum/default/large sizes, actions, persisted drafts,
selection, scene/code reload, syntax-error recovery, one host PID and clean exit.
Inspect its rendered UI as well as protocol results.

Desktop acceptance is separate: record real DXGI desktop updates for maximize
and restore, verify fresh native-resolution poses, initialized edges, immediate
caption placement, exact native bounds, sub-millisecond resize-to-commit gaps
and motion cadence. Reject occluded or missed-update recordings. Record binary
and dependency hashes; app traces and screenshots alone do not certify a window.

## Evidence and scope

The common compositor passed three repeated two-cycle Lite desktop checks,
then the packaged release and exact live controller/DLL bundle. A clean
generated `host-proof` app also passed a desktop check at 125% DPI on the same
shared host, with no app-specific presentation changes. The first Lite full
release gate passed at a 324.0 ms warm startup median; subsequent foundation
results and exact artifacts are retained in the acceptance evidence.

The final foundation gate passes, including Lite `verify.py --full`: startup
median **323.2 ms** against the unchanged 350 ms limit, with a **6,073,955-byte**
zero-CRT package. All 139 native source files match that verified snapshot.
The optimized live bundle and the generated starter also pass desktop checks
at 125% DPI/144 Hz: 71 and 72 native updates, zero missed acquisitions,
zero glyph/edge/caption mismatch, and 0.263–0.489 ms resize-to-commit gaps.
The live app now runs that exact optimized bundle, with its draft and selection
preserved and the source watcher active. Normal desktop visibility was inspected.

Local evidence is under `apps/opencode-lite-v2/build/performance/`: `w7-final-desktop-*`,
`w7-release-desktop`, `w7-live-bundle-desktop`, `generated-host-desktop-3`,
`w7-compositor-full.log` and `w7-live-applied.json`. Rejected captures remain
alongside them. The canonical and generated starter produce `build/template-check.png`.
Final evidence is `authoritative-foundation-final.log`,
`authoritative-release-desktop-1`, `optimized-live-desktop-3`,
`optimized-starter-desktop-1`, `host-template-optimized-check.log`,
`generator-optimized-check.log` and `authoritative-live-applied.json`.
The [Lite report](apps/opencode-lite-v2/WINDOW-SYSTEM-EXPECTATIONS.md) retains
the implementation history and measured profiles. Additional monitor, driver,
exclusive-fullscreen and physical edge-drag configurations require their own
recordings; adoption of this template does not manufacture that evidence.
