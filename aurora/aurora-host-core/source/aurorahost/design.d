module aurorahost.design;

import aurorahost.canvas : parseCanvasColor;
import aurora : Color, Theme;
import std.exception : enforce;
import std.format : format;
import std.json : JSONType, JSONValue;

/**
 * A reusable visual style declared in a scene's `design.styles` block.
 *
 * Every field is optional; a preset only fills node properties the scene node
 * did not set itself. Colors are resolved from design tokens when the scene is
 * loaded, so a style can follow the active light/dark theme.
 */
struct DesignStyle
{
    bool hasBackground;
    Color background;
    bool hasBorder;
    Color border;
    bool hasTextColor;
    Color textColor;
    bool hasRadius;
    int radius;
    bool hasPadding;
    int padding;
    bool hasSpacing;
    int spacing;
    bool hasFontSize;
    int fontSize;
    bool hasScale;
    int scale;
    bool hasWidth;
    int width;
    bool hasHeight;
    int height;
    bool hasFlex;
    int flex;
    bool hasAlign;
    string alignment;
}

/**
 * The effective design system for one scene: semantic colors (theme roles plus
 * scene-defined tokens), a named metric scale, and named style presets.
 */
struct SceneDesign
{
    Color[string] colors;
    int[string] metrics;
    DesignStyle[string] styles;
}

private bool isIdentifier(string name)
{
    if (name.length == 0)
        return false;
    foreach (index, character; name)
    {
        const digit = character >= '0' && character <= '9';
        const letter = (character >= 'a' && character <= 'z') ||
            (character >= 'A' && character <= 'Z');
        if (!digit && !letter && character != '_' && character != '-')
            return false;
        if (index == 0 && digit)
            return false;
    }
    return true;
}

private string tokenName(string value)
{
    return value.length > 0 && value[0] == '$' ? value[1 .. $] : value;
}

/** Semantic theme roles and short aliases available to every scene. */
Color[string] themePalette(Theme palette)
{
    Color[string] colors;
    colors["windowBackground"] = palette.windowBackground;
    colors["panelBackground"] = palette.panelBackground;
    colors["panelElevated"] = palette.panelElevated;
    colors["text"] = palette.text;
    colors["textMuted"] = palette.textMuted;
    colors["border"] = palette.border;
    colors["focusBorder"] = palette.focusBorder;
    colors["focusRing"] = palette.focusRing;
    colors["accent"] = palette.accent;
    colors["accentHover"] = palette.accentHover;
    colors["accentPressed"] = palette.accentPressed;
    colors["selection"] = palette.selection;
    colors["selectionText"] = palette.selectionText;
    colors["fieldBackground"] = palette.fieldBackground;
    colors["buttonBackground"] = palette.buttonBackground;
    colors["buttonHover"] = palette.buttonHover;
    colors["buttonPressed"] = palette.buttonPressed;
    colors["disabled"] = palette.disabled;
    colors["danger"] = palette.danger;
    colors["taskbar"] = palette.taskbar;
    colors["taskbarHover"] = palette.taskbarHover;
    colors["shadow"] = palette.shadow;

    // Short aliases for scene authors and component code.
    colors["bg"] = palette.windowBackground;
    colors["surface"] = palette.panelBackground;
    colors["elevated"] = palette.panelElevated;
    colors["muted"] = palette.textMuted;
    colors["field"] = palette.fieldBackground;
    colors["button"] = palette.buttonBackground;
    return colors;
}

/** A design with theme tokens only. Every scene has one, even without a design block. */
SceneDesign baseSceneDesign(Theme palette)
{
    SceneDesign design;
    design.colors = themePalette(palette);
    return design;
}

private Color resolveColor(string name, string[string] raw,
    const(Color[string]) base, ref Color[string] resolved,
    ref bool[string] visiting, string label)
{
    if (auto done = name in resolved)
        return *done;
    if (auto source = name in raw)
    {
        enforce(!(name in visiting),
            format("%s: color token cycle at '$%s'", label, name));
        visiting[name] = true;
        scope (exit) visiting.remove(name);
        const value = *source;
        const Color color = value.length > 0 && value[0] == '$'
            ? resolveColor(value[1 .. $], raw, base, resolved, visiting, label)
            : parseCanvasColor(value, format("%s.colors.%s", label, name));
        resolved[name] = color;
        return color;
    }
    if (auto theme = name in base)
        return *theme;
    throw new Exception(format("%s: unknown color token '$%s'", label, name));
}

private int readStyleInt(JSONValue style, string key, int minimum, int maximum,
    string label, const(int[string]) metrics)
{
    auto found = key in style.object;
    if (found is null)
        return 0;
    long value;
    if ((*found).type == JSONType.integer)
        value = (*found).integer;
    else if ((*found).type == JSONType.string)
    {
        const name = tokenName((*found).str);
        auto metric = name in metrics;
        enforce(metric !is null,
            format("%s.%s references unknown metric '$%s'", label, key, name));
        value = *metric;
    }
    else
        throw new Exception(format("%s.%s must be an integer or a $metric", label, key));
    enforce(value >= minimum && value <= maximum,
        format("%s.%s must be between %d and %d", label, key, minimum, maximum));
    return cast(int) value;
}

private bool isStyleField(string name)
{
    switch (name)
    {
        case "background":
        case "border":
        case "textColor":
        case "radius":
        case "padding":
        case "spacing":
        case "fontSize":
        case "scale":
        case "width":
        case "height":
        case "flex":
        case "align":
            return true;
        default:
            return false;
    }
}

private DesignStyle parseStyle(JSONValue value, string label,
    const(SceneDesign) design)
{
    enforce(value.type == JSONType.object, label ~ " must be an object");
    DesignStyle style;
    foreach (name, item; value.object)
        enforce(isStyleField(name),
            format("%s has unknown style field '%s'", label, name));

    if (auto found = "background" in value.object)
    {
        enforce((*found).type == JSONType.string,
            label ~ ".background must be a color string or $token");
        style.hasBackground = true;
        style.background = parseDesignColor(design, (*found).str,
            label ~ ".background");
    }
    if (auto found = "border" in value.object)
    {
        enforce((*found).type == JSONType.string,
            label ~ ".border must be a color string or $token");
        style.hasBorder = true;
        style.border = parseDesignColor(design, (*found).str,
            label ~ ".border");
    }
    if (auto found = "textColor" in value.object)
    {
        enforce((*found).type == JSONType.string,
            label ~ ".textColor must be a color string or $token");
        style.hasTextColor = true;
        style.textColor = parseDesignColor(design, (*found).str,
            label ~ ".textColor");
    }
    if ("radius" in value.object)
    {
        style.hasRadius = true;
        style.radius = readStyleInt(value, "radius", 0, 64, label,
            design.metrics);
    }
    if ("padding" in value.object)
    {
        style.hasPadding = true;
        style.padding = readStyleInt(value, "padding", 0, 64, label,
            design.metrics);
    }
    if ("spacing" in value.object)
    {
        style.hasSpacing = true;
        style.spacing = readStyleInt(value, "spacing", 0, 64, label,
            design.metrics);
    }
    if ("fontSize" in value.object)
    {
        style.hasFontSize = true;
        style.fontSize = readStyleInt(value, "fontSize", 8, 96, label,
            design.metrics);
    }
    if ("scale" in value.object)
    {
        style.hasScale = true;
        style.scale = readStyleInt(value, "scale", 1, 8, label, design.metrics);
    }
    if ("width" in value.object)
    {
        style.hasWidth = true;
        style.width = readStyleInt(value, "width", 0, 10000, label,
            design.metrics);
    }
    if ("height" in value.object)
    {
        style.hasHeight = true;
        style.height = readStyleInt(value, "height", 0, 10000, label,
            design.metrics);
    }
    if ("flex" in value.object)
    {
        style.hasFlex = true;
        style.flex = readStyleInt(value, "flex", 0, 1000, label,
            design.metrics);
    }
    if (auto found = "align" in value.object)
    {
        enforce((*found).type == JSONType.string, label ~ ".align must be a string");
        const text = (*found).str;
        enforce(text == "left" || text == "center" || text == "right",
            label ~ ".align must be left, center, or right");
        style.hasAlign = true;
        style.alignment = text;
    }
    return style;
}

/**
 * Parse a scene `design` block on top of the active theme palette.
 *
 * Colors may reference theme roles or other design colors with `$name`.
 * Metrics are named integers reused by styles and components. Styles are named
 * property bundles referenced from a node with `"preset": "name"`.
 */
SceneDesign parseSceneDesign(JSONValue value, string label, Theme palette)
{
    enforce(value.type == JSONType.object, label ~ " must be an object");
    auto design = baseSceneDesign(palette);

    string[string] rawColors;
    if (auto colors = "colors" in value.object)
    {
        enforce((*colors).type == JSONType.object,
            label ~ ".colors must be an object");
        foreach (name, item; (*colors).object)
        {
            enforce(isIdentifier(name),
                format("%s.colors has invalid token name '%s'", label, name));
            enforce(item.type == JSONType.string,
                format("%s.colors.%s must be a color string or $token",
                    label, name));
            rawColors[name] = item.str;
        }
    }

    Color[string] resolved;
    bool[string] visiting;
    foreach (name; rawColors.keys)
        resolveColor(name, rawColors, design.colors, resolved, visiting, label);
    foreach (name, color; resolved)
        design.colors[name] = color;

    if (auto metrics = "metrics" in value.object)
    {
        enforce((*metrics).type == JSONType.object,
            label ~ ".metrics must be an object");
        foreach (name, item; (*metrics).object)
        {
            enforce(isIdentifier(name),
                format("%s.metrics has invalid metric name '%s'", label, name));
            enforce(item.type == JSONType.integer,
                format("%s.metrics.%s must be an integer", label, name));
            const metric = item.integer;
            enforce(metric >= 0 && metric <= 10000,
                format("%s.metrics.%s must be between 0 and 10000", label, name));
            design.metrics[name] = cast(int) metric;
        }
    }

    if (auto styles = "styles" in value.object)
    {
        enforce((*styles).type == JSONType.object,
            label ~ ".styles must be an object");
        foreach (name, item; (*styles).object)
        {
            enforce(isIdentifier(name),
                format("%s.styles has invalid style name '%s'", label, name));
            design.styles[name] = parseStyle(item,
                format("%s.styles.%s", label, name), design);
        }
    }

    foreach (name, ignored; value.object)
        enforce(name == "colors" || name == "metrics" || name == "styles",
            format("%s has unknown design field '%s'", label, name));
    return design;
}

/** Copy a design so a scene's const design can be retained by a registry. */
SceneDesign copySceneDesign(const SceneDesign source)
{
    SceneDesign result;
    foreach (name, color; source.colors)
        result.colors[name] = color;
    foreach (name, value; source.metrics)
        result.metrics[name] = value;
    foreach (name, style; source.styles)
        result.styles[name] = style;
    return result;
}

/** Resolve a `$token` (or bare token name) to a color. */
Color designToken(const SceneDesign design, string value, string label)
{
    const name = tokenName(value);
    auto found = name in design.colors;
    enforce(found !is null,
        format("%s: unknown color token '$%s'", label, name));
    return *found;
}

/** Resolve a color string (hex or `$token`) inside a style definition. */
private Color parseDesignColor(const SceneDesign design, string value,
    string label)
{
    return value.length > 0 && value[0] == '$'
        ? designToken(design, value, label)
        : parseCanvasColor(value, label);
}

/** Look up a named metric, or return the fallback when it is absent. */
int metricValue(const SceneDesign design, string value, int fallback = -1)
{
    const name = tokenName(value);
    auto found = name in design.metrics;
    return found is null ? fallback : *found;
}
