# Reply, observation and action completion

The 2026-11-28 desktop-listing regression was one instance of a broader error:
an unfamiliar opening word became an implementation task, and familiar verbs
such as `write`, `create` and `rewrite` implied an artifact edit even when their
deliverable was the reply itself. A first 69-request local corpus reproduced
43 incorrect policy decisions, including forced continuations, unavailable
lookup tools, and answer-only classification of a goal containing a later action.

## Shared interpretation

`requestInstructions` interprets the instruction before both request intent and
artifact evidence are inferred. The other scope predicates use the same
interpretation, so quoted failure reports, holds, approvals and plan commands
cannot independently create obligations.
This interpretation is local to policy; the model receives the original user
text and source material, and chat history is not rewritten.

- A generated reply is distinct from an external artifact. Output vocabulary
  is open: a limerick does not need its own exception to the verb `write`.
  Concrete destinations, project/code/UI targets and work references retain
  their action requirements. Explicit inline code is a reply; code written to a
  file is an edit.
- Source references are distinct from destinations. A summary **of** a file
  needs observation; a summary written **to** a file needs an artifact effect.
  Windows drive colons and URLs are not source-material separators.
- Quotes, code fences and explicitly introduced source material are data.
  Action words inside them do not authorize those actions. A separate directive
  survives the response frame, including a new paragraph beginning `Then`.
- An unfamiliar opening word alone no longer demands implementation evidence.
  Concrete work targets and references to ongoing work still preserve terse
  action requests. Uncertain informational requests keep their tools.

The interpretation and compiled expressions are cached on the policy thread.
This adds no provider request, task/tool count limit or plan requirement.

## Completion and grounding

Reply and conversation contracts do not require action evidence. A saved
misclassified reply or observation can be repaired only with its original user
anchor, no later action/approval, no recorded work and no required/failed
verification. History is preserved. Restoring an ordinary reply does not waive
an active project's checks.

A conversational prefix cannot override a later real action when deciding
whether a goal is answer-only. A completed previous task also cannot make the
next explanation tool-free: only an explicit final handoff or a question wholly
about recorded task state may do that. Merely mentioning `status` or `summary`
does not establish that a new source has been read.

Actual edits in the current turn retain their verification obligation even if
the request was interpreted as a reply. This applies to required, failed and
missing verification flags; an artifact-only receipt cannot substitute for the
required tests. A diagnostic check's own output files do not turn that check into
an implementation edit. Earlier edits also do not create a new obligation for
an unrelated answer turn.

Numerical grounding, named failed checks, verification receipts, artifact input
coverage, strict-plan opt-in and productive long-goal continuation remain
separate obligations. No retry ceilings or tool limits were introduced.

## Local regression coverage

`simple_request_completion_contracts` covers 61 reply requests, 22 lookups and
39 action controls. Each reply/lookup also has a separate-action variant,
an obsolete saved-header replay and an active answer-goal check. Histories
include synthetic provider and filesystem failures before the terminal answer;
lookups after a completed edit must retain their tools. These are policy tests,
not live model or provider runs.

The accompanying native suites cover ordinary task scope, the original desktop
loop, project goal ownership, genuine failures, numerical claims and execution,
inline/native verification, receipt reconciliation and planning. The application
binary is unchanged while releases and live runs remain deferred.
