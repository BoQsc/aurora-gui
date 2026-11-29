# Research completion and uncertain command effects

A command may invalidate earlier workspace evidence without proving that it
edited an artifact. Incomplete workspace observations are recorded as
`workspaceEffect: unknown`; complete observations distinguish `changed` from
`unchanged`. The existing conservative `workspaceChanged` invalidation remains.
Unknown effects neither count as progress nor establish a completed artifact edit.

Research and reply turns do not acquire a code-verification obligation solely
because an arbitrary helper command had unknown effects. Observed edits still
require verification. Implementation work remains conservative, named check
obligations remain recorded, and source/numerical evidence is still invalidated.

The old behavior produced repeated paraphrases of an already delivered research
answer: an incomplete snapshot manufactured an edit, then the outcome observer
kept requesting verification unrelated to the lookup. Restoration reconciles that
specific legacy bookkeeping only when there are no real edits, explicit checks,
goal obligations or planned work. It never labels unknown effects as unchanged
or marks code verified.

Startup and empty resume commands consult the shared outcome decision before
contacting a provider. A delivered healthy answer with no remaining obligations
settles without another message. New user requests, queued instructions, truncated
responses and unfinished work continue normally. All saved messages remain intact.

`research_completion_contracts` covers incomplete observations, actual command
mutations, required verification, codec persistence and repeated resume attempts.
Optional `AURORA_REPLAY_THREAD` and `AURORA_REPLAY_INDEX` paths replay a saved
conversation through the native policies without executing its tools or contacting
a provider. Live provider tests are separate from this offline replay.
