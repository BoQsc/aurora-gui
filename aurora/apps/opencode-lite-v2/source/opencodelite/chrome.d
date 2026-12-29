module opencodelite.chrome;

import aurora;
import aurorahost.component : ComponentContext, ComponentFactory;
import aurorahost.host_ui : ChromeButton;
import std.algorithm.comparison : clamp, max, min;
import std.json : JSONValue;
import std.string : indexOf;

private alias FindWidget = Widget delegate(string);

/// Preserve Aurora's keyboard activation, disabled state and accessible
/// command names while painting the small controls used in the composer.
private final class CompactControl : ChromeButton
{
    private string _action;
    private dstring _label;
    private bool _physicalPress;

    this(ComponentContext context, string action, string label)
    {
        import std.utf : toUTF32;
        super(label);
        _action = action;
        _label = toUTF32(label);
        onClick = delegate()
        {
            context.dispatchAction(action);
            if (action == "voice-input" && _physicalPress) voiceTyping();
        };
    }

    // Let Windows handle its voice-typing UI and permissions. Never start it
    // from a controller action, automation, background window or synthetic click.
    private void voiceTyping()
    {
        import core.sys.windows.windows;
        DWORD owner;
        GetWindowThreadProcessId(GetForegroundWindow(), &owner);
        if (owner != GetCurrentProcessId()) return;
        INPUT[4] keys;
        foreach (i, ref input; keys)
        {
            input.type = INPUT_KEYBOARD;
            input.ki.wVk = i == 0 || i == 3 ? VK_LWIN : 'H';
            input.ki.dwFlags = i < 2 ? 0 : KEYEVENTF_KEYUP;
        }
        SendInput(4, keys.ptr, INPUT.sizeof);
    }

    override bool onMouseUp(ref Event event)
    {
        _physicalPress = !event.synthetic;
        scope (exit) _physicalPress = false;
        return super.onMouseUp(event);
    }

    override bool onKeyUp(ref Event event)
    {
        _physicalPress = !event.synthetic;
        scope (exit) _physicalPress = false;
        return super.onKeyUp(event);
    }

    protected override void onPaint(ref Canvas canvas)
    {
        const w = bounds.width, h = bounds.height;
        if (w < 4 || h < 4) return;
        const p = theme();
        const mid = h / 2;
        const box = Rect(0, 0, w, h);
        const bg = pressed ? p.buttonPressed : hovered ? p.buttonHover : p.buttonBackground;
        const ink = enabled ? p.text : p.disabled;
        const border = focusRingVisible ? p.accent : p.border;
        if (_action == "send")
        {
            canvas.drawRoundedRect(box, 6, bg, focusRingVisible || hovered ? p.accent :
                p.windowBackground, 1);
            const cx = w / 2;
            if (text == "Stop"d)
                canvas.fillRoundedRect(Rect(cx - 6, mid - 6, 12, 12), 2, p.danger);
            else if (text == "Continue"d)
                drawIcon(canvas, IconKind.chevronRight, Rect(cx - 9, mid - 9, 18, 18), p.accent);
            else
                drawIcon(canvas, IconKind.chevronUp, Rect(cx - 9, mid - 9, 18, 18),
                    hovered ? p.text : p.textMuted);
            return;
        }
        if (_action == "session-new")
        {
            canvas.drawRoundedRect(box, 7, bg, border, 1);
            drawIcon(canvas, IconKind.newDocument, Rect(8, mid - 9, 18, 18), ink, p.accent);
            canvas.drawTextInRect(Rect(36, 0, w - 42, h), _label, ink, 1, HorizontalAlign.left,
                VerticalAlign.middle, true, FontRole.ui, p.uiFont, 13);
            return;
        }
        if (_action == "voice-input")
        {
            const cx = w / 2;
            const mic = hovered || focusRingVisible ? p.text : p.textMuted;
            canvas.fillRoundedRect(Rect(cx - 3, mid - 8, 6, 10), 3, mic);
            foreach (dir; [-1, 1])
            {
                canvas.fillRect(Rect(cx + 6 * dir, mid - 2, 1, 5), mic);
                canvas.drawLine(Point(cx + 6 * dir, mid + 2), Point(cx + 3 * dir, mid + 4), mic, 1);
            }
            canvas.fillRect(Rect(cx - 3, mid + 4, 7, 1), mic);
            canvas.fillRect(Rect(cx, mid + 4, 1, 3), mic);
            canvas.fillRect(Rect(cx - 3, mid + 7, 7, 1), mic);
            return;
        }
        if (_action == "peak-schedule")
        {
            const dot = text.length && text[0] == 'O' ? Color.fromHex(0x31a458) : Color.fromHex(0xffaa44);
            canvas.fillRoundedRect(Rect(4, mid - 4, 8, 8), 4, dot);
            canvas.drawTextInRect(Rect(18, 0, w - 18, h), text, ink, 1, HorizontalAlign.left,
                VerticalAlign.middle, true, FontRole.ui, p.uiFont, 13);
            return;
        }
        if (hovered || focusRingVisible)
            canvas.fillRoundedRect(box, 5, p.buttonHover);
        const check = Rect(6, mid - 8, 17, 17);
        if (activeState)
        {
            canvas.fillRoundedRect(check, 3, enabled ? p.accent : p.disabled);
            canvas.drawLine(Point(9, mid), Point(13, mid + 4), p.selectionText, 2);
            canvas.drawLine(Point(13, mid + 4), Point(20, mid - 4), p.selectionText, 2);
        }
        else canvas.drawRoundedRect(check, 3, bg, border, 1);
        canvas.drawTextInRect(Rect(30, 0, max(0, w - 30), h), _label, ink, 1,
            HorizontalAlign.left, VerticalAlign.middle, true, FontRole.ui, p.uiFont, 13);
    }
}

ComponentFactory compactControlFactory()
{
    return delegate(ComponentContext context, JSONValue props)
    {
        return new CompactControl(context, props["action"].str, props["label"].str);
    };
}

void configureChrome(FindWidget find)
{
    if (auto title = cast(TitleBar)find("app-titlebar"))
    {
        title.setTitleFontSize(13);
        title.setIcon(IconKind.terminal);
        title.setShowIcon(true);
        title.setIconSize(20);
    }
}

/// Reserve fixed targets for actions first. Reduce the model field and
/// fold secondary information into More before any input is clipped.
void fitComposer(FindWidget find, int available)
{
    if (auto toolbar = find("chat-toolbar"))
    {
        // Account for the title, system buttons and scaling before making
        // the caption controls wider. Include row padding and all gaps.
        enum full = 28 + 62 + 137 + 100 + 113 + 109 + 107 + 55 + 8 * 8 + 8;
        const narrow = toolbar.bounds.width < full;
        void size(string id, int normal, int small)
        {
            auto item = find(id);
            const width = narrow ? small : normal;
            if (item !is null && item.layoutHints().preferredWidth != width)
            {
                item.layoutHints().preferredWidth = width;
                item.invalidate();
            }
        }
        size("commands-button", 62, 46);
        size("checkpoint-menu", 137, 111);
        size("profile-menu", 100, 79);
        size("settings-button", 113, 92);
        size("rebuild-menu", 109, 87);
        size("update-menu", 107, 86);
    }
    auto model = cast(Button)find("model-menu");
    if (model is null) return;
    auto schedule = cast(Button)find("peak-badge");
    auto reminders = find("request-reminders");
    auto total = find("time-total");
    const fullName = model.text.indexOf("/"d) >= 0;
    int space = available - 16 - (44 + 128 + 76 + 65 + 30 + 40 + 7 * 3);
    const target = fullName ? 252 : 174;
    bool fit(Widget w, int size, int reserve, bool relevant = true)
    {
        if (w is null) return false;
        const show = relevant && space >= size + 3 + reserve;
        if (show) space -= size + 3;
        if (w.visible != show) w.setVisible(show);
        return show;
    }
    fit(schedule, 131, fullName ? 172 : 135, schedule !is null && schedule.text.length);
    fit(reminders, 104, fullName ? 205 : 145);
    fit(total, 82, target);
    const size = clamp(space, 74, target);
    if (model.layoutHints().preferredWidth != size)
    {
        model.layoutHints().preferredWidth = size;
        model.invalidate();
    }
    if (auto label = find("goal-label"))
    {
        const goalWidth = clamp(available / 6, 75, 135);
        if (label.layoutHints().preferredWidth != goalWidth)
        {
            label.layoutHints().preferredWidth = goalWidth;
            label.invalidate();
        }
    }
}
