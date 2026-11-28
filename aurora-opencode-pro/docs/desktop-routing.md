# Desktop access

Files, APIs, CLI tools and headless checks are the default route for coding,
research and verification. Enabling desktop access does not make it a routine
prerequisite. The conversation owner computes access from the current request
and actual execution receipts, and the worker enforces that snapshot.

- **Allow screen capture without desktop input** is an independent opt-in,
  initially off. `screen` reads one relevant window without input or focus
  changes. An existing computer-use opt-in continues to include capture.
- **Desktop input - programmatic fallback only** permits requested GUI
  interaction or a fallback after a current execution receipt establishes a
  missing programmatic UI capability. Syntax errors, failed assertions,
  timeouts and provider outages do not establish that need.
- Input requires a named window/title, including in batches and loaded macros.
  Virtual background input is the default. The pointer overlay is optional.
  Background keyboard helpers post messages and never silently activate native
  input or raise a window. Queued input is not proof of an application response.
- Explicit native-input requirements or current capability failures allow
  `input_mode: native`. Both the argument guard and the native OS boundary
  enforce the route. Whole-desktop capture or unfiltered window inventories
  require a whole-desktop request.

Capture and input retain the stop switch and the scheduling worker's cancellation
token. Cleanup can still release already held input after cancellation; it cannot
send new gestures through that exception. Disabling input does not disable an
independently enabled capture setting. Screenshots remain observational evidence;
they do not substitute for required functional checks or prove source edits.
Policy refusals are logged, suggest a programmatic route and do not count as
transient execution failures that need the same action retried.

`desktop_route_contracts` exercises routing, tool availability, nested argument
guards, follow-ups, settings migration and refusal dispatch without observing or
controlling the real desktop. `computer_toggle_stop_test` runs only timed waits
to verify cancellation. No provider is involved. These checks cannot establish
that every application's background input works; application responses still
need observation when desktop interaction is actually used.
