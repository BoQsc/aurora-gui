# Aurora Companion

A native Aurora Host app derived from `deepseek-autocomplete` and remade into a
growing AI companion: you type, DeepSeek answers **live**, uses **tools**, executes
them, and learns durable facts that persist and feed every later reply.

```text
python -B aurora/apps/aurora-companion/run.py
python -B aurora/apps/aurora-companion/verify.py
```

## What it does

- **Real-time replies.** Messages are sent with a debounced-free SSE stream to
  the DeepSeek route configured in Aurora OpenCode Pro. Tokens update the
  conversation (newest first) as they arrive while the status line shows
  `Thinking…`, `Streaming…`, `Choosing a tool…` or `Working with tools…` and the
  meta line shows model/latency.
- **Tools that execute.** The model can call a small, explicit JSON tool protocol:
  - `remember` — stores a durable fact/preference/goal in long-term memory and
    `build/knowledge.json` (deduplicated, visible in **Learned memory**).
  - `recall` — searches long-term memory, recent conversation and workspace names.
  - `calculate` — safe AST arithmetic (`+ - * / // % **`, parentheses, `sqrt`,
    `log`, `sin`, `pi`, …); no eval or imports.
  - `write_file` / `read_file` / `list_files` — execute inside a confined
    `build/workspace` folder; absolute paths and `..` escapes are rejected.
- **Grows with you.** Memory, tool activity, workspace files, conversation
  history and the current draft persist in `build/state.json` (plus
  `build/knowledge.json` for memory). Every model call is rebuilt with the
  latest memory, workspace listing and conversation history — including while a
  turn is still running between tool steps. **New chat** clears the conversation
  but keeps everything learned and the workspace.
- **Controls.** `Enter` sends (Shift+Enter adds a newline); **Send**, **Stop**,
  **New chat** buttons; hover tooltips on every control and read-only surface;
  status and typed/error messages are human-readable.
- **Failure recovery.** Provider/settings/network errors appear in the status
  line and leave the draft editable and conversation saved. Stop cancels an
  in-flight stream and keeps any partial text with a `[stopped]` marker. Scene
  and `app.py` live reloads preserve state and recover from syntax, restore and
  handler failures.

## Provider configuration

Reads `%APPDATA%\Aurora OpenCode\settings.json` at request time (top-level
`baseUrl`/`apiKey`/`model`, then `providerKeys` fallbacks; CommandCode uses
`vendor/model` and `CommandCode-Session-Id`, OpenCode Go uses bare ids and
`x-opencode-session`). API keys never enter app state, UI or logs.
`AURORA_COMPANION_SETTINGS` can point at an alternate settings JSON for
diagnostics (used by the error-path fixture).

## Files

| File | Role |
|---|---|
| [`scene.json`](scene.json) | Host scene: chat panel (status/header/transcript/composer/action row), side panel (learned memory, tools & knowledge, workspace), hidden tick canvas for async pump |
| [`app.py`](app.py) | Streaming agent loop, tool execution, memory/workspace persistence, UI projection |
| [`run.py`](run.py) | Shared live host runner |
| [`verify.py`](verify.py) | Local streaming stub + disposable-fixture verification (tools, learning, stop, reloads, error path, pixels) |

## Behavior notes and limits

- Conversation is shown **newest first** so streaming text is always at the top
  without moving focus from the composer; the newest 16 messages and pinned
  memory are sent to the model.
- Tool protocol is a strict JSON-object text protocol (`{"tool":...,"args":{...}}`)
  chosen for portability across the configured gateways; normal replies are
  streamed as plain prose and tool JSON is suppressed from the conversation.
- `calculate` is intentionally not a general Python evaluator; there is no shell
  execution tool. File tools are confined to the app's `build/workspace`.
- Tool steps are capped at 6 per user turn (the companion pauses and can
  continue when asked).
- The generic host textArea has no rich markdown renderer; replies are plain
  text. It also has no inline scroll command, which is why the thread renders
  newest first.
- DeepSeek needs network access; failures show a human-readable error.

The normative contracts remain [window expectations](../../WINDOW-SYSTEM-EXPECTATIONS.md)
and [UI standards](../../UI-STANDARDS.md).
