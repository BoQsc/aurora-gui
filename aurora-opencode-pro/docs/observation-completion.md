# Observation completion regression

On 2026-11-28 a saved chat asking "list what you see on desktop" exposed an
ordinary-turn loop. The request classifier did not recognize `list` as research,
so the generic imperative fallback recorded implementation work. Successful
directory listings could not satisfy the implementation action gate. The
engine consequently forced eight continuations for the same unresolved outcome,
repeating the answer and prompting unrelated subfolder exploration.

The correction classifies list, enumerate, read, search and show requests as
analysis. Explicit actions elsewhere in the same request still take precedence.
Existing completion and numerical-grounding checks remain in place; no retry or
tool-count limits were added.

Task restoration also corrects the obsolete implementation intent for an
unamended observation with its original user-message anchor. It preserves chat
history. Later actions or approvals, recorded work, and required or failed
verification prevent this migration. An observation during an active project
does not discard the project or its checks.

Desktop folder contents cannot establish what is visible on screen. The prompt
requires that distinction. With computer use disabled, the agent should give a
truthful capability limitation and finish the observation answer, without
unrequested filesystem exploration or a permission-to-continue question. This
does not enable or bypass the computer-use setting.

## Local evidence

`observation_completion_contracts` first failed on the original classifier for
the exact reported request. With the correction it covers fresh requests, mixed
lookup/action requests, the saved eight-recovery reproduction, restoration,
action amendments, approvals, recorded work, failed checks and goal ownership.
Its optional offline replay decodes a private snapshot through the application's
conversation codec and runs the actual settlement policy before and after intent
repair. The reported 27-message chat changed from requesting another turn to
settling as completed, with all messages preserved. The original chat files were
not modified.

Focused checks also cover request scope, conversation quality, task continuation,
numerical grounding and failed-check observations. These are isolated native
executables; no production image is replaced and no live provider is contacted.
The prompt checks establish the instruction and disabled-tool boundary; they do
not establish compliance by every future model response.

This is a source-only correction while releases and live runs are deferred. It
does not change the running 0.66.84 binary.
