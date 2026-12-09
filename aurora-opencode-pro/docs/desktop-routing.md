# Computer use

Files, APIs, CLI tools and headless checks are the default route for coding,
research and verification. Enabling desktop access does not make it a routine
prerequisite. The conversation owner computes access from the current request
and actual execution receipts, and the worker enforces that snapshot.

- **See the screen (screenshots, no input)** is an independent opt-in,
  initially off. `screen` reads one relevant window without input or focus
  changes. Enabling mouse and keyboard input also includes capture. The
  setting itself is the authority for the read-only tool: once it is on,
  `screen` is offered on ordinary turns, not only when the request wording
  mentions pixels, so the model never has to fall back to a PowerShell or
  Python screenshot script. An explicit "no screenshots" or "programmatic
  only" instruction still withdraws it, and input remains separately gated.
- **Control the mouse and keyboard (real input)** permits requested GUI
  interaction or a fallback after a current execution receipt establishes a
  missing programmatic UI capability. Syntax errors, failed assertions,
  timeouts and provider outages do not establish that need.
- Computer use (the `computer` tool) is the only route for pointer and keyboard input.
  Hand-rolled PowerShell, Python or AutoHotkey input scripts are not a
  substitute, whether input is on or off: with input on they duplicate a
  sanctioned tool, and with it off they are a workaround for a disabled
  setting. When the task needs input that is off, the reply says so and names
  the setting.
- Keyboard input requires a named window/title, including in batches and loaded
  macros. A coordinate pointer action resolves the window under its point and
  commits it, so a following keystroke may inherit that explicit target.
  Native mouse and keyboard control is the default. **Ghost mouse mode** is the
  optional background-input mode: it posts messages to the target window, draws
  its own cursor, and never moves the real pointer, steals focus or raises a
  window. Queued input is not proof of an application response. The Settings
  choice is the single authority and is exclusive: native moves the real pointer
  (including onto the target's title bar when focus is taken) and types on the
  real keyboard; ghost never moves the pointer. A call cannot mix the two.
- The user's own task instruction is the lasting authorization for that task.
  A follow-up that continues the task ("rework the minimized-window capture"
  after "look at the Edge window") keeps the route, so the tool a task is about
  stays offered and verifiable. A direct side question, a diagnostic follow-up
  (observation only) or an explicit programmatic-only restriction still ends or
  narrows it; capability evidence is never inherited this way. A task opened to
  diagnose previous desktop work ("why did that capture fail?") also keeps
  observation, never input, so the reported window can be seen while the tool
  is repaired. If that follow-up explicitly asks to test the whole working path,
  the task's own input authorization continues so the path can actually be
  exercised; the diagnostic words alone never grant it.
- `input_mode` may only confirm the mode selected in Settings: native is the
  default and moves the real pointer and keyboard, while virtual is available
  only while ghost mouse mode is on. The argument cannot switch modes mid-task;
  the argument guard and the native OS boundary enforce the selected mode.
  Observation a task grants also covers the whole
  desktop and the unfiltered window list, so
  the agent can see the window it was asked to look at instead of guessing a
  title; naming the relevant window is still the preferred, smaller capture.
- A `steps` batch may establish its input target in an earlier step: `focus`
  names a window and later steps inherit it. The batch does not also need the
  same `window`/`title` repeated at the top level, but input before any target
  is still refused.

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
