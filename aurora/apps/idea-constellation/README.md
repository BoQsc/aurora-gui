# Idea Constellation

A native Aurora Host example built to exercise live development: a scene
(`scene.json`) plus a Python controller (`app.py`) that draws through the host's
canvas widget and owns persistent domain state.

## What it does

- Type a constellation name and notes.
- Click **Add spark** for a deterministic hash-based star, or click anywhere in
  the sky canvas to place a star at that spot.
- Move through four palettes (Aurora, Ember, Moss, Orchid) with **Shuffle palette**.
- **Clear sky** removes stars; **Reset** restores the default text and state.
- State persists to `build/state.json`. The window, controls, canvas, input,
  renderer and layout belong to Aurora Host; no window code or private text path
  lives here.

## Run live

```text
python -B aurora/apps/idea-constellation/run.py
```

Keep the window open and edit either file:

- `app.py` reloads in the controller process. The host PID and domain state
  survive; the latest generation is reported in `build/live.json`.
- `scene.json` reloads inside the host. Layout and static nodes update on the
  same host PID.

Scene reloads are state-preserving: unrelated scene edits retain editor
text/selection/focus, runtime label text, and canvas commands. The host also
emits `sceneReloaded`; `live_scene_app` automatically calls the app's optional
`on_scene_reloaded(host, state)` hook, or `restore(host, state)` when no hook is
defined. Explicit scene value changes still win for the nodes they change.
`build/state.json` keeps the domain state. A broken `app.py` edit keeps the last
good generation and reports `reloadError` in `build/live.json`; transient failed
scene or app writes are retried. When editing programmatically, atomic saves
(temporary file then replace) remain recommended.

Reloads reconcile the retained widget tree by key: same-type widgets update in
place, and keyed state survives node removals and type changes. Runtime
menu/chrome overrides are keyed as well.

## Files

| File | Role |
|---|---|
| [`scene.json`](scene.json) | Native layout, controls, theme and canvas node. |
| [`app.py`](app.py) | State, actions, canvas command builder and event handling. |
| [`run.py`](run.py) | Shared live launcher from Aurora Host. |
| [`verify.py`](verify.py) | Disposable end-to-end check: layout, actions, pointer, state, preserved live scene/code reload, broken-edit recovery and pixels. |
| [`README.md`](README.md) | This file. |

## Verify

```text
python -B aurora/apps/idea-constellation/verify.py
```

The verifier launches an isolated minimized copy, drives the real host control
channel, and closes it through control. It does not touch a live development
window.
