# Aurora Host Core

`aurora-host-core` is the reusable retained-scene host runtime.

It owns the standard GUI and platform boundary used by every host-based Aurora
program:

- scene parsing and validation;
- host window creation, layout, painting, input, and frame service;
- scene application and live scene reload;
- control/shared-surface contracts;
- generic widgets, text editing, dialogs, icons, and host chrome.

The `aurora-host` package is the thin CLI/dev shell over this core. Applications
may depend on `aurora-host-core` for the standard GUI, but must not depend on
the `aurora-host` CLI package. Application domain policy stays in the app and
updates scenes through the host APIs; it does not get copied into core.

## Shared window and UI baseline

All applications using this runtime inherit the
[window expectations](../WINDOW-SYSTEM-EXPECTATIONS.md) and
[UI standards](../UI-STANDARDS.md). Standard frameless scenes use the shared
background-first path: final canvas and caption immediately, fresh content
reflow afterward, exact resize, and owner-driven drag. Apps configure content
and product actions; they do not fork window procedures or presentation policy.
The standards distinguish required behavior from measured coverage and known
lifecycle gaps.

## Design system

Scenes can use semantic `$tokens` for theme colors, a named metric scale, style
presets (`"preset": "card"`), and the portable `host.card`, `host.badge`,
`host.stat`, and `host.divider` components. Custom components receive the
effective theme and token/metric lookups through `ComponentContext`.

See [DESIGN-SYSTEM.md](DESIGN-SYSTEM.md) for the contract, presets, precedence,
component props, and the custom-component API. The showcase scene is
`aurora-host/samples/design.scene.json`.

## Live UI modules

`host.module` loads app UI code behind a stable C ABI and replaces it as a
generation without recreating the window. The host keeps the window, input,
fonts, scene engine, and renderer; the module draws through callbacks and
exports/imports JSON state. See [UI-MODULES.md](UI-MODULES.md) for the ABI,
generation lifecycle, build recipe, and the no-unload tradeoff.

Build:

```bat
dub build --config=library --compiler=dmd
```

The host boundary checker treats `aurora-host-core` as host code and rejects
apps that import `aurorahost.*` without depending on core, or that depend on the
host CLI.
