module aurorahost.design_kit;

import aurorahost.component : ComponentContext;
import aurora;
import std.exception : enforce;
import std.format : format;
import std.json : JSONType, JSONValue;
import std.utf : toUTF32;

/**
 * Portable design components shipped with every host.
 *
 * They are deliberately small and token-aware: the point is to give scene
 * authors composition blocks (card, badge, stat, divider) that already follow
 * the active theme and design tokens, while an application can still register
 * its own `component` factories for product-specific surfaces.
 */

private string propString(JSONValue props, string key, string fallback,
    string component)
{
    if (props.type != JSONType.object)
        return fallback;
    auto found = key in props.object;
    if (found is null)
        return fallback;
    enforce((*found).type == JSONType.string,
        format("%s.%s must be a string", component, key));
    return (*found).str;
}

private Color toneColor(ComponentContext context, string tone,
    string component)
{
    switch (tone)
    {
        case "accent":
        case "":
            return context.color("$accent");
        case "danger":
            return context.color("$danger");
        case "muted":
            return context.color("$textMuted");
        case "text":
            return context.color("$text");
        case "surface":
            return context.color("$panelElevated");
        default:
            throw new Exception(format("%s.tone has unknown value '%s'",
                component, tone));
    }
}

private int metricOr(ComponentContext context, string name, int fallback)
{
    const value = context.metric(name);
    return value >= 0 ? value : fallback;
}

private final class WrapLabel : Widget
{
    private string _text;
    private Color _color;
    private int _pixelSize;
    private int _wrapWidth;

    this(string text, Color color, int pixelSize, int wrapWidth)
    {
        _text = text;
        _color = color;
        _pixelSize = pixelSize;
        _wrapWidth = wrapWidth > 0 ? wrapWidth : 240;
        layoutHints().preferredWidth = _wrapWidth;
        layoutHints().preferredHeight = wrapHeight(_wrapWidth);
    }

    private TextLayout textLayout(int width)
    {
        TextLayoutOptions options;
        options.role = FontRole.ui;
        options.pixelSize = _pixelSize;
        options.wrap = true;
        options.maxWidth = width;
        return fontSystem().textEngine.layout(toUTF32(_text), options);
    }

    private int wrapHeight(int width)
    {
        return textLayout(width).measuredSize().height;
    }

    protected override Size onMeasure(Size available)
    {
        const width = available.width > 0 && available.width < _wrapWidth
            ? available.width : _wrapWidth;
        return Size(width, wrapHeight(width));
    }

    protected override void onPaint(ref Canvas canvas)
    {
        const width = bounds().width > 0 ? bounds().width : _wrapWidth;
        canvas.drawLayout(Point(0, 0), textLayout(width), _color);
    }
}

/** Card: kicker + title + body on an elevated, bordered surface. */
Widget createCard(ComponentContext context, JSONValue props)
{
    const gap = metricOr(context, "space", context.theme.spacing);
    const pad = metricOr(context, "space-lg", gap * 2);
    const width = 300;
    auto card = new VBox(gap, Insets(pad));
    card.setBackground(context.color(propString(props, "background",
        "$panelElevated", "host.card")));
    card.setBorder(context.color(propString(props, "border", "$border",
        "host.card")), context.theme.cornerRadius + 4);
    const accent = toneColor(context, propString(props, "tone", "accent",
        "host.card"), "host.card");

    const kicker = propString(props, "kicker", "", "host.card");
    if (kicker.length > 0)
    {
        auto label = new Label(kicker);
        label.setPixelSize(12);
        label.setColor(accent);
        card.add(label);
    }
    const title = propString(props, "title", "", "host.card");
    if (title.length > 0)
    {
        auto label = new Label(title);
        label.setScale(3);
        label.setColor(context.color("$text"));
        card.add(label);
    }
    const body = propString(props, "body", "", "host.card");
    if (body.length > 0)
    {
        auto label = new WrapLabel(body, context.color("$textMuted"), 14,
            width - pad * 2);
        card.add(label);
    }
    const measured = card.measure(Size(width, int.max));
    card.layoutHints().preferredWidth = width;
    card.layoutHints().preferredHeight = measured.height;
    return card;
}

private final class BadgeWidget : Widget
{
    private string _text;
    private Color _background;
    private Color _foreground;
    private int _pixelSize = 12;

    this(string text, Color background, Color foreground)
    {
        _text = text;
        _background = background;
        _foreground = foreground;
        const measured = textLayout().measuredSize();
        layoutHints().preferredWidth = measured.width + 20;
        layoutHints().preferredHeight = 24;
        layoutHints().minHeight = 24;
        layoutHints().fillCrossAxis = false;
    }

    private TextLayout textLayout()
    {
        TextLayoutOptions options;
        options.role = FontRole.ui;
        options.pixelSize = _pixelSize;
        options.wrap = false;
        return fontSystem().textEngine.layoutCached(toUTF32(_text), options);
    }

    protected override Size onMeasure(Size available)
    {
        const measured = textLayout().measuredSize();
        return Size(measured.width + 20, 24);
    }

    protected override void onPaint(ref Canvas canvas)
    {
        const width = bounds().width;
        const height = bounds().height;
        const measured = textLayout().measuredSize();
        canvas.fillRoundedRect(Rect(0, 0, width, height), height / 2,
            _background);
        canvas.drawLayout(Point(maxInt(0, (width - measured.width) / 2),
            maxInt(0, (height - measured.height) / 2)), textLayout(),
            _foreground);
    }
}

/** Badge: compact status/role pill for headers and cards. */
Widget createBadge(ComponentContext context, JSONValue props)
{
    const text = propString(props, "text", "", "host.badge");
    enforce(text.length > 0, "host.badge requires props.text");
    const tone = propString(props, "tone", "accent", "host.badge");
    const foreground = tone == "muted" || tone == "surface"
        ? context.color("$windowBackground") : context.color("$text");
    return new BadgeWidget(text, toneColor(context, tone, "host.badge"),
        foreground);
}

/** Stat: large value with a muted caption, optionally accented. */
Widget createStat(ComponentContext context, JSONValue props)
{
    const gap = metricOr(context, "space-xs", 4);
    auto box = new VBox(gap, Insets(0));
    const value = propString(props, "value", "", "host.stat");
    const caption = propString(props, "label", "", "host.stat");
    const tone = propString(props, "tone", "text", "host.stat");
    enforce(value.length > 0 || caption.length > 0,
        "host.stat requires props.value or props.label");
    if (value.length > 0)
    {
        auto label = new Label(value);
        label.setScale(4);
        label.setColor(toneColor(context, tone, "host.stat"));
        box.add(label);
    }
    if (caption.length > 0)
    {
        auto label = new Label(caption);
        label.setScale(1);
        label.setColor(context.color("$textMuted"));
        box.add(label);
    }
    const measured = box.measure(Size(int.max, int.max));
    box.layoutHints().preferredWidth = measured.width;
    box.layoutHints().preferredHeight = measured.height;
    return box;
}

/** Divider: themed rule between sections. */
Widget createDivider(ComponentContext context, JSONValue props)
{
    const orientation = propString(props, "orientation", "horizontal",
        "host.divider");
    enforce(orientation == "horizontal" || orientation == "vertical",
        "host.divider.orientation must be horizontal or vertical");
    return new Separator(orientation == "vertical"
        ? Orientation.vertical : Orientation.horizontal);
}
