# Conversation quality

The current request and its durable task have separate intent and identity.
Questions and investigations preserve the parent objective, plan and work position without resuming implementation. Explicit task switches
archive the old contract and start fresh requirements. Completed tasks get a new
objective on the next action request. Continuation can restore archived work.
Intent recognition is conservative local English parsing; the full instruction
remains available to the model. It is not a general natural-language classifier.

Corrections own the work. A failure report or direction change ("I said ...",
"still not ...", "you are not fixing ...") keeps the active task running and
invalidates an earlier passing check, even after a completed turn. A terse
suffix such as "at all" inherits the correction it continues. A yes/no status
question ("is it all done and complete?") is answer-only and never becomes a new
implementation objective.

Plans keep stable IDs, acceptance conditions (`done`), categories, evidence and
blockers. Updates preserve omitted metadata, restore omitted completed steps in their original relative order, and reject dropped unfinished
outcomes at every plan size. Completed steps need compatible successful tool
evidence. Verification steps additionally need an accepted current check.
Unfinished substeps prevent parent/task completion. The agent records a short
living plan for every request; a direct answer gets a one-step answer outcome.
Steps adapt in the same turn at phase changes, detours, new evidence and
requirement changes while preserving objectives and completed outcomes. The
default plan-first gate covers substantial or multi-call work, so a single quick
action proceeds without a planning round. Plan maintenance never adds a
completion round. Strict checklist and evidence enforcement remains an explicit
opt-in.
New outcomes are appended after existing items automatically, even when the
model submits them at the beginning or in the middle. Their relative order is
preserved. Tool feedback reports the applied order. Explicit user-directed plan
replacement can establish a new order.
Existing plans require an explanation for additions, changed acceptance,
reordering, or pausing/skipping unfinished work. Normal completed-to-next progress
needs no explanation. Completed outcomes can reopen only with an explicit
`reopen_steps` ID and a reason; their old completion evidence is cleared. Stable
IDs cannot silently change, duplicate outcomes are rejected, and completed
acceptance cannot change while remaining checked. Reasons accompany durable
decisions; an explained focus switch retains the paused outcome's return point.
Entering editing or accepted verification prompts early internal reconciliation
when the active item still describes an earlier phase. Tool counts alone never mark a healthy plan stale or demand maintenance. Reminders stay bounded
and do not block tools, ask permission, or tick work without evidence.
An accepted optional check also records a passed verification result, so an
explicit verification outcome can complete even when no code change required it.
Action evidence and required verification remain necessary. Evidence shows what executed;
it cannot establish that a model chose complete behavioral assertions.

`update_plan.work_context` records the current action, next action and a detour's
reason, completion condition and return point under its stable parent step ID.
This context survives storage, copies, branches and compaction, and resets when
the active outcome changes. Nested work follows its parent's stable ID across
renames and reordering. Original requested outcomes accompany model-written
objective summaries so compaction cannot silently narrow the scope.

An empty action task cannot settle merely because the model said it was done.
Stagnation resets on newly supported evidence or accepted verification, not the
number of checked rows. Stalled replies trigger recurring diagnosis changes;
tools without new findings/effects get a recovery checkpoint every sixteen calls.
Neither limit ends authorized work or asks the user to restart. Exact repeated
calls remain suppressed; unusable output recovers with a different action.
Verification guidance names accepted checker formats and saved recipes so a
testing choice does not become a request for user intervention.
Analysis checkpoints request supported findings and never steer toward edits.
Native implementation tools reject analysis-only requests. Delegated work uses
the same completion gate and reports application-recorded evidence to its parent.

`request_input` replaces the advertised blocker tool. It accepts one essential
user-owned fact only after the agent records inspected sources/alternatives and
finishes independent work. Permission-to-continue questions and external-error
reports are rejected with recovery guidance. Genuine absent information is
recorded, but an active goal keeps running instead of settling into
`waiting_input`; it is never certified as completed. With multiple unfinished
outcomes/actions, `blocked_steps` must identify each remaining dependency;
`independent_work_complete` alone cannot pause unrelated work. Embedded routine
permission questions, implementation/file/test choices and locked-build
obstacles are rejected with recovery guidance. A supplied fact or short approval
such as "go ahead" resumes the same objective; unrelated conversational
follow-ups still stop. The legacy `task_blocker` name follows these same rules.
Commit/publish permission questions are also rejected: completed delivery is
authorized work, and a dirty worktree is handled by committing only this task's
changes or by reporting the local-only limitation.

The waiting state must correspond to an accepted essential-information request
on the active branch after the latest user message. On startup, a completed
false pause in the visible chat resumes the unfinished objective automatically.
Opening a conversation retries that recovery after its lazy history loads, so a
saved false pause cannot leave an active goal looking permanently idle.
A recorded Plan-mode proposal waiting for approval is an explicit user-owned
boundary, not a false pause: startup, rebuild, restart and conversation-opening
recovery leave it stopped with the approval controls offered until the user
approves, adjusts or rejects the plan.
Genuine missing facts and an explicit Stop remain respected. Legacy plans gain
a durable identity anchored before their first matching task snapshot, so a
later question or short confirmation does not hide earlier task evidence.
Unfinished work continues with useful tool actions; delivery summaries are
reserved for completion.
Provider/account outages and unavailable essential facts cannot be solved by
removing a completion gate; failures and incomplete work remain honestly recorded.

Task metadata survives normal storage, journal replay, copies, compaction and
branch selection. Earlier contracts and transcripts are retained. The active
plan's acceptance condition is available in its objective tooltip. Structured
constraints, decisions, rejected hypotheses and evidence accompany compaction.
The model receives a bounded projection of that state, prioritizing objective,
work position, return point, constraints and unfinished outcomes. Completed IDs,
accepted checker call IDs and recent plan-change reasons accompany it. The full
plan and audit remain saved. A large accumulated audit cannot overflow a rolling
checkpoint header and force compaction after every tool result.

New settings default to Concise. Explicit existing verbosity choices are kept.
The base prompt also requests concise, useful progress and final answers.
Verbosity controls visible language independently of reasoning effort. Tool
batching, the stable prompt prefix and image retirement remain supported.

## Adaptive work and discoveries

The durable task tracks the requested objective, larger outcomes and small work
records. A small task can use only work records; a larger task attaches them to
stable outcome IDs. `update_plan` accepts incremental `work_items` and
`work_context` without resending the checklist. Omitted records persist and new
records append. Completing the active small action updates its recorded focus;
explicit context can describe the more precise next action.

Record discoveries that change necessary work, approach or acceptance. Each
record identifies its parent, reason, origin (`planned`, `discovery`, `recovery`)
and completion condition. Batch related notes with useful execution. Ordinary
tool results do not require a new record. Planned detail and necessary recovery
belong under existing outcomes; a new requested result belongs at the end of the
outcome list. Detours retain an exit condition and return point. Existing parent
acceptance supplies defaults when those are already known.

Required work remains outstanding until supported by compatible successful tool
evidence. It cannot disappear from an incremental update, and an outcome cannot
complete with open required actions. Explicit, explained optional follow-ups
remain saved outside current scope; they do not silently become new obligations.
Reclassification, reparenting or reopening requires an explanation, and changed
completed acceptance requires reopening first. No records are required for a
quick answer or a task that needs no tracking.

`read_plan` provides a read-only summary or paged full details. Details can select
outcomes or actions and filter actions by parent ID, including objective-level
actions with an empty parent. Offset/limit and completed-record controls let the
agent recover precise evidence or acceptance after compaction without rewriting
state. The normal model context prioritizes current actions and required open
work, counts retained records and shows recent optional follow-ups. Full records
survive persistence, snapshots, branch navigation, task archives and journal
replay. No UI layout changes are involved.

```json
{"work_items":[{"id":"compat","step":"Preserve legacy IDs","parent_id":"import","origin":"discovery","reason":"Existing files use the legacy format","done":"Legacy regression passes","status":"in_progress"}],"work_context":{"action":"Preserve legacy IDs","detour_reason":"Legacy format discovered","done_when":"Legacy regression passes","return_to":"Finish importer"}}
```

```json
{"view":"details","collection":"actions","parent_id":"import","offset":0,"limit":12}
```

Run `python tests/test_adaptive_work.py` for real HTTP/native coverage, or add
`--production` to exercise the built executable in isolated fixture storage.

## Verification and measurement

`tests/conversation_quality_contracts.d` covers intent, scope switches,
questions/blockers, unsupported completion, evidence reuse, short-plan loss,
pending substeps, persistence, replay, branches, tool-loop stagnation and a
5,000-message performance fixture. Its timing measures local decision overhead,
without provider requests.

Run the existing HTTP/SSE suites for actual scheduler, UI and transport behavior:

```text
python tests/run_architecture_checks.py plan_consistency_contracts conversation_quality_contracts task_continuation_contracts task_policy_contracts early_plan_contracts tools_test history_preservation_contracts
python tests/test_conversation_flow.py
python tests/test_task_continuation.py
python tests/test_task_diagnosis.py
```

The opt-in live evaluation exercises analysis, implementation, a question and a
constraint-preserving correction in one conversation. It independently checks
artifacts and records resolution, model requests, tool calls, available token
usage, answer length and end-to-end latency. Question-line counts are a heuristic
for unnecessary questions, not a semantic judgment. Live latency includes the
provider and network and must not be presented as local client overhead.
It also requires accepted verification, completed task state and at most 100
words per reply. `--headless-loop-json` frames settled replies independently of
model-authored markers; live runs do not depend on the model repeating a sentinel.

```text
python benchmarks/conversation_quality.py --live
```

Use the same executable/model route, prompts and repetitions for comparisons.
One passing run establishes no universal model-quality or latency guarantee.
