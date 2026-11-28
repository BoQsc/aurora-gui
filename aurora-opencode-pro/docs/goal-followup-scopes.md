# Follow-up scopes during persistent goals

The 2026-11-28 local sequence tests reproduced 16 policy failures when a chat
switched between a reply, research and implementation during an active goal.
These included archiving the parent work after a local task completed, retaining
a read-only research role during goal work, reusing pre-approval action evidence,
and completing a research-shaped goal after it had acquired implementation work.

## Goal work and side requests

An active goal owns its task contract, constraints, work items, source receipts
and verification state even when a local task is marked completed. Ordinary
answers and research return to that goal automatically. An explicit read-only
restriction or hold is respected; a later authorized implementation instruction
or explicit goal resume can lift the restriction. Output formats such as
`Return only JSON` restrict presentation and do not themselves suspend a goal.
Separate no-edit instructions still apply.

The existing internal goal-continuation record is the durable work boundary.
It survives intermediate tool results and saved-state restoration, so a final
research answer does not become the requested deliverable again after every
tool call. Desktop and actor requests use the same admission policy to restore
the continuation role. New human messages and queued human steering supersede
older goal boundaries. Recorded response scope remains available for final
formatting after goal completion without authorizing further work.

Both request preparation and desktop answer normalization use the goal's
response contract after that boundary. A completed side calculation or JSON
reply therefore does not keep imposing its formatting instructions on the next
goal action or final answer. Numerical execution and claim checks remain active;
the completed side answer's formatting handoff is not a new task.

An implementation amendment upgrades the completion rules of a goal originally
phrased as research or a reply. A bare answer cannot complete the amended work.
An explicitly separate reply task suspends and archives the old goal exactly;
resuming restores that goal's own ledger and verification.

## Evidence and failure continuity

Approval opens a fresh action-evidence window. Old receipts plus a passing flag
cannot close newly approved work. A fresh approved behavior check can reuse a
delivered parent edit rather than requiring a gratuitous second edit. Existing
current, behavior-verified no-change receipts remain valid.

Unresolved named checks survive side questions. Resumed goal work replays their
checker obligations from the parent task, retaining exact command identities
and the original inline-check revision authority. An unrelated passing check
cannot clear them; the matching rerun or accepted correction can. Tool counters
and transient tool obstacles remain local to the current turn, so resolved old
startup or command failures are not revived with the checker obligations.
Model-generated inline checks remain correctable across side questions in active
goal work. User-supplied assertions stay protected across that task, and paused
goals retain the stricter current-request correction boundary.

No retry ceiling, tool-count limit, planning requirement, provider call or new
user approval step was added.

## Local regression evidence

`goal_followup_contracts` covers 24 complete reply/research/edit sequences across
active/completed task states and required/failed/passed verification states.
They include synthetic provider errors, filesystem failures, edit failures and
failed checks, then reach accepted goal completion and a settled turn. Targeted
cases cover saved-state restoration, original receipt reuse, fresh approvals,
research-goal implementation upgrades, named-check inheritance, numeric claims,
JSON formatting, explicit boundaries, queued steering and independent tasks.

The fixture models trusted tool receipts and policy decisions. It is not a live
model/provider campaign. The accompanying native grounding, verification,
receipt, scope, goal, recovery and compaction suites check the shared paths.
The production executable stays unchanged while versions and live runs are
deferred.
