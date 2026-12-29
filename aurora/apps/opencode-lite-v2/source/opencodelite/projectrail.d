module opencodelite.projectrail;

import aurora;
import aurora.widgets.contextmenu : ContextMenuItem, showContextMenu;
import aurorahost.component : ComponentContext, ComponentFactory;
import aurorahost.ui_module : ModuleWidget;
import opencodelite.projects : Projects, Project, readProjects, projectsPath;
import opencodelite.chrome : fitComposer;
import std.algorithm.comparison : clamp, min, max;
import std.conv : to;
import std.datetime : SysTime;
import std.file : timeLastModified;
import std.json : JSONValue;
import std.string : toUpper, startsWith, split;
import std.utf : toUTF32, stride;

private alias FindWidget = Widget delegate(string);

private void widthOf(Widget widget, int size)
{
    if (widget is null || widget.layoutHints().preferredWidth == size) return;
    widget.layoutHints().preferredWidth = size;
    widget.invalidate();
}

/// The rail and the controller can be replaced independently. The same small
/// project catalogue supplies both the tile order and the saved split ratio.
final class ProjectRail : Widget
{
    private enum header = 48, pitch = 40, footer = 44;
    private enum dividerWidth = 3, minChat = 548, minList = 188;
    private enum none = -1, toggle = -2, add = -3;
    private ComponentContext _context;
    private FindWidget _find;
    private Projects _projects;
    private SysTime _stamp;
    private string _path;
    private double _untilCheck = 0;
    private int _offset, _hover = none, _down = none, _cursor = none;
    private int _startY, _insert = none;
    private bool _reveal = true;
    private double _dragRatio = 0;
    private int _lastHeight;

    this(ComponentContext context, FindWidget find)
    {
        _context = context;
        _find = find;
        _path = projectsPath();
        setFocusable(true);
        layoutHints().preferredWidth = 48;
        refresh();
    }

    private int count() const { return cast(int) _projects.normalCount; }
    private bool pinned() const { return count < _projects.items.length; }
    private int rowsHeight() { return max(0, bounds().height - header - footer - (pinned ? pitch : 0)); }
    private int maxOffset() { return max(0, count * pitch - rowsHeight); }
    private int railWidth() const { return _projects.collapsed ? 48 : 150; }

    private void refresh()
    {
        try
        {
            const stamp = timeLastModified(_path);
            if (stamp == _stamp) return;
            auto next = readProjects(_path);
            if (_projects.active != next.active)
            {
                _reveal = true;
                _cursor = none;
            }
            _projects = next;
            _stamp = stamp;
            _hover = none;
            invalidate();
        }
        catch (Exception) { } // First run, or a concurrent atomic replacement.
    }

    private void send(string action)
    {
        _context.dispatchAction(action);
        refresh();
        fit();
    }

    private void reveal(int i)
    {
        if (i < 0 || i >= count) return;
        _offset = clamp(min(i * pitch, max(_offset, (i + 1) * pitch - rowsHeight)), 0, maxOffset);
    }

    private void fit()
    {
        if (parent is null || parent.bounds.width <= 0) return;
        const w = parent.bounds.width - railWidth;
        const ratio = _dragRatio > 0 ? _dragRatio : _projects.ratio;
        auto sidebar = _find("sidebar");
        const chats = clamp(cast(int)(w * ratio + 0.5), minList, max(minList, w - dividerWidth - minChat));
        widthOf(this, railWidth);
        widthOf(sidebar, chats);
        fitComposer(_find, w - (sidebar !is null && sidebar.visible ? chats + dividerWidth : 0));
        if (_lastHeight != bounds.height || _reveal)
        {
            _lastHeight = bounds.height;
            _reveal = false;
            reveal(_projects.index(_projects.active));
        }
        _offset = clamp(_offset, 0, maxOffset);
    }

    void resizeChats(int x, bool commit)
    {
        const w = max(1, parent.bounds.width - railWidth);
        const requested = clamp(x - railWidth, minList, max(minList, w - dividerWidth - minChat));
        _dragRatio = clamp(cast(double)requested / w, 0.05, 0.60);
        fit();
        if (commit)
        {
            send("project-ratio:" ~ to!string(_dragRatio));
            _dragRatio = 0;
        }
    }

    protected override void onTick(double delta)
    {
        _untilCheck -= delta;
        if (_untilCheck <= 0)
        {
            _untilCheck = 0.12;
            refresh();
        }
        fit();
    }

    private int at(Point pos)
    {
        if (pos.x < 0 || pos.x >= bounds.width || pos.y < 0 || pos.y >= bounds.height) return none;
        if (pos.y < header) return toggle;
        if (pos.y >= bounds.height - footer) return add;
        if (pinned && pos.y >= header + rowsHeight) return count;
        const index = (pos.y - header + _offset) / pitch;
        return index < count ? index : none;
    }

    string targetAt(Point pos)
    {
        const i = at(pos);
        return i < 0 ? "" : _projects.items[i].id;
    }

    void indicate(Point pos, bool clear)
    {
        const i = clear ? none : at(pos);
        if (_hover == i) return;
        _hover = i;
        invalidate();
    }

    private void activate(int i)
    {
        if (i == toggle) send("project-expand");
        else if (i == add) send("project-new");
        else if (i >= 0 && i < _projects.items.length)
            send("project-select:" ~ _projects.items[i].id);
    }

    private void menu(int i, Point global)
    {
        ContextMenuItem[] items;
        if (i >= 0 && i < _projects.items.length)
        {
            const project = _projects.items[i];
            const id = project.id;
            items ~= ContextMenuItem.command("New chat", IconKind.newDocument,
                delegate() { send("project-chat:" ~ id); });
            if (project.path.length)
                items ~= ContextMenuItem.command("Open in Explorer", IconKind.folder,
                    delegate() { send("project-open:" ~ id); });
            if (!project.console)
            {
                items ~= ContextMenuItem.command("Rename project…",
                    delegate() { send("project-rename:" ~ id); });
                items ~= ContextMenuItem.command("Change folder…",
                    delegate() { send("project-folder:" ~ id); });
                if (count > 1)
                    items ~= ContextMenuItem.command("Remove from list…",
                        delegate() { send("project-remove:" ~ id); });
            }
        }
        items ~= ContextMenuItem.command("New project", IconKind.newDocument,
            delegate() { send("project-new"); });
        items ~= ContextMenuItem.command("Add existing folder…", IconKind.folder,
            delegate() { send("workspace-browse"); });
        showContextMenu(this, global, items);
    }

    override bool onMouseDown(ref Event event)
    {
        const i = at(event.position);
        if (event.button == MouseButton.right) { menu(i, event.globalPosition); return true; }
        if (event.button != MouseButton.left || i == none) return false;
        _down = i;
        _startY = event.position.y;
        _cursor = _insert = none;
        captureMouse();
        return true;
    }

    override bool onMouseMove(ref Event event)
    {
        const y = event.position.y;
        if (_down >= 0 && _down < count && (_insert >= 0 || y - _startY > 4 || _startY - y > 4))
        {
            if (y < header + 6) _offset = max(0, _offset - 10);
            else if (y > header + rowsHeight - 6) _offset = min(maxOffset, _offset + 10);
            _insert = clamp((y - header + _offset + pitch / 2) / pitch, 0, count);
            setCursor(CursorKind.move);
            invalidate();
            return true;
        }
        const i = at(event.position);
        if (i != _hover)
        {
            _hover = i;
            setCursor(i == none ? CursorKind.arrow : CursorKind.hand);
            setTooltipText(i == toggle ? (_projects.collapsed ? "Show project names" : "Collapse projects") :
                i == add ? "New project" : i < 0 ? "" : _projects.items[i].name);
            invalidate();
        }
        return i != none;
    }

    protected override void onMouseLeave()
    {
        _hover = none;
        setTooltipText("");
        invalidate();
    }

    override bool onMouseUp(ref Event event)
    {
        if (_down == none || event.button != MouseButton.left) return false;
        releaseMouse();
        const from = _down, before = _insert;
        _down = _insert = _hover = none;
        setCursor(CursorKind.arrow);
        invalidate();
        if (before >= 0 && from >= 0 && from < count)
        {
            if (before != from && before != from + 1)
                send("project-order:" ~ _projects.items[from].id ~ ":" ~
                    (before < count ? _projects.items[before].id : ""));
        }
        else if (from == at(event.position)) activate(from);
        return true;
    }

    override bool onMouseWheel(ref Event event)
    {
        if (!maxOffset) return false;
        _offset = clamp(_offset - event.wheelY * pitch, 0, maxOffset);
        _hover = none;
        invalidate();
        return true;
    }

    override bool onKeyDown(ref Event event)
    {
        const i = _cursor >= 0 ? _cursor : _projects.index(_projects.active);
        if (event.key == Key.left || event.key == Key.right)
        {
            if (_projects.collapsed == (event.key == Key.right)) activate(toggle);
            return true;
        }
        if (event.key == Key.enter || event.key == Key.space)
        {
            activate(i);
            return true;
        }
        if ((event.key != Key.up && event.key != Key.down) || !_projects.items.length) return false;
        _cursor = clamp(i + (event.key == Key.up ? -1 : 1), 0, cast(int)_projects.items.length - 1);
        reveal(_cursor);
        invalidate();
        return true;
    }

    protected override void onFocusChanged(bool value)
    {
        if (!value) _cursor = none;
        invalidate();
    }

    private void label(ref Canvas canvas, Rect r, string value, Color color,
        HorizontalAlign alignment = HorizontalAlign.left, int size = 13)
    {
        canvas.drawTextInRect(r, toUTF32(value), color, 1, alignment, VerticalAlign.middle,
            true, FontRole.ui, theme().uiFont, size);
    }

    private void tile(ref Canvas canvas, int index, int y)
    {
        const p = _projects.items[index];
        const selected = p.id == _projects.active;
        const body = Rect(8, y + 3, bounds.width - 16, 34);
        const accent = theme().accent;
        const ink = selected ? accent : index == _hover ? theme().buttonHover : theme().panelElevated;
        canvas.fillRoundedRect(body, 8, ink);
        if (index == _cursor)
            canvas.drawRoundedRect(body, 8, ink, theme().text, 1);
        const badge = Rect(body.x + 7, y + 9, 22, 22);
        if (!selected) canvas.fillRoundedRect(badge, 6, accent.withAlpha(95));
        auto initial = p.name[0 .. stride(p.name, 0)].toUpper;
        label(canvas, badge, initial, Color.rgb(255,255,255), HorizontalAlign.center);
        if (!_projects.collapsed)
            label(canvas, Rect(badge.right + 8, y, body.width - 43, pitch), p.name, theme().text);
    }

    protected override void onPaint(ref Canvas canvas)
    {
        const w = bounds.width, h = bounds.height;
        if (w < 28 || h < header + footer) return;
        const palette = theme();
        const fg = palette.text;
        const accent = palette.accent;
        canvas.fillRect(Rect(0, 0, w, h), palette.windowBackground);
        if (_hover == toggle)
            canvas.fillRoundedRect(Rect(4, 5, w - 8, header - 10), 8, palette.buttonHover);
        if (!_projects.collapsed)
            label(canvas, Rect(4, 0, w - 38, header), "Projects", palette.textMuted);
        drawIcon(canvas, _projects.collapsed ? IconKind.chevronRight : IconKind.chevronDown,
            Rect(w - 34, 15, 18, 18), fg, accent);
        auto rows = canvas.clipped(Rect(0, header, w, rowsHeight));
        const first = _offset / pitch;
        const end = min(count, (_offset + rowsHeight + pitch - 1) / pitch);
        foreach (i; first .. end) tile(rows, i, header + i * pitch - _offset);
        if (_insert >= 0)
            rows.fillRect(Rect(4, header + _insert * pitch - _offset - 1, w - 8, 2), accent);
        if (pinned) tile(canvas, count, h - footer - pitch);
        const r = Rect(4, h - footer + 2, w - 8, footer - 6);
        canvas.drawRoundedRect(r, 7, _hover == add ? palette.buttonHover :
            palette.buttonBackground, palette.border, 1);
        drawIcon(canvas, IconKind.newDocument, Rect(12, r.y + 10, 18, 18), fg, accent);
        if (!_projects.collapsed)
            label(canvas, Rect(40, r.y, w - 46, r.height), "New project", fg);
    }
}

private final class ChatDivider : Widget
{
    private FindWidget _find;
    private bool _moving;

    this(FindWidget find)
    {
        _find = find;
        setCursor(CursorKind.resizeHorizontal);
        setTooltipText("Drag to resize chats");
        layoutHints().preferredWidth = 3;
    }

    private void resize(int x, bool commit)
    {
        if (auto rail = cast(ProjectRail)_find("projects-panel"))
            rail.resizeChats(x, commit);
    }

    override bool onMouseDown(ref Event event)
    {
        if (event.button != MouseButton.left) return false;
        captureMouse();
        _moving = true;
        invalidate();
        return true;
    }

    override bool onMouseMove(ref Event event)
    {
        if (_moving) resize(event.globalPosition.x, false);
        return true;
    }

    override bool onMouseUp(ref Event event)
    {
        if (!_moving) return false;
        releaseMouse();
        _moving = false;
        resize(event.globalPosition.x, true);
        invalidate();
        return true;
    }

    protected override void onPaint(ref Canvas canvas)
    {
        canvas.fillRect(Rect(0, 0, bounds.width, bounds.height),
            _moving || hovered ? theme().accent : theme().border);
    }
}

ComponentFactory projectRailFactory(FindWidget find)
{
    return delegate(ComponentContext context, JSONValue props) { return new ProjectRail(context, find); };
}

ComponentFactory chatDividerFactory(FindWidget find)
{
    return delegate(ComponentContext context, JSONValue props) { return new ChatDivider(find); };
}

/// A session DLL has no access to the project panel, and no reason to
/// know its width. Resolve the drop against the current window geometry.
void configureChatDrags(FindWidget find)
{
    auto list = cast(ModuleWidget)find("session-list");
    auto rail = cast(ProjectRail)find("projects-panel");
    if (list is null || rail is null) return;
    list.captureDrags = true;
    list.mapAction = delegate string(string action)
    {
        const drop = action.startsWith("chat-drop:");
        if (!drop && !action.startsWith("chat-over:")) return action;
        const fields = action.split(":");
        if (fields.length < 3) return "";
        const origin = list.globalOrigin();
        const point = Point(origin.x + to!int(fields[1]), origin.y + to!int(fields[2]));
        const pos = rail.globalToLocal(point);
        rail.indicate(pos, drop);
        if (!drop || fields.length != 4) return "";
        const id = fields[3];
        const destination = rail.targetAt(pos);
        if (destination.length) return "session-move:" ~ destination ~ ":" ~ id;
        auto panel = find("chat-panel");
        if (panel !is null && Rect(0, 0, panel.bounds.width, panel.bounds.height)
            .contains(panel.globalToLocal(point))) return "session-reference:" ~ id;
        return "";
    };
}
