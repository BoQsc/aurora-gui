# Sibling Aurora GUI live development

This note records why an earlier agent disturbed the user while redesigning
Aurora Host and Aurora OpenCode Lite, and the guidance added so the next agent
uses the live-development path by default.

## Why the agent was not guided

1. **Auto-loaded instructions only covered Pro's own rebuild tool.** The
   workspace-root `AGENTS.md` described `aurora-opencode-pro`'s `rebuild` flow
   and generic host visuals, but had no rule for sibling `../aurora/` projects.
   The live loops lived only in sibling READMEs that are not injected into the
   Pro prompt.
2. **No desktop-etiquette rule.** Launch/kill/relaunch of visible host windows
   was not classified as a user-disturbing action, so the agent treated opening
   and terminating host windows as ordinary verification.
3. **No attach-first protocol.** Nothing told the agent to check for an existing
   live host (control port / `tools/live_v2_check.py`) and keep it alive. With no
   host running, the agent launched the host binary directly, repeatedly, and on
   the console in the foreground — stealing focus each time.
4. **Test flags were mistaken for development flags.**
   `--no-single-instance`, direct `build/aurora-opencode-lite-v2-host.exe`
   launches, and foreground `run` calls bypassed the single-instance guard and
   produced duplicate visible windows. Those switches are for isolated,
   minimized tests only.
5. **No guidance on silent inspection.** The agent used desktop screen capture
   (which grabbed the overlapping Pro/Edge window) and foreground launches
   instead of the host control channel's `screenshot`, `tree`, `getBounds`, and
   `moduleState` commands, or the headless host renderer.
6. **Standalone packaging was used as an iteration test.** Running
   `tools/build_standalone.py` and launching the standalone EXE made every
   build a visible relaunch instead of a live module/controller swap.

## Guidance added

- `AURORA.md` in the Pro workspace root (loaded second by the project
  instructions feature, so it reaches every prompt) contains the live rule,
  attach-first preflight, start-once protocol, and failure signals.
- `AGENTS.md` points sibling work at `AURORA.md` and this document.
- `tests/check_live_guidance.py` guards the 16 KiB prompt cap, required live
  rules, and relative links in the instruction docs.
- The canonical workflow docs now carry the same agent preflight:
  - `aurora/apps/opencode-lite-v2/README.md` — live-first rule and attach-first
    details.
  - `aurora/apps/README.md` — agent live-development etiquette.
  - `aurora/aurora-host/README.md` — reuse one `live_host.py` runtime and use
    `--replace` only for an explicit controlled relaunch.

## Expected live loop

### Aurora OpenCode Lite

1. Check for a live host without opening a window:
   `python -B tools/live_v2_check.py` (port 8792). If it is not running, inspect
   processes and control port; do not launch a duplicate.
2. If none is running, announce one launch and start it once in the background
   with `allowSourceBackground=true`: `python -B tools/run_live.py` (controller
   plugin + `conversation.dll`, `sessions.dll`, `commands.dll`, `settings.dll` on
   port 8792). The default single-instance group is `lite-live`; do not pass
   `--no-single-instance`, `--no-activate`, or `--start-minimized` for the
   visible development window.
3. Keep that PID/window open. Edit:
   - scene: `assets/lite.scene.json` — live reload;
   - UI module: rebuild only the changed DLL with `tools/build_*_module.py` or
     run `python -B tools/live_dev.py`; the host swaps generations;
   - controller: rebuild the plugin (`dub build --config=plugin`) or external
     controller; the host reconnects/keeps the window.
4. Verify while open with `python -B verify.py` (live mode: rebuilds controller
   DLL + modules, validates scene, never rebuilds the locked standalone EXE),
   `tools/live_v2_check.py`, and control commands (`tree`, `getBounds`,
   `moduleState`, `screenshot` to a PPM file). Do not run `verify.py --full` or
   `tools/build_standalone.py` while iterating.
5. Automated tests may create disposable hosts only with
   `--no-single-instance --no-activate --start-minimized --instance-group <test>`
   and clean them up through control `close`.

### Aurora Host / generic host apps

1. Read `aurora/apps/README.md` and `aurora/aurora-host/LIVE-BUILDING.md`.
2. For scene/editing work, use one persistent `--dev` host (native control
   socket `--listen <port>` or `python -B tools/live_host.py --scene <scene>`).
   The launcher copies the host into a unique runtime directory so rebuilding
   the original binary never locks or closes the visible window.
3. Reuse the same window for screenshots and edits (`tools/live_cli.py --port
   <port> '{"command":"screenshot",...}'`, `reload`, etc.).
4. For host-core/host relinking, use one announced controlled relaunch at an
   explicit restart point (`tools/live_host.py --replace <pid>` closes the old
   window gracefully only after the new copy is up). Never loop kills.
5. Use `aurora-host-headless --render` for headless pixel checks and the host
   verification gate for shared changes.

### Isolated tests vs. development

| Purpose | Flags |
|---|---|
| Visible live development window | documented live launcher (`run_live.py`, `live_host.py`, app `run.py`), single instance, kept open |
| Automated tests / probes | `--start-minimized --no-activate --instance-group <test>`, unique control port, close via control `close` |
| Delivery package | `tools/build_standalone.py` / `verify.py --full` once, after the live work is complete and the host is intentionally closed |

## Agent checklist

- [ ] Read the sibling app's README live section before touching it.
- [ ] Attach to an existing live host (control ping / `live_v2_check.py`) or
      announce one launch.
- [ ] Keep one PID/window for the whole task; never terminate a healthy host.
- [ ] Rebuild only modules/controller/plugin live; scene edits reload live.
- [ ] Verify with control/headless checks and live `verify.py`.
- [ ] Rebuild the standalone EXE once at delivery, not during iteration.
