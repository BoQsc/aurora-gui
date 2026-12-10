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
An invalid application edit retains the last good version and logs its error;
implementation messages do not replace product chrome. Core host changes take
one controlled restart; they are not described as an in-process hot reload.

The starter includes native editable fields and one example action. Replace
these with product content. Persisted state and live-process diagnostics live
under the app's ignored `build/` directory. No renderer or window procedure is
copied into a generated application. `--surface` selects the separate Canvas/
media producer example when that is the intended domain content.

The authoritative contracts are [window expectations](../../WINDOW-SYSTEM-EXPECTATIONS.md)
and [UI standards](../../UI-STANDARDS.md). Run `python -B verify.py` in a generated
app. Framework release acceptance also requires the common regression gates and
real desktop transition recordings; a starter smoke check does not replace them.
