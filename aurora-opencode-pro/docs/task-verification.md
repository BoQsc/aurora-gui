# Task execution and verification

## Ownership

An explicit existing Git checkout in a real user message becomes that task's
workspace. Quoted paths and spaces are supported. Internal messages, tool output
and rebuild notices cannot retarget it. Ambiguous references to multiple checkouts
preserve the previous workspace. Sidebar project membership is preserved.
Subpackage checks map to their checkout. A D compiler running in a temporary
directory maps to the task only when its source/include paths name that checkout.
Unrelated checks cannot satisfy it.

On restart, the recorded owner receives its specific cause and build result.
Other interrupted chats receive a neutral notice and resume their own objective
and guidance. Another chat's application rebuild does not verify their outputs.

## Run the relevant check once

Ordinary test commands produce native receipts without another verification
framework: pytest/unittest, conventional direct Python test files, Aurora's
architecture runner, and test executables ending in `_test`, `_tests`,
`_contracts` or `_smoke`. Help and collection-only invocations do not count;
the architecture runner's prune-only mode is also excluded. Python byte
compilation counts as compilation, not behavioral testing.

For an arbitrary custom check, add `check` and `inputs` to the same foreground
`run` call. For example:

```json
{"program":"python","args":["-B","check_artifact.py"],"check":"tests","inputs":["deliverable.zip","check_artifact.py"]}
```

This runs once and hashes the declared inputs before and after. Do not execute
the command first and repeat it through `verify`. When behavioral checks prove
the requested outcome already holds, `no_change_needed:true` permits a verified
result without an unnecessary implementation edit. Compilation alone cannot
establish that outcome.

## Optional multi-step verification

Use `verify` with inline `inputs` and `steps`, or save a reusable recipe and call
`verify({"recipe":".aurora/verify.json"})`. The runner executes a finite sequence
in one supervised operation, with progress and cancellation. Arguments are
literal arrays. Recipe commands stay foreground until their deadline; they do
not automatically detach at thirty seconds. Execution stops at the first failure.

```json
{
  "inputs": ["source", "tests"],
  "steps": [
    {"kind":"compile","command":{"program":"dmd","args":["-i","-Isource","-of=build/check.exe","tests/check.d"],"timeout":120000}},
    {"kind":"tests","command":{"program":"build/check.exe","args":[]}},
    {"kind":"prepare","command":{"program":"build/capture.exe","args":["tests/page.html","320","240","build/actual.ppm"]}},
    {"kind":"render","reference":"tests/reference.png","actual":"build/actual.ppm","referenceSource":"Independent browser; frozen HTML hash; 320x240; device scale 1"},
    {"kind":"interaction","command":{"program":"build/check.exe","args":["--interaction"]}}
  ]
}
```

Paths resolve from the task workspace; command `workdir` may override that.
`inputs` must cover the actual deliverables and relevant source/checker files.
Exclude files that the check itself generates or rewrites.
The recipe and inputs are hashed before and after execution. Reference hashes
are frozen before commands run. Changes invalidate the result. Receipts record
commands, results, source/recipe hashes, reference provenance, image dimensions,
image hashes and mismatched pixels.

Every successful checker targeting the task checkout receives an accepted receipt
with its tool call ID. Individual outcomes can cite it while other required
categories remain outstanding; partial coverage cannot certify the whole task.
Native recipe receipts remain current when the recipe, declared source inputs
and independent reference hashes still match. Unrelated process queries,
document edits or application restarts do not discard unchanged recipe proof.
A later failed recipe or render case supersedes the affected proof. Plain
command checks remain tied to the native source generation. Changed inputs
require fresh checks before completing new outcomes. Historical completions stay
recorded, and metadata updates do not reopen them or revalidate pending rows.
Input validation uses bounded inventory and hash caches within one native source
generation; changing file inventories refreshes content hashes.

An actual failed invocation stays pending until that same command passes again or
a corrected inline check records `check_revisions`. A passing check of another
command does not retire it, so verification stays open. Pending failed checks
travel with every tool-enabled request (`# Pending failed checks`, exact program,
arguments and observed failure), and a completion refusal names the failed call
before the generic verification status. The model therefore repairs the recorded
obstacle instead of repeating an assessment it cannot satisfy.

For D compilers with an explicit `-of=` output, a locked executable is built to
a unique temporary artifact automatically. Later recipe commands use that
artifact. Receipts record requested and effective commands and the output map.
The original executable, running window, recipe and independent references are
preserved. Other build systems can recover by selecting a separate output path;
a locked image is not a missing user-owned fact.

Types: `compile`, `tests`, `render`, `interaction`, `prepare`. Preparation alone
supplies no verification. Compilation requires a recognized compiler/build
attributable to the task checkout. Test/interaction commands must execute real
assertions with meaningful exit codes. A recipe is a declared contract, not proof
that its author chose complete assertions.

Rendering tasks require compile, test and render evidence. Rendering requests
that include browser interaction additionally require interaction evidence.
The successful recipe must supply the relevant set. Generic nonvisual tasks
retain existing checker behavior.

Images are compared as decoded RGBA, including PNG/PPM combinations. Dimensions
must match. Comparison is exact by default. Optional `channelTolerance` is 0..8;
`maxDifferentPixels` is at most 2% of the frame. Both are recorded. Choose them
from independent expectations, never to hide a known defect. A mismatch attaches
both reference and actual pixels to the next request, even on tool failure.

Bounds: 64 KiB recipe, 16 steps, 64 input roots, 20,000 traversed entries, 8 GiB
streamed source inputs (64 KiB buffer), 32 MiB encoded images, 16 million decoded pixels. Input symlinks
and paths outside the task checkout are rejected. Failed, detached, cancelled or
timed-out commands cannot certify success.

## Independent browser corpus

Original frozen fixtures cover box sizing/borders/padding, flex/grid positions,
SVG placement and button/link behavior. They use no external assets or fonts.
Capture references with an explicitly selected installed Edge/Chromium browser:

```powershell
python tools/capture-browser-reference.py --browser "C:/Program Files (x86)/Microsoft/Edge/Application/msedge.exe" --output build/browser-references --verify
```

This uses a private temporary profile and a local fixture server. The manifest
records browser/HTML/reference hashes, viewport and device scale. Existing
references are never overwritten. `--verify-existing` checks frozen hashes and
runs the current engine without recapture. The generated `verify.json` also works
with Aurora's native tool. The probe captures page content without window chrome
at the matching viewport. Interaction assertions check actual click dispatch and
link destinations.

The first comparison on 16 October 2026 passed 38 engine-test modules but failed
the independent box-model frame by 14,200 of 76,800 pixels. Both images confirmed
wrong border color and width. This is an existing browser-engine discrepancy;
the new runner correctly keeps rendering verification failed. Passing client
regressions does not mean the browser corpus passes.

## Progress, context and diagnostic review

Continuation measures completed outcomes and accepted verification. Novel
queries, no-match results, repeated builds and plan rewrites alone cannot reset
stagnation. Three stalled continuations trigger a new diagnosis using a reduced
case, independent expectations and contradictory evidence. Further stalls trigger recurring recovery with a changed approach, preserving work/history. Actual outcome progress resets the
window. Productive tool work has no fixed round cap.

The model/context button's context menu controls the target and automatic
compaction. A selected target stays in effect for the entire task, regardless
of tool-round count. Auto uses the provider window. Provider limits and a
learned overflow budget can reduce a target; ordinary tool activity cannot.
The former 32-round cap, `adaptiveWorkingContext` setting and
`AURORA_WORKING_CONTEXT_TOKENS` override are retired. Existing settings files
load without reactivating the cap. Compaction retains the full transcript and
branches on disk.

The menu also exposes an optional diagnostic review:

- **Use this model for stalled-task diagnosis**: off until explicitly selected.
  A configured reviewer gets at most four requests and a 64k context ceiling
  through the current provider. Only inspection tools are advertised/accepted;
  the scheduler rejects mutation/execution even if requested. The main model
  resumes after the diagnosis. Aurora never automatically chooses a more
  expensive model or changes the task's main model.

Checklist reminders follow a missing work position or a phase mismatch, rather
than elapsed tool counts, and remain advisory. Identical durable checkpoints
are coalesced. Bounded task-state projections keep rolling checkpoint headers
within their budget even after many plan revisions. Full history is kept, and
`read_plan view=history` recovers earlier plans with their stated reasons.

## Network inactivity and checks

Each WinHTTP completion wait has an application-level inactivity deadline.
Default: 120 seconds per operation. Continuing data starts fresh windows; there
is no total generation cap. `AURORA_NETWORK_INACTIVITY_MS` accepts 100..600000 ms.
Per-request cancellation and callback/handle lifetime guarantees remain intact.

Regression coverage includes actual GUI/scheduler scope acceptance, wrong pixels
after green tests, two-chat resume isolation, distinct-search stagnation, changed
recipe inputs, preparation-only checks, reviewer routing/write rejection,
callback inactivity/connection release, conversation flow and preserved history.
Reviewer accuracy with real models remains an experiment. These checks establish
no universal latency or browser-correctness guarantee.

```powershell
python tests/run_architecture_checks.py task_policy_contracts task_policy_ui_contracts task_continuation_contracts early_plan_contracts history_preservation_contracts execution_ui_contracts
python tests/test_task_diagnosis.py
python tests/test_latency_transport.py
python tests/test_conversation_flow.py
```
