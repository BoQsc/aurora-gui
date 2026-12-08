# Two-level planning

Larger tasks use one current advisory plan. Its main rows describe stable user
outcomes; detail belongs beneath the relevant outcome. Small questions and
straightforward edits need no plan.

`update_plan` updates the main plan by default. Pass `parent_id` to update only
that outcome's subplan. Tool feedback and `read_plan` expose the IDs. Ordinary
updates merge: omitted rows, completed work and evidence survive, and the rows
keep the order the submission lists them in, with retained completions above
the current work. Rename a row using its existing ID. Use `plan_mode: "full"`
when the checklist should be replaced outright; `replace_entire_plan: true`
explicitly replaces the selected plan. The older
`update_subplan` tool and numeric `parent_step` remain compatible, but saved
ownership follows `parentId`, never a changing row number.

Existing plans receive durable IDs when loaded. Renaming, reordering, saving,
restoring and history previews keep child ownership. Finished subplans collapse
without deleting their contents. The current plan appears once, inline or in
the detached panel. History starts collapsed; deliberate revision previews show
the matching historical detail and return to the current plan on pointer leave.

Plans describe approach and progress. They do not authorize actions, require
approval, limit tool use, satisfy failed checks or establish task completion.
Actual user scope, source grounding, verification and delivery assessment keep
their existing independent owners. Local recovery changes the relevant detail;
it does not require replacing the main outcomes or repeating the checklist in
chat.

Offline coverage: `two_level_plan_contracts` exercises native tool settlement,
merge semantics, stable identity, migration and advisory completion;
`two_level_plan_ui_contracts` exercises the single current view, default detail,
history disclosure and retained completed detail with the native renderer.
