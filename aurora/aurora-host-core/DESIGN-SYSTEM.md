# Aurora Host design system

The host scene language now carries a small design system: semantic color
tokens, named metrics, reusable style presets, and a portable component kit.
Applications keep owning their product surfaces; the design system gives them
one vocabulary for color, spacing, and composition.

Everything here is part of the scene contract, so it reloads live with the rest
of the scene and works in the headless renderer.

## 1. Tokens

Every scene can use the active theme's semantic colors as `$tokens`:

```
$windowBackground  $panelBackground  $panelElevated  $text  $textMuted
$border  $accent  $accentHover  $accentPressed  $selection
$selectionText  $fieldBackground  $buttonBackground  $buttonHover
$buttonPressed  $disabled  $danger  $taskbar  $taskbarHover  $shadow
$bg  $surface  $elevated  $muted  $field  $button
```

The short aliases map to the long roles (`$bg` = `$windowBackground`, `$surface`
= `$panelBackground`, `$elevated` = `$panelElevated`, `$muted` = `$textMuted`,
`$field` = `$fieldBackground`, `$button` = `$buttonBackground`).

Use a token in a node's `background`, `border`, or `textColor`, and in style
definitions:

```json
{
  "type": "label",
  "text": "Hello",
  "textColor": "$textMuted",
  "background": "$panelElevated"
}
```

Canvas, image, and surface `background` fields remain hex-only; they are
backing surfaces rather than themed UI nodes.

Colors still accept `#RRGGBB` and `#RRGGBBAA`; tokens are resolved when the
scene loads, so a design follows the window's `light`/`dark` theme and any
`themeOverrides`.

## 2. Design block

Declare custom tokens, metrics, and style presets at the scene root:

```json
{
  "design": {
    "colors": {
      "canvas": "$windowBackground",
      "surface": "$panelElevated",
      "brand": "#7aa2ff",
      "brandSoft": "#24324d"
    },
    "metrics": {
      "space": 12,
      "space-lg": 24,
      "radius": 12
    },
    "styles": {
      "page": {
        "background": "$canvas",
        "padding": "$space-lg",
        "spacing": "$space-lg"
      },
      "card": {
        "background": "$surface",
        "border": "$border",
        "radius": "$radius",
        "padding": "$space",
        "spacing": "$space"
      },
      "display": {
        "textColor": "$text",
        "fontSize": 40
      }
    }
  }
}
```

Rules:

- Token and metric names start with a letter and contain letters, digits, `_`,
  or `-`.
- A custom color can reference a theme role or another custom color with
  `$name`. Cycles and unknown names are rejected when the scene loads.
- Custom colors override theme roles with the same name.
- Metrics are non-negative integers up to 10000.
- Style numeric fields accept an integer or `$metric`. Style color fields accept
  a hex color or `$token`.
- A style may set `background`, `border`, `textColor`, `radius`, `padding`,
  `spacing`, `fontSize`, `scale`, `width`, `height`, `flex`, and `align`.

## 3. Presets

Reference a style with `preset`:

```json
{
  "type": "column",
  "preset": "card",
  "children": [
    { "type": "label", "text": "Card body", "preset": "display" }
  ]
}
```

Precedence is explicit: a preset fills a property only when the node did not set
it. This means a shared style can change every card at once while one card can
still override its own width, padding, or color.

`preset` is separate from a button's `style`; `style` keeps its existing
meaning (`standard`, `toolbar`, `menu`, `flat`, `status`).

### Editing the design system live

In `--dev`, switch the host panel to **Styles**. Three tabs edit the scene's
design declarations:

- **Presets** edits background, border, text color, radius, padding, spacing,
  font size, scale, width, height, flex, and alignment fields.
- **Colors** edits custom `design.colors` tokens.
- **Metrics** edits named `design.metrics` integers.

Type an entry name and press **Load** (or **Add** to create it), then edit the
field or **Value**. **Apply** rewrites the scene source and reloads it live, so
the scene and the JSON source stay in sync. A blank preset field removes the
property; color values accept `#hex`, `#RRGGBBAA`, or `$tokens`; metric values
are integers from 0 to 10000; metric-backed style fields accept `$metric`.
**Delete** requires a second click. **Reset** reloads the fields from the
current source.

## 4. Portable components

Every host registers four token-aware components:

| Component | Props | Result |
|---|---|---|
| `host.card` | `kicker`, `title`, `body`, `tone`, `background`, `border` | Elevated, bordered card with wrapped body text |
| `host.badge` | `text`, `tone` | Compact status pill |
| `host.stat` | `value`, `label`, `tone` | Large value with a muted caption |
| `host.divider` | `orientation` (`horizontal`/`vertical`) | Themed rule |

`tone` accepts `accent`, `danger`, `muted`, `text`, or `surface`.

```json
{
  "type": "component",
  "component": "host.card",
  "width": 310,
  "props": {
    "kicker": "TOKENS",
    "title": "Theme aware",
    "body": "Every color resolves from the active theme."
  }
}
```

Components are ordinary scene nodes, so `width`, `height`, `flex`, `padding`,
`preset`, and `id` work normally.

## 5. Custom components

An application still registers scene components through
`NodeRegistry.components`. The component context now includes the active theme
and the scene's design lookups:

```d
Widget createPanel(ComponentContext context, JSONValue props)
{
    auto panel = new VBox(context.metric("space", context.theme.spacing));
    panel.setBackground(context.color("$panelElevated"));
    panel.setBorder(context.color("$border"), context.theme.cornerRadius);
    return panel;
}
```

- `context.theme` is the effective theme (palette + `themeOverrides`).
- `context.color("$token")` resolves theme roles and scene tokens; unknown names
  throw with a scene-level message.
- `context.metric("space")` returns the named metric or `-1`; the optional
  second argument is a fallback.

Host box layout allocates a child from its layout hints, not from its measured
content. A component that returns a container should set
`layoutHints().preferredWidth`/`preferredHeight` (the kit does), or the scene
node should provide `width`/`height`.

Custom components therefore follow the same tokens and live reload path as the
host kit, including when the window theme changes.

## 6. Validation

The scene validator rejects:

- unknown style presets (`node 'x' references unknown style preset 'y'`);
- unknown colors (`unknown color token '$name'`);
- color token cycles (`color token cycle at '$name'`);
- unknown style or design fields.

Run `python tools/verify_host.py` for the full gate and
`aurora-host-headless --check samples/design.scene.json` for a fast check of the
showcase scene.
