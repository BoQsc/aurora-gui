# Agent control and delivery

The control flow distinguishes user scope, observations, verification and
delivery. These are separate facts. A checklist or successful checker cannot
establish that a complete product has been delivered.

## Ownership

`taskstate.d` implements the native `task` control operation. `taskflow.d`
retains user message IDs and branch ownership. `toolsettlement.d` applies
validated changes in both the desktop and asynchronous conversation actor.
`turnpolicy.d` decides whether to answer, recover, continue a goal or retain a
real dependency. Transport retries and native tool execution remain shared.

Small replies and lookups use their ordinary response path. An ambiguous
project follow-up is interpreted in its conversation with `task scope`, rather
than trusting the lexical intent hint. Actual native mutations also establish
implementation intent. An outcome assessment may be included in the relevant
`verify` call, using `$check` to cite that call, so successful work needs no
additional bookkeeping round. Existing receipts may instead support `task
complete`. Persistent goals use `goal_complete`, reusing an accepted assessment
or supplying one with the completion call.

## The eight changes

| Former failure | Current behavior |
| --- | --- |
| Recovery demanded another operation regardless of relevance | Pending outcomes cause reassessment with actual failure evidence and adaptive backoff. Tool selection stays automatic; there is no tool or round cap. |
| Keyword classification owned follow-up behavior | Lexical intent is provisional. Semantic scope records the current user request, purpose and adopted discussion without erasing the parent project. Explicit reply/hold boundaries remain binding. |
| Passing checks and completed plans meant task completion | Checks establish only their measured behavior. Delivery requires scope coverage, real evidence, an integration review and no unfinished outcomes. |
| Model-written expectations replaced user requirements | Coverage references original user message IDs. Explicitly adopted discussion follows its saved ownership lineage. Agent plans cannot remove user scope. |
| Receipts encouraged checking a shadow copy | Source observations and native mutations bind the actual checkout. A receipt from a different checkout cannot verify the bound source. Non-Git files bind their directory. |
| UI additions accumulated without integration review | Delivery review covers command ownership, reuse and redundancy. Relevant UI changes require observed image evidence as well as applicable behavioral checks. A reported review finding leaves delivery open. |
| Every real constraint was rejected as something to retry forever | Evidenced constraints retain an open outcome after feasible independent work. External dependencies receive scheduled cancellable retries; the matching successful operation clears them. Essential user facts are not invented. |
| Multiple policy/checkpoint layers competed | One concise base policy and one fresh task state reach the provider. Historical control instructions stay saved but are not replayed. Default periodic plan nudges and forced-operation dispatch are removed. |

## Invariants

- Passing checks, source grounding, revision tracking, named failed checks and
  receipt provenance stay enforced. Model prose is not a receipt.
- A rejected inline delivery assessment retains the genuine passing checker
  result and records why delivery remains open.
- An identical corroborating check does not demand another delivery review.
  A new mutation or changed checked inputs invalidates the accepted assessment.
- Plans and subsidiary work records are advisory unless the user explicitly
  selects strict planning. Explicit Plan mode still requires approval.
- Normal Send queues for the next entire turn. Side replies and research retain
  the parent scope and checks; they do not authorize unrelated implementation.
- Cancellation, user constraints, saved history and branch navigation retain
  their ownership. Ordinary failures do not require Continue.

## Deterministic verification

`tests/agent_rewrite_contracts.d` tests the reducer, workspace binding,
dependencies, delivery assessment, inline assessment rejection, policy
projection and persistence. Pass the saved conversation JSON as its optional
argument to replay the exact false-completeness final
`m639315638396492939-229` in `t-m639315464733954553-655` without modifying that
conversation. The replay rejects the historical final, restores the original
resolve-all scope and rejects completion with the omitted workflows.

`python tests/test_agent_rewrite_actor.py` uses a local scripted HTTP server,
the production asynchronous actor and real native file/check operations. Both
ordinary and persistent-goal paths encounter HTTP 503, printed DSML instead of
an executed tool, a failing Python assertion and a false final claim. They
repair the actual source, pass its behavior check, assess delivery inline and
finish automatically. The fixture checks exact request counts and automatic
tool selection, with stale provisional plan rows deliberately left pending.
Fixture deadlines and expected request counts detect regressions; they impose
no production tool limits.

Related scope, composer queue, simple request, recovery, grounding, native
assertion, receipt revision and history fixtures cover the retained guards.
Logs and source/binary receipts belong under ignored `build/agent-control-rewrite`.

These checks prove native transitions and deterministic recovery, not universal
model competence. A model can still misjudge semantics, scope coverage or
visual quality. Evidence IDs and image observations establish provenance, not
the correctness of every assertion about that evidence. Live provider/product
quality tests must be reported separately when authorized. This rewrite does
not itself implement the missing features in the historical Lite project.
