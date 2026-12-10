# Lite UI standards

These rules are mandatory for host-native scene controls and every
`host.module` surface. They are enforced by the full Lite gate, not left to
taste.

## 1. Pointer semantics

| Surface | Cursor |
| --- | --- |
| Button, link, session row, list row, toggle, menu item, tab | hand |
| Editable field, composer, search, rename input | text |
| Static label, card, message body, background | arrow |
| Disabled control | arrow; never hand |
| Splitter / resize edge | resizeHorizontal, resizeVertical, or diagonal |
| Drag handle | move |

Rules:

- Update the cursor on every pointer move, not only on press.
- Moving from an interactive region to a non-interactive region must restore
  arrow immediately.
- Popups own the cursor while open; an interactive popup row is hand and a
  popup field is text.
- Hover state and cursor must agree: if it looks clickable, it is hand; if it
  accepts text, it is text.
- No hidden click targets without a visible hover affordance.

## 1a. Rendering path

- The production host uses the hardware renderer by default. Software rendering
  is a fallback for failed Vulkan initialization, not a launch policy.
- Never force software rendering on a machine that can present Vulkan; it makes
  maximize, resize, and pointer latency visibly worse regardless of CPU.
- `status` reports `renderer` and `rendererFallbackReason`; a non-empty reason
  must explain why hardware was not used.

## 2. Hover, press, focus

- Interactive surfaces have a visible hover state.
- Pressed state is distinct from hover and clears on release/leave.
- Disabled controls have no hover/press response.
- Keyboard focus is visible with a 2 px accent ring or equivalent.
- Tab order follows visual order. Escape closes popups. Focus returns to the
  opener when a popup closes.
- Clicking a disabled control does nothing and does not steal focus.

## 3. Popups and menus

- Anchor to the opener, clamp inside the window, and never cover the opener's
  hit target.
- Dismiss on outside press and Escape.
- Focus the first useful field/row on open.
- Background controls do not receive input while a modal popup is open.
- A popup must not be wider/taller than the usable window.

## 3a. Window movement

- Never use the Win32 modal move loop (`WM_NCLBUTTONDOWN`/`HTCAPTION`) for an
  Aurora host window. It freezes Aurora presentation and lets DWM show a black
  or stale pre-drag surface.
- Window drag is owner-driven: move the HWND with `SetWindowPos`, keep the
  presented surface intact, and let the normal frame loop paint only when the
  content actually changes.
- Do not force a synchronous full repaint on every pointer sample while moving;
  that is the path that exposes erased/black frames.
- No drag snapshot, resize proxy, or pre-drag thumbnail may be visible during a
  window move. A black frame or stale pre-drag frame is a release blocker.
- Restore/maximize transitions still present one exact frame; snap previews may
  repaint because their content changes.

## 3b. Window resize

- Interactive resize reflows the retained scene at every new client size.
- Never stretch, scale, or snapshot the previous frame across a resize; text,
  cards, controls, and hit regions must stay crisp and correctly proportioned
  during the drag, not only after release.
- Software and hardware renderers use the same exact-layout rule.
- Resize frames must not show distorted text, stretched cards, blurry surfaces,
  or stale pre-resize content.

## 3c. Maximize and restore

- Maximize and restore present the exact new layout in the same WM_SIZE pass;
  deferring the paint exposes a black, white, or old-size frame.
- Prepare the exact target scene and frame before changing native window
  bounds. Where supported, finish the target Vulkan image before the commit
  and submit its presentation in WM_SIZE. The first present must be within
  one millisecond of the resize event. A CPU resize bridge is permitted only
  with an actual, reported `resizePreparationFallbackReason`.
- DWM's per-window maximize/restore transition is disabled for exact-layout
  host windows. It interpolates the pre-maximize surface and cannot be made
  seamless without either stretching (forbidden) or an app-owned animation.
- A maximized frameless window must not keep the DWM 1 px extended frame: that
  is the source of the white border flash during the transition.
- Restore the DWM frame extension only after leaving the maximized state.
- No blank, white, old-frame, or stretched-maximize frame is acceptable.
- W16's accepted desktop recording has complete background coverage, no stale,
  scaled, black, white, or uncovered edge frames, and zero missed DXGI updates.
  See [the investigation](WINDOW-TRANSITION-INVESTIGATION.md) for before/after
  evidence and the scope of validation.
- The clarified maximize experience (W16) is background first: final window
  bounds and complete app-background coverage immediately, followed by smooth
  movement of freshly rendered UI elements within that fixed area. Text and
  cards retain crisp, correct proportions. UI position changes are allowed;
  interpolation of the native window size or a stretched old window image is
  not. The host implements this as a 180 ms fresh layout reflow on an opaque,
  target-size Vulkan scene; GPU queue and visible-commit times are traced separately.
- Caption controls take their final bounds immediately. Their click targets do
  not slide across the window during content animation. Active motion is checked
  for long pauses as well as pixel correctness (W17).

## 4. Layout, type, contrast

- Spacing and sizes use a 4 px grid; common gaps are 4/8/12/16/24.
- Text sizes: 11 caption, 12 secondary, 13 body-small, 14 body, 16 section,
  18 title, 22 page title.
- Hit targets are at least 28 px high; primary buttons at least 32 px.
- Text contrast is at least 4.5:1; control borders and focus indicators at
  least 3:1.
- Color is never the only state signal; pair it with weight, icon, cursor,
  text, or position.
- Long text clips or wraps deliberately; no accidental overlap.

## 5. States and continuity

- Empty, loading, streaming, error, stopped, disabled, and success states are
  designed, not accidental.
- Module generations preserve scroll, active selection, expanded reasoning,
  and draft/focus intent where possible.
- A broken generation leaves the last good frame and reports the error.
- Popups and context menus reset on generation swap.

## 6. Module contract

Every `host.module` UI must:

- request the correct cursor on pointer move through `HostApi.setCursor`;
- expose JSON state needed across generation swaps;
- keep hit regions in sync with painted content;
- use the host token palette for color;
- dispatch controller actions instead of mutating controller-owned state;
- avoid host object references across the module boundary.

## 7. Composition and content

- Conversation content is centered in a readable measure (roughly 900–1100 px
  at desktop widths); it does not stretch edge to edge.
- Starter suggestions are real cards with a fixed width, padding, border/raised
  surface, and centered copy. They are grouped and centered, not stretched.
- Empty states are centered in the available area with one clear heading, one
  hint, and no competing debug labels.
- Sidebar cards must fit their visible children. Collapsed content is hidden or
  scrollable; no label or field may be clipped at the card edge.
- Metadata is human-formatted: sessions show `HH:MM` or a date, never raw ISO
  strings, sub-second precision, or serialized timestamps.
- Chrome contains user concepts, not implementation concepts. Avoid labels such
  as “Session controls” when “Mode” or no label is sufficient.
- One primary action per region. Secondary actions are quieter; destructive
  actions use danger styling and confirmation.
- Hidden approval/error rows do not reserve visual space until active.
- Every card, row, field, and button aligns to the same left/right content
  edges within its column.

## Enforcement

- `tests/run_ui_standards_test.py` hovers real controls and asserts cursor
  semantics for the commands button, settings button, session row, composer,
  static chrome, settings field, and Save button.
- `tests/run_visual_standards_test.py` runs layout/clipping audits at
  `1180x780` and `980x720`; hidden nodes are excluded because they are not
  visible UI.
- `tests/run_drag_move_test.py` performs repeated real window moves through the
  owner-driven path and rejects a black/erased frame.
- `tests/run_maximize_restore_test.py` maximizes and restores the real window,
  checking both sizes and rejecting blank/black frames.
- `tests/run_frame_trace_test.py` records every presented frame during
  maximize/restore, requires hardware Vulkan, and rejects intermediate widths.
- `tools/check_drag_standards.py` rejects the OS modal move loop and app calls
  to `beginSystemMove`.
- `verify.py --full` runs that test with the generated modules.
- During development, `tools/live_dev.py` rebuilds the module and the host
  exposes the current cursor in `status` for diagnostics.
- A UI change is not complete until the standards test and the full Lite gate
  pass.
