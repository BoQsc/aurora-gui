# AGENTS.md

## Start here: Sibling Aurora Host / Lite live development

**First check on startup:** before editing, launching, or checking anything
else, check whether a live development host is already running and attach to
it (Lite: `python -B tools/live_v2_check.py` on control port 8792; Host:
control `ping` / `tools/live_cli.py`). Only if no live host is running, announce
and open one; never begin with a fresh host launch or a second window.

When a task touches sibling `../aurora/` projects (Aurora Host, host-core,
OpenCode Lite, or other host-rendered apps), follow [AURORA.md](AURORA.md) and
[docs/sibling-live-development.md](docs/sibling-live-development.md). The
expected loop is one long-lived live host window: attach to the running host
(control port / `tools/live_v2_check.py`), apply scene/module/controller edits
live (watchers or live rebuild), and verify through the control channel or
headless host. Do not launch/kill/relaunch visible host windows per edit or
check, do not use `--no-single-instance` for visible development, and do not
rebuild the standalone EXE until final delivery. Keep each instruction file
under the 16 KiB prompt cap.

If a live-development tool raises `LiveWorkflowViolation` (or any equivalent
relaunch guard), treat it as a blocking workflow defect: fix the live-update
path (attach, live reload, controller supervision, hot-swappable UI modules)
instead of closing or relaunching the running program. Only an explicit user
request to restart the program authorizes a relaunch.

Guidance for AI coding agents working in this repository (Aurora OpenCode).

This project is written in **D** and built with **DUB**. Packages:

- `aurora-opencode-pro` — the desktop application (this repo).
- `aurora-opencode-core` — the core library it depends on.

## Golden rule: the running app is NOT the code you just edited

The executable that is currently running (`aurora-opencode-pro.exe`) is an
**already-built binary**. Editing `.d` source files does **not** change it. A
change is not "working" until a rebuild has happened **and** the rebuilt binary
has been relaunched.

Never report success based only on having edited the sources. This is the single
most common mistake here: the agent edits `source/auroraopencode/appui.d`, the
app keeps running the old build, and the change appears to do nothing (or the
next interaction fails with an error such as `undefined identifier ...` because
the running binary is stale).

## Agent discipline and rebuilds

Two failures to avoid, with a shared root cause: acting as if actions are free.

Productive task work has no fixed tool-round cap. Use the current task state,
actual results and relevant checks to decide what remains; do not stop at a
partial stage to satisfy an imagined round budget.

While a chat turn is active, normal Send/Enter queues the user's message for
the next complete turn. It must not inject that message as mid-turn steering or
reset the active task's checks or continuations. An empty composer keeps Stop;
the pending message's explicit Send now action remains an interruption.

- One file = one patch. Batch all edits to a file into a single
  `apply_patch`/`write`; many small sequential `edit` calls lose track of what
  is on disk and can leave a file half-written (e.g. a deleted function
  signature).
- Spend reads only on the unknown that gates the next edit; do not re-read for
  confidence or to restate what is already known.
- Complete the requested outcome and its relevant verification. Do not finish
  on unapplied edits, an unverified mutation, or a bookkeeping-only remainder.
- Agent control has three independent facts: actual user scope, current
  verification, and delivery assessment. `taskstate.d` owns scope/dependency/
  delivery transitions; `turnpolicy.d` owns continuation. A passing check or
  plan update never establishes whole-task completion. Bind receipts to the
  actual source checkout; never copy a project to satisfy receipt bookkeeping.
- Interpret follow-ups using the conversation. Keyword intent is a hint, not
  authorization or completion. Preserve original user message IDs and adopted
  findings through discussion, compaction and reload. A disputed claim needs
  fresh relevant evidence; an unchanged observation needs no repeated check.
- Plans and work items are advisory by default. Keep real failed checks and
  unfinished user outcomes binding. Use an evidenced dependency for a real
  user constraint or unavailable external prerequisite after independent work;
  do not replace it with unrelated tool activity or fabricate completion.
  For larger work, maintain one current plan of stable outcomes and put detail
  beneath each outcome using its ID. Merge ordinary updates; keep completed
  work and evidence. See [two-level planning](docs/two-level-planning.md).
- Keep recovery policy in the shared owner. Historical control messages stay
  saved, but provider requests never stack them: only the newest control
  instruction that opens an automatic turn (goal resume/continuation, recovery,
  plan reminder) reaches the provider, as a user-role turn, and the human's
  latest request survives compaction. See [agent control](docs/agent-control-rewrite.md).
- Ordinary direct test commands produce verification receipts. Use a tracked
  custom check once when needed; do not rerun passing commands through another
  framework solely to make their results count.

**A rebuild is a deploy, not a save.** `rebuild` persists the conversation,
**closes the running app**, runs `dub build`, and relaunches it with whatever the
source currently is - including half-finished changes.

- Rebuild only when the source is complete and coherent *and* applying it to the
  running app is the goal, and announce it at that moment.
- Never rebuild as a byproduct of answering a question, mid-discussion, on
  half-applied code, or twice for the same change.
- The rebuild *is* required to make a change real (see above); the point is to
  do it deliberately, not to skip it.

**General rule.** State-changing actions - writing files, and especially
rebuilding/relaunching the app - happen only when they are the requested outcome
or when they have been explicitly announced. Investigation and explanation are
read-only and produce no side effects.

## Build

- User preference: always rebuild after completing an implementation, verify
  the rebuilt binary and its relaunch, then check delivery performance. A
  source-only result is not completion. Prefer the in-app `rebuild` tool. If an
  external coding session does not expose it and Aurora is already closed,
  invoke the same rebuild flow through a detached copy of the application with
  `--aurora-rebuild-helper`; provide the current package and executable paths.
  Before closing a supervised app from an external session, honor
  `shared/rebuild.d`'s `writeSupervisorHandoff` protocol in the current
  supervisor's log directory and wait for both processes to exit. A shutdown
  crash can otherwise make the supervisor restart the old image during linking
  and lock the executable. Discover the current supervisor and its `--log`
  argument from the running app's parent; do not reuse a previous build's path.
  Completed user-requested fixes must publish to the configured update channel
  by default, including when the rebuild is launched by an external agent.
  Do not set `FORGE_PUBLISH_SKIP` for the final delivery rebuild. Use it only
  for an explicitly requested local-only build or an isolated intermediate
  verification build. Before reporting completion, run
  `python tools/publish-forge.py --required` with `FORGE_PUBLISH_SKIP` unset;
  confirm that publishing and public download verification succeed. A skipped
  or failed upload is incomplete delivery and must be reported explicitly.
  Keep the binary update and downloadable source aligned: before delivering an
  update, commit and publish its source to the maintainer branch selected in
  `assets/maintainer-source-branch.txt` and verify the remote contains that
  commit. Get source, sync, the rebuild guard, and contribution PRs all follow
  this branch; do not assume the repository's default branch contains the
  shipped app.
  Do not
  replace this flow with a manual build against a running executable. Report
  measured client overhead separately from provider/network latency; do not
  claim an absolute latency minimum from a finite benchmark.

- Apply a source change with the in-app **`rebuild` tool**, not a manual
  `dub build`/`dub run`. The tool closes the app, runs `dub build --build=release`
  in the package root, and relaunches it with the new build.
- Do **not** run `dub build` or `dub run` while the app is running. The live
  executable is locked, so DUB cannot replace it: the command either fails or
  rewrites the file while the old build keeps running, the edit never goes live,
  and the agent ends up recompiling the `.exe` over and over instead of
  triggering a rebuild. The `run` tool refuses `dub build`/`dub run` in Aurora's
  own package for exactly this reason. Use `dub test` (or a target with a
  separate output) when a build-only check is genuinely needed.
- Rebuild/restart flow: the app copies *itself* to a throwaway
  `bin/aurora-rebuild-helper-<pid>.exe`, spawns that copy as the agent, and then
  closes immediately; there is no separate helper executable to build or keep in
  sync. The agent waits for the image to be released, shows a small
  always-on-top progress window, runs `dub build` in place, records the
  lifecycle in `rebuildstate.json`, and relaunches the app supervised. A failed
  compile relaunches the previous build and the relaunched app reports the
  errors. `bin/restart-now.bat` and `bin/supervise-now.bat` drive the no-rebuild
  run/supervise paths; the app selects agent mode in `source/app.d` when `main`
  sees `--aurora-rebuild-helper`.
- Build-side support and in-app build-awareness both live in the single module
  `shared/rebuild.d`: the ledger (`rebuildstate.json` and the build artifacts),
  the app-side launch flow, the resume notice, the Win32 progress window, and
  the agent itself (`runRebuildHelperMode`, dispatched from `source/app.d`).

## How to check whether a rebuild already happened

Do this **before** concluding any change is complete:

1. **Reports/logs** — read `rebuild-report.txt` and `build.log` in the repo root
   if present. They contain the compiler errors and the tail of the build output
   (written by the rebuild agent in `shared/rebuild.d`).
2. **State file** — if `rebuildstate.json` exists, its `status`
   (`pending` / `running` / `ok` / `failed`), timestamps, duration, and log paths
   tell you whether a rebuild is in flight, succeeded, or failed.
3. **Staleness** — if any `.d` file is newer than the built binary, the running
   build is stale.
4. **Tool refusal** — a `run` call that reported it refused `dub build`/`dub run`
   means nothing was compiled: use the `rebuild` tool instead.

If the build is stale or failed, say so explicitly and recommend a rebuild
rather than claiming the change works.

## Definition of done for a source change

1. Edit the source.
2. Request the in-app rebuild (`rebuild` tool). Do not run `dub build` yourself -
   it cannot replace the running executable and only recompiles the file.
3. Confirm the binary is newer than the edited sources.
4. Confirm the rebuilt app was relaunched.
5. Only then report the outcome, and state what was actually verified.

## Aurora host app visuals (primary standard)

- App visuals belong in a host-owned `AURSFACE`. Do not put the app's primary
  rendering area in an external child HWND or child swapchain; DPI
  virtualisation can shrink it to 288x192 and offset it from a 360x240 host
  body.
- GPU apps render offscreen at the surface dimensions and publish
  double-buffered `AURSFACE` frames; the host owns placement.
- Animated apps write the inactive frame in place, flip the active frame,
  increment the sequence, and wait for host consumption.
- A host surface node must set `"flex": 1` to fill the resized/maximized host.
  Fixed bounds without flex intentionally remain fixed.
- Surface mouse capture must hide the host window cursor and restore it on
  Escape or focus loss. Producer-side `ShowCursor` does not affect the host
  window thread.
- Publish the native `AURSFACE` at the host-preferred pixel resolution. A small
  fixed surface upscaled by a flexed host is visibly pixelated; this is a
  producer-resolution problem, not a host-layout fix.
- Size the offscreen/readback target to the host work area and verify the
  surface publication rate. Oversized targets plus full readback can reduce
  movement to 15 fps; do not hide it with a fixed sleep. Keep native detail
  only while meeting the FPS budget.
- Verify with `../aurora/apps/verify_animated_surface.py`: sequence advance,
  host-ack progress, prior-frame consumption, and changed pixels. `host_read`
  may lag the newest sequence by one; never assert `host_read >= sequence` at
  an arbitrary sample.
- Verify flex and native sizing with
  `../aurora/apps/verify_native_surface.py --surface ... --title ... --scene ...`.
- Verify the live publication rate with
  `../aurora/apps/verify_surface_rate.py --surface ... --min-fps 30`.
- The full standard is [the app workflow](../aurora/apps/README.md).

## Conventions

- Preserve chat history unless the user explicitly deletes it. Regenerate,
  retry, editing, stopping, compaction and branch navigation must retain prior
  messages and continuations. Regenerated responses need numbered previous/next
  navigation during streaming as well as after completion and reload.

- Language: D. Match the surrounding style; add comments only where the code is
  not self-explanatory.
- Prefer small, targeted edits over whole-file rewrites.
- Keep the user's existing changes intact; do not revert unrelated edits.

## Driving a real desktop (games, GUI-only apps)

Rules that cost hours to rediscover live in
[docs/computer-use-game-testing.md](docs/computer-use-game-testing.md): native
input for games, coordinates only from native-resolution frames, one focused
batch per step because a fullscreen game pauses itself when it loses foreground,
and verification against the application's own confirmation text rather than a
changed picture.

This file is loaded into every prompt as the project-instructions section (see
[docs/project-instructions.md](docs/project-instructions.md)). Durable knowledge
belongs here or in `docs/`, not in a conversation that ends.
