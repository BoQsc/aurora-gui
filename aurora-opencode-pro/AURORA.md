# AURORA.md — sibling Aurora GUI live development

**Start here:** the live-development rule is in
[docs/sibling-live-development.md](docs/sibling-live-development.md) — work in
**one long-lived live host window** (attach first, edit/reload live, verify
through control/headless checks, never launch/kill/relaunch visible windows per
edit or check).

Aurora OpenCode Pro is developed in the same `aurora-gui` checkout as
[Aurora Host](../aurora/aurora-host), [host-core](../aurora/aurora-host-core),
[Aurora OpenCode Lite](../aurora/apps/opencode-lite-v2), and other host-rendered
apps. Pro's own `rebuild` rules remain in AGENTS.md; the rules below govern work
on those siblings.

## The user's desktop is shared

A visible window launch steals focus. Killing or relaunching a healthy host
loses its live state and is a visible interruption. The expected way to develop
a host-rendered app is **one long-lived live host window** whose scene, UI
modules, and controller are replaced without closing it.

1. Never launch a new visible host window for each edit, screenshot, or test.
2. Never force-stop, terminate, kill, or close a healthy live host with OS
   commands or the process tool. Close it only through the host control
   `close` command at an explicit restart point.
3. Do not use `--no-single-instance`, `--allow-duplicate-instance`, or a direct
   `build/...host.exe` launch for ordinary development windows. Those flags and
   direct launches are for isolated automated tests using
   `--no-activate --start-minimized` and a test-only `--instance-group`.
4. Do not rebuild the standalone EXE (`tools/build_standalone.py`,
   `verify.py --full`) while iterating or while the user's host is running.
   Package only once at final delivery, after live work is complete.
5. Inspect through the host control channel (`tree`, `getBounds`, `moduleState`,
   `screenshot` to a file) or headless rendering. `screenshot` captures only the
   app; desktop screen capture can grab an overlapping app and requires the
   window to be foreground. Use host control actions (`uiClick`, `setText`,
   `trigger`) rather than desktop input automation for Aurora windows.

## Preflight: attach before you launch

Before editing or launching anything under `../aurora/`:

- Read `../aurora/apps/README.md`, the target app's `README.md` (for Lite, the
  **Live-first development** and **Live-development rule** sections), and
  `../aurora/aurora-host/LIVE-BUILDING.md`.
- Look for an already-running live host:
  - Lite: `python -B tools/live_v2_check.py` (control port 8792), or send a
    control `ping` over TCP.
  - Host: `python -B tools/live_cli.py --port <port> '{"command":"ping"}'`.
  - Also inspect running `aurora-host*` / Lite host processes before opening
    anything.
- If a live host is running, **attach to it and keep its PID/window alive**.

## While a live host is open

- Scene edits: save the scene file; live reload applies it. No restart.
- Lite UI modules: rebuild the one changed DLL with
  `python -B tools/build_conversation_module.py`, `build_sessions_module.py`,
  `build_commands_module.py`, or `build_settings_module.py`; the host swaps the
  next generation. `python -B tools/live_dev.py` watches and does this
  automatically. Controller changes: rebuild the plugin DLL
  (`dub build --config=plugin`) or the external controller; the host reconnects.
- Verify with `python -B verify.py` (auto-selects the live check while the host
  is open) and control commands. `python -B verify.py --full` is opt-in for
  stopped/isolated runs only.
- Host-core or `aurora-d` changes that require relinking the host binary need
  one announced, controlled relaunch at an explicit restart point (for the
  generic host: `python -B tools/live_host.py --scene ... --replace <pid>`).
  Never loop kill/rebuild/relaunch.

## If no live host is running

1. Announce that you will open **one** live host window and that it will stay
   open during the work.
2. Launch it once in the background (`background=true`,
   `allowSourceBackground=true`):
   - Lite: `python -B tools/run_live.py` (live controller plugin + all four UI
     sidecars on control port 8792), or the app's `run.py` for the host template.
   - Generic host: `python -B tools/live_host.py --scene <scene>`.
3. Reuse that same window for every iteration and screenshot. Do not start a
   second development window.

## Verification recipe

Prefer silent checks: `tools/live_v2_check.py`, control `tree` / `getBounds` /
`screenshot` (PPM path; convert off-screen), `moduleState`, headless
`aurora-host-headless --render`, and the app's test suite (tests must use
`--start-minimized --no-activate --no-single-instance --instance-group <test>`
and close through control `close`). Use a visible screen capture only when
visual pixels from the actual user window are required.

## Failure signals — stop and switch to the live loop

- More than one development host PID in your session, or a new host launch for
  each check.
- Any `terminate()`, `taskkill`, `Stop-Process`, `process kill`, or `close` used
  to make a rebuild succeed.
- `--no-single-instance` on a visible development window.
- `build_standalone.py` or `verify.py --full` run during iteration.
- Screenshot attempts that capture another app (window not foreground).

Why the earlier run missed this and the full playbook are recorded in
[docs/sibling-live-development.md](docs/sibling-live-development.md).
