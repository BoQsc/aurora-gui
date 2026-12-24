# Aurora OpenCode Lite — Product and Development Expectations

This file is the contract for Lite. A feature is not “done” because code exists;
it is done when the expectation below has an implementation and a check that can
fail. New work must update this file when the contract changes.

## Product scope

Lite is a complete single-window, host-rendered, OpenAI-compatible
**workspace-enabled agent chat product**: sessions, search, navigation menus,
Markdown, streaming, provider model discovery, connection testing,
import/export, copy/regenerate, settings, an honest first-run state, and a
bounded workspace tool loop with approval-gated edits and shell commands.
Computer-use, subagents, and the full Pro orchestration stack remain Pro
features. These are explicit non-goals:

- no computer-use or desktop automation;
- no subagents or full Pro orchestration;
- no unattended command execution, terminal pane, or persistent shell;
- no file/terminal attachments;
- no dedicated multi-result search page (search selects the next matching
  conversation instead);
- no custom themes or plugin marketplace;
- no second app window or helper console.

Lite's bounded workspace tools (`list_files`, `read_file`, `search_files`,
`write_file`, `edit_file`, `run_command`) run behind explicit consent and
per-action Approve/Deny approval. Plan mode is a real read-only gate: only
list/read/search tools are advertised and edits or commands are refused.
Streaming accepts `reasoning` as an alias for `reasoning_content`, surfaces SSE
`error` payloads as failed turns, and accepts non-streaming JSON chat
completions. Computer-use, subagents, and the full Pro orchestration stack
remain Pro features.

## Functional expectations

| ID | Expectation | Implementation | Check |
| --- | --- | --- | --- |
| P1 | Launch one titled window, restore a sane size, no console window. | `hostlite.d`, scene window min size | `verify.py --live`; `warm_startup_ms` |
| P2 | Keep one live host; duplicate launches must not create a second window. | `HostInstance`, single-instance policy | `run_single_instance_test.py` (release gate) |
| P3 | Persist named sessions; create, select, rename, delete, and restore the active session. | `store.d`, `controller.d`, `sessionlist.d` | `run_v2_features_test.py` |
| P4 | Migrate legacy `workspace.json` transcripts once; never overwrite an existing session store. | `store.migrateLegacy` | production migration + `run_v2_features_test.py` |
| P5 | Store structured messages, not a parsed flat transcript. | `store.d`, `controller.d` | `run_v2_features_test.py` assertion on `sessions.json` |
| P6 | Render Markdown: headings, lists, inline code, fenced code, links and proportional prose. | `markdown.d`, `messageview.d` | `run_v2_features_test.py` screenshot; production pixel check |
| P7 | Stream assistant text, show busy state, and keep the composer usable. | `session.d`, `controller.d`, `messageview.d` | HTTP/session smoke; slow-stream stop check |
| P8 | Stop an in-flight reply and persist a `stopped` message. | `ChatSession.cancel`, controller stop | `run_v2_features_test.py` slow-stream case |
| P9 | Retry a failed turn without duplicating the user message. | `controller.retry` | `run_v2_features_test.py` failure/retry case |
| P10 | Show provider failure detail in the failed message. | `store.LiteMessage.error`, `messageview.d` | `run_v2_features_test.py` failure case |
| P11 | Multiline composer: Enter sends, Shift+Enter adds a line, empty sends are ignored. | `textArea.submitAction`, `HostTextEditor.onSubmitted`, `controller.send` | `run_enter_submit_test.py` |
| P12 | Settings: base URL, model, API key; presets fill only; Save applies; Clear removes keys; key is never displayed. | `settings_modal.d`, `settings.d` | settings round-trip + fresh-key check; visual modal check |
| P13 | Fresh install is honest: no key produces “Add an API key in Settings”, not a failed request. | `controller` constructor + `send` guard | `run_v2_features_test.py` fresh-settings case |
| P14 | Persist every turn and restore it after controller/host reload. | `store.d`, `controller.d` | `run_v2_features_test.py`; controller restart tests |
| P15 | Export the active transcript as Markdown with a timestamped file. | `controller.exportSession` | `run_v2_features_test.py` export case |
| P16 | Control/CLI path: status, set/get text, trigger actions, screenshot, close. | `cli_main.d`, host control protocol | `run_cli_control_test.py` |
| P17 | No fake demo data or dead controls. Visible controls do what they say or are removed. | `lite.scene.json`, `controller.d` | scene check + production screenshot |
| P18 | Isolate a controller crash/restart without closing the host window. | `ControllerSupervisor`, external controller | `run_controller_supervisor_test.py`, `run_external_controller_test.py` |
| P19 | A failed send cannot kill the host. | controller process isolation | `run_external_failure_test.py` |
| P20 | Standalone EXE: zero-CRT build, OS-only imports, icon, subsystem 2, startup ≤ 350 ms including the conversation module generation. | `tools/build_standalone.py`, `verify.py`, `build_conversation_module.py` | `verify.py --full` |
| P21 | Text and controls fit the supported window sizes; no accidental clipping. | scene layout, host text fit | `verify.py` scene checks; screenshots |
| P22 | Real menu navigation for File, Edit, View, and Help with working actions. | `lite.scene.json` menus, `controller.handleAction` | production screenshot; search/copy/import action checks |
| P23 | Search conversations by title and message content; repeated search advances to the next match. | `controller.searchSessions`, `lite-search` field | `run_v2_features_test.py` search case |
| P24 | Discover provider models and test the connection without fake status. | `fetchModels`, `model-menu`, `refresh-models`, `test-connection` | `run_v2_features_test.py` model-list case |
| P25 | Import a Markdown/JSON conversation, copy the last reply, regenerate the last turn. | `importSession`, `copyLastReply`, `retry`/regenerate action | `run_v2_features_test.py` import/copy cases |
| P26 | Show connection readiness, model, key presence, and chat count in persistent onboarding/status surfaces. | connection card, footer, `refreshView` | production screenshot; live tree check |
| P27 | Settings can be opened from the menus and sidebar, not only the header. | `settings-open`, second `opencode.settings` component | visual modal check |
| P28 | A real Thinking toggle updates settings and survives relaunch. | `thinking-toggle`, `controller.toggleThinking` | `run_v2_features_test.py` thinking case |
| P29 | Queue a follow-up while a reply is streaming; it sends automatically when the reply ends. | `queue-prompt`, `_queuedPrompt`, controller service loop | `run_v2_features_test.py` queue case |
| P30 | Preserve a per-session composer draft when switching conversations. | `LiteSession.draft`, `selectSession` | `run_v2_features_test.py` draft case |
| P31 | Remember model and Thinking choice per conversation. | `LiteSession.model/thinkingOn`, controller preference handoff | live session switch; store fields |
| P32 | Command surface includes Copy transcript, Clear search, a visible connection Test, and a live queue-count label. | `copy-transcript`, `clear-search`, `connection-test`, `queue` | `run_v2_features_test.py` copy/test/clear/queue cases |
| P33 | Depth states are guarded: no search match, empty import, and deleting the last conversation. | controller search/import/delete guards | `run_v2_features_test.py` no-match/empty-import/last-session cases |
| P34 | A real workspace tool loop: `list_files`, `read_file`, `search_files`, `write_file`, `edit_file`, `run_command`, with path containment and tool traces. | `session.d` agent loop, tools | `run_v2_features_test.py` tool round trip; `run_practical_agent_test.py` |
| P35 | Tools and workspace are user-visible and persisted; workspace path is editable. | Tools toggle, workspace field, settings | live tree; settings modal |
| P36 | Host-side Copy, Jump to latest, reasoning block, and session timestamps are part of the message surface. | `messageview.d`, `sessionlist.d` | production frame + component source |
| P37 | Command owners are non-duplicated, and the follow-up queue is visible and clearable. | scene/controller cleanup, `clear-queue` | `run_v2_features_test.py`; live scene check |
| P38 | Workspace writes require explicit Writes consent; missing workspace is visible and tool calls fail cleanly. | `allowWrites`, Writes toggle, workspace validation | `run_v2_features_test.py` write round trip; live scene check |
| P39 | Workspace Browse, status severity, and collapsible reasoning/tool traces are part of the live surface. | `settings_modal.d`, scene status badge, `messageview.d` | `run_v2_features_test.py`; live scene check |
| P40 | `write_file`, `edit_file`, and `run_command` pause for explicit Approve/Deny with a target/content preview before acting. | session approval gate, scene approval row | `run_v2_features_test.py` write approval round trip; `run_practical_agent_test.py` |
| P41 | Settings is anchored, scrollable, and masks the API key field. | `settings_modal.d` SecretField/ScrollView | settings screenshot; focused suite |
| P42 | Model filter and a single Commands surface are available. | model filter action/menu, Commands menu | `run_v2_features_test.py` model filter; live scene check |
| P43 | The Commands surface is a searchable palette with clean labels and live actions. | `commandpalette.d`, `commands-button` component | live palette screenshot; focused suite |
| P44 | Structured tool-call history persists and restores across session switches/restarts. | `providerHistory` store/controller | `run_v2_features_test.py` providerHistory + restore assertion |
| P45 | Model count, active model, and filter are visible in the sidebar. | `model-meta`, model filter/controller | live scene check; focused suite |
| P46 | Message right-click actions and session duplication are available. | `messageview.d`, `sessionlist.d` | focused suite; live scene check |
| P47 | Sessions can be pinned persistently from the rail. | `pinned` store field, session-list context action | focused suite; live scene check |
| P48 | Sessions can be archived/unarchived persistently from the rail. | `archived` store field, session-list context action | live rail interaction; focused suite |
| P49 | Hover tooltips explain primary controls and rail actions. | scene tooltip fields, host tooltip | live tooltipState/text check |
| P50 | Session rail supports keyboard navigation. | session-list key routing | live Down-key frame comparison |
| P51 | Conversation Home, PageDown, PageUp, and End keyboard scrolling are verified. | message-list key handler | live Home/PageDown/PageUp/End frame comparisons |
| P52 | Native Ctrl+N creates a chat and Ctrl+P opens the Commands palette. | window global key handler, hostlite shortcuts | native key test; palette screenshot |
| P53 | Tab moves focus to a visible focus ring. | host focus traversal | native Tab frame |
| P54 | Connection test shows busy state and latency, then restores the button. | controller testConnection, connection-latency label | `run_v2_features_test.py` latency assertion |
| P55 | Settings Save is disabled until a field changes and shows unsaved/saved state. | settings dirty tracking | focused suite; live Settings frame |
| P56 | Message context menus show Copy code; clipboard copy is not yet verified. | messageview fencedCode/context menu | live code-message menu; clipboard pending |
| P57 | Primary header and Session controls have separate hierarchy. | scene session-bar | live 63-node frame |
| P58 | Session rail uses Pinned/Recent/Archived sections. | sessionlist sections | live rail |
| P59 | Provider card is compact with explicit Details expansion. | connection-card visibility/height | live collapsed/expanded card |
| P60 | Approval row is hidden until a write is pending. | approval-row visibility | focused suite; live composer |
| P61 | Queue/Clear queue are hidden when inactive. | queue visibility | live composer |
| P62 | Composer secondary actions live in More; Send is primary. | composer-more menu | live composer |
| P63 | Message context menus open at the pointer with full labels and Copy code reaches the clipboard. | messageview globalPosition, short labels | live menu + clipboard |
| P64 | Message headers have no duplicate inline Copy; copy lives in the context menu. | messageview layout | live message header |
| P65 | Settings groups provider and workspace/authentication sections; Save stays gated. | settings_modal sections | live Settings modal |
| P66 | Session rail sections show counts. | sessionlist section headers | live sidebar |
| P67 | Session deletion offers an Undo that restores the prior store. | sessionlist Undo popup | live delete/Undo; 5 sessions restored |
| P68 | Search reports match count/no-match state in the rail. | search-results label | live search “Main” shows Match 1/3 |
| P69 | Session rename/delete/Undo dialogs use centered placement. | sessionlist popup placement | focused suite; live rail flow |
| P70 | Styling is token-driven: scene colors and presets come from `design.colors`; components resolve the same palette. | lite.scene.json, design.d, messageview, markdown, plan_card, settings_modal, widgets | `verify.py` token checks; `run_v2_features_test.py` paint |
| P71 | The conversation surface is a reloadable `host.module` generation with session rendering, scrolling, and state restored across swaps. | conversation_module.d, build_conversation_module.py, lite.scene.json | `run_v2_features_test.py`; live generation swap; screenshot |
| P72 | Source changes rebuild and swap the live conversation/controller generation without closing the window; failures keep the last good generation. | live_dev.py, build_conversation_module.py, conversation_module.d | `run_conversation_live_swap_test.py`; `live-status` label |
| P73 | The session rail is a reloadable `host.module` generation with sections, search results, selection, and controller actions. | sessions_module.d, build_sessions_module.py, lite.scene.json | `run_sessions_module_test.py`; live screenshot |
| P74 | The commands button and searchable popup are a reloadable `host.module` generation using the module popup contract. | commands_module.d, build_commands_module.py, ui_module_abi.d | `run_commands_module_test.py`; live screenshot |
| P75 | The settings button and settings form are a reloadable `host.module` generation using the module popup contract. | settings_module.d, build_settings_module.py, ui_module_abi.d | `run_settings_module_test.py`; live screenshot |
| P76 | The conversation module renders GFM tables and clickable Markdown links through the host link-open callback. | conversation_module.d, ui_module_abi.d, ui_module.d | conversation screenshot; full gate |
| P77 | Pointer semantics follow the Lite UI standards: hand for actions, text for fields, arrow for static/disabled, enforced by hover tests. | UI-STANDARDS.md, module cursor handling, GuiWindow pointer cursor | `run_ui_standards_test.py` |
| P78 | Composition follows the UI standards: centered readable content, card-based starters, human metadata, no clipped visible nodes, no hidden-node audit noise. | UI-STANDARDS.md, scene layout, sessions/conversation modules, layout audit | `run_visual_standards_test.py`; screenshots |
| P79 | Window movement is owner-driven; the OS modal move loop and black/pre-drag drag frames are forbidden. | UI-STANDARDS.md, titlebar.d, filedialog.d, win32.d | `check_drag_standards.py`; drag review |
| P80 | Repeated real window moves keep a present, non-black frame instead of a pre-drag snapshot. | titlebar move path, win32 SetWindowPos, control moveWindow | `run_drag_move_test.py` |
| P81 | Maximize/restore presents exact frames, never white-border flashes or dead transitions. | win32 WM_SIZE/frame margins, titlebar maximize | `run_maximize_restore_test.py` |
| P82 | Maximize/restore commits final native bounds and caption controls immediately; only live content animates. DWM size interpolation and white borders are forbidden. | titlebar.d, win32 DWM transitions/borders, window.d live reflow | `run_maximize_restore_test.py`; W16/W17 desktop inspection |
| P83 | The production host uses hardware Vulkan by default; software rendering is fallback/diagnostic only. | hostlite.d, app.d, render/select.d, control.d | `status.renderer`; maximize timing |
| P84 | Every presented frame during maximize/restore is traced; no intermediate/stretched widths and hardware rendering is required. | window.d frame trace, control frameTrace, run_frame_trace_test | `run_frame_trace_test.py` |
| P85 | Maximize/restore renders and queues the target Vulkan scene before bounds change, then switches live composition in WM_SIZE; resize-to-visible-commit stays under 1 ms. | window.d pre-render, titlebar prepareResizeFrame, separate queue/commit trace | `run_frame_trace_test.py` |
| P86 | Window behavior is governed by named, measured expectations for renderer, bounds changes, first present, intermediate frames, resize, drag, state restore, DWM artifacts, and startup. | WINDOW-SYSTEM-EXPECTATIONS.md | frame trace, move/maximize/visual gates |
| P87 | Caption controls commit immediately; live content reflow has bounded frame intervals and preserves Vulkan through source minimize/restore. | W16/W17, cached fitting-label shaping, internal source lifecycle | `run_w16_transition_test.py`; `run_presentation_lifecycle_test.py` |
| P88 | Temporary WSI unavailability stays on Vulkan beyond 180 deferred paints and resumes fresh hardware frames; actual backend errors retain their fallback reason. | Vulkan zero-extent handling, pending-frame diagnostics, exception-based fallback | `run_presentation_backpressure_test.py` |
| P89 | The live source watcher rebuilds only targets affected by the changed imports across app, host-core, and framework sources (default `--target auto`), rebuilds stale targets at startup, and reports host-relink changes as requiring a host rebuild instead of silently ignoring them. | `tools/live_dev.py` import graph, stale-artifact check, `host_rebuild` status | `tests/run_live_dev_targets_test.py`; `live_dev.py --once --changed ...` |
| P90 | `run_live.py --watch` starts the host and its watcher in one command, and attaches the watcher in-process to an already-running host without opening another window. | `tools/run_live.py` | `tests/run_run_live_watch_test.py` |
| P91 | Editing the watched scene file while the live watcher runs reloads it through host control, reports `live · scene`, reports invalid scenes as `live · scene error` while keeping the previous tree, and recovers on the next valid edit. | `tools/live_dev.py` scene watch, control `reload`, `run_live.py --scene` | `tests/run_run_live_watch_test.py` |
| P92 | The live check accepts `--port` (and `verify.py` honors `AURORA_LITE_CONTROL_PORT`), and the dev gate skips relinking the host image while a live host runs it so validation never attempts to overwrite the locked executable. | `tools/live_v2_check.py`, `verify.py` | `tests/run_verify_guard_test.py`; `tests/run_verify_live_check_test.py`; isolated-host dev-gate run |
| P93 | Commands consent is explicit (`Commands` toggle, disabled in Plan mode); `run_command` runs only inside the workspace after per-command approval, returns a bounded output with exit code, times out after 1–120s, and Stop terminates a pending or running command. | `settings.d` `commandsOn`, `session.d` `runWorkspaceCommand`, `controller.d` `toggleCommands` | `run_practical_agent_test.py` command approve/deny/timeout cases |
| P94 | `edit_file` replaces exact text only for a unique match (or `replace_all`), requires Writes consent plus an approval preview, and leaves the file untouched when denied or ambiguous. | `session.d` `edit_file`, approval gate | `run_practical_agent_test.py` edit/ambiguous cases |
| P95 | Plan mode is read-only: only list/read/search tools are advertised, write/edit/command calls are refused even if requested, Writes/Commands toggles are disabled, and the workspace hint reports read-only planning. | `modeInstructions`, tool filtering, `executeTool` plan gate, `controller.d` `refreshView` | `run_practical_agent_test.py` plan-mode cases; `build/practical-plan.png` |
| P96 | Provider compatibility: `reasoning` streams like `reasoning_content`, SSE `error` payloads fail the turn with the provider message, and non-streaming JSON chat completions parse into the same transcript path. | `session.d` `parseDelta`, `http.d` `streamSse` | `run_practical_agent_test.py` alias/error/JSON cases |
| P97 | Tool rounds are bounded at 12 and reaching the bound reports `Step limit reached` instead of claiming completion; cancellation is checked before each provider turn and tool call. | `session.d` `runStreamGuarded`, `http.d` `streamSse` | `run_practical_agent_test.py` step-cap case |
| P98 | The live-development contract is unambiguous: `run_live.py --watch` is the single visible canonical live host (instance group `lite-live`, control port 8792, repo scene `assets/lite.scene.json`), isolated test hosts are separate (distinct instance group, state directory, free control port, `--start-minimized`, `--no-activate`), and `live_v2_check.py` requires the Commands toggle and never accepts a test fixture as a substitute for live development. | EXPECTATIONS.md D4/D5/D12/D13, README preflight, `tools/live_v2_check.py` | `tests/run_verify_live_check_test.py`, `tests/run_verify_guard_test.py`; live `verify.py` run |

## Development-workflow expectations

These are hard rules for this repository, not suggestions. They exist because
Lite is itself a live host application.

| ID | Rule |
| --- | --- |
| D1 | **Never close the live Lite host during development.** Do not kill, terminate, or relaunch the production host to apply a scene/controller change. |
| D2 | Apply scene changes through the watched `lite.scene.json`; apply controller changes by rebuilding the controller and restarting only the controller, or by the in-process plugin reload. |
| D3 | Apply host-core or framework (`aurora-d`, `aurora-standard`) changes to the current development session with one explicitly announced controlled restart, preserving sessions and unsent drafts. This relaunch is part of the requested development work; do not leave the old executable running and hand the restart back to the user. |
| D4 | Every **isolated test host** must use a distinct `--instance-group`, `--state-dir`, and free control port; tests never use the dedicated live-development instance group `lite-live` or its control port 8792. The single canonical **live-development host** is launched by `python -B tools/run_live.py --watch` (instance group `lite-live`, repo scene `assets/lite.scene.json`, control port 8792) and kept open for the session. |
| D5 | Every **isolated test window** must start `--start-minimized` and use `--no-activate`; tests that inherently need foreground activation are release-only. The one canonical live-development window is the visible exception: launch it without `--no-activate`, `--start-minimized`, or `--no-single-instance`. |
| D6 | Never synthesize desktop mouse/keyboard input. Use the host control channel, `--control-port`, or the CLI. |
| D7 | A test must never target or terminate the live production PID. Tests own only the processes they launch. |
| D8 | `python verify.py` (the no-flag default) is the live check: preflight the running host, build the plugin, validate the running scene, never open another window; `--full` refuses while any Lite host image is running. |
| D9 | `python verify.py --dev` runs the minimized, isolated behavior tests and checks the live host is still present before and after. It must not close the live host. |
| D10 | `python verify.py --full` is the release gate. It may run release-only tests and build/start standalone fixtures minimized; still never touch the live host. |
| D11 | Every change updates this expectations table and its check; a missing check is a gap. |
| D12 | Use control-channel inspection (`tree`, `moduleState`, `screenshot`) for the live host and `--start-minimized`/`--no-activate` for isolated tests; never bring a window forward or use desktop input. |
| D13 | If `python -B tools/live_v2_check.py` reports no live host running, announce **one** launch and start `python -B tools/run_live.py --watch` once in the background (`background=true`, `allowSourceBackground=true`), then keep it open. Never use isolated test fixtures as a substitute for live development; if live artifacts are missing, build host-lite, the plugin, and the four modules once before launching. |

## Acceptance status

- P1–P97 are implemented in the current source. The behavioral checks cover the
  session lifecycle, Markdown, streaming/stop/retry, fresh-key state, search,
  copy, model discovery, import, delete, controller isolation, packaging,
  approved/denied/timed-out commands, targeted edits, Plan-mode read-only
  gating, provider compatibility, and the visible tool-round cap.
- Per-session model/thinking handoff is implemented; its store fields and
  thinking toggle are exercised by the v2 test.
- Current results (2026-12-24): `tests/run_v2_features_test.py`,
  `tests/run_practical_agent_test.py`, `tests/run_visual_standards_test.py`,
  `tests/run_commands_module_test.py`, and the module/UI/window/release checks
  in `verify.py --full` pass. `verify.py --full` passes every functional,
  module, UI-standards, transition, single-instance, journal, standalone-build,
  import, icon, and packaging check, then fails only the final warm-startup
  budget: median `403.2 ms` against `<=350 ms` on this host. Re-measurements of
  the current build were median `377.4–395.9 ms`; a pristine HEAD standalone
  built in a scratch worktree measured median `465.2 ms` on the same host, so
  this is host load rather than a change regression. The 350 ms budget remains
  unmet in this run and is not waived here.
- Shared framework fix: `aurora-d/source/aurora/widgets/button.d` no longer
  resets `preferredHeight` when text or font pixel size changes, preserving
  authored scene heights; `run_visual_standards_test.py` now passes at
  1180x780 and 980x720.
- Release-only: P2 and the crash-journal relaunch test (`run_run_journal_test.py`)
  intentionally exercise process close/activation behavior; they are not part of
  the live development loop.
- Visual acceptance: pixel evidence `build/practical-plan.png` (Plan on:
  Writes/Commands controls dimmed, workspace hint "Plan mode — read-only
  planning", tool refusal visible) and `build/practical-commands.png`
  (Commands: On, edited content visible in tool traces), both 1475x975,
  inspected from control-channel screenshots. No live Lite host was running
  during the implementation turn.
- Live-development follow-up (2026-12-24): the canonical live host was launched
  once with `python -B tools/run_live.py --watch` (PID 15072) after correcting
  the contradictory isolation wording in D4/D5/D12 and README. `live_v2_check.py`
  passed (one window, 90 nodes, no helper; `commands-toggle` is now required),
  `python verify.py` live check passed while rebuilding the controller DLL and
  four modules without touching the host (conversation module generation 2),
  and touching the watched scene reloaded it as `live · scene` with the host PID
  unchanged. Pixel evidence `build/live-dev-proof.png` (1536x824) inspected from
  a control-channel screenshot showing the live frame and `live · scene` label.
  The host was left open for the session.

## Regular-program parity boundary

The host-side Copy, Jump to latest, reasoning block, and timestamps are now in
the rebuilt host. Approved workspace shell commands and targeted edits are now
Lite capabilities with explicit consent and per-action approval. The remaining
Pro-only boundary is unattended command execution, attachments, computer-use,
subagents, and the full orchestration stack, not the regular chat/message
surface.

## Definition of done

A change is done only when:

1. the expectation above is updated or already accurate;
2. the implementation is live in the running host, or the controller-only change
   is attached to the running host;
3. the relevant minimized test passes;
4. the live host PID is unchanged across the development check;
5. any remaining limitation is named in this file rather than hidden in the UI.

## Planning backlog

The redundancy, usability, feature-completeness, and interaction audit is
maintained in
[`PLAN-REDUNDANCY-USABILITY-GAPS.md`](PLAN-REDUNDANCY-USABILITY-GAPS.md).

That document is **planning only**; it does not create a new P-number until an
item is promoted, implemented, and given a failing check. The first-cut
sequence is redundancy cleanup, workspace safety/usability, queue management,
settings usability, status feedback, and collapsible reasoning/tool traces.
