# Aurora Host UI standard

This is the shared UI contract for every host-based program in the superseding
`aurora/` project. It replaces app-local copies of the common rules. It applies
to scene controls, host chrome, dialogs, `host.module` UI generations, and UI
drawn on application surfaces. Product-specific content remains app-owned.

Use the common [window standard](WINDOW-SYSTEM-EXPECTATIONS.md) and
[host design system](aurora-host-core/DESIGN-SYSTEM.md). Smooth windows and
correct controls are framework defaults, not optional per-application polish.

## Pointer semantics

| Surface | Cursor |
|---|---|
| Enabled button, link, actionable row/card, toggle, menu item, tab | Hand |
| Editable field, search, editor, rename input | Text |
| Static text/card, content, background, disabled control | Arrow |
| Splitter or resize edge | Matching horizontal, vertical, or diagonal resize |
| Explicit drag handle | Move |
| Blank titlebar area | Normal caption cursor; owner-driven window drag |

Update the cursor on pointer movement and popup entry/exit. Leaving an action
restores the appropriate cursor immediately. Painted affordances, cursor, and
hit testing agree. There are no invisible clickable areas without an affordance.
Popups own input and cursor semantics within their active surfaces.

## Hover, press, focus, and keyboard

- Enabled actions have visible hover and distinct pressed states. Press clears
  on release/cancel/leave. Disabled actions neither respond nor steal focus.
- Keyboard focus is visible: a 2 px accent ring or an equivalent clear indicator.
  Tab order follows the visible hierarchy and skips hidden/disabled controls.
- Menus and dialogs support Escape and return focus to their opener. Text
  fields use ordinary editing/selection semantics; global shortcuts do not
  intercept text intended for an editor.
- Pointer capture ends on release, Escape, cancellation, or focus loss as
  appropriate. A lost capture never leaves a pressed/dragging state stuck.
- Caption and edge hit targets are correct from the first committed bounds.
  They do not slide across the window while content reflows.

## Menus, popups, and dialogs

- Anchor deliberately, clamp to usable bounds, and keep the opener reachable.
  The panel fits or scrolls; visible items are never accidentally clipped.
- Outside press and Escape dismiss transient popups. Click-away hit testing
  does not steal hover or unrelated input from the entire root.
- Hover flyouts use show intent, hide grace, and a pointer-inside check so the
  pointer can travel from opener to panel without flicker.
- Modal dialogs block background actions and focus the first useful control.
  Ordinary commands do not introduce unnecessary confirmation dialogs.

## Rendering and motion

- Use Aurora Canvas, the shared text engine, host tokens, and the shared window
  system. Applications do not introduce private text/raster/window paths.
- Vulkan is the normal host renderer. Software is a diagnosed fallback or an
  explicit diagnostic choice, with its reason available through host status.
- Maximize/restore commits full canvas, final native bounds, and caption
  controls immediately. Only live content reflows, currently over 180 ms.
- Text, controls, cards, and hit targets retain their native proportions during
  every resize/motion frame. No whole-window scaling, stale snapshot, or release
  jump is acceptable. DWM's size animation does not replace live layout.
- Reuse shaping/retained draw data only when its geometry is valid. Wrapped
  text still wraps at the current width. Cache reuse never freezes a layout.
- Drive animation with the host tick/clock, sanitize invalid deltas, and
  invalidate changed content. Avoid expensive cold work on the first visible
  motion frame. Measure click response and frame cadence, not only total time.
- A fixed-resolution image, video, or 3D view may intentionally contain/letterbox
  content. That is not permission to stretch application text or controls.
  UI on a shared pixel surface must redraw for the preferred physical size or
  use reflowing host scene/UI-module controls.

## Typography, spacing, contrast, and hit targets

- Use shared font roles and semantic color/metric tokens; avoid per-widget
  font/color experiments. The default UI uses a coherent type hierarchy and a
  4 px spacing grid, commonly 4/8/12/16/24 px gaps.
- Keep body copy readable and deliberate at each supported DPI. Use roles for
  captions, secondary copy, body text, section titles, and page titles.
- Normal text contrast is at least 4.5:1. Control boundaries and focus
  indicators have at least 3:1 contrast against their surroundings.
- Color alone does not communicate a state; pair it with text, icon, shape,
  weight, or position. Disabled and secondary content remain legible.
- Control hit targets are at least 28 px high; primary actions are at least
  32 px high. Layout and hit geometry remain aligned at fractional DPI.
- Long text wraps, truncates, or scrolls intentionally. No overlapping labels,
  clipped visible buttons, inaccessible fields, or content behind the caption.

## Default composition

- Start with a pleasant, complete composition at default and minimum sizes.
  Align controls to shared edges and group related actions. Avoid accidental
  blank strips, competing headings, or oversized empty panels.
- Reading-oriented views use a centered readable measure. Editors, canvases,
  timelines, and dense tools use the work area according to their content.
  A chat-specific sidebar or content width is not mandatory for other products.
- One clear primary action per region; secondary actions are quieter.
  Destructive actions use clear labeling and appropriate danger treatment.
- Empty, loading, working/streaming, stopped, error, disabled, and success states
  are designed. Hidden approval/error/queue controls do not reserve empty space.
- Cards and sidebars fit their visible children or scroll. Expansion/collapse
  preserves clear hierarchy. Use human-formatted metadata and timestamps.
- Chrome uses product concepts. No module errors, node counts, renderer names,
  serialized state, implementation labels, or debug build details in normal
  user-facing chrome. Explain product failures in user terms.

## Modules, state, and delivery

- A UI generation uses host callbacks for text, paint, cursor, and actions;
  hit regions match the current painted layout. It does not own another HWND,
  renderer, glyph atlas, or frame clock.
- Preserve scroll, selection, drafts, expanded state, and focus intent across
  successful swaps. A broken generation retains the last good UI and reports
  diagnostics without replacing usable content with implementation errors.
- Reset transient menus/popups appropriately on a swap. Do not retain host
  object references across module boundaries.
- The application owns domain state and action policy; UI dispatches actions
  through the controller/host contracts.
- A delivered bundle includes all scene-referenced DLLs/assets. Test that exact
  bundle after copying/installing it. Loaded generation counts are supporting
  evidence; actual visible controls, text, and interactions must also work.
- User launches use normal visibility/activation. Background diagnostic flags
  are not copied into a user's launcher. Do not say a window is open in front
  merely because its process exists.

## Enforcement and scope

Every application inherits these rules and the W1–W19 window expectations.
The reference checks are listed in the [window standard](WINDOW-SYSTEM-EXPECTATIONS.md).
Run shared regressions and affected app smoke/interaction tests; review actual
default/minimum/large/DPI layouts and both desktop transition directions.

Cursor/clipping tests do not automatically certify typography, contrast,
accessibility, lifecycle recovery, or every monitor. Keep those acceptance
results and remaining gaps explicit. A source assertion, node count, module
generation, compilation, or settled image alone cannot certify the UI.

Host-wide fixes belong in shared code, with reproduction and regression
evidence. Applications may extend product content and design tokens, but may
not weaken common behavior or hide a framework regression with a private fork.
