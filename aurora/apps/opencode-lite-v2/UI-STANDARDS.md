# OpenCode Lite UI acceptance and composition

The authoritative common rules are the [Aurora Host UI standard](../../UI-STANDARDS.md)
and [window system standard](../../WINDOW-SYSTEM-EXPECTATIONS.md). They apply to
all Lite scene controls and UI modules. This document contains only Lite-specific
composition and validation; it does not override the shared window behavior.

## Product composition

- Center the transcript and composer on the same axis. Match their reading
  widths at the default window size and reflow at the minimum size.
- Starter suggestions are padded cards grouped around the empty-state heading;
  they retain readable proportions while the live layout reflows.
- Give the session rail, provider details, mode controls, conversation, and
  composer a clear hierarchy. Metadata uses human-readable times/dates.
- Keep Send primary. Secondary composer actions belong in More. Approval,
  error, and queue controls appear only when relevant and reserve no hidden space.
- Collapsed sidebar cards fit their visible children; expanded content fits or
  scrolls. No visible label, field, or button is clipped.
- UI-module generations preserve session selection, scroll, draft, expanded
  state, and focus intent. Product actions go through the controller.

## Delivered package

Lite currently requires `conversation.dll`, `sessions.dll`, `commands.dll`, and
`settings.dll` alongside its executable. The zero-CRT standalone executable is
not a single-file bundle. Validate the delivered directory, all module loads,
actual visible UI, and the renderer after copying it.

Normal user launches do not include background-test `--no-activate` or
`--start-minimized` flags. A process, restored bounds, or loaded-generation count
alone does not prove that the user can see and interact with the app.

## Checks and coverage

- `run_showcase_test.py` uses a copied host and temporary settings. Check the
  provider details and queued composer at minimum width, repeated popup use,
  draft selection across valid and invalid swaps, first streamed content
  before socket close and controller replacement after a reply.
- `run_ui_standards_test.py`: action/field/static/popup cursor and interaction checks.
- `run_visual_standards_test.py`: visible-control clipping at 1180x780 and 980x720.
- Frame, move, maximize, lifecycle, and desktop checks follow the shared window contract.
- `verify.py --full`: functional, UI-module, renderer, package, and startup regression gate.

See the [Lite window acceptance report](WINDOW-SYSTEM-EXPECTATIONS.md) and
[measured investigation](WINDOW-TRANSITION-INVESTIGATION.md) for before/after
results and remaining gaps. Contrast/typography review, interactive resize,
fullscreen/occlusion recovery, and wider monitor coverage are not automatically
certified by the cursor/clipping tests.
