# Aurora host application template

This is the canonical starter for reflowing Aurora applications. The shared
host owns the window, Vulkan renderer, compositor, titlebar, input, text,
controls and layout. Applications own `scene.json`, actions and domain state.

```text
python -B aurora/scripts/new_app.py my-app --title "My App"
python -B aurora/apps/my-app/run.py
```

Normal launches show the app. The runner builds an optimized, source-fingerprinted shared
host when needed, without overwriting a running binary. Edit `scene.json` or
`app.py`: both reload with the same host PID and preserved application state.
One controller owns each project. Generation zero means the controller is
waiting for a successful initial restore. Fix a failed first edit in place.
A candidate must provide synchronous
`restore(host, state)` and `handle(host, state, event)` functions. Its restore
runs with a copy of the saved JSON state. If it fails, the runner retains
the previous code and asks it to restore the view. A handler exception
rolls back the JSON state. External effects cannot be undone. Inspect
`reloadError`, `controllerError` and `generation` in `build/live.json`.
Native runtime changes require a planned restart. The runner refuses
to replace a live host.

The starter includes native editable fields and one example action. Replace
these with product content. Persisted state and live-process diagnostics live
under the app's ignored `build/` directory. No renderer or window procedure is
copied into a generated application. `--surface` selects the separate Canvas/
media producer example when that is the intended domain content.

The authoritative contracts are [window expectations](../../WINDOW-SYSTEM-EXPECTATIONS.md)
and [UI standards](../../UI-STANDARDS.md). Run `python -B verify.py` in a generated
app. Framework release acceptance also requires the common regression gates and
real desktop transition recordings; a starter smoke check does not replace them.
