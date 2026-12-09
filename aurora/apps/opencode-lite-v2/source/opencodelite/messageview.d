module opencodelite.messageview;

import aurora : Canvas, Color, Event, Key, MouseButton, Point, Rect, Size,
    Widget;
import aurora.icons : IconKind;
import aurora.layout : VBox;
import aurora.types : HorizontalAlign, Insets, VerticalAlign, maxInt;
import aurora.widgets.button : Button;
import aurora.widgets.contextmenu : ContextMenuItem, showContextMenuKeepPopups;
import aurora.widgets.label : Label;
import aurora.widgets.scrollview : ScrollView;
import aurora.widgets.texteditor : TextArea;
import aurorahost.component : ComponentContext, ComponentFactory;
import opencodelite.design : LitePalette;
import opencodelite.markdown : MdComposition, composeMarkdownInto, parseMarkdown,
    paintMarkdown, setMarkdownPalette;
import opencodelite.settings : defaultSettingsPath, loadSettings;
import opencodelite.store : LiteMessage, activeSessionId, loadStore,
    sessionsPath;
import std.datetime : SysTime;
import std.file : exists, timeLastModified;
import std.json : JSONValue;
import std.string : indexOf, lastIndexOf, splitLines, startsWith, strip;
import std.utf : toUTF32;

private string shortStamp(string value)
{
    if (value.length == 0)
        return "";
    auto text = value;
    const space = lastIndexOf(text, ' ');
    if (space >= 0 && space + 1 < text.length)
        text = text[space + 1 .. $];
    const dot = indexOf(text, '.');
    if (dot > 0)
        text = text[0 .. dot];
    return text;
}

private final class MessageBubble : Widget
{
    private const int pad = 14;
    private LiteMessage _message;
    private MdComposition _markdown;
    private int _width = -1;
    private size_t _version;
    private size_t _built;
    private int _height;
    private Button _thinkingButton;
    private bool _showThinking;
    private LitePalette _palette;

    private void copyValue(string value)
    {
        auto clipboard = new TextArea(value);
        clipboard.selectAll();
        clipboard.copyToClipboard();
    }

    private static string fencedCode(string text)
    {
        string result;
        bool inCode;
        foreach (line; text.splitLines)
        {
            if (line.strip.startsWith("```"))
            {
                inCode = !inCode;
                continue;
            }
            if (!inCode)
                continue;
            if (result.length > 0)
                result ~= "\n";
            result ~= line;
        }
        return result;
    }

    this(LiteMessage message, LitePalette palette)
    {
        _message = message;
        _palette = palette;
        _version = 1;
        _thinkingButton = add(new Button("Thinking"));
        _thinkingButton.onClick = delegate()
        {
            _showThinking = !_showThinking;
            ++_version;
            invalidate();
        };
        _thinkingButton.setVisible(false);
    }

    override bool onMouseDown(ref Event event)
    {
        if (event.button == MouseButton.right)
        {
            ContextMenuItem[] items;
            if (_message.content.length > 0)
                items ~= ContextMenuItem.command("Copy text",
                    IconKind.none, delegate() {
                        copyValue(_message.content);
                    });
            const code = fencedCode(_message.content);
            if (code.length > 0)
                items ~= ContextMenuItem.command("Copy code",
                    IconKind.none, delegate() {
                        copyValue(code);
                    });
            if (_message.error.length > 0)
                items ~= ContextMenuItem.command("Copy error",
                    IconKind.none, delegate() {
                        copyValue(_message.error);
                    });
            if (_message.reasoning.length > 0)
                items ~= ContextMenuItem.command("Thinking",
                    IconKind.none, delegate() {
                        copyValue(_message.reasoning);
                    });
            if (items.length > 0)
                showContextMenuKeepPopups(this, event.globalPosition, items);
            return true;
        }
        return super.onMouseDown(event);
    }

    void setMessage(LiteMessage message)
    {
        if (_message.content == message.content &&
            _message.reasoning == message.reasoning &&
            _message.status == message.status &&
            _message.error == message.error &&
            _message.timestamp == message.timestamp)
            return;
        _message = message;
        ++_version;
        invalidate();
    }

    private int innerWidth(int width)
    {
        return maxInt(24, width - pad * 2);
    }

    private void ensureLayout(int width)
    {
        if (_built == _version && _width == width)
            return;
        _width = width;
        _built = _version;
        MdComposition composition;
        if (_message.content.length > 0)
        {
            auto blocks = parseMarkdown(toUTF32(_message.content));
            composeMarkdownInto(composition, blocks, innerWidth(width),
                _message.status == "streaming");
        }
        _markdown = composition;
        int height = pad + 20 + 8 + pad;
        if (_message.reasoning.length > 0 && _showThinking)
        {
            MdComposition thinking;
            composeMarkdownInto(thinking,
                parseMarkdown(toUTF32(_message.reasoning)),
                maxInt(24, innerWidth(width) - 12), false);
            _thinking = thinking;
            height += 26 + cast(int) thinking.height;
        }
        else
            _thinking = MdComposition.init;
        if (_markdown.height > 0)
            height += cast(int) _markdown.height;
        else if (_message.status == "streaming")
            height += 22;
        if (_message.error.length > 0)
            height += 20;
        _height = height;
        layoutHints().preferredHeight = height;
    }

    private MdComposition _thinking;

    protected override void onLayout()
    {
        const width = bounds().width;
        _thinkingButton.setVisible(_message.reasoning.length > 0);
        _thinkingButton.setText(_showThinking ? "Hide thinking" : "Thinking");
        _thinkingButton.setBounds(Rect(
            maxInt(pad, width - pad - 58 - 98), 4, 94, 22));
    }

    protected override Size onMeasure(Size available)
    {
        const width = maxInt(160, available.width);
        ensureLayout(width);
        layoutHints().preferredWidth = width;
        return Size(width, _height);
    }

    protected override void onPaint(ref Canvas canvas)
    {
        const width = bounds().width;
        ensureLayout(width);
        const height = bounds().height;

        if (_message.role == "user")
        {
            canvas.fillRoundedRect(Rect(0, 0, width, height), 10,
                _palette.userBubble);
            canvas.fillRect(Rect(0, 0, 3, height), _palette.accent);
        }
        else if (_message.status == "failed")
            canvas.fillRect(Rect(0, 0, 3, height), _palette.danger);

        string role = _message.role == "user" ? "You" :
            _message.role == "system" ? "System" : "Aurora";
        const stamp = shortStamp(_message.timestamp);
        if (stamp.length > 0)
            role ~= "  ·  " ~ stamp;
        if (_message.status == "streaming")
            role ~= "  ·  streaming";
        Color roleColor = _message.status == "streaming" ? _palette.success :
            _palette.muted;
        int reserved = _message.reasoning.length > 0 ? 100 : 0;
        canvas.drawTextInRect(Rect(pad, pad - 4,
            maxInt(1, width - pad * 2 - reserved),
            20), toUTF32(role), roleColor, 1, HorizontalAlign.left,
            VerticalAlign.middle, true);

        int y = pad + 20;
        if (_message.reasoning.length > 0 && _showThinking)
        {
            canvas.fillRoundedRect(Rect(pad - 2, y, width - pad * 2 + 4,
                cast(int) _thinking.height + 24), 6,
                _palette.codePanel);
            canvas.drawTextInRect(Rect(pad + 4, y + 2,
                maxInt(1, width - pad * 2 - 8), 18), toUTF32("Thinking"),
                _palette.success, 1, HorizontalAlign.left, VerticalAlign.top,
                true);
            paintMarkdown(canvas, _thinking, pad + 8, y + 22);
            y += cast(int) _thinking.height + 26;
        }
        if (_message.content.length > 0)
        {
            paintMarkdown(canvas, _markdown, pad, y);
            y += cast(int) _markdown.height;
        }
        else if (_message.status == "streaming")
        {
            canvas.drawTextInRect(Rect(pad, y, maxInt(1, width - pad * 2), 22),
                "Thinking…", _palette.success, 1, HorizontalAlign.left,
                VerticalAlign.middle, true);
            y += 22;
        }
        if (_message.error.length > 0)
        {
            canvas.drawTextInRect(Rect(pad, y + 2,
                maxInt(1, width - pad * 2), 18),
                toUTF32(_message.error), _palette.danger, 1,
                HorizontalAlign.left,
                VerticalAlign.top, true);
        }
    }
}

private final class ConversationColumn : VBox
{
    private MessageBubble[] _bubbles;
    private LiteMessage[] _shown;
    private VBox _empty;
    private Label _planNote;
    private LitePalette _palette;

    this(LitePalette palette)
    {
        super(14, Insets(22, 24));
        _palette = palette;
        _empty = new VBox(4, Insets(0, 0));
        auto heading = new Label("Start a conversation");
        heading.setScale(2);
        heading.setColor(_palette.muted);
        auto hint = new Label(
            "Ask a question, or choose a starter above.");
        hint.setColor(_palette.muted);
        auto examples = new Label(
            "Starters draft a prompt in the composer for you to edit.");
        examples.setColor(_palette.muted);
        _planNote = new Label(
            "Plan mode outlines the steps before acting.");
        _planNote.setColor(_palette.muted);
        _planNote.setVisible(false);
        _empty.add(heading);
        _empty.add(hint);
        _empty.add(examples);
        _empty.add(_planNote);
        _empty.layoutHints().preferredHeight = 120;
        add(_empty);
    }

    void setPlanMode(bool enabled)
    {
        _planNote.setVisible(enabled);
    }

    private static string signature(const LiteMessage[] messages)
    {
        string result;
        foreach (message; messages)
            result ~= message.id ~ ":" ~ message.status ~ ";";
        return result;
    }

    private void setMessages(LiteMessage[] messages)
    {
        const sameShape = _shown.length == messages.length &&
            signature(_shown) == signature(messages);
        if (sameShape)
        {
            bool changed;
            foreach (index, message; messages)
            {
                if (_bubbles[index]._message.content != message.content ||
                    _bubbles[index]._message.reasoning != message.reasoning ||
                    _bubbles[index]._message.error != message.error)
                {
                    _bubbles[index].setMessage(message);
                    changed = true;
                }
            }
            _shown = messages;
            if (changed)
                invalidate();
            return;
        }

        clearChildren();
        _bubbles.length = 0;
        _shown = messages;
        if (messages.length == 0)
        {
            add(_empty);
            return;
        }
        foreach (message; messages)
        {
            auto bubble = new MessageBubble(message, _palette);
            _bubbles ~= bubble;
            add(bubble);
        }
    }

}

/// Scrollable, Markdown-rendered conversation surface fed by sessions.json.
final class MessageListView : ScrollView
{
    private ConversationColumn _conversation;
    private SysTime _stamp;
    private string _activeId;
    private bool _follow = true;
    private Button _latestButton;
    private SysTime _settingsStamp;
    private LitePalette _palette;

    this(LitePalette palette)
    {
        _palette = palette;
        setMarkdownPalette(palette.markdown());
        _conversation = new ConversationColumn(palette);
        _conversation.setPlanMode(loadSettings().planOn);
        _conversation.layoutHints().preferredWidth = 720;
        setContent(_conversation);
        setFocusable(true);
        _latestButton = add(new Button("Latest"));
        _latestButton.setVisible(false);
        _latestButton.onClick = delegate()
        {
            _follow = true;
            setScrollY(maxScroll());
            _latestButton.setVisible(false);
        };
        bringChildToFront(_latestButton);
    }

    override bool onKeyDown(ref Event event)
    {
        const page = maxInt(120, bounds().height * 3 / 4);
        switch (event.key)
        {
            case Key.pageDown:
                _follow = false;
                scrollBy(page);
                _follow = scrollY() >= maxScroll() - 6;
                return true;
            case Key.pageUp:
                _follow = false;
                scrollBy(-page);
                return true;
            case Key.home:
                _follow = false;
                setScrollY(0);
                return true;
            case Key.end:
                _follow = true;
                setScrollY(maxScroll());
                return true;
            default:
                return super.onKeyDown(event);
        }
    }

    private void reload()
    {
        const path = sessionsPath();
        if (!exists(path))
            return;
        try
        {
            const stamp = timeLastModified(path);
            if (stamp == _stamp)
                return;
            _stamp = stamp;
        }
        catch (Exception)
        {
            return;
        }
        auto store = loadStore();
        const active = activeSessionId(store);
        LiteMessage[] messages;
        foreach (session; store.sessions)
            if (session.id == active)
                messages = session.messages;
        const atEnd = scrollY() >= maxScroll() - 6 || _activeId != active;
        _activeId = active;
        _conversation.setMessages(messages);
        _follow = atEnd;
    }

    private void reloadSettings()
    {
        const path = defaultSettingsPath();
        try
        {
            const stamp = timeLastModified(path);
            if (stamp == _settingsStamp)
                return;
            _settingsStamp = stamp;
        }
        catch (Exception)
        {
            return;
        }
        _conversation.setPlanMode(loadSettings(path).planOn);
    }

    protected override void onTick(double deltaSeconds)
    {
        reloadSettings();
        reload();
        if (_follow)
        {
            if (maxScroll() > 0)
                setScrollY(maxScroll());
            _follow = scrollY() >= maxScroll() - 6;
        }
        if (_latestButton !is null)
            _latestButton.setVisible(maxScroll() > 0 &&
                scrollY() < maxScroll() - 6);
    }

    protected override void onLayout()
    {
        super.onLayout();
        if (_latestButton is null)
            return;
        _latestButton.setBounds(Rect(
            maxInt(0, bounds().width - 100),
            maxInt(0, bounds().height - 46), 84, 30));
    }

}

ComponentFactory messageListFactory()
{
    return delegate(ComponentContext context, JSONValue props)
    {
        return new MessageListView(LitePalette.fromContext(context));
    };
}
