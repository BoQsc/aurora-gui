# DeepSeek Autocomplete

A native Aurora Host app that turns DeepSeek into an inline writing autocomplete
for Windows. It uses the shared host window, Vulkan renderer, layout, focus and
text editor — no private window, compositor or rasterizer.

```text
python -B aurora/apps/deepseek-autocomplete/run.py
python -B aurora/apps/deepseek-autocomplete/verify.py
```

## What it does

- **Type in the draft editor.** After a short debounce the controller asks
  DeepSeek for the next words and shows them in the **Ghost suggestion** card
  below the editor. The model, round-trip latency and current activity are
  shown in the card header; the status line reports thinking, ready, dismissed
  and provider errors in plain language.
- **Press Tab to accept.** Host `textArea` editors turn Tab into four spaces.
  The controller detects exactly that insertion, removes it and inserts the
  suggested chunk instead:
  - **Next word** — inserts one word at a time; Tab again takes the following
    word from the same suggestion.
  - **Next sentence** — inserts through the next sentence terminator.
  - **Next paragraph** — inserts through the next paragraph break (or the
    whole suggestion).
  When the suggestion is used up a fresh request starts automatically. Tab with
  no ready suggestion leaves the draft untouched and explains why.
- **Buttons and context menu.** Mode buttons choose the Tab granularity;
  **New suggestion** forces a fresh request; **Accept** inserts the current
  chunk; **Clear** empties the draft. Right-clicking the draft offers Accept
  word/sentence/paragraph, New suggestion, Dismiss suggestion and Clear draft.
- **Hover hints.** Every control and the editor/ghost surfaces carry host
  tooltips shown after the normal dwell in the host overlay.
- **Persistence and live editing.** Draft text, caret/selection, mode, accepted
  count and the pending suggestion are stored in `build/state.json` and survive
  scene edits, `app.py` edits, syntax errors and failed restores. The host PID
  stays the same across all live reloads.

## Provider configuration

Suggestions are made through the DeepSeek provider already configured in
Aurora OpenCode Pro. The controller reads
`%APPDATA%\Aurora OpenCode\settings.json` at request time:

- the active top-level `baseUrl`, `apiKey` and `model` are tried first, then
  the configured `providerKeys` entries (CommandCode uses `vendor/model` ids
  and `CommandCode-Session-Id`; OpenCode Go uses bare ids and
  `x-opencode-session`);
- requests are OpenAI-compatible `POST <baseUrl>/chat/completions` calls with
  `max_tokens: 240`, `temperature: 0.2` and a short inline-autocomplete system
  prompt;
- API keys stay in the process only, are never written to app state, UI or
  logs, and never leave the local request.

For diagnostics, `AURORA_AUTOCOMPLETE_SETTINGS` may point at an alternate
settings JSON file (used by the error-path verification fixture).

## Files

| File | Role |
|---|---|
| [`scene.json`](scene.json) | Host scene: titlebar, editor, mode row, ghost card, footer, hidden tick canvas that pumps async results. |
| [`app.py`](app.py) | Controller: settings/provider resolution, debounced background requests, chunking, Tab detection, UI projection, persistence. |
| [`run.py`](run.py) | Shared live runner (`live_scene_app.py`); same host PID across scene and controller reloads. |
| [`verify.py`](verify.py) | Disposable-fixture verification of layout, interaction, DeepSeek end-to-end flow, reloads, error path and pixel evidence. |

## Behavior notes and limits

- The generic host `textArea` has no inline ghost-paint API, so the ghost
  continuation is rendered in the native read-only preview card under the
  editor rather than between glyphs inside the editor buffer.
- Accepting a chunk rewrites the editor buffer through `setText`, which resets
  the host editor's internal undo stack for that edit; draft text, selection
  and suggestions are preserved.
- Tab is recognised from the host editor's four-space insertion. Pasting exactly
  four spaces in one edit would also be treated as Tab.
- DeepSeek needs network access; failures show a human-readable error in the
  status line and keep the draft editable. Typing or **New suggestion** retries.

The normative contracts remain [window expectations](../../WINDOW-SYSTEM-EXPECTATIONS.md)
and [UI standards](../../UI-STANDARDS.md).
