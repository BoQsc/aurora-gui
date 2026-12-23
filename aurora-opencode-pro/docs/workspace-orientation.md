# Workspace orientation (agent intuition)

A model working in a parent folder or monorepo needs to know where the actual
projects and their rules live before it guesses paths or runs their tooling.
The referenced failure: a conversation whose workspace was the general
`aurora-gui` folder had no `AGENTS.md`/`AURORA.md` at its root, so
[project instructions](project-instructions.md) injected nothing. The agent
never saw the nested live-development rules and guessed at paths
(`aurora-opencode-lite`) instead of inspecting the layout.

## What the prompt now carries

A bounded `# Workspace orientation` section, built from the real workspace on
each prompt render:

- **Top-level folders** (sorted, hidden and generated folders skipped, capped
  at `workspaceOrientationFolderLimit` = 64, with a `(+N more)` marker).
- **Nested project guidance paths** — `AGENTS.md` / `AURORA.md` files found at
  depth 1 and 2 under the workspace (sorted, capped at
  `workspaceOrientationGuidanceLimit` = 16, directory walk capped at
  `workspaceOrientationScanDirLimit` = 128).

The section states plainly that nested guidance files are **not applied
automatically as rules**; the agent should read the guidance for the subproject
it is working in before editing or running its tooling. This keeps the existing
[project-instructions](project-instructions.md) guarantee (a monorepo's file
cannot silently govern a nested project) while fixing discoverability.

## Behavior

- An empty or missing workspace produces no body and no section, so the stock
  prompt is unchanged for empty projects.
- The section sits after `# Project instructions` and before `# Environment`,
  so the cacheable prefix and dynamic tail keep their positions.
- `workspaceOrientationSignature(workspace)` carries folder names plus each
  guidance file's path, size and modification time. The app's cached prompt key
  in `appui.d` includes it, so editing or adding a nested guidance file
  refreshes the cached prompt even though the root-only project-instruction
  signature is unchanged.
- Scanning is shallow and exception-safe: unreadable directories and missing
  workspaces silently yield what is available.

## Known limits

- Depth is capped at 2 and guidance listing at 16 files; deeper files are not
  advertised. The section is a bounded orientation aid, not a recursive search
  or a rule-enforcement mechanism.
- It does not load nested file contents; reading the right file remains the
  agent's job.

## Verifying it

```text
python tests/run_architecture_checks.py workspace_orientation_contracts project_instructions_test
```

`tests/workspace_orientation_contracts.d` asserts: top-level layout and
depth-1/depth-2 guidance paths appear; hidden/generated folders, depth-3
guidance and nested rule text never leak into the prompt; an empty workspace
adds no section; editing nested guidance changes the orientation signature;
and the folder/guidance caps hold with their markers.
