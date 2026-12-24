# Lite Redundancy, Usability, Completeness, and Interaction Plan

Status: **planning complete; Phase 0 plus message context actions, code-block copy menu, session duplication/pinning/archiving, structured tool history, model metadata, searchable Commands palette, hover tooltips, connection busy/latency, settings dirty state, and the first UI organization pass implemented live**
Source audited: current `opencode-lite-v2` scene, controller, session/tool engine, settings, and message components.
Live surface checked: one window, 50 nodes, no helper window.

This plan is intentionally not an implementation claim. Items become contract work only when promoted into `EXPECTATIONS.md` with an acceptance check.

### Implemented in the current live slice

- R1: connection-card Settings duplicate removed; header + View menu remain.
- R2: model-menu Test duplicate removed; card + View remain.
- R3: sidebar `app-model` duplicate removed; model stays in selector/footer/session meta.
- R4: footer key duplicate removed; connection card owns key state.
- R5: footer session-count duplicate removed; rail count owns it.
- R6: composer-context New chat removed; header + File remain.
- R8: duplicate Regenerate menu entry removed.
- R9: duplicate Copy-last menu entry removed; per-message Copy + Copy transcript remain.
- R12: provider-profile/Test entries removed from model menu; Settings owns profiles.
- U4: queue is visible, counted, and can be cleared; composer shows the queued prompt.
- U3 partial: explicit global Writes consent; `write_file` refuses without it.
- Workspace validation: missing workspace is visible and tool calls fail cleanly.
- U1 partial: Settings now has a native folder Browse control for the workspace.
- U6 partial: compact status severity badge (OK/RUN/QUEUE/ERR).
- U9 partial: reasoning and tool traces are collapsed behind a per-message
  Thinking control.
- U3 complete: `write_file` pauses for explicit Approve/Deny with a target and
  content preview.
- U5 complete: Settings is right-anchored, scrollable, and uses a masked API-key
  field; workspace Browse remains.
- U8 complete: model filter is live.
- F4 complete: searchable Commands palette is live.
- F1 complete: structured tool-call history is persisted and restored across
  session switches; the same restore path runs on restart.
- F6 complete: model count, active model, and filter are visible in the sidebar.
- I1 partial: message right-click Copy message/Copy thinking is live.
- I8 partial: session Duplicate, Pin, and Archive are live; accessibility/focus/shortcuts remain.
- U12 complete: connection testing disables its button, reports latency, and
  restores state on success/failure.
- I7 complete: Settings Save is disabled until a field changes and the modal
  shows unsaved/saved state.
- F15 complete: message context menus open at the pointer, show full labels,
  and Copy code puts the fenced code on the clipboard.
- UI organization pass 1 complete: primary header and Session controls are
  separated; the rail has Pinned/Recent/Archived sections; the provider card
  is compact with Details; the approval row is hidden until a write is pending;
  inactive Queue/Clear queue controls are hidden; Retry/Export are grouped in
  a composer More menu with Send as the primary action; message context menus
  open at the pointer with full labels; the duplicate inline message Copy button
  is removed; Settings groups provider and workspace/authentication fields;
  rail sections show counts; session deletion offers Undo; search reports a
  local match count/no-match label.
- U10 complete: hover tooltips, session-rail and conversation keyboard
  navigation, native Ctrl+N/Ctrl+P global shortcuts, and Tab focus traversal
  are live and verified.
- Practical agent slice: F7 Plan mode is now a real read-only gate (only
  list/read/search tools are advertised and edits/commands are refused); F9
  cancellation is checked before every provider turn and tool call and the
  12-round cap reports "Step limit reached"; F12 gained approval-gated
  `run_command` (explicit Commands consent, workspace cwd, timeout,
  cancellation, bounded output) and `edit_file` (unique match or `replace_all`,
  approval preview). Streaming accepts the `reasoning` alias, surfaces SSE
  error payloads, and accepts non-streaming JSON completions.

Current live surface: one window, 63 nodes, no helper. Behavioral check:
`run_v2_features_test.py`.

Still open: R7/R10/R11 decisions, U2/U13, F2-F5/F7-F16, I1/I5, attachments and
provider profiles. Done since the original backlog: search feedback (U7),
pin/archive/duplicate (U11), settings key masking and Browse (U5), queue
visibility (U4), Undo for delete (U14), and the UI organization pass 1.

## Governing rules

1. One primary owner per command; menus may mirror a primary command only when they are a standard keyboard/discoverability path.
2. Every state has a visible state: disabled, loading, empty, error, queued, running, stopped, or complete.
3. Destructive or workspace-writing actions need an explicit decision point.
4. Long surfaces must be inspectable: collapse reasoning/tool traces or provide a detail view.
5. The plan must preserve the working host/controller/tool build; no item may silently remove working behavior.

## Current surface audit

Primary surface:

- Menus: `file-menu`, `edit-menu`, `view-menu`, `help-menu`.
- Header: `app-status`, `thinking-toggle`, `tools-toggle`, `model-menu`, `new-session`, `settings-button`.
- Rail: `session-count`, `lite-search`, `search-clear`, `session-list`.
- Connection card: `connection-title`, `connection-hint`, `workspace-label`, `settings-sidebar`, `connection-test`.
- Conversation: `session-title`, `session-meta`, `conversation-widget`.
- Composer: `lite-input`, `composer-hint`, `retry`, `export`, `queue`, `lite-send`.
- Footer: `footer-key`, `footer-model`, `footer-sessions`, product text.

Current action set includes `session-new`, `new-chat`, `import`, `import-path:`, `export`, `retry`, `regenerate`, `stop`, `send`, `queue-prompt`, `session-delete`, `session-select:`, `session-rename:`, `settings-open`, `test-connection`, `refresh-models`, `copy-last`, `copy-transcript`, `clear-search`, `toggle-thinking`, `toggle-tools`, `preset-opencode`, `preset-openai`, `model-select:`, `history-prev`, `history-next`, `about`, `help`, and `refresh`.

## 1. Redundancy register

| ID | Current duplicate | Decision | Acceptance |
| --- | --- | --- | --- |
| R1 | `settings-button` (header), `settings-sidebar` (connection card), View → Connection settings | Header is primary; View menu is standard discoverability; convert the card button into a non-button status/Manage affordance or remove it. | One visible Settings button plus standard menu; duplicate node/action removed. |
| R2 | `test-connection` on the connection card, View menu, and model menu | Connection card is primary; View menu may retain one standard command; remove from the model menu. | One card Test, one menu Test maximum; no model-menu Test. |
| R3 | `model-menu`, `app-model`, `footer-model`, connection hint, session meta | Model selector owns the action; footer is secondary; connection hint should describe provider/key, not repeat the model. Remove `app-model` or repurpose it for workspace. | Active model appears at most twice, with one interactive owner. |
| R4 | `footer-key` plus connection title/hint and Settings key state | Connection card is primary; remove the footer key badge or turn it into a compact provider badge. | Key state has one persistent owner. |
| R5 | `session-count` plus `footer-sessions` | Rail count is primary; remove footer count. | One conversation count. |
| R6 | `new-session` header, File → New conversation, composer context New chat | Keep header and File; remove composer context New chat. | One primary new-chat control plus standard File command. |
| R7 | File → Export and composer Export | Keep both only if File is treated as the standard menu path; otherwise remove File. | Explicitly accepted or removed; no accidental duplicate. |
| R8 | `regenerate` and `retry` both call retry | Make Regenerate replace the last assistant turn; Retry resend the last failed prompt. Or remove Regenerate. | Distinct semantics, or one command removed. |
| R9 | Copy last reply, per-message Copy, Copy transcript | Per-message Copy is primary; Copy transcript is menu-level; remove Copy last reply or make it a keyboard/context shortcut. | One copy owner per scope: message, transcript, last. |
| R10 | Edit → Stop plus Send→Stop | Keep Send/Stop as primary; menu Stop as standard shortcut only. | Accepted or removed. |
| R11 | Search label plus “Search conversations” placeholder | Low priority; keep the label, shorten placeholder, or drop the separate label. | One clear search affordance. |
| R12 | Model profile presets in model menu and Settings presets | Keep Settings presets; model menu should contain model actions only, not provider forms. | No overlapping provider-form entry points. |

### Redundancy rule after cleanup

- Header: status, Thinking, Tools, model menu, New chat, Settings.
- View menu: Settings, Test connection, Refresh models (standard menu mirror).
- Connection card: provider/key/workspace status, Test, workspace browse.
- Footer: provider/model/workspace summary only, not key/count duplicates.
- Composer: Send/Stop, Queue, Export; no New chat context entry.

## 2. Usability register

| ID | Issue | Plan | Acceptance |
| --- | --- | --- | --- |
| U1 | Workspace path has no Browse/validation and long paths clip | Add native folder picker, normalized validation, ellipsis/tooltip. | Empty, valid, invalid, and long paths behave predictably. |
| U2 | “Tools: Off” has no explanation and “No workspace” is low-signal | Add a one-line tools help and primary workspace action. | User can explain what Tools does and where files are read/written. |
| U3 | `write_file` can run without approval | Default to read-only until explicit approval; show diff/write target. | Write denied without approval; approved write succeeds; path traversal denied. |
| U4 | Queue is a single hidden follow-up with no management | Show queued text/count, allow edit/clear/send-now. | Queue state visible and reversible. |
| U5 | Settings panel is fixed height, key text field is not a password field, no in-panel Test/Browse | Make the panel scrollable; mask key; add Browse and Test; show validation inline. | Small window remains usable; key never rendered in clear. |
| U6 | Status is one overwritten line | Add severity/timing and a short recent-status history or toast. | Error/success/queued/running are distinguishable and recoverable. |
| U7 | Search has no count or result context | Show match count and selected match; keep next-match semantics. | Search state explains where the user is. |
| U8 | Model menu is a flat check list | Add search/filter, active check, and capability/context metadata where known. | Large lists are navigable. |
| U9 | Long tool traces and reasoning dominate the transcript | Collapse by default; expand-on-click; Copy code/result. | Long trace does not bury the answer. |
| U10 | Keyboard/focus/accessibility are minimal | Add standard shortcuts, focus order, labels, visible focus, and contrast audit. | Keyboard-only user can search, switch session, send, stop, and open settings. |
| U11 | Session rail lacks pin/archive/duplicate and clear recency | Add pin/archive/duplicate and explicit selected state. | Rail remains coherent with many sessions. |
| U12 | Test connection has no busy/latency feedback | Disable while testing and show success/failure latency. | No double requests; result is visible. |
| U13 | Tool execution has no running/cancel state | Show tool activity in the conversation and allow cancellation. | User can tell what the agent is doing and stop it. |
| U14 | Destructive deletion has no undo | Add toast Undo for session delete. | Deleted session can be restored during the toast window. |

## 3. Incompleteness and lacking features

### Lite backlog

| ID | Missing capability | Priority | Notes |
| --- | --- | --- | --- |
| F1 | Persistent structured tool history | P1 | Store tool calls/results, not only rendered traces. |
| F2 | Write approval / diff / undo | P0/P1 | Safety prerequisite for workspace writes. |
| F3 | Workspace file browser | P1 | Browse, open, attach path. |
| F4 | Command palette and global shortcuts | P1 | Ctrl+K, Ctrl+N, Ctrl+F, Esc. |
| F5 | Search results list/filter | P1 | Current next-match search is not a results page. |
| F6 | Model metadata and searchable picker | P1 | Context window/capabilities where provider exposes them. |
| F7 | Plan-mode UI | P1 | `planOn` exists in settings but has no visible control. |
| F8 | Token/context usage and compaction | P1 | Show context use and warn before overflow. |
| F9 | Tool history/cancellation and max-turn status | P1 | Agent loop currently bounded and not user-inspectable. |
| F10 | Offline/queued send recovery | P2 | Retry/queue with backoff. |
| F11 | Attachment/image input | P2/Pro decision | Do not advertise until implemented. |
| F12 | Run/Patch/Diff tools | P2 | Pro boundary until approval/undo exists. |
| F13 | Provider profile manager | P2 | Presets only today. |
| F14 | Session archive/pin/duplicate | P1 | Rail actions. |
| F15 | Copy code block and per-tool result copy | P1 | Message Copy is whole-message today. |
| F16 | Accessibility audit | P1 | Keyboard, labels, focus, contrast, scaling. |

### Explicit Pro boundary (do not imply Lite has it)

- Computer use/desktop automation.
- Subagents and full Pro orchestration.
- File/terminal attachments until approved as a Lite feature.
- Full run-command/patch orchestration.

## 4. Lacking interactions

| ID | Interaction | Current state | Plan |
| --- | --- | --- | --- |
| I1 | Message context menu | Only visible Copy plus menu transcript actions | Right-click message: Copy, Copy code, Retry, Regenerate. |
| I2 | Collapsible reasoning/tool traces | Rendered inline | Collapsible cards with default summary and Copy. |
| I3 | Workspace picker | Text field only | Native Browse + drag/drop + validation. |
| I4 | Queue manager | Hidden single queue | Show queued prompt, clear/edit/send-now. |
| I5 | Tool approval | None | Approval dialog with target/diff. |
| I6 | Model picker search | Flat menu | Searchable modal/list with active check. |
| I7 | Settings dirty state | Save always active | Disable Save until changed; show unsaved state. |
| I8 | Session rail actions | Rename/delete context | Add pin, duplicate, archive, export. |
| I9 | Status feedback | One label | Toast/severity/history. |
| I10 | Keyboard/focus | Basic Enter/Shift | Add shortcuts, focus order, visible focus. |
| I11 | Attachments | None | Explicitly decide Lite vs Pro before UI. |
| I12 | Scroll/jump/read position | Jump source exists; needs verification in all states | Verify button visibility and behavior. |

## 5. Sequencing

### Phase 0 — remove confusion and safety gaps

1. R1–R6, R8–R9 decisions.
2. U1/U2 workspace controls and tools explanation.
3. U3 read-only default + write approval.
4. U4 queue manager.
5. U5 settings scroll/key mask/Browse.
6. U6 status severity.
7. U13 tool running/cancel visibility.
8. I2 collapse reasoning/tool traces.

### Phase 1 — make the surface fully navigable

1. R7/R10/R11 final cleanup.
2. U7 search context; U8 model search; U9 long-content handling.
3. U10 accessibility; F4 command palette; F5 results list; F6 model metadata.
4. F1 structured tool history; F7 plan-mode UI; F8 context usage.
5. U11 session rail actions; U12 connection busy; U14 undo.
6. I1 message context; I6 model picker; I7 dirty state; I8 rail actions.

### Phase 2 — deliberate feature expansion

1. F10 offline/retry recovery.
2. F11 attachment decision; F12 run/patch/diff only with approval/undo.
3. F13 provider profiles; F15 code-block copy; F16 accessibility regression suite.
4. Pro boundary review: computer use/subagents stay Pro unless explicitly promoted.

## 6. Acceptance and verification

Each promoted item needs:

- a scene/action audit proving one owner;
- an isolated minimized test using the control path;
- a pixel check for layout/fit;
- a failure-path check (empty, disabled, invalid, denied, offline, cancelled);
- an `EXPECTATIONS.md` P-number and a named test.

Recommended tests:

- `run_redundancy_test.py`: no duplicate action owners; required nodes/actions resolve.
- `run_workspace_approval_test.py`: read-only default, path traversal denied, approved write, undo.
- `run_queue_manager_test.py`: queue text/count/edit/clear.
- `run_settings_usability_test.py`: scroll, masked key, Browse validation, dirty Save.
- `run_model_picker_test.py`: filter/active/capability.
- `run_accessibility_test.py`: focus order/keyboard actions.
- pixel check for long tool/reasoning collapse, workspace path, status/toast.

## 7. Definition of done for this plan

This planning pass is done when:

1. this audit exists and is linked from `EXPECTATIONS.md`;
2. the current live surface has been checked (one window, 50 nodes, no helper);
3. redundancy decisions are explicit;
4. every planned item has an owner, priority, acceptance, and verification path;
5. no item is presented as implemented before it is promoted and tested.

## 8. First cut recommendation

Start with **Phase 0, first five items**:

1. R1–R6, R8–R9 redundancy cleanup.
2. Workspace Browse + validation + tools explanation.
3. Read-only default and write approval.
4. Queue manager.
5. Settings scroll/key mask/Browse.
6. Status severity and collapsible tool/reasoning traces.

This produces the biggest reduction in user confusion without destabilizing the working tools/agent build.
