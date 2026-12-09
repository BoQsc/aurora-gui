module opencodelite.widgets;

import aurora;
import aurorahost.component : ComponentContext, ComponentFactory;
import opencodelite.design : LitePalette;
import std.conv : to;
import std.json : JSONType, JSONValue;
import std.utf : toUTF32;

private enum int tokenPadding = 6;
private enum int tokenRadius = 8;
private enum int tokenCardHeight = 64;
private enum int tokenBadgeHeight = 32;
private enum int tokenToolbarHeight = 38;
private enum int tokenEmptyHeight = 88;
private enum int tokenDialogHeight = 96;

/// Declarative card/header widget shared by every scene instance.
final class UniversalWidget : Widget
{
    private dstring _kicker;
    private dstring _title;
    private dstring _subtitle;
    private Color _accent;
    private Color _background;
    private Color _border;
    private Color _textColor;
    private Color _mutedColor;
    private int _radius;
    private int _padding;
    private bool _shadow;
    private bool _accentBar;
    private string _mode;

    this(JSONValue props, LitePalette palette)
    {
        validateProps(props);
        _kicker = toUTF32(readString(props, "kicker", ""));
        _title = toUTF32(readString(props, "title", ""));
        _subtitle = toUTF32(readString(props, "subtitle", ""));
        _accent = readColor(props, "accent", palette.widgetAccent);
        _background = readColor(props, "background", palette.widgetBg);
        _border = readColor(props, "border", palette.widgetBorder);
        _textColor = readColor(props, "textColor", palette.widgetText);
        _mutedColor = readColor(props, "mutedColor", palette.widgetMuted);
        _radius = readInt(props, "radius", 8, 0, 32);
        _padding = readInt(props, "padding", 12, 2, 40);
        _shadow = readBool(props, "shadow", true);
        _accentBar = readBool(props, "accentBar", true);
        _mode = readString(props, "mode", "card");
        setFocusable(false);
        setCursor(CursorKind.arrow);
    }

    protected override Size onMeasure(Size available)
    {
        if (_mode == "badge")
            return Size(available.width, tokenBadgeHeight);
        if (_mode == "toolbar")
            return Size(available.width, tokenToolbarHeight);
        if (_mode == "empty")
            return Size(available.width, tokenEmptyHeight);
        if (_mode == "dialog")
            return Size(available.width, tokenDialogHeight);
        return Size(maxInt(120, available.width), tokenCardHeight);
    }

    protected override void onPaint(ref Canvas canvas)
    {
        const w = bounds().width;
        const h = bounds().height;
        if (w <= 0 || h <= 0)
            return;
        const body = Rect(0, 0, w, h);
        if (_mode == "toolbar")
        {
            canvas.drawRoundedRect(body, _radius, _background, _border, 1);
            if (_accentBar)
                canvas.fillRect(Rect(0, h - 2, w, 2), _accent);
            canvas.drawTextInRect(Rect(_padding, 0, maxInt(1, w - _padding * 2), h),
                _title, _textColor, 1, HorizontalAlign.left,
                VerticalAlign.middle, true);
            if (_subtitle.length > 0)
                canvas.drawTextInRect(Rect(_padding, 0, maxInt(1, w - _padding * 2), h),
                    _subtitle, _mutedColor, 1, HorizontalAlign.right,
                    VerticalAlign.middle, true);
            return;
        }
        if (_mode == "empty" || _mode == "dialog")
        {
            canvas.drawRoundedRect(body, _radius, _background, _border, 1);
            if (_mode == "dialog" && _accentBar)
                canvas.fillRect(Rect(0, 0, w, 3), _accent);
            const top = _mode == "dialog" ? 18 : 20;
            canvas.drawTextInRect(Rect(_padding, top, maxInt(1, w - _padding * 2), 24),
                _title, _textColor, 2, HorizontalAlign.center,
                VerticalAlign.middle, true);
            if (_subtitle.length > 0)
                canvas.drawTextInRect(Rect(_padding, top + 28,
                    maxInt(1, w - _padding * 2), maxInt(1, h - top - 30)),
                    _subtitle, _mutedColor, 1, HorizontalAlign.center,
                    VerticalAlign.top, true);
            return;
        }
        if (_mode == "badge")
        {
            if (_shadow)
                canvas.fillRoundedRect(Rect(1, 2, maxInt(1, w - 2), maxInt(1, h - 2)),
                    h / 2, Color.rgba(0, 0, 0, 70));
            canvas.drawRoundedRect(body, h / 2, _background, _border, 1);
            canvas.fillCircle(Point(_padding, h / 2), 4, _accent);
            const textLeft = _padding + 12;
            const textWidth = maxInt(1, w - textLeft - _padding);
            if (_title.length > 0)
                canvas.drawTextInRect(Rect(textLeft, 0, _subtitle.length > 0 ?
                    maxInt(1, textWidth - 54) : textWidth, h), _title, _textColor,
                    1, HorizontalAlign.left, VerticalAlign.middle, true);
            if (_subtitle.length > 0)
                canvas.drawTextInRect(Rect(maxInt(textLeft, w - _padding - 50),
                    0, 50, h), _subtitle, _mutedColor, 1,
                    HorizontalAlign.right, VerticalAlign.middle, true);
            return;
        }


        if (_shadow)
            canvas.fillRoundedRect(Rect(2, 3, maxInt(1, w - 4), maxInt(1, h - 4)),
                _radius, Color.rgba(0, 0, 0, 85));
        canvas.drawRoundedRect(body, _radius, _background, _border, 1);
        if (_accentBar)
            canvas.fillRoundedRect(Rect(0, _radius, 4, maxInt(1, h - _radius * 2)),
                2, _accent);

        const lineCount = (_kicker.length > 0 ? 1 : 0) +
            (_title.length > 0 ? 1 : 0) + (_subtitle.length > 0 ? 1 : 0);
        if (lineCount == 0)
            return;
        const innerHeight = maxInt(lineCount, h - _padding * 2);
        const lineHeight = innerHeight / lineCount;
        int y = _padding + (h - _padding * 2 - lineHeight * lineCount) / 2;
        const textX = _padding + 6;
        const textWidth = maxInt(1, w - _padding * 2 - 6);
        if (_kicker.length > 0)
        {
            canvas.drawTextInRect(Rect(textX, y, textWidth, lineHeight),
                _kicker, _accent, 1, HorizontalAlign.left,
                VerticalAlign.middle, true);
            y += lineHeight;
        }
        if (_title.length > 0)
        {
            canvas.drawTextInRect(Rect(textX, y, textWidth, lineHeight),
                _title, _textColor, lineHeight >= 24 ? 2 : 1,
                HorizontalAlign.left, VerticalAlign.middle, true);
            y += lineHeight;
        }
        if (_subtitle.length > 0)
            canvas.drawTextInRect(Rect(textX, y, textWidth, lineHeight),
                _subtitle, _mutedColor, 1, HorizontalAlign.left,
                VerticalAlign.middle, true);
    }
}

private void validateProps(JSONValue props)
{
    immutable string[] allowed = [
        "mode", "kicker", "title", "subtitle", "accent", "background",
        "border", "textColor", "mutedColor", "radius", "padding", "shadow",
        "accentBar", "allowTextClip"];
    foreach (key, value; props.object)
    {
        bool supported;
        foreach (candidate; allowed)
            if (candidate == key)
            {
                supported = true;
                break;
            }
        if (!supported)
            throw new Exception("opencode.universal: unsupported prop: " ~ key);
    }
}

ComponentFactory universalWidgetFactory()
{
    return delegate(ComponentContext context, JSONValue props)
    {
        return new UniversalWidget(props, LitePalette.fromContext(context));
    };
}

private string readString(JSONValue props, string key, string fallback)
{
    auto found = key in props.object;
    return found !is null && (*found).type == JSONType.string ? (*found).str : fallback;
}

private bool readBool(JSONValue props, string key, bool fallback)
{
    auto found = key in props.object;
    return found !is null && (*found).type == JSONType.true_ ? true :
        found !is null && (*found).type == JSONType.false_ ? false : fallback;
}

private int readInt(JSONValue props, string key, int fallback, int low, int high)
{
    auto found = key in props.object;
    if (found is null || (*found).type != JSONType.integer)
        return fallback;
    const value = cast(int) (*found).integer;
    return value < low ? low : value > high ? high : value;
}

private Color readColor(JSONValue props, string key, Color fallback)
{
    const text = readString(props, key, "");
    if (text.length != 7 && text.length != 9) return fallback;
    if (text[0] != '#') return fallback;
    try
    {
        const r = to!int(text[1 .. 3], 16);
        const g = to!int(text[3 .. 5], 16);
        const b = to!int(text[5 .. 7], 16);
        const a = text.length == 9 ? to!int(text[7 .. 9], 16) : 255;
        return Color.rgba(r, g, b, a);
    }
    catch (Exception)
        return fallback;
}
