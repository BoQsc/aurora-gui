# Aurora OpenCode Pro — Agent Logic, Tools and Chat Flow Audit

Scope reviewed:

- `aurora-opencode-pro/source/auroraopencode/agentloop.d`, `turnpolicy.d`, `executioncontrol.d`, `taskflow.d`, `taskstate.d`, `goalmode.d`
- `aurora-opencode-pro/source/auroraopencode/conversationactor.d`, `conversationregistry.d`, `execution.d`, `toolsettlement.d`, `toolscheduler.d`
- `aurora-opencode-pro/source/auroraopencode/tools.d`, `requestbuilder.d`, `requestpolicy.d`, `controlhistory.d`, `queuedprompts.d`
- `aurora-opencode-pro/source/auroraopencode/appui.d` (send/queue/retry/regenerate/duplicate/background paths)
- `aurora-opencode-core/source/auroraopencode/retrypolicy.d`, `providerstream.d`, `core.d`, `outputguard.d`

Method: static path tracing across desktop (`appui.d`) and actor (`conversationactor.d`) owners plus a standalone D probe for the retry policy (`build/audit-probe/retry_probe.d`).

## 1. High — persistent retry policy replays terminal provider failures forever

Locations:

- `aurora-opencode-core/source/auroraopencode/retrypolicy.d:29-42` (`ProviderRetryPolicy.resend`)
- `aurora-opencode-core/source/auroraopencode/retrypolicy.d:99-124` (`replayDelayMs`)
- `aurora-opencode-pro/source/auroraopencode/appui.d:28650-28666` and `:36327-36331`
- `aurora-opencode-pro/source/auroraopencode/conversationactor.d:1394-1400`

`replayDelayMs` returns `-1` for persistent rate limits and HTTP 401/403/404/422 with the documented meaning "do not replay; the user must decide". However `resend` only rejects a negative delay when `outageBudget > Duration.zero`:

```d
if (delay < 0 && !manual && outageBudget > Duration.zero)
    return RetryDecision(false, RetryReason.invalidRequest, 0);
```

The default configuration is the persistent policy (`outageBudget == Duration.zero`): `configuredProviderRetryPolicy` leaves the budget zero unless `AURORA_PROVIDER_OUTAGE_MS` is set, and `ActorConfiguration.outageBudgetMs = -1` is converted to that same zero value. Under that default, a `-1` delay falls through to the `60_000 ms` fallback and `retry` is true.

Behavioral probe output (actual `resend` implementation):

```
HTTP 401 Unauthorized => retry=true reason=transportFailure delayMs=60000
HTTP 403 Forbidden => retry=true reason=transportFailure delayMs=60000
HTTP 404 Not Found => retry=true reason=transportFailure delayMs=60000
HTTP 422 Unprocessable Entity => retry=true reason=transportFailure delayMs=60000
You have hit your usage limit => retry=true reason=transportFailure delayMs=60000
bounded 401 => retry=false reason=invalidRequest
```

Impact: an invalid API key, forbidden route, missing model endpoint or a permanent quota wall is auto-resubmitted every 60 seconds indefinitely instead of surfacing as a terminal failure, in both the desktop and actor execution paths.

## 2. High — the diagnostic/reviewer model path is unreachable in both execution owners

Locations:

- `aurora-opencode-pro/source/auroraopencode/turnpolicy.d:34` (`TurnDecision.diagnosticRequests`, never assigned anywhere)
- `aurora-opencode-pro/source/auroraopencode/conversationactor.d:646-705`, `:751-755`
- `aurora-opencode-pro/source/auroraopencode/appui.d:24398`, `:24440-24447`, `:28397-28399`, `:28440`

Evidence:

- `decideTurn` never sets `diagnosticRequests` or `clearDiagnostic`, so `decision.diagnosticRequests > 0` is always false; `policy.diagnosticAvailable` is populated in `appui.d:24398` but never read by `decideTurn`.
- In `ConversationActor.beginDiagnostic()` (lines 751-755) only `diagnosticRemaining` and `diagnosticUsed` are set; `diagnosticActive` is never set to true.
- In `ConversationActor.request()` lines 668-675, `diagnosticActive` is forced to false and `diagnosticRemaining` to 0, then `roundModel` is chosen with `diagnosticActive ? config.diagnosticModel : session.model` (always `session.model`) and `thinking` is selected with the same false flag (line 705).
- In `appui.d`, `_execution.diagnosticActive` is only ever assigned `false` (lines 24442, 28398, 28440, 37666); it is never set true.

Impact: the configured diagnostic model and the entire read-only diagnostic-review branch can never run; all review turns fall back to the ordinary model and ordinary execution path.

## 3. High — duplicating a conversation corrupts the source conversation's plan evidence

Locations:

- `aurora-opencode-pro/source/auroraopencode/appui.d:33679-33709` (`duplicateSession`)
- `aurora-opencode-pro/source/auroraopencode/appui.d:33778-33806` (`duplicateSessionCompacted`)
- `aurora-opencode-pro/source/auroraopencode/taskflow.d:521-535` (`remapTaskContract`)

`duplicateSession` copies `copy.taskSteps = source.taskSteps;` and `copy.nestedPlans = source.nestedPlans.dup;`. The outer `nestedPlans` array is duplicated, but each nested `plan.steps` slice still aliases the source's step storage; `taskSteps` is not duplicated at all. Then `remapTaskContract(copy, idMap)` runs in-place writes:

```d
foreach (ref step; session.taskSteps)
    foreach (ref evidence; step.evidence) if (auto mapped = evidence in ids) evidence = *mapped;
foreach (ref plan; session.nestedPlans)
    foreach (ref step; plan.steps)
        foreach (ref evidence; step.evidence) if (auto mapped = evidence in ids) evidence = *mapped;
```

Because the copy's steps alias the source's steps, remapping the copy's evidence IDs rewrites the source conversation's `TaskStep.evidence` entries to IDs that only exist on the copy. `copy.messages` also shallow-copies `ChatMessage` (`toolCalls`, `images`, `retiredImages` arrays are shared) in `duplicateSession` line 33695 and `duplicateSessionCompacted` line 33792.

Impact: after duplicating a chat with a recorded plan, the original chat's plan/evidence links point at the new copy's message IDs, breaking evidence validation and completion checks in the source conversation and potentially allowing cross-chat mutation of plan state.

## 4. Medium — queued follow-up messages drop attachments/images and expose hidden attachment context as user text

Locations:

- `aurora-opencode-pro/source/auroraopencode/appui.d:26616-26681` (normal send path)
- `aurora-opencode-pro/source/auroraopencode/appui.d:26723-26732` (`queueFollowUp`)
- `aurora-opencode-pro/source/auroraopencode/appui.d:27083-27118` (`startNextQueuedFollowUp`)
- `aurora-opencode-pro/source/auroraopencode/attachments.d:590-665`

Normal `sendMessage` builds a visible summary, attaches `images` as inline image parts, stores `attachmentsJson`, and puts `attachmentContextBlock` in a separate hidden internal message. `queueFollowUp`, which is the normal Enter/Send path while a turn is running, instead stores:

```d
session.queuedFollowUps ~= text ~ attachmentContextBlock(_pendingAttachments);
```

and then clears the composer attachments. `startNextQueuedFollowUp` later takes that raw text as `userMessage.content`, creates no `images` and no `attachmentsJson`, and calls `addUserBubble(text)`. `appendComposerContext` only handles `@path` mentions and slash commands, not attachment blocks.

Impact: an image/file attached to a message sent while a turn is active loses its inline image payload and metadata; the hidden "Attached content and local file references" block is shown in the user-visible bubble and sent as ordinary user prose instead of hidden context.

## 5. Medium — queued prompt removal/edit/send-now desynchronizes the parallel context arrays

Locations:

- `aurora-opencode-core/source/auroraopencode/core.d:1452-1458` (`ChatSession.queuedGuidanceContext`, `queuedFollowUpContext`)
- `aurora-opencode-pro/source/auroraopencode/queuedprompts.d:5-30`
- `aurora-opencode-pro/source/auroraopencode/conversationimages.d:47-50`
- `aurora-opencode-pro/source/auroraopencode/appui.d:26774-26796` (`takePendingPrompt`)
- `aurora-opencode-pro/source/auroraopencode/appui.d:26845-26861` (`sendPendingPromptNow`)

Queued prompts have parallel text and context arrays; `queuePrompt`/`takeQueuedPrompt` maintain their alignment, and `ConversationImages` reads images from the context arrays. In `appui.d`, `takePendingPrompt` slices only `queuedGuidance` / `queuedFollowUps`, never the matching context arrays; `sendPendingPromptNow` also rebuilds only the text arrays.

Impact: for sessions whose contexts are non-empty (persisted/restored or produced by the actor owner), editing/removing/promoting a queued prompt at an index shifts the contexts, so a later prompt inherits the wrong images/`inputId`/hidden context, or image context is silently dropped.

## 6. Low — constrained-window control-history compaction can insert a boundary mid-turn and duplicate checkpoints

Locations:

- `aurora-opencode-pro/source/auroraopencode/controlhistory.d:88-113`
- `aurora-opencode-pro/source/auroraopencode/appui.d:20108-20863` (`ensureDurableTaskCheckpoint` called at 28421)
- `aurora-opencode-pro/source/auroraopencode/appui.d:24993`, `:35976` (tool-continuation requests with `userTurn=false`)

`controlHistoryCompactionNeeded` normally requires a real human boundary and the last message to be that human request (`path[$-1]` user non-internal). Its constrained-window branch (`if (constrainedWindow) return count >= 2;`) bypasses both checks. `ensureDurableTaskCheckpoint` runs for every `startChatRequest`, including automatic tool-continuation requests with `userTurn=false`. When it emits a boundary it then scans backwards for an existing checkpoint and stops at the newly appended boundary, so it cannot see the previous checkpoint and appends a duplicate durable checkpoint.

Impact: in small context windows (<= 32k budget) a history-boundary message can be appended in the middle of an active turn, violating the module's own "never change projection mid-turn" rule and appending duplicate task checkpoints.
