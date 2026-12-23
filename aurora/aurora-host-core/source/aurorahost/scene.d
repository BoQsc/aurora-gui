module aurorahost.scene;

import aurorahost.canvas : CanvasCommand, CanvasSpec, CanvasWidget,
    parseCanvasColor;
import aurorahost.console : errLine;
import aurorahost.app_icon : applicationIconPath;
import aurorahost.caption : StandardCaptionBar;
import aurorahost.component : ComponentContext, ComponentRegistry;
import aurorahost.components : registerBuiltinComponents;
import aurorahost.design : DesignStyle, SceneDesign, baseSceneDesign,
    copySceneDesign, designToken, metricValue, parseSceneDesign;
import aurorahost.events : HostEvent;
import aurorahost.host_editor : HostTextArea, HostTextEditor;
import aurorahost.host_ui : ChromeButton, ChromeStyle, ContextTextArea,
    ContextHostTextArea, ContextTextField, HostMenuButton, TabItem, TabStrip,
    iconForName, parseChromeStyle;
import aurorahost.image_widget : ImageWidget;
import aurorahost.surface : SurfaceInfo, SurfaceSpec, SurfaceWidget;
import aurorahost.ui_module : ModuleWidget;
import aurorahost.protocol : MaxSceneDepth, MaxSceneNodes, NodeTypes,
    MaxCanvasCommands, MaxInputEvents, MaxSurfacePixels, SchemaVersion;
import aurorahost.scene_icon : decodeSceneIcon, sceneIconPath;
import std.algorithm : canFind, max;
import std.conv : to;
import std.exception : enforce;
import std.file : readText;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON, toJSON;
import std.path : absolutePath, buildPath, dirName, isAbsolute;
import std.utf : toUTF8;

import aurora;
import aurora.image : RgbaImage, decodeIcoImage;
import aurora.widget : LayoutHints;

struct SceneWindow
{
    string title = "Aurora Host";
    int width = 760;
    int height = 520;
    int minWidth;
    int minHeight;
    string theme = "light";
    bool decorated = true;
    bool alwaysOnTop;
    ubyte[] iconData;
    RgbaImage iconImage;
}

private void reportCallback(string where, Throwable error)
{
    errLine("aurora-host: " ~ where ~ " callback failed: " ~ error.msg);
}

struct SceneNode
{
    string id;
    string type;
    string text;
    string tooltip;
    string action;
    int scale = 2;
    int spacing = 8;
    string src;
    int width;
    int height;
    int flex;
    int padding;
    bool hasPadding;
    bool allowTextClip;
    bool hasBackground;
    Color background;
    bool hasBorder;
    Color border;
    int radius;
    string style;
    string preset;
    string backgroundToken;
    string borderToken;
    string textColorToken;
    bool hasSpacing;
    bool hasScale;
    bool hasRadius;
    bool hasFontSize;
    bool hasWidth;
    bool hasHeight;
    bool hasFlex;
    bool hasAlign;
    string icon;
    string orientation = "horizontal";
    bool active;
    bool lineNumbers;
    bool highlightCurrentLine;
    bool readOnly;
    int fontSize;
    string textAlign;
    bool hasTextColor;
    Color textColor;
    RgbaImage image;
    string[] events;
    int tickHz;
    string component;
    JSONValue props;
    CanvasSpec canvas;
    SurfaceSpec surface;
    MenuItemSpec[] menuItems;
    TabItem[] tabItems;
    bool commandLine;
    string submitAction;
    string placeholder;
    SceneNode[] children;
}

struct MenuItemSpec
{
    string label;
    string shortcut;
    string action;
    string icon;
    bool separator;
    bool enabled = true;
    bool checked;
    MenuItemSpec[] children;
}

struct SceneThemeOverrides
{
    Color[string] colors;
    int cornerRadius = -1;
    int borderWidth = -1;
    int focusBorderWidth = -1;
    int focusRingWidth = -1;
    int controlHeight = -1;
    int fontScale = -1;
    int spacing = -1;
}

struct NodeInfo
{
    string id;
    string type;
    string text;
}

private TabItem[] copyTabItems(const(TabItem)[] source)
{
    TabItem[] result;
    result.reserve(source.length);
    foreach (item; source)
        result ~= TabItem(item.label, item.action, item.active, item.dirty);
    return result;
}

private bool sameTabItems(const(TabItem)[] left, const(TabItem)[] right)
{
    if (left.length != right.length)
        return false;
    foreach (index; 0 .. left.length)
    {
        const a = left[index];
        const b = right[index];
        if (a.label != b.label || a.action != b.action ||
            a.active != b.active || a.dirty != b.dirty)
            return false;
    }
    return true;
}

private bool sameCanvasCommands(const(CanvasCommand)[] left,
    const(CanvasCommand)[] right)
{
    if (left.length != right.length)
        return false;
    foreach (index; 0 .. left.length)
    {
        const a = left[index];
        const b = right[index];
        if (a.op != b.op || a.x != b.x || a.y != b.y ||
            a.x2 != b.x2 || a.y2 != b.y2 ||
            a.x3 != b.x3 || a.y3 != b.y3 ||
            a.width != b.width || a.height != b.height ||
            a.radius != b.radius || a.thickness != b.thickness ||
            a.scale != b.scale || a.text != b.text || a.src != b.src ||
            a.color.r != b.color.r || a.color.g != b.color.g ||
            a.color.b != b.color.b || a.color.a != b.color.a)
            return false;
    }
    return true;
}

private MenuItemSpec[] copyMenuItems(const(MenuItemSpec)[] source)
{
    MenuItemSpec[] result;
    result.reserve(source.length);
    foreach (item; source)
    {
        MenuItemSpec copy;
        copy.label = item.label;
        copy.shortcut = item.shortcut;
        copy.action = item.action;
        copy.icon = item.icon;
        copy.separator = item.separator;
        copy.enabled = item.enabled;
        copy.checked = item.checked;
        copy.children = copyMenuItems(item.children);
        result ~= copy;
    }
    return result;
}

private bool sameMenuItems(const(MenuItemSpec)[] left,
    const(MenuItemSpec)[] right)
{
    if (left.length != right.length)
        return false;
    foreach (index; 0 .. left.length)
    {
        const a = left[index];
        const b = right[index];
        if (a.label != b.label || a.shortcut != b.shortcut ||
            a.action != b.action || a.icon != b.icon ||
            a.separator != b.separator || a.enabled != b.enabled ||
            a.checked != b.checked ||
            !sameMenuItems(a.children, b.children))
            return false;
    }
    return true;
}

struct ChromeState
{
    string kind;
    ChromeStyle style = ChromeStyle.standard;
    IconKind icon = IconKind.none;
    bool active;
    int pixelSize;
    bool hasTextColor;
    Color textColor;
}

private bool sameColor(Color a, Color b)
{
    return a.r == b.r && a.g == b.g && a.b == b.b && a.a == b.a;
}

private ChromeState readChromeState(Widget widget, string type)
{
    ChromeState state;
    state.kind = type;
    if (auto chrome = cast(ChromeButton) widget)
    {
        state.style = chrome.chromeStyle();
        state.icon = chrome.chromeIcon();
        state.active = chrome.activeState();
        state.pixelSize = chrome.pixelSize();
        state.hasTextColor = chrome.hasTextColor();
        state.textColor = chrome.customTextColor();
        return state;
    }
    if (auto label = cast(Label) widget)
    {
        state.pixelSize = label.pixelSizeOverride();
        state.hasTextColor = label.hasCustomColor();
        state.textColor = label.customColor();
    }
    return state;
}

private bool chromeTextBaselineSame(const ChromeState cached,
    const ChromeState current)
{
    if (cached.hasTextColor != current.hasTextColor)
        return false;
    if (cached.hasTextColor && !sameColor(cached.textColor, current.textColor))
        return false;
    return cached.pixelSize == current.pixelSize;
}

struct KeyedNodeState
{
    string type;
    bool hasText;
    string authoredText;
    string runtimeText;
    bool textOverridden;
    bool hasEditor;
    string editorText;
    bool editorFocused;
    size_t editorAnchor;
    size_t editorCursor;
    int editorScrollLine;
    bool visible = true;
    bool enabled = true;
    int authoredHeight;
    int runtimeHeight;
    bool heightOverridden;
    bool hasCanvas;
    CanvasCommand[] sceneCanvasCommands;
    int sceneCanvasTick;
    CanvasCommand[] runtimeCanvasCommands;
    int runtimeCanvasTick;
    bool hasTabs;
    TabItem[] sceneTabs;
    TabItem[] runtimeTabs;
    bool hasChrome;
    ChromeState chromeBaseline;
    ChromeState chromeRuntime;
    bool hasMenu;
    MenuItemSpec[] sceneMenuItems;
    MenuItemSpec[] runtimeMenuItems;
}

class NodeRegistry
{
    private Widget[string] _widgets;
    private string[string] _types;
    private string[string] _texts;
    private string[string] _sceneTexts;
    private bool[string] _assignedTexts;
    private string[string] _tooltips;
    private string[string] _actions;
    private bool[string] _quiet;
    private string[] _order;
    private bool[string] _allowTextClip;
    private CanvasCommand[][string] _sceneCanvasCommands;
    private int[string] _sceneCanvasTicks;
    private int[string] _scenePreferredHeights;
    private TabItem[][string] _sceneTabs;
    private bool[string] _assignedCanvas;
    private bool[string] _assignedTick;
    private bool[string] _assignedVisible;
    private bool[string] _assignedEnabled;
    private bool[string] _assignedHeight;
    private bool[string] _assignedTabs;
    private KeyedNodeState[string] _keyedState;
    private LayoutHints[string] _baseHints;
    private ChromeState[string] _sceneChrome;
    private MenuItemSpec[][string] _sceneMenuItems;
    private MenuItemSpec[][string] _runtimeMenuItems;
    private bool[string] _assignedChrome;
    private bool[string] _assignedMenu;
    private string[string] _componentNames;
    private string[string] _componentProps;
    Size sceneSize;
    private SurfaceWidget[] _surfaces;

    string assetBase;
    GuiWindow window;
    Theme palette;
    SceneDesign design;
    bool decorated = true;
    string iconPath;
    RgbaImage iconImage;
    ComponentRegistry components;

    this()
    {
        components = new ComponentRegistry();
        registerBuiltinComponents(components);
    }

    Color designColor(string value)
    {
        return designToken(design, value, "component");
    }

    int designMetric(string value, int fallback = -1)
    {
        return metricValue(design, value, fallback);
    }

    void delegate(string) onActivate;
    void delegate(string node, string action) onAction;
    void delegate(HostEvent) onEvent;
    void delegate() onAfterApply;
    void delegate() onSceneReloaded;
    void delegate(double) onService;

    void reset()
    {
        _widgets = null;
        _types = null;
        _texts = null;
        _sceneTexts = null;
        _assignedTexts = null;
        _tooltips = null;
        _actions = null;
        _quiet = null;
        _order.length = 0;
        _allowTextClip = null;
        _sceneCanvasCommands = null;
        _sceneCanvasTicks = null;
        _scenePreferredHeights = null;
        _sceneTabs = null;
        _assignedCanvas = null;
        _assignedTick = null;
        _assignedVisible = null;
        _assignedEnabled = null;
        _assignedHeight = null;
        _assignedTabs = null;
        _sceneChrome = null;
        _sceneMenuItems = null;
        _runtimeMenuItems = null;
        _assignedChrome = null;
        _assignedMenu = null;
        _surfaces.length = 0;
    }

    void registerNode(string id, string type, Widget widget, string text)
    {
        enforce(id.length > 0, "node id must not be empty");
        enforce((id in _widgets) is null, "duplicate node id: " ~ id);
        _widgets[id] = widget;
        _types[id] = type;
        _texts[id] = text;
        _sceneTexts[id] = text;
        _order ~= id;
        _scenePreferredHeights[id] = widget.layoutHints().preferredHeight;
        if (auto canvas = cast(CanvasWidget) widget)
        {
            _sceneCanvasCommands[id] = canvas.commands();
            _sceneCanvasTicks[id] = canvas.tickHz();
        }
        else if (auto strip = cast(TabStrip) widget)
            _sceneTabs[id] = copyTabItems(strip.items());
        if (auto surface = cast(SurfaceWidget) widget)
            _surfaces ~= surface;
    }

    bool setText(string id, string text, bool notify = true)
    {
        auto widget = id in _widgets;
        if (widget is null) return false;
        if (auto editor = cast(HostTextEditor) *widget)
            editor.setText(text, notify);
        else if (auto editor = cast(TextEditor) *widget)
            editor.setText(text, notify);
        else if (auto label = cast(Label) *widget)
            label.setText(text);
        else if (auto button = cast(Button) *widget)
            button.setText(text);
        else
            return false;
        _texts[id] = text;
        _assignedTexts[id] = true;
        return true;
    }

    string text(string id)
    {
        auto widget = id in _widgets;
        if (widget is null)
            return "";
        if (auto editor = cast(HostTextEditor) *widget)
            return editor.textUtf8();
        if (auto editor = cast(TextEditor) *widget)
            return editor.textUtf8();
        auto stored = id in _texts;
        return stored is null ? "" : *stored;
    }

    bool setEnabled(string id, bool value)
    {
        auto widget = id in _widgets;
        if (widget is null)
            return false;
        (*widget).setEnabled(value);
        _assignedEnabled[id] = true;
        return true;
    }

    bool setVisible(string id, bool value)
    {
        auto widget = id in _widgets;
        if (widget is null)
            return false;
        (*widget).setVisible(value);
        (*widget).invalidate();
        _assignedVisible[id] = true;
        return true;
    }

    bool setHeight(string id, int value)
    {
        auto widget = id in _widgets;
        if (widget is null)
            return false;
        (*widget).layoutHints().preferredHeight = value;
        (*widget).invalidate();
        _assignedHeight[id] = true;
        return true;
    }

    Widget widget(string id)
    {
        auto found = id in _widgets;
        return found is null ? null : *found;
    }

    ModuleWidget moduleWidget(string id)
    {
        return cast(ModuleWidget) widget(id);
    }

    bool isModule(string id)
    {
        return moduleWidget(id) !is null;
    }

    string moduleState(string id)
    {
        auto uiModule = moduleWidget(id);
        return uiModule is null ? "" : uiModule.state();
    }

    long moduleGeneration(string id)
    {
        auto uiModule = moduleWidget(id);
        return uiModule is null ? 0 : uiModule.generation();
    }

    bool reloadModule(string id)
    {
        auto uiModule = moduleWidget(id);
        return uiModule is null ? false : uiModule.reload();
    }

    string moduleError(string id)
    {
        auto uiModule = moduleWidget(id);
        return uiModule is null ? "" : uiModule.lastError();
    }

    string[] order()
    {
        return _order;
    }

    string type(string id)
    {
        auto found = id in _types;
        return found is null ? "" : *found;
    }

    void markAllowTextClip(string id)
    {
        _allowTextClip[id] = true;
    }

    string[] auditLayout(Size rootSize = Size.init)
    {
        string[] issues;
        foreach (id; _order)
        {
            auto found = id in _widgets;
            if (found is null) continue;
            auto w = *found;
            if (!w.visible()) continue;
            const b = w.bounds();
            const type = _types[id];
            if ((type == "button" || type == "menu") && b.height > 0 &&
                b.height < 24)
                issues ~= id ~ ":target-height " ~ to!string(b.height);
            if (!(id in _allowTextClip) && _texts[id].length > 0 &&
                (type == "label" || type == "button" || type == "menu"))
            {
                const needed = w.measure(Size(100000, 100000));
                if (needed.width > b.width + 1 || needed.height > b.height + 1)
                    issues ~= id ~ ":text-overflow needed=" ~
                        to!string(needed.width) ~ "x" ~ to!string(needed.height) ~
                        " bounds=" ~ to!string(b.width) ~ "x" ~ to!string(b.height);
            }
            foreach (childId; _order)
            {
                if (childId == id) continue;
                auto childFound = childId in _widgets;
                if (childFound is null) continue;
                auto child = *childFound;
                if (child.parent() !is w) continue;
                if (!child.visible()) continue;
                if (id != "root") continue;

                auto parentOrigin = w.globalOrigin();
                int parentWidth = b.width;
                int parentHeight = b.height;
                if ((w.parent() is null || id == "root") && window !is null)
                {
                    auto size = rootSize;
                    if (size.width < 200 || size.height < 200)
                    {
                        size = window.logicalClientSize();
                        if (size.width < 200 || size.height < 200)
                            size = window.designedClientSize();
                    }
                    parentOrigin = Point(0, 0);
                    parentWidth = size.width;
                    parentHeight = size.height;
                }
                const childOrigin = child.globalOrigin();
                const cb = child.bounds();
                if (childOrigin.x < parentOrigin.x ||
                    childOrigin.y < parentOrigin.y ||
                    childOrigin.x + cb.width >
                        parentOrigin.x + parentWidth ||
                    childOrigin.y + cb.height >
                        parentOrigin.y + parentHeight)
                    issues ~= childId ~ ":outside-parent " ~ id;
            }
        }
        return issues;
    }

    void setAction(string id, string action)
    {
        if (id in _widgets && action.length > 0)
            _actions[id] = action;
    }

    string action(string id)
    {
        auto found = id in _actions;
        return found is null ? "" : *found;
    }

    /** Attach an explanatory hover hint without changing widget layout. */
    void setTooltip(string id, string tooltip)
    {
        if (id in _widgets)
            _tooltips[id] = tooltip;
    }

    /** Hide a node's verbose text from the diagnostic tree. */
    void setQuiet(string id)
    {
        _quiet[id] = true;
    }

    struct EditorSnapshot
    {
        string id;
        bool focused;
        size_t anchor;
        size_t cursor;
        int scrollLine;
        string text;
        string authoredText;
    }

    struct TextSnapshot
    {
        string id;
        string type;
        string text;
        string authoredText;
    }

    struct VisibilitySnapshot
    {
        string id;
        string type;
        bool visible;
        bool enabled;
        int authoredHeight;
        int runtimeHeight;
        bool hasHeightOverride;
    }

    struct CanvasSnapshot
    {
        string id;
        CanvasCommand[] sceneCommands;
        int sceneTick;
        CanvasCommand[] runtimeCommands;
        int runtimeTick;
    }

    struct TabsSnapshot
    {
        string id;
        TabItem[] sceneItems;
        TabItem[] runtimeItems;
    }

    struct SceneReloadState
    {
        EditorSnapshot[] editors;
        TextSnapshot[] texts;
        VisibilitySnapshot[] visibility;
        CanvasSnapshot[] canvas;
        TabsSnapshot[] tabs;
    }

    EditorSnapshot[] captureEditorState()
    {
        EditorSnapshot[] snapshots;
        foreach (id; _order)
        {
            if (auto editor = cast(HostTextEditor) _widgets[id])
            {
                snapshots ~= EditorSnapshot(id, editor.focused(),
                    editor.selectionAnchor(), editor.cursorIndex(),
                    editor.scrollLine(), editor.textUtf8(), _sceneTexts[id]);
            }
            else if (auto editor = cast(TextEditor) _widgets[id])
            {
                snapshots ~= EditorSnapshot(id, editor.focused(),
                    editor.selectionAnchor(), editor.cursorIndex(), 0,
                    editor.textUtf8(), _sceneTexts[id]);
            }
        }
        return snapshots;
    }

    void restoreEditorState(EditorSnapshot[] snapshots)
    {
        foreach (snapshot; snapshots)
        {
            auto widget = snapshot.id in _widgets;
            if (widget is null)
                continue;
            // Unrelated scene edits preserve a user's draft. An explicit new
            // scene value, or a controller's onAfterApply assignment, wins.
            const preserveText = (snapshot.id in _assignedTexts) is null &&
                _sceneTexts[snapshot.id] == snapshot.authoredText;
            if (auto editor = cast(HostTextEditor) *widget)
            {
                if (preserveText)
                    editor.setText(snapshot.text, false);
                const length = editor.textView.length;
                const anchor = snapshot.anchor > length ? length : snapshot.anchor;
                const cursor = snapshot.cursor > length ? length : snapshot.cursor;
                editor.setSelection(anchor, cursor);
                if (snapshot.focused) editor.requestFocus();
                editor.restoreScrollLine(snapshot.scrollLine);
            }
            else if (auto editor = cast(TextEditor) *widget)
            {
                if (preserveText)
                    editor.setText(snapshot.text, false);
                const length = editor.textView.length;
                const anchor = snapshot.anchor > length ? length : snapshot.anchor;
                const cursor = snapshot.cursor > length ? length : snapshot.cursor;
                editor.setSelection(anchor, cursor);
                if (snapshot.focused) editor.requestFocus();
            }
        }
    }

    TextSnapshot[] captureTextState()
    {
        TextSnapshot[] snapshots;
        foreach (id; _order)
        {
            auto widget = _widgets[id];
            auto hosted = cast(HostTextEditor) widget;
            auto editor = cast(TextEditor) widget;
            if (hosted !is null || editor !is null)
                continue;
            string current;
            if (auto label = cast(Label) widget)
                current = toUTF8(label.text());
            else if (auto button = cast(Button) widget)
                current = toUTF8(button.text());
            else
                continue;
            if (current == _sceneTexts[id])
                continue;
            snapshots ~= TextSnapshot(id, _types[id], current, _sceneTexts[id]);
        }
        return snapshots;
    }

    void restoreTextState(TextSnapshot[] snapshots)
    {
        foreach (snapshot; snapshots)
        {
            if ((snapshot.id in _assignedTexts) !is null)
                continue;
            auto widget = snapshot.id in _widgets;
            if (widget is null || _types[snapshot.id] != snapshot.type)
                continue;
            if (_sceneTexts[snapshot.id] != snapshot.authoredText)
                continue;
            auto label = cast(Label) *widget;
            auto button = cast(Button) *widget;
            if (label !is null)
                label.setText(snapshot.text);
            else if (button !is null)
                button.setText(snapshot.text);
            else
                continue;
            _texts[snapshot.id] = snapshot.text;
            _assignedTexts[snapshot.id] = true;
        }
    }

    VisibilitySnapshot[] captureVisibilityState()
    {
        VisibilitySnapshot[] snapshots;
        foreach (id; _order)
        {
            auto widget = _widgets[id];
            int authored = widget.layoutHints().preferredHeight;
            if (auto stored = id in _scenePreferredHeights)
                authored = *stored;
            const runtime = widget.layoutHints().preferredHeight;
            const heightChanged = runtime != authored;
            if (widget.visible() && widget.enabled() && !heightChanged)
                continue;
            snapshots ~= VisibilitySnapshot(id, _types[id], widget.visible(),
                widget.enabled(), authored, runtime, heightChanged);
        }
        return snapshots;
    }

    void restoreVisibilityState(VisibilitySnapshot[] snapshots)
    {
        foreach (snapshot; snapshots)
        {
            auto widget = snapshot.id in _widgets;
            if (widget is null || _types[snapshot.id] != snapshot.type)
                continue;
            if (!snapshot.visible && (snapshot.id in _assignedVisible) is null)
            {
                (*widget).setVisible(false);
                (*widget).invalidate();
                _assignedVisible[snapshot.id] = true;
            }
            if (!snapshot.enabled && (snapshot.id in _assignedEnabled) is null)
            {
                (*widget).setEnabled(false);
                _assignedEnabled[snapshot.id] = true;
            }
            if (snapshot.hasHeightOverride &&
                (snapshot.id in _assignedHeight) is null &&
                (snapshot.id in _scenePreferredHeights) !is null &&
                _scenePreferredHeights[snapshot.id] == snapshot.authoredHeight)
            {
                (*widget).layoutHints().preferredHeight = snapshot.runtimeHeight;
                (*widget).invalidate();
                _assignedHeight[snapshot.id] = true;
            }
        }
    }

    CanvasSnapshot[] captureCanvasState()
    {
        CanvasSnapshot[] snapshots;
        foreach (id; _order)
        {
            auto canvas = cast(CanvasWidget) _widgets[id];
            if (canvas is null)
                continue;
            auto sceneCommands = id in _sceneCanvasCommands;
            auto sceneTick = id in _sceneCanvasTicks;
            if (sceneCommands is null || sceneTick is null)
                continue;
            auto runtime = canvas.commands();
            const runtimeTick = canvas.tickHz();
            if (sameCanvasCommands(*sceneCommands, runtime) &&
                *sceneTick == runtimeTick)
                continue;
            snapshots ~= CanvasSnapshot(id, (*sceneCommands).dup, *sceneTick,
                runtime, runtimeTick);
        }
        return snapshots;
    }

    void restoreCanvasState(CanvasSnapshot[] snapshots)
    {
        foreach (snapshot; snapshots)
        {
            auto widget = snapshot.id in _widgets;
            if (widget is null)
                continue;
            auto canvas = cast(CanvasWidget) *widget;
            if (canvas is null)
                continue;
            auto sceneCommands = snapshot.id in _sceneCanvasCommands;
            auto sceneTick = snapshot.id in _sceneCanvasTicks;
            if (sceneCommands is null || sceneTick is null)
                continue;
            if (!sameCanvasCommands(*sceneCommands, snapshot.sceneCommands) ||
                *sceneTick != snapshot.sceneTick)
                continue;
            if ((snapshot.id in _assignedCanvas) is null &&
                !sameCanvasCommands(canvas.commands(), snapshot.runtimeCommands))
            {
                canvas.setCommands(snapshot.runtimeCommands.dup);
                _assignedCanvas[snapshot.id] = true;
            }
            if ((snapshot.id in _assignedTick) is null &&
                snapshot.runtimeTick != snapshot.sceneTick)
            {
                canvas.setTick(snapshot.runtimeTick);
                _assignedTick[snapshot.id] = true;
            }
        }
    }

    TabsSnapshot[] captureTabsState()
    {
        TabsSnapshot[] snapshots;
        foreach (id; _order)
        {
            auto strip = cast(TabStrip) _widgets[id];
            if (strip is null)
                continue;
            auto sceneItems = id in _sceneTabs;
            if (sceneItems is null)
                continue;
            auto runtime = copyTabItems(strip.items());
            if (sameTabItems(*sceneItems, runtime))
                continue;
            snapshots ~= TabsSnapshot(id, copyTabItems(*sceneItems), runtime);
        }
        return snapshots;
    }

    void restoreTabsState(TabsSnapshot[] snapshots)
    {
        foreach (snapshot; snapshots)
        {
            if ((snapshot.id in _assignedTabs) !is null)
                continue;
            auto widget = snapshot.id in _widgets;
            if (widget is null)
                continue;
            auto strip = cast(TabStrip) *widget;
            if (strip is null)
                continue;
            auto sceneItems = snapshot.id in _sceneTabs;
            if (sceneItems is null || !sameTabItems(*sceneItems, snapshot.sceneItems))
                continue;
            strip.setItems(copyTabItems(snapshot.runtimeItems));
            _assignedTabs[snapshot.id] = true;
        }
    }

    SceneReloadState captureSceneState()
    {
        SceneReloadState state;
        state.editors = captureEditorState();
        state.texts = captureTextState();
        state.visibility = captureVisibilityState();
        state.canvas = captureCanvasState();
        state.tabs = captureTabsState();
        return state;
    }

    void restoreSceneState(SceneReloadState state)
    {
        restoreEditorState(state.editors);
        restoreTextState(state.texts);
        restoreVisibilityState(state.visibility);
        restoreCanvasState(state.canvas);
        restoreTabsState(state.tabs);
    }

    void rememberBaseHints(string id, Widget widget)
    {
        _baseHints[id] = widget.layoutHints();
    }

    void resetHints(string id, Widget widget)
    {
        if (auto hints = id in _baseHints)
        {
            widget.layoutHints() = *hints;
            widget.invalidate();
        }
    }

    void rememberChromeState(string id, Widget widget, string type)
    {
        _sceneChrome[id] = readChromeState(widget, type);
    }

    void rememberMenuItems(string id, const(MenuItemSpec)[] items)
    {
        _sceneMenuItems[id] = copyMenuItems(items);
        _runtimeMenuItems[id] = copyMenuItems(items);
    }

    void rememberComponentSignature(string id, string component, string props)
    {
        _componentNames[id] = component;
        _componentProps[id] = props;
    }

    bool matchesComponentSignature(string id, string component, string props)
    {
        auto name = id in _componentNames;
        auto stored = id in _componentProps;
        return name !is null && stored !is null &&
            *name == component && *stored == props;
    }

    bool hasKeyedText(string id, string authoredText)
    {
        auto state = id in _keyedState;
        return state !is null && state.hasText &&
            state.authoredText == authoredText;
    }

    void captureKeyedState()
    {
        foreach (id; _order)
        {
            KeyedNodeState state;
            if (auto existing = id in _keyedState)
                state = *existing;
            state.type = _types[id];
            auto widget = _widgets[id];
            if (auto editor = cast(HostTextEditor) widget)
            {
                const authored = _sceneTexts[id];
                const current = editor.textUtf8();
                state.hasText = true;
                state.authoredText = authored;
                state.runtimeText = current;
                state.textOverridden = current != authored;
                state.hasEditor = true;
                state.editorText = current;
                state.editorFocused = editor.focused();
                state.editorAnchor = editor.selectionAnchor();
                state.editorCursor = editor.cursorIndex();
                state.editorScrollLine = editor.scrollLine();
            }
            else if (auto editor = cast(TextEditor) widget)
            {
                const authored = _sceneTexts[id];
                const current = editor.textUtf8();
                state.hasText = true;
                state.authoredText = authored;
                state.runtimeText = current;
                state.textOverridden = current != authored;
                state.hasEditor = true;
                state.editorText = current;
                state.editorFocused = editor.focused();
                state.editorAnchor = editor.selectionAnchor();
                state.editorCursor = editor.cursorIndex();
                state.editorScrollLine = 0;
            }
            else if (auto label = cast(Label) widget)
            {
                const authored = _sceneTexts[id];
                const current = toUTF8(label.text());
                if (state.hasText && state.authoredText != authored)
                    state.hasEditor = false;
                else if (state.hasEditor && state.editorText != current)
                    state.hasEditor = false;
                state.hasText = true;
                state.authoredText = authored;
                state.runtimeText = current;
                state.textOverridden = current != authored;
            }
            else if (auto button = cast(Button) widget)
            {
                const authored = _sceneTexts[id];
                const current = toUTF8(button.text());
                if (state.hasText && state.authoredText != authored)
                    state.hasEditor = false;
                else if (state.hasEditor && state.editorText != current)
                    state.hasEditor = false;
                state.hasText = true;
                state.authoredText = authored;
                state.runtimeText = current;
                state.textOverridden = current != authored;
            }
            state.visible = widget.visible();
            state.enabled = widget.enabled();
            int authoredHeight = widget.layoutHints().preferredHeight;
            if (auto stored = id in _scenePreferredHeights)
                authoredHeight = *stored;
            state.authoredHeight = authoredHeight;
            state.runtimeHeight = widget.layoutHints().preferredHeight;
            state.heightOverridden = state.runtimeHeight != state.authoredHeight;
            if (auto canvas = cast(CanvasWidget) widget)
            {
                auto sceneCommands = id in _sceneCanvasCommands;
                auto sceneTick = id in _sceneCanvasTicks;
                if (sceneCommands !is null && sceneTick !is null)
                {
                    state.hasCanvas = true;
                    state.sceneCanvasCommands = (*sceneCommands).dup;
                    state.sceneCanvasTick = *sceneTick;
                    state.runtimeCanvasCommands = canvas.commands();
                    state.runtimeCanvasTick = canvas.tickHz();
                }
            }
            if (auto strip = cast(TabStrip) widget)
            {
                if (auto sceneItems = id in _sceneTabs)
                {
                    state.hasTabs = true;
                    state.sceneTabs = copyTabItems(*sceneItems);
                    state.runtimeTabs = copyTabItems(strip.items());
                }
            }
            const chromeCapable = (cast(ChromeButton) widget) !is null ||
                (cast(Label) widget) !is null;
            if (chromeCapable)
            {
                state.hasChrome = true;
                state.chromeRuntime = readChromeState(widget, _types[id]);
                if (auto baseline = id in _sceneChrome)
                    state.chromeBaseline = *baseline;
                else
                    state.chromeBaseline = state.chromeRuntime;
            }
            if (auto menu = cast(HostMenuButton) widget)
            {
                if (auto sceneItems = id in _sceneMenuItems)
                {
                    state.hasMenu = true;
                    state.sceneMenuItems = copyMenuItems(*sceneItems);
                    if (auto runtimeItems = id in _runtimeMenuItems)
                        state.runtimeMenuItems = copyMenuItems(*runtimeItems);
                    else
                        state.runtimeMenuItems = copyMenuItems(*sceneItems);
                }
            }
            _keyedState[id] = state;
        }
    }

    void restoreKeyedState()
    {
        foreach (id; _order)
        {
            auto state = id in _keyedState;
            if (state is null)
                continue;
            auto widget = _widgets[id];
            restoreKeyedNode(id, *state, widget);
        }
    }

    private void restoreKeyedNode(string id, ref KeyedNodeState state,
        Widget widget)
    {
        const assignedText = (id in _assignedTexts) !is null;
        const textBaselineSame = state.hasText &&
            _sceneTexts[id] == state.authoredText;
        if (auto hostEditor = cast(HostTextEditor) widget)
        {
            const preserveText = !assignedText && textBaselineSame;
            if (preserveText && state.hasEditor)
            {
                if (hostEditor.textUtf8() != state.editorText)
                    hostEditor.setText(state.editorText, false);
            }
            else if (preserveText && state.textOverridden)
            {
                if (hostEditor.textUtf8() != state.runtimeText)
                    hostEditor.setText(state.runtimeText, false);
            }
            if (state.hasEditor)
            {
                const length = hostEditor.textView.length;
                const anchor = state.editorAnchor > length ? length :
                    state.editorAnchor;
                const cursor = state.editorCursor > length ? length :
                    state.editorCursor;
                if (hostEditor.selectionAnchor() != anchor ||
                    hostEditor.cursorIndex() != cursor)
                    hostEditor.setSelection(anchor, cursor);
                if (state.editorFocused)
                    hostEditor.requestFocus();
                if (hostEditor.scrollLine() != state.editorScrollLine)
                    hostEditor.restoreScrollLine(state.editorScrollLine);
            }
        }
        else if (auto editor = cast(TextEditor) widget)
        {
            const preserveText = !assignedText && textBaselineSame;
            if (preserveText && state.hasEditor)
            {
                if (editor.textUtf8() != state.editorText)
                    editor.setText(state.editorText, false);
            }
            else if (preserveText && state.textOverridden)
            {
                if (editor.textUtf8() != state.runtimeText)
                    editor.setText(state.runtimeText, false);
            }
            if (state.hasEditor)
            {
                const length = editor.textView.length;
                const anchor = state.editorAnchor > length ? length :
                    state.editorAnchor;
                const cursor = state.editorCursor > length ? length :
                    state.editorCursor;
                if (editor.selectionAnchor() != anchor ||
                    editor.cursorIndex() != cursor)
                    editor.setSelection(anchor, cursor);
                if (state.editorFocused)
                    editor.requestFocus();
            }
        }
        else if (auto label = cast(Label) widget)
        {
            if (!assignedText && textBaselineSame && state.textOverridden)
            {
                label.setText(state.runtimeText);
                _texts[id] = state.runtimeText;
                _assignedTexts[id] = true;
            }
        }
        else if (auto button = cast(Button) widget)
        {
            if (!assignedText && textBaselineSame && state.textOverridden)
            {
                button.setText(state.runtimeText);
                _texts[id] = state.runtimeText;
                _assignedTexts[id] = true;
            }
        }
        if (!state.visible && (id in _assignedVisible) is null)
        {
            widget.setVisible(false);
            widget.invalidate();
            _assignedVisible[id] = true;
        }
        if (!state.enabled && (id in _assignedEnabled) is null)
        {
            widget.setEnabled(false);
            _assignedEnabled[id] = true;
        }
        if (state.heightOverridden &&
            (id in _assignedHeight) is null &&
            (id in _scenePreferredHeights) !is null &&
            _scenePreferredHeights[id] == state.authoredHeight)
        {
            widget.layoutHints().preferredHeight = state.runtimeHeight;
            widget.invalidate();
            _assignedHeight[id] = true;
        }
        if (auto canvas = cast(CanvasWidget) widget)
        {
            if (state.hasCanvas &&
                (id in _sceneCanvasCommands) !is null &&
                (id in _sceneCanvasTicks) !is null &&
                sameCanvasCommands(_sceneCanvasCommands[id],
                    state.sceneCanvasCommands) &&
                _sceneCanvasTicks[id] == state.sceneCanvasTick)
            {
                if ((id in _assignedCanvas) is null &&
                    !sameCanvasCommands(canvas.commands(),
                        state.runtimeCanvasCommands))
                {
                    canvas.setCommands(state.runtimeCanvasCommands.dup);
                    _assignedCanvas[id] = true;
                }
                if ((id in _assignedTick) is null &&
                    state.runtimeCanvasTick != state.sceneCanvasTick)
                {
                    canvas.setTick(state.runtimeCanvasTick);
                    _assignedTick[id] = true;
                }
            }
        }
        if (auto strip = cast(TabStrip) widget)
        {
            if (state.hasTabs && (id in _assignedTabs) is null &&
                (id in _sceneTabs) !is null &&
                sameTabItems(_sceneTabs[id], state.sceneTabs))
            {
                if (!sameTabItems(strip.items(), state.runtimeTabs))
                    strip.setItems(copyTabItems(state.runtimeTabs));
                _assignedTabs[id] = true;
            }
        }
        if (auto chrome = cast(ChromeButton) widget)
        {
            if (state.hasChrome && (id in _assignedChrome) is null)
            {
                if (auto baseline = id in _sceneChrome)
                {
                    if (chromeTextBaselineSame(state.chromeBaseline, *baseline))
                    {
                        if (state.chromeBaseline.kind != "label" &&
                            state.chromeBaseline.kind == baseline.kind)
                        {
                            chrome.setChromeStyle(state.chromeRuntime.style);
                            chrome.setChromeIcon(state.chromeRuntime.icon);
                            chrome.setActive(state.chromeRuntime.active);
                        }
                        chrome.setPixelSize(state.chromeRuntime.pixelSize);
                        if (state.chromeRuntime.hasTextColor)
                            chrome.setTextColor(state.chromeRuntime.textColor);
                        else
                            chrome.clearTextColor();
                        _assignedChrome[id] = true;
                    }
                }
            }
        }
        else if (auto label = cast(Label) widget)
        {
            if (state.hasChrome && (id in _assignedChrome) is null)
            {
                if (auto baseline = id in _sceneChrome)
                {
                    if (chromeTextBaselineSame(state.chromeBaseline, *baseline))
                    {
                        label.setPixelSize(state.chromeRuntime.pixelSize);
                        if (state.chromeRuntime.hasTextColor)
                            label.setColor(state.chromeRuntime.textColor);
                        else
                            label.useThemeColor();
                        _assignedChrome[id] = true;
                    }
                }
            }
        }
        if (auto menu = cast(HostMenuButton) widget)
        {
            if (state.hasMenu && (id in _assignedMenu) is null &&
                (id in _sceneMenuItems) !is null &&
                sameMenuItems(_sceneMenuItems[id], state.sceneMenuItems))
            {
                bool needsReplace = true;
                if (auto runtimeItems = id in _runtimeMenuItems)
                    needsReplace = !sameMenuItems(*runtimeItems,
                        state.runtimeMenuItems);
                if (needsReplace)
                {
                    menu.setItems(buildMenuItems(
                        copyMenuItems(state.runtimeMenuItems), this, id));
                    _runtimeMenuItems[id] =
                        copyMenuItems(state.runtimeMenuItems);
                }
                _assignedMenu[id] = true;
            }
        }
    }

    /**
     * Find the deepest enabled, hovered node carrying a tooltip.
     *
     * Registration order is parent-before-child, so walking in reverse keeps
     * nested controls from being shadowed by a container hint.
     */
    private Widget hoveredTooltipWidget(Widget widget)
    {
        if (widget is null || !widget.visible() || !widget.enabled())
            return null;
        auto children = widget.children();
        foreach_reverse (index; 0 .. children.length)
        {
            auto found = hoveredTooltipWidget(children[index]);
            if (found !is null)
                return found;
        }
        return widget.hovered() && widget.tooltipText().length > 0
            ? widget : null;
    }

    bool hoveredTooltip(out string id, out string text, out Rect rect)
    {
        foreach_reverse (candidate; _order)
        {
            auto tooltip = candidate in _tooltips;
            if (tooltip is null || (*tooltip).length == 0) continue;
            auto widget = candidate in _widgets;
            if (widget is null || *widget is null) continue;
            if (!(*widget).visible() || !(*widget).enabled() ||
                !(*widget).hovered()) continue;
            const origin = (*widget).globalOrigin();
            const bounds = (*widget).bounds();
            id = candidate;
            text = *tooltip;
            rect = Rect(origin.x, origin.y, bounds.width, bounds.height);
            return true;
        }
        foreach_reverse (candidate; _order)
        {
            auto widget = candidate in _widgets;
            if (widget is null || *widget is null) continue;
            if (!(*widget).visible() || !(*widget).enabled()) continue;
            auto target = hoveredTooltipWidget(*widget);
            if (target is null) continue;
            const origin = target.globalOrigin();
            const bounds = target.bounds();
            id = candidate;
            text = target.tooltipText();
            rect = Rect(origin.x, origin.y, bounds.width, bounds.height);
            return true;
        }
        return false;
    }

    bool activate(string id)
    {
        auto widget = id in _widgets;
        if (widget is null) return false;
        auto button = cast(Button) *widget;
        if (button !is null)
        {
            button.activate();
            return true;
        }
        auto component = cast(ModuleWidget) *widget;
        if (component !is null)
            return component.activate();
        return false;
    }

    void notifyActivated(string id)
    {
        if (onActivate !is null)
        {
            try
                onActivate(id);
            catch (Throwable error)
                reportCallback("activate", error);
        }
    }

    void dispatchAction(string node, string action)
    {
        if (onAction !is null)
        {
            try
                onAction(node, action);
            catch (Throwable error)
                reportCallback("action", error);
        }
    }

    void notifySceneReloaded()
    {
        if (onSceneReloaded !is null)
        {
            try
                onSceneReloaded();
            catch (Throwable error)
                reportCallback("scene reload", error);
        }
    }

    bool setCanvasCommands(string id, CanvasCommand[] commands)
    {
        auto widget = id in _widgets;
        if (widget is null) return false;
        auto canvas = cast(CanvasWidget) *widget;
        if (canvas is null) return false;
        canvas.setCommands(commands);
        _assignedCanvas[id] = true;
        return true;
    }

    bool setTick(string id, int hz)
    {
        auto widget = id in _widgets;
        if (widget is null) return false;
        auto canvas = cast(CanvasWidget) *widget;
        if (canvas is null) return false;
        canvas.setTick(hz);
        _assignedTick[id] = true;
        return true;
    }

    bool setTabs(string id, TabItem[] tabs)
    {
        auto widget = id in _widgets;
        if (widget is null) return false;
        auto strip = cast(TabStrip) *widget;
        if (strip is null) return false;
        strip.setItems(tabs);
        _assignedTabs[id] = true;
        return true;
    }

    /**
     * Update portable chrome state without exposing Aurora widget classes to
     * the control protocol. Empty strings and -1 mean "leave unchanged".
     */
    bool setChrome(string id, string styleName = "", string iconName = "",
        int active = -1, string textColor = "", int fontSize = -1)
    {
        auto widget = id in _widgets;
        if (widget is null) return false;
        bool changed;
        auto chrome = cast(ChromeButton) *widget;
        auto button = cast(Button) *widget;
        if (chrome !is null && styleName.length > 0)
        {
            chrome.setChromeStyle(parseChromeStyle(styleName,
                ChromeStyle.standard));
            changed = true;
        }
        if (button !is null && iconName.length > 0)
        {
            const icon = iconForName(iconName);
            if (chrome !is null)
                chrome.setChromeIcon(icon);
            else
                button.setIcon(icon);
            changed = true;
        }
        if (chrome !is null && active >= 0)
        {
            chrome.setActive(active != 0);
            changed = true;
        }
        if (textColor.length > 0)
        {
            const color = textColor[0] == '$'
                ? designToken(design, textColor, "textColor")
                : parseCanvasColor(textColor, "textColor");
            if (auto label = cast(Label) *widget)
            {
                label.setColor(color);
                changed = true;
            }
            else if (chrome !is null)
            {
                chrome.setTextColor(color);
                changed = true;
            }
        }
        if (fontSize > 0)
        {
            if (auto label = cast(Label) *widget)
            {
                label.setPixelSize(fontSize);
                changed = true;
            }
            else if (chrome !is null)
            {
                chrome.setPixelSize(fontSize);
                changed = true;
            }
        }
        if (changed)
            _assignedChrome[id] = true;
        return changed;
    }

    bool injectPointer(string id, string kind, int x, int y,
        MouseButton button, uint modifiers, int wheelX = 0, int wheelY = 0)
    {
        auto widget = id in _widgets;
        if (widget is null) return false;
        if (auto canvas = cast(CanvasWidget) *widget)
        {
            canvas.injectPointer(kind, x, y, button, modifiers, wheelX, wheelY);
            return true;
        }
        if (auto surface = cast(SurfaceWidget) *widget)
        {
            surface.injectPointer(kind, x, y, button, modifiers, wheelX, wheelY);
            return true;
        }
        return false;
    }

    /**
     * Replace a menu node's portable popup items. Applications use this to
     * reflect live checked state without recreating the scene.
     */
    int setMenuItems(string id, JSONValue items)
    {
        auto widget = id in _widgets;
        if (widget is null) return -1;
        auto menu = cast(HostMenuButton) *widget;
        if (menu is null) return -1;
        auto specs = parseMenuItems(items, id ~ ".items");
        menu.setItems(buildMenuItems(specs, this, id));
        _runtimeMenuItems[id] = copyMenuItems(specs);
        _assignedMenu[id] = true;
        return cast(int) menu.itemCount();
    }

    bool injectKey(string id, string kind, Key key, uint modifiers)
    {
        auto widget = id in _widgets;
        if (widget is null) return false;
        if (auto canvas = cast(CanvasWidget) *widget)
        {
            canvas.injectKey(kind, key, modifiers);
            return true;
        }
        if (auto surface = cast(SurfaceWidget) *widget)
        {
            surface.injectKey(kind, key, modifiers);
            return true;
        }
        if (auto editor = cast(HostTextEditor) *widget)
        {
            Event event;
            event.type = kind == "down" ? EventType.keyDown : EventType.keyUp;
            event.key = key;
            event.modifiers = modifiers;
            if (kind == "down")
                return editor.onKeyDown(event);
            editor.onKeyUp(event);
            return true;
        }
        if (auto editor = cast(TextEditor) *widget)
        {
            Event event;
            event.type = kind == "down" ? EventType.keyDown : EventType.keyUp;
            event.key = key;
            event.modifiers = modifiers;
            if (kind == "down")
                return editor.onKeyDown(event);
            editor.onKeyUp(event);
            return true;
        }
        if (auto target = *widget)
        {
            Event event;
            event.type = kind == "down" ? EventType.keyDown : EventType.keyUp;
            event.key = key;
            event.modifiers = modifiers;
            if (kind == "down")
                return target.onKeyDown(event);
            return target.onKeyUp(event);
        }
        return false;
    }

    bool surfaceInfo(string id, out SurfaceInfo info)
    {
        auto widget = id in _widgets;
        if (widget is null) return false;
        auto surface = cast(SurfaceWidget) *widget;
        if (surface is null) return false;
        info = surface.info();
        return true;
    }

    void refreshSurfaces()
    {
        foreach (surface; _surfaces)
            surface.refresh(0.0);
    }

    NodeInfo[] tree()
    {
        NodeInfo[] result;
        foreach (id; _order)
        {
            string text = _texts[id];
            if (id in _quiet)
                text = "<dev source>";
            else if (auto editor = cast(HostTextEditor) _widgets[id])
                text = editor.textUtf8();
            else if (auto editor = cast(TextEditor) _widgets[id])
                text = editor.textUtf8();
            else if (auto label = cast(Label) _widgets[id])
                text = toUTF8(label.text());
            else if (auto button = cast(Button) _widgets[id])
                text = toUTF8(button.text());
            result ~= NodeInfo(id, _types[id], text);
        }
        return result;
    }

    size_t length() const
    {
        return _order.length;
    }
}

struct Scene
{
    int schemaVersion;
    string assetBase;
    SceneWindow window;
    SceneThemeOverrides themeOverrides;
    SceneDesign design;
    SceneNode root;
}

private bool hasField(JSONValue object, string key)
{
    return (key in object.object) !is null;
}

private bool isCommonNodeField(string name)
{
    switch (name)
    {
        case "id":
        case "type":
        case "tooltip":
        case "width":
        case "height":
        case "flex":
        case "padding":
        case "background":
        case "border":
        case "radius":
        case "style":
        case "preset":
        case "icon":
        case "active":
        case "fontSize":
        case "textColor":
        case "align":
        case "allowTextClip":
            return true;
        default:
            return false;
    }
}

private bool isNodeSpecificField(string type, string name)
{
    switch (type)
    {
        case "column":
        case "row":
            return name == "children" || name == "spacing";
        case "label":
            return name == "text" || name == "scale";
        case "button":
            return name == "text" || name == "action";
        case "menu":
            return name == "text" || name == "items" || name == "commandLine";
        case "tabs":
            return name == "items";
        case "separator":
            return name == "orientation";
        case "textArea":
            return name == "text" || name == "events" || name == "menu" ||
                name == "lineNumbers" || name == "highlightCurrentLine" ||
                name == "readOnly" || name == "submitAction" ||
                name == "placeholder";
        case "textField":
            return name == "text" || name == "events" || name == "menu" ||
                name == "submitAction" || name == "placeholder";
        case "titleBar":
            return name == "text";
        case "component":
            return name == "component" || name == "props";
        case "canvas":
            return name == "events" || name == "tickHz" ||
                name == "commands";
        case "image":
            return name == "src";
        case "surface":
            return name == "path" || name == "events" ||
                name == "staleMs" || name == "fit";
        case "spacer":
            return false;
        default:
            return false;
    }
}

private bool isSceneField(string name)
{
    switch (name)
    {
        case "schemaVersion":
        case "window":
        case "themeOverrides":
        case "design":
        case "root":
            return true;
        default:
            return false;
    }
}

private bool isWindowField(string name)
{
    switch (name)
    {
        case "title":
        case "width":
        case "height":
        case "minWidth":
        case "minHeight":
        case "theme":
        case "decorated":
        case "alwaysOnTop":
        case "icon":
            return true;
        default:
            return false;
    }
}

private bool isMenuItemField(string name)
{
    switch (name)
    {
        case "label":
        case "shortcut":
        case "action":
        case "icon":
        case "separator":
        case "enabled":
        case "checked":
        case "children":
            return true;
        default:
            return false;
    }
}

private bool isTabItemField(string name)
{
    switch (name)
    {
        case "label":
        case "action":
        case "active":
        case "dirty":
            return true;
        default:
            return false;
    }
}

private bool isCanvasCommandField(string name)
{
    switch (name)
    {
        case "op":
        case "x":
        case "y":
        case "x2":
        case "y2":
        case "x3":
        case "y3":
        case "width":
        case "height":
        case "radius":
        case "thickness":
        case "scale":
        case "text":
        case "src":
        case "color":
            return true;
        default:
            return false;
    }
}

private void requireNoChildren(JSONValue object, string label)
{
    enforce(!hasField(object, "children"), label ~ " does not accept children");
}

private string readString(JSONValue object, string key, string fallback,
    string label)
{
    auto found = key in object.object;
    if (found is null) return fallback;
    enforce((*found).type == JSONType.string,
        format("%s.%s must be a string", label, key));
    return (*found).str;
}

private int readInt(JSONValue object, string key, int fallback, string label)
{
    auto found = key in object.object;
    if (found is null) return fallback;
    enforce((*found).type == JSONType.integer,
        format("%s.%s must be an integer", label, key));
    const value = (*found).integer;
    enforce(value >= int.min && value <= int.max,
        format("%s.%s is out of range", label, key));
    return cast(int) value;
}

private int readRange(JSONValue object, string key, int fallback, int minimum,
    int maximum, string label)
{
    const value = readInt(object, key, fallback, label);
    enforce(value >= minimum && value <= maximum,
        format("%s.%s must be between %d and %d", label, key, minimum, maximum));
    return value;
}

private string resolveAssetPath(string assetBase, string path)
{
    return isAbsolute(path) ? path : buildPath(assetBase, path);
}

private string[] parseEvents(JSONValue value, string label)
{
    enforce(value.type == JSONType.array, label ~ " must be an array");
    string[] events;
    foreach (index, event; value.array)
    {
        enforce(event.type == JSONType.string,
            format("%s[%d] must be a string", label, index));
        const name = event.str;
        enforce(name == "pointer" || name == "key" || name == "tick",
            format("%s[%d] has unknown event '%s'", label, index, name));
        if (!events.canFind(name))
            events ~= name;
    }
    return events;
}

private string[] parseEditorEvents(JSONValue value, string label)
{
    enforce(value.type == JSONType.array, label ~ " must be an array");
    string[] events;
    foreach (index, event; value.array)
    {
        enforce(event.type == JSONType.string,
            format("%s[%d] must be a string", label, index));
        const name = event.str;
        enforce(name == "change" || name == "cursor",
            format("%s[%d] has unknown editor event '%s'", label, index, name));
        if (!events.canFind(name))
            events ~= name;
    }
    return events;
}

private bool readBool(JSONValue object, string key, bool fallback, string label)
{
    auto found = key in object.object;
    if (found is null) return fallback;
    enforce((*found).type == JSONType.true_ || (*found).type == JSONType.false_,
        format("%s.%s must be a boolean", label, key));
    return (*found).boolean;
}

private MenuItemSpec[] parseMenuItems(JSONValue value, string label, int depth = 0)
{
    enforce(depth <= 4, label ~ " exceeds max menu depth 4");
    enforce(value.type == JSONType.array, label ~ " must be an array");
    enforce(value.array.length <= 64,
        format("%s exceeds max menu item count 64", label));
    MenuItemSpec[] items;
    foreach (index, item; value.array)
    {
        const itemLabel = format("%s[%d]", label, index);
        enforce(item.type == JSONType.object, itemLabel ~ " must be an object");
        MenuItemSpec spec;
        spec.label = readString(item, "label", "", itemLabel);
        spec.shortcut = readString(item, "shortcut", "", itemLabel);
        spec.action = readString(item, "action", "", itemLabel);
        spec.icon = readString(item, "icon", "", itemLabel);
        spec.separator = readBool(item, "separator", false, itemLabel);
        spec.enabled = readBool(item, "enabled", true, itemLabel);
        spec.checked = readBool(item, "checked", false, itemLabel);
        foreach (name, ignored; item.object)
            enforce(isMenuItemField(name),
                format("%s has unknown field '%s'", itemLabel, name));
        if (spec.separator)
            enforce(spec.label.length == 0 && spec.action.length == 0,
                itemLabel ~ ": a separator cannot have a label or action");
        else
            enforce(spec.label.length > 0, itemLabel ~ ".label is required");
        if (auto children = "children" in item.object)
            spec.children = parseMenuItems(*children, itemLabel ~ ".children",
                depth + 1);
        items ~= spec;
    }
    return items;
}

TabItem[] parseTabItems(JSONValue value, string label)
{
    enforce(value.type == JSONType.array, label ~ " must be an array");
    enforce(value.array.length <= 64,
        format("%s exceeds max tab count 64", label));
    TabItem[] items;
    foreach (index, item; value.array)
    {
        const itemLabel = format("%s[%d]", label, index);
        enforce(item.type == JSONType.object, itemLabel ~ " must be an object");
        TabItem tab;
        tab.label = readString(item, "label", "", itemLabel);
        enforce(tab.label.length > 0, itemLabel ~ ".label is required");
        tab.action = readString(item, "action", "", itemLabel);
        tab.active = readBool(item, "active", false, itemLabel);
        tab.dirty = readBool(item, "dirty", false, itemLabel);
        foreach (name, ignored; item.object)
            enforce(isTabItemField(name),
                format("%s has unknown field '%s'", itemLabel, name));
        items ~= tab;
    }
    return items;
}

private bool isThemeColor(string name)
{
    switch (name)
    {
        case "windowBackground":
        case "panelBackground":
        case "panelElevated":
        case "text":
        case "textMuted":
        case "border":
        case "focusBorder":
        case "focusRing":
        case "accent":
        case "accentHover":
        case "accentPressed":
        case "selection":
        case "selectionText":
        case "fieldBackground":
        case "buttonBackground":
        case "buttonHover":
        case "buttonPressed":
        case "disabled":
        case "danger":
        case "taskbar":
        case "taskbarHover":
        case "shadow":
            return true;
        default:
            return false;
    }
}

private void parseThemeOverrides(JSONValue value, string label,
    ref SceneThemeOverrides overrides)
{
    enforce(value.type == JSONType.object, label ~ " must be an object");
    foreach (name, item; value.object)
    {
        const itemLabel = label ~ "." ~ name;
        if (name == "cornerRadius")
        {
            overrides.cornerRadius = readRange(value, name, -1, 0, 64,
                label);
            continue;
        }
        if (name == "borderWidth")
        {
            overrides.borderWidth = readRange(value, name, -1, 0, 8, label);
            continue;
        }
        if (name == "focusBorderWidth")
        {
            overrides.focusBorderWidth = readRange(value, name, -1, 0, 8, label);
            continue;
        }
        if (name == "focusRingWidth")
        {
            overrides.focusRingWidth = readRange(value, name, -1, 0, 8, label);
            continue;
        }
        if (name == "controlHeight")
        {
            overrides.controlHeight = readRange(value, name, -1, 18, 120,
                label);
            continue;
        }
        if (name == "fontScale")
        {
            overrides.fontScale = readRange(value, name, -1, 1, 8, label);
            continue;
        }
        if (name == "spacing")
        {
            overrides.spacing = readRange(value, name, -1, 0, 64, label);
            continue;
        }
        enforce(isThemeColor(name),
            format("%s has unknown theme field '%s'", label, name));
        enforce(item.type == JSONType.string,
            itemLabel ~ " must be a color string");
        overrides.colors[name] = parseCanvasColor(item.str, itemLabel);
    }
}

private CanvasCommand parseCanvasCommand(JSONValue value, int index,
    string label, string assetBase)
{
    enforce(value.type == JSONType.object, label ~ " must be an object");
    CanvasCommand command;
    foreach (name, ignored; value.object)
        enforce(isCanvasCommandField(name),
            format("%s has unknown field '%s'", label, name));
    command.op = readString(value, "op", "", label);
    enforce(command.op == "rect" || command.op == "roundedRect" ||
        command.op == "line" || command.op == "triangle" ||
        command.op == "circle" ||
        command.op == "ring" || command.op == "text" ||
        command.op == "image",
        format("%s.op is unknown: '%s'", label, command.op));
    command.x = readRange(value, "x", 0, -100000, 100000, label);
    command.y = readRange(value, "y", 0, -100000, 100000, label);
    command.x2 = readRange(value, "x2", 0, -100000, 100000, label);
    command.y2 = readRange(value, "y2", 0, -100000, 100000, label);
    command.x3 = readRange(value, "x3", 0, -100000, 100000, label);
    command.y3 = readRange(value, "y3", 0, -100000, 100000, label);
    command.width = readRange(value, "width", 0, 0, 100000, label);
    command.height = readRange(value, "height", 0, 0, 100000, label);
    command.radius = readRange(value, "radius", 0, 0, 100000, label);
    command.thickness = readRange(value, "thickness", 1, 1, 64, label);
    command.scale = readRange(value, "scale", 2, 1, 8, label);
    command.text = readString(value, "text", "", label);
    if (command.op == "image")
    {
        command.src = readString(value, "src", "", label);
        enforce(command.src.length > 0, label ~ ".src is required for image");
        command.image = loadImage(resolveAssetPath(assetBase, command.src));
        enforce(command.image.width() > 0 && command.image.height() > 0,
            label ~ " image has no pixels");
        enforce(cast(ulong) command.image.width() * command.image.height() <=
            MaxSurfacePixels,
            format("%s image exceeds max pixel count %d", label,
                MaxSurfacePixels));
        if (command.width == 0)
            command.width = command.image.width();
        if (command.height == 0)
            command.height = command.image.height();
        command.color = Color(255, 255, 255, 255);
    }
    else
        command.color = parseCanvasColor(
            readString(value, "color", "", label), label ~ ".color");
    return command;
}

CanvasCommand[] parseCanvasCommands(JSONValue value, string label,
    string assetBase = "")
{
    enforce(value.type == JSONType.array,
        label ~ " must be an array");
    enforce(value.array.length <= MaxCanvasCommands,
        format("%s exceeds max canvas command count %d", label,
            MaxCanvasCommands));
    CanvasCommand[] commands;
    foreach (index, command; value.array)
        commands ~= parseCanvasCommand(command, cast(int) index,
            format("%s[%d]", label, index), assetBase);
    return commands;
}

private CanvasSpec parseCanvas(JSONValue value, string label, string assetBase)
{
    CanvasSpec canvas;
    canvas.width = readRange(value, "width", 0, 0, 10000, label);
    canvas.height = readRange(value, "height", 0, 0, 10000, label);
    canvas.flex = readRange(value, "flex", 0, 0, 1000, label);
    if (auto background = "background" in value.object)
    {
        enforce((*background).type == JSONType.string,
            label ~ ".background must be a string");
        canvas.hasBackground = true;
        canvas.background = parseCanvasColor(
            (*background).str, label ~ ".background");
    }
    if (auto events = "events" in value.object)
        canvas.events = parseEvents(*events, label ~ ".events");
    canvas.tickHz = readRange(value, "tickHz", 0, 0, 240, label);
    if (auto commands = "commands" in value.object)
        canvas.commands = parseCanvasCommands(*commands,
            label ~ ".commands", assetBase);
    if (canvas.events.canFind("tick") && canvas.tickHz == 0)
        enforce(false,
            label ~ ".tickHz must be set when events includes 'tick'");
    if (canvas.tickHz > 0 && !canvas.events.canFind("tick"))
        enforce(false,
            label ~ ".events must include 'tick' when tickHz is set");
    return canvas;
}

private void parseBackground(JSONValue value, string label, ref bool hasBackground,
    ref Color background)
{
    if (auto found = "background" in value.object)
    {
        enforce((*found).type == JSONType.string,
            label ~ ".background must be a string");
        hasBackground = true;
        background = parseCanvasColor((*found).str, label ~ ".background");
    }
}

private void parseImageNode(JSONValue value, string label, string assetBase,
    ref SceneNode node)
{
    node.src = readString(value, "src", "", label);
    enforce(node.src.length > 0, label ~ ".src is required for image");
    node.image = loadImage(resolveAssetPath(assetBase, node.src));
    const sourceWidth = node.image.width();
    const sourceHeight = node.image.height();
    enforce(sourceWidth > 0 && sourceHeight > 0,
        label ~ " image has no pixels");
    enforce(cast(ulong) sourceWidth * sourceHeight <= MaxSurfacePixels,
        format("%s image exceeds max pixel count %d", label,
            MaxSurfacePixels));
    node.width = readRange(value, "width", sourceWidth, 1, 10000, label);
    node.height = readRange(value, "height", sourceHeight, 1, 10000, label);
    node.flex = readRange(value, "flex", 0, 0, 1000, label);
    parseBackground(value, label, node.hasBackground, node.background);
}

private SurfaceSpec parseSurface(JSONValue value, string label,
    string assetBase)
{
    SurfaceSpec surface;
    const path = readString(value, "path", "", label);
    enforce(path.length > 0, label ~ ".path is required for surface");
    surface.path = resolveAssetPath(assetBase, path);
    surface.width = readRange(value, "width", 320, 1, 10000, label);
    surface.height = readRange(value, "height", 240, 1, 10000, label);
    enforce(cast(ulong) surface.width * surface.height <= MaxSurfacePixels,
        format("%s surface exceeds max pixel count %d", label,
            MaxSurfacePixels));
    surface.flex = readRange(value, "flex", 0, 0, 1000, label);
    surface.fit = readString(value, "fit", "stretch", label);
    enforce(surface.fit == "stretch" || surface.fit == "contain",
        format("%s.fit must be 'stretch' or 'contain'", label));
    surface.staleMs = cast(uint) readRange(value, "staleMs", 500, 50,
        3600000, label);
    parseBackground(value, label, surface.hasBackground, surface.background);
    if (auto events = "events" in value.object)
        surface.events = parseEvents(*events, label ~ ".events");
    return surface;
}

private SceneNode[] parseChildren(JSONValue object, ref int count, int depth,
    string label, string parentId, string assetBase)
{
    auto found = "children" in object.object;
    if (found is null) return [];
    enforce((*found).type == JSONType.array,
        label ~ ".children must be an array");
    SceneNode[] children;
    foreach (index, child; (*found).array)
        children ~= parseNode(child, count, depth + 1,
            format("%s.children[%d]", label, index),
            format("%s.%d", parentId, index), assetBase);
    return children;
}

private SceneNode parseNode(JSONValue value, ref int count, int depth,
    string label, string fallbackId, string assetBase)
{
    enforce(depth <= MaxSceneDepth,
        format("%s exceeds max scene depth %d", label, MaxSceneDepth));
    enforce(value.type == JSONType.object, label ~ " must be an object");
    ++count;
    enforce(count <= MaxSceneNodes,
        format("scene exceeds max node count %d", MaxSceneNodes));

    SceneNode node;
    node.id = readString(value, "id", fallbackId, label);
    enforce(node.id.length > 0, label ~ ".id must not be empty");
    node.type = readString(value, "type", "", label);
    enforce(node.type.length > 0, label ~ ".type is required");
    enforce(NodeTypes.canFind(node.type),
        format("%s has unknown node type '%s'", label, node.type));
    foreach (name, ignored; value.object)
        enforce(isCommonNodeField(name) ||
            isNodeSpecificField(node.type, name),
            format("%s has unknown field '%s'", label, name));
    node.tooltip = readString(value, "tooltip", "", label);
    enforce(node.tooltip.length <= 240,
        label ~ ".tooltip must not exceed 240 characters");

    switch (node.type)
    {
        case "column":
        case "row":
            node.spacing = readInt(value, "spacing", 8, label);
            node.hasSpacing = hasField(value, "spacing");
            enforce(node.spacing >= 0 && node.spacing <= 64,
                format("%s.spacing must be between 0 and 64", label));
            node.children = parseChildren(value, count, depth, label, node.id,
                assetBase);
            break;
        case "label":
            requireNoChildren(value, label);
            node.text = readString(value, "text", "", label);
            node.scale = readInt(value, "scale", 2, label);
            node.hasScale = hasField(value, "scale");
            enforce(node.scale >= 1 && node.scale <= 8,
                format("%s.scale must be between 1 and 8", label));
            break;
        case "button":
            requireNoChildren(value, label);
            node.text = readString(value, "text", "", label);
            node.action = readString(value, "action", "", label);
            break;
        case "textArea":
            requireNoChildren(value, label);
            node.text = readString(value, "text", "", label);
            node.submitAction = readString(value, "submitAction", "", label);
            node.placeholder = readString(value, "placeholder", "", label);
            node.lineNumbers = readBool(value, "lineNumbers", false, label);
            node.highlightCurrentLine = readBool(value,
                "highlightCurrentLine", false, label);
            node.readOnly = readBool(value, "readOnly", false, label);
            if (auto events = "events" in value.object)
                node.events = parseEditorEvents(*events, label ~ ".events");
            if (auto menu = "menu" in value.object)
                node.menuItems = parseMenuItems(*menu, label ~ ".menu");
            break;
        case "textField":
            requireNoChildren(value, label);
            node.text = readString(value, "text", "", label);
            node.submitAction = readString(value, "submitAction", "", label);
            node.placeholder = readString(value, "placeholder", "", label);
            if (auto events = "events" in value.object)
                node.events = parseEditorEvents(*events, label ~ ".events");
            if (auto menu = "menu" in value.object)
                node.menuItems = parseMenuItems(*menu, label ~ ".menu");
            break;
        case "titleBar":
            requireNoChildren(value, label);
            node.text = readString(value, "text", "", label);
            enforce(node.text.length > 0, label ~ ".text is required");
            break;
        case "component":
            requireNoChildren(value, label);
            node.component = readString(value, "component", "", label);
            enforce(node.component.length > 0,
                label ~ ".component is required");
            if (auto props = "props" in value.object)
            {
                enforce((*props).type == JSONType.object,
                    label ~ ".props must be an object");
                node.props = *props;
            }
            break;
        case "menu":
            requireNoChildren(value, label);
            node.text = readString(value, "text", "", label);
            enforce(node.text.length > 0, label ~ ".text is required");
            node.commandLine = readBool(value, "commandLine", false, label);
            if (auto items = "items" in value.object)
                node.menuItems = parseMenuItems(*items, label ~ ".items");
            break;
        case "tabs":
            requireNoChildren(value, label);
            if (auto items = "items" in value.object)
                node.tabItems = parseTabItems(*items, label ~ ".items");
            break;
        case "separator":
            requireNoChildren(value, label);
            node.orientation = readString(value, "orientation",
                "horizontal", label);
            enforce(node.orientation == "horizontal" ||
                node.orientation == "vertical",
                label ~ ".orientation must be horizontal or vertical");
            break;
        case "canvas":
            requireNoChildren(value, label);
            node.canvas = parseCanvas(value, label, assetBase);
            break;
        case "image":
            requireNoChildren(value, label);
            parseImageNode(value, label, assetBase, node);
            break;
        case "surface":
            requireNoChildren(value, label);
            node.surface = parseSurface(value, label, assetBase);
            break;
        case "spacer":
            requireNoChildren(value, label);
            break;
        default:
            enforce(false, "unsupported node type: " ~ node.type);
    }

    if (auto width = "width" in value.object)
    {
        node.width = readRange(value, "width", 0, 0, 10000, label);
        node.hasWidth = true;
    }
    if (auto height = "height" in value.object)
    {
        node.height = readRange(value, "height", 0, 0, 10000, label);
        node.hasHeight = true;
    }
    if (auto flex = "flex" in value.object)
    {
        node.flex = readRange(value, "flex", 0, 0, 1000, label);
        node.hasFlex = true;
    }
    if (auto padding = "padding" in value.object)
    {
        node.padding = readRange(value, "padding", 0, 0, 64, label);
        node.hasPadding = true;
    }
    if (auto background = "background" in value.object)
    {
        enforce((*background).type == JSONType.string,
            label ~ ".background must be a color string or $token");
        node.hasBackground = true;
        const text = (*background).str;
        if (text.length > 0 && text[0] == '$')
            node.backgroundToken = text;
        else
            node.background = parseCanvasColor(text, label ~ ".background");
    }
    if (auto border = "border" in value.object)
    {
        enforce((*border).type == JSONType.string,
            label ~ ".border must be a color string or $token");
        node.hasBorder = true;
        const text = (*border).str;
        if (text.length > 0 && text[0] == '$')
            node.borderToken = text;
        else
            node.border = parseCanvasColor(text, label ~ ".border");
    }
    if (auto radius = "radius" in value.object)
    {
        node.radius = readRange(value, "radius", 0, 0, 64, label);
        node.hasRadius = true;
    }
    if (auto style = "style" in value.object)
        node.style = readString(value, "style", "", label);
    if (auto preset = "preset" in value.object)
        node.preset = readString(value, "preset", "", label);
    if (auto icon = "icon" in value.object)
        node.icon = readString(value, "icon", "", label);
    if (auto active = "active" in value.object)
        node.active = readBool(value, "active", false, label);
    if (auto allowClip = "allowTextClip" in value.object)
        node.allowTextClip = readBool(value, "allowTextClip", false, label);
    if (auto fontSize = "fontSize" in value.object)
    {
        node.fontSize = readRange(value, "fontSize", 0, 8, 96, label);
        node.hasFontSize = true;
    }
    if (auto textColor = "textColor" in value.object)
    {
        enforce((*textColor).type == JSONType.string,
            label ~ ".textColor must be a color string or $token");
        node.hasTextColor = true;
        const text = (*textColor).str;
        if (text.length > 0 && text[0] == '$')
            node.textColorToken = text;
        else
            node.textColor = parseCanvasColor(text, label ~ ".textColor");
    }
    if (auto alignValue = "align" in value.object)
    {
        node.hasAlign = true;
        node.textAlign = readString(value, "align", "left", label);
        enforce(node.textAlign == "left" || node.textAlign == "center" ||
            node.textAlign == "right",
            label ~ ".align must be left, center, or right");
    }
    if (!node.hasPadding)
        node.padding = node.type == "column" ? 12 : 0;
    return node;
}

Scene loadScene(string path)
{
    const JSONValue document = parseJSON(readText(path));
    enforce(document.type == JSONType.object, "scene root must be an object");
    foreach (name, ignored; document.object)
        enforce(isSceneField(name),
            format("scene has unknown field '%s'", name));

    Scene scene;
    scene.schemaVersion = readInt(document, "schemaVersion", -1, "scene");
    enforce(scene.schemaVersion == SchemaVersion,
        format("unsupported schemaVersion %d (expected %d)",
            scene.schemaVersion, SchemaVersion));
    scene.assetBase = dirName(absolutePath(path));

    auto windowValue = "window" in document.object;
    if (windowValue !is null)
    {
        enforce((*windowValue).type == JSONType.object,
            "scene.window must be an object");
        auto window = *windowValue;
        foreach (name, ignored; window.object)
            enforce(isWindowField(name),
                format("scene.window has unknown field '%s'", name));
        scene.window.title = readString(window, "title",
            "Aurora Host", "scene.window");
        scene.window.width = readInt(window, "width", 760, "scene.window");
        scene.window.height = readInt(window, "height", 520, "scene.window");
        scene.window.minWidth = readRange(window, "minWidth", 0, 0, 10000,
            "scene.window");
        scene.window.minHeight = readRange(window, "minHeight", 0, 0, 10000,
            "scene.window");
        scene.window.theme = readString(window, "theme", "light", "scene.window");
        scene.window.decorated = readBool(window, "decorated", true,
            "scene.window");
        scene.window.alwaysOnTop = readBool(window, "alwaysOnTop", false, "scene.window");
        if (auto icon = "icon" in window.object)
        {
            enforce((*icon).type == JSONType.string,
                "scene.window.icon must be a base64 string");
            scene.window.iconData = decodeSceneIcon((*icon).str);
            try
                scene.window.iconImage = decodeIcoImage(
                    scene.window.iconData, "scene.window.icon");
            catch (Exception error)
                throw new Exception(
                    "scene.window.icon is not a valid ICO: " ~ error.msg);
        }
        enforce(scene.window.width >= 200 && scene.window.width <= 10000,
            "scene.window.width must be between 200 and 10000");
        enforce(scene.window.height >= 200 && scene.window.height <= 10000,
            "scene.window.height must be between 200 and 10000");
        enforce(scene.window.theme == "light" || scene.window.theme == "dark",
            "scene.window.theme must be 'light' or 'dark'");
    }
    if (auto themeOverrides = "themeOverrides" in document.object)
        parseThemeOverrides(*themeOverrides, "scene.themeOverrides",
            scene.themeOverrides);

    auto palette = themeWithOverrides(scene);
    scene.design = baseSceneDesign(palette);
    if (auto design = "design" in document.object)
        scene.design = parseSceneDesign(*design, "scene.design", palette);

    auto rootValue = "root" in document.object;
    enforce(rootValue !is null, "scene is missing field 'root'");
    int count;
    scene.root = parseNode(*rootValue, count, 0, "scene.root", "root",
        scene.assetBase);
    applySceneDesign(scene);
    bool[string] ids;
    validateUniqueIds(scene.root, ids);
    return scene;
}

private void validateUniqueIds(const SceneNode node, ref bool[string] seen)
{
    enforce((node.id in seen) is null, "duplicate node id: " ~ node.id);
    seen[node.id] = true;
    foreach (child; node.children)
        validateUniqueIds(child, seen);
}

string describeScene(const Scene scene)
{
    return format("%s %dx%d theme=%s root=%s",
        scene.window.title, scene.window.width, scene.window.height,
        scene.window.theme, scene.root.type);
}

private void emitEditorEvent(T)(T editor, string node, string kind,
    NodeRegistry registry)
{
    if (registry.onEvent is null)
        return;
    HostEvent event;
    event.node = node;
    event.name = "editor";
    event.kind = kind;
    event.cursor = editor.cursorIndex();
    event.anchor = editor.selectionAnchor();
    event.length = editor.textView.length;
    event.line = editor.cursorLine();
    event.column = editor.cursorColumn();
    try
        registry.onEvent(event);
    catch (Throwable error)
        reportCallback("editor event", error);
}

private void wireEditorEvents(T)(T editor, const SceneNode node,
    NodeRegistry registry)
{
    editor.onChanged = null;
    editor.onCursorMoved = null;
    if (node.events.canFind("change"))
        editor.onChanged = delegate()
        {
            emitEditorEvent(editor, node.id, "change", registry);
        };
    if (node.events.canFind("cursor"))
        editor.onCursorMoved = delegate()
        {
            emitEditorEvent(editor, node.id, "cursor", registry);
        };
}

Theme themeFor(string name)
{
    return name == "dark" ? Theme.dark() : Theme.light();
}

private Theme themeWithOverrides(const Scene scene)
{
    auto palette = themeFor(scene.window.theme);
    const overrides = scene.themeOverrides;
    if (overrides.cornerRadius >= 0)
        palette.cornerRadius = overrides.cornerRadius;
    if (overrides.borderWidth >= 0)
        palette.borderWidth = overrides.borderWidth;
    if (overrides.focusBorderWidth >= 0)
        palette.focusBorderWidth = overrides.focusBorderWidth;
    if (overrides.focusRingWidth >= 0)
        palette.focusRingWidth = overrides.focusRingWidth;
    if (overrides.controlHeight >= 0)
        palette.controlHeight = overrides.controlHeight;
    if (overrides.fontScale >= 0)
        palette.fontScale = overrides.fontScale;
    if (overrides.spacing >= 0)
        palette.spacing = overrides.spacing;
    if (auto value = "windowBackground" in overrides.colors)
        palette.windowBackground = *value;
    if (auto value = "panelBackground" in overrides.colors)
        palette.panelBackground = *value;
    if (auto value = "panelElevated" in overrides.colors)
        palette.panelElevated = *value;
    if (auto value = "text" in overrides.colors)
        palette.text = *value;
    if (auto value = "textMuted" in overrides.colors)
        palette.textMuted = *value;
    if (auto value = "border" in overrides.colors)
        palette.border = *value;
    if (auto value = "focusBorder" in overrides.colors)
        palette.focusBorder = *value;
    if (auto value = "focusRing" in overrides.colors)
        palette.focusRing = *value;
    if (auto value = "accent" in overrides.colors)
        palette.accent = *value;
    if (auto value = "accentHover" in overrides.colors)
        palette.accentHover = *value;
    if (auto value = "accentPressed" in overrides.colors)
        palette.accentPressed = *value;
    if (auto value = "selection" in overrides.colors)
        palette.selection = *value;
    if (auto value = "selectionText" in overrides.colors)
        palette.selectionText = *value;
    if (auto value = "fieldBackground" in overrides.colors)
        palette.fieldBackground = *value;
    if (auto value = "buttonBackground" in overrides.colors)
        palette.buttonBackground = *value;
    if (auto value = "buttonHover" in overrides.colors)
        palette.buttonHover = *value;
    if (auto value = "buttonPressed" in overrides.colors)
        palette.buttonPressed = *value;
    if (auto value = "disabled" in overrides.colors)
        palette.disabled = *value;
    if (auto value = "danger" in overrides.colors)
        palette.danger = *value;
    if (auto value = "taskbar" in overrides.colors)
        palette.taskbar = *value;
    if (auto value = "taskbarHover" in overrides.colors)
        palette.taskbarHover = *value;
    if (auto value = "shadow" in overrides.colors)
        palette.shadow = *value;
    return palette;
}

private void applyHints(Widget widget, const SceneNode node)
{
    if (node.width > 0)
        widget.layoutHints().preferredWidth = node.width;
    if (node.height > 0)
        widget.layoutHints().preferredHeight = node.height;
    if (node.flex > 0)
        widget.layoutHints().flex = cast(double) node.flex;
}

private void applyPanelChrome(Widget widget, const SceneNode node)
{
    auto panel = cast(Panel) widget;
    if (panel is null) return;
    if (node.hasBackground)
        panel.setBackground(node.background);
    if (node.hasBorder)
        panel.setBorder(node.border, node.radius);
}

private void applyDesignStyle(ref SceneNode node, const DesignStyle style)
{
    if (!node.hasBackground && style.hasBackground)
    {
        node.background = style.background;
        node.hasBackground = true;
    }
    if (!node.hasBorder && style.hasBorder)
    {
        node.border = style.border;
        node.hasBorder = true;
    }
    if (!node.hasTextColor && style.hasTextColor)
    {
        node.textColor = style.textColor;
        node.hasTextColor = true;
    }
    if (!node.hasRadius && style.hasRadius)
    {
        node.radius = style.radius;
        node.hasRadius = true;
    }
    if (!node.hasPadding && style.hasPadding)
    {
        node.padding = style.padding;
        node.hasPadding = true;
    }
    if (!node.hasSpacing && style.hasSpacing)
    {
        node.spacing = style.spacing;
        node.hasSpacing = true;
    }
    if (!node.hasFontSize && style.hasFontSize)
    {
        node.fontSize = style.fontSize;
        node.hasFontSize = true;
    }
    if (!node.hasScale && style.hasScale)
    {
        node.scale = style.scale;
        node.hasScale = true;
    }
    if (!node.hasWidth && style.hasWidth)
    {
        node.width = style.width;
        node.hasWidth = true;
    }
    if (!node.hasHeight && style.hasHeight)
    {
        node.height = style.height;
        node.hasHeight = true;
    }
    if (!node.hasFlex && style.hasFlex)
    {
        node.flex = style.flex;
        node.hasFlex = true;
    }
    if (!node.hasAlign && style.hasAlign)
    {
        node.textAlign = style.alignment;
        node.hasAlign = true;
    }
}

private void applyDesignToNode(ref SceneNode node, const SceneDesign design)
{
    if (node.preset.length > 0)
    {
        auto style = node.preset in design.styles;
        enforce(style !is null,
            format("node '%s' references unknown style preset '%s'",
                node.id, node.preset));
        applyDesignStyle(node, *style);
    }
    if (node.backgroundToken.length > 0)
    {
        node.background = designToken(design, node.backgroundToken,
            format("node '%s' background", node.id));
        node.backgroundToken = null;
    }
    if (node.borderToken.length > 0)
    {
        node.border = designToken(design, node.borderToken,
            format("node '%s' border", node.id));
        node.borderToken = null;
    }
    if (node.textColorToken.length > 0)
    {
        node.textColor = designToken(design, node.textColorToken,
            format("node '%s' textColor", node.id));
        node.textColorToken = null;
    }
    foreach (ref child; node.children)
        applyDesignToNode(child, design);
}

private void applySceneDesign(ref Scene scene)
{
    applyDesignToNode(scene.root, scene.design);
}

private void delegate() menuAction(NodeRegistry registry, string nodeId,
    string action)
{
    return delegate()
    {
        registry.dispatchAction(nodeId, action);
    };
}

private ContextMenuItem[] buildMenuItems(const(MenuItemSpec)[] specs,
    NodeRegistry registry, string nodeId)
{
    ContextMenuItem[] items;
    foreach (spec; specs)
    {
        if (spec.separator)
        {
            items ~= ContextMenuItem.separatorItem();
            continue;
        }
        auto icon = iconForName(spec.icon);
        if (spec.children.length > 0)
        {
            auto childItems = buildMenuItems(spec.children, registry, nodeId);
            items ~= ContextMenuItem.submenuItem(toUTF8(spec.label), icon,
                childItems, spec.enabled);
            continue;
        }
        void delegate() action;
        if (spec.action.length > 0)
            action = menuAction(registry, nodeId, toUTF8(spec.action));
        auto item = ContextMenuItem.command(toUTF8(spec.label), icon, action,
            toUTF8(spec.shortcut), spec.enabled);
        item.checked = spec.checked;
        items ~= item;
    }
    return items;
}

private ContextMenuItem[] buildCommandItems(NodeRegistry registry, string selfId)
{
    ContextMenuItem[] controls;
    foreach (id; registry.order())
    {
        if (id == selfId)
            continue;
        auto widget = registry.widget(id);
        if (widget is null)
            continue;
        const action = registry.action(id);
        if (action.length > 0)
        {
            const label = "Trigger " ~ action ~ "  [" ~
                registry.type(id) ~ " " ~ id ~ "]";
            controls ~= ContextMenuItem.command(label, IconKind.none,
                delegate()
                {
                    registry.dispatchAction(id, action);
                }, "", true);
        }
        else if (widget.focusable() && widget.enabled() && widget.visible())
        {
            controls ~= ContextMenuItem.command(
                "Focus  [" ~ registry.type(id) ~ " " ~ id ~ "]",
                IconKind.none, delegate() { widget.requestFocus(); }, "", true);
        }
    }
    if (controls.length == 0)
    {
        controls ~= ContextMenuItem.command("No active controls",
            IconKind.none, null, "", false);
    }
    return controls;
}

Widget buildWidget(const SceneNode node, NodeRegistry registry)
{
    switch (node.type)
    {
        case "column":
        {
            auto column = new VBox(node.spacing, Insets(node.padding));
            applyPanelChrome(column, node);
            applyHints(column, node);
            registry.registerNode(node.id, node.type, column, node.text);
            foreach (child; node.children)
                column.add(buildWidget(child, registry));
            return column;
        }
        case "row":
        {
            auto row = new HBox(node.spacing, Insets(node.padding));
            if (node.height == 0)
                row.layoutHints().preferredHeight = 44;
            applyPanelChrome(row, node);
            applyHints(row, node);
            registry.registerNode(node.id, node.type, row, node.text);
            foreach (child; node.children)
                row.add(buildWidget(child, registry));
            return row;
        }
        case "label":
        {
            auto label = new Label(node.text);
            if (node.fontSize > 0)
                label.setPixelSize(node.fontSize);
            else
                label.setScale(node.scale);
            if (node.hasTextColor)
                label.setColor(node.textColor);
            if (node.textAlign == "center")
                label.setAlignment(HorizontalAlign.center);
            else if (node.textAlign == "right")
                label.setAlignment(HorizontalAlign.right);
            applyHints(label, node);
            registry.registerNode(node.id, node.type, label, node.text);
            return label;
        }
        case "button":
        {
            auto button = new ChromeButton(node.text, iconForName(node.icon),
                parseChromeStyle(node.style));
            if (node.fontSize > 0)
                button.setPixelSize(node.fontSize);
            if (node.active)
                button.setActive(true);
            if (node.hasTextColor)
                button.setTextColor(node.textColor);
            if (node.width == 0)
                button.layoutHints().preferredWidth = 96;
            if (node.height == 0)
                button.layoutHints().preferredHeight = 36;
            applyHints(button, node);
            registry.registerNode(node.id, node.type, button, node.text);
            if (node.action.length > 0)
            {
                registry.setAction(node.id, node.action);
                button.onClick = delegate()
                {
                    registry.dispatchAction(node.id, node.action);
                };
            }
            else
                button.onClick = delegate() { registry.notifyActivated(node.id); };
            return button;
        }
        case "menu":
        {
            auto button = new HostMenuButton(node.text,
                parseChromeStyle(node.style, ChromeStyle.menu));
            if (node.fontSize > 0)
                button.setPixelSize(node.fontSize);
            if (node.hasTextColor)
                button.setTextColor(node.textColor);
            applyHints(button, node);
            registry.registerNode(node.id, node.type, button, node.text);
            if (node.commandLine)
            {
                button.onClick = delegate()
                {
                    button.setItems(buildCommandItems(registry, node.id));
                    button.open();
                };
                return button;
            }
            auto items = buildMenuItems(node.menuItems, registry, node.id);
            button.setItems(items);
            button.onEmpty = delegate() { registry.notifyActivated(node.id); };
            button.onClick = delegate() { button.open(); };
            return button;
        }
        case "tabs":
        {
            TabItem[] tabs;
            foreach (item; node.tabItems)
                tabs ~= TabItem(toUTF8(item.label), toUTF8(item.action),
                    item.active, item.dirty);
            auto strip = new TabStrip(tabs);
            applyHints(strip, node);
            registry.registerNode(node.id, node.type, strip, "");
            strip.onAction = delegate(string action)
            {
                registry.dispatchAction(node.id, action);
            };
            return strip;
        }
        case "separator":
        {
            auto separator = new Separator(node.orientation == "vertical" ?
                Orientation.vertical : Orientation.horizontal);
            applyHints(separator, node);
            registry.registerNode(node.id, node.type, separator, "");
            return separator;
        }
        case "textArea":
        {
            HostTextEditor editor = node.menuItems.length > 0 ?
                new ContextHostTextArea(node.text,
                    buildMenuItems(node.menuItems, registry, node.id)) :
                new HostTextArea(node.text);
            if (node.hasTextColor)
                editor.setTextColor(node.textColor);
            editor.setLineNumbers(node.lineNumbers);
            editor.setCurrentLineHighlight(node.highlightCurrentLine);
            editor.setReadOnly(node.readOnly);
            if (node.fontSize > 0)
                editor.setFontPixelSize(node.fontSize);
            if (node.placeholder.length > 0)
                editor.setPlaceholder(node.placeholder);
            // A text area defaults to filling the remaining space, but an
            // explicit height/flex must win so a fixed transcript can coexist
            // with a footer or composer below it.
            if (node.flex > 0 || node.height > 0)
                editor.layoutHints().flex = cast(double) node.flex;
            else
                editor.layoutHints().flex = 1.0;
            applyHints(editor, node);
            registry.registerNode(node.id, node.type, editor, node.text);
            wireEditorEvents(editor, node, registry);
            if (node.submitAction.length > 0)
                editor.onSubmitted = delegate()
                {
                    registry.dispatchAction(node.id, node.submitAction);
                };
            return editor;
        }
        case "textField":
        {
            TextEditor field = node.menuItems.length > 0 ?
                new ContextTextField(node.text,
                    buildMenuItems(node.menuItems, registry, node.id)) :
                new TextField(node.text);
            if (node.hasTextColor)
                field.setTextColor(node.textColor);
            if (node.fontSize > 0)
                field.setPixelSizeOverride(node.fontSize);
            if (node.width == 0)
                field.layoutHints().preferredWidth = 180;
            applyHints(field, node);
            registry.registerNode(node.id, node.type, field, node.text);
            if (node.placeholder.length > 0)
                field.setPlaceholder(node.placeholder);
            wireEditorEvents(field, node, registry);
            if (node.submitAction.length > 0)
                field.onSubmitted = delegate()
                {
                    registry.dispatchAction(node.id, node.submitAction);
                };
            return field;
        }
        case "titleBar":
        {
            if (registry.decorated)
            {
                auto spacer = new Spacer(0.0);
                registry.registerNode(node.id, node.type, spacer, node.text);
                return spacer;
            }
            enforce(registry.window !is null,
                "titleBar requires a window host");
            auto bar = new StandardCaptionBar(registry.window);
            bar.setTitle(node.text);
            bar.setShowIcon(true);
            if (registry.iconImage !is null)
                bar.setIconImage(registry.iconImage);
            if (node.height > 0)
                bar.setBarHeight(node.height);
            if (node.hasBackground)
                bar.setBackground(node.background);
            if (node.hasBorder)
                bar.setBorderColor(node.border);
            if (node.hasTextColor)
                bar.setTextColor(node.textColor);
            if (node.radius > 0)
                bar.setCornerRadius(node.radius);
            applyHints(bar, node);
            registry.registerNode(node.id, node.type, bar, node.text);
            return bar;
        }
        case "component":
        {
            auto widget = registry.components.create(node.component,
                ComponentContext(registry.window, registry.assetBase,
                    delegate(string action)
                    {
                        registry.dispatchAction(node.id, action);
                    }, registry.iconImage, registry.palette,
                    delegate Color(string value)
                    {
                        return registry.designColor(value);
                    },
                    delegate int(string value)
                    {
                        return registry.designMetric(value);
                    }), node.props);
            applyHints(widget, node);
            registry.registerNode(node.id, node.type, widget, node.text);
            return widget;
        }
        case "canvas":
        {
            auto canvas = new CanvasWidget(node.canvas);
            const eventNode = node.id;
            canvas.onInput = delegate(HostEvent event)
            {
                event.node = eventNode;
                if (registry.onEvent !is null)
                {
                    try
                        registry.onEvent(event);
                    catch (Throwable error)
                        reportCallback("canvas event", error);
                }
            };
            applyHints(canvas, node);
            registry.registerNode(node.id, node.type, canvas, "");
            return canvas;
        }
        case "image":
        {
            auto source = cast(SceneNode) node;
            auto image = new ImageWidget(source.image, source.width,
                source.height, source.flex, source.hasBackground,
                source.background);
            applyHints(image, node);
            registry.registerNode(source.id, source.type, image, source.src);
            return image;
        }
        case "surface":
        {
            auto source = cast(SceneNode) node;
            auto surface = new SurfaceWidget(source.surface);
            const eventNode = source.id;
            surface.onInput = delegate(HostEvent event)
            {
                event.node = eventNode;
                if (registry.onEvent !is null)
                {
                    try
                        registry.onEvent(event);
                    catch (Throwable error)
                        reportCallback("surface event", error);
                }
            };
            applyHints(surface, node);
            registry.registerNode(source.id, source.type, surface,
                source.surface.path);
            return surface;
        }
        case "spacer":
        {
            auto spacer = new Spacer();
            applyHints(spacer, node);
            registry.registerNode(node.id, node.type, spacer, node.text);
            return spacer;
        }
        default:
            throw new Exception("Unsupported node type: " ~ node.type);
    }
}

private void updatePanelChrome(Widget widget, const SceneNode node)
{
    auto panel = cast(Panel) widget;
    if (panel is null)
        return;
    if (node.hasBackground)
        panel.setBackground(node.background);
    else
        panel.setBackground(Color.rgba(0, 0, 0, 0));
    if (node.hasBorder)
        panel.setBorder(node.border, node.radius);
    else
        panel.clearBorder();
}

private void reconcileChildWidgets(Box box, const SceneNode node,
    NodeRegistry registry, Widget[string] previousWidgets,
    string[string] previousTypes)
{
    Widget[] desired;
    desired.reserve(node.children.length);
    foreach (child; node.children)
        desired ~= reconcileWidget(child, registry, previousWidgets,
            previousTypes);
    box.reconcileChildren(desired);
}

Widget reconcileWidget(const SceneNode node, NodeRegistry registry,
    Widget[string] previousWidgets, string[string] previousTypes)
{
    Widget existing;
    if (auto previous = node.id in previousWidgets)
        existing = *previous;
    string previousType;
    if (auto kind = node.id in previousTypes)
        previousType = *kind;

    switch (node.type)
    {
        case "column":
        {
            VBox column = null;
            const reused = previousType == "column" &&
                (cast(VBox) existing) !is null;
            if (reused)
            {
                column = cast(VBox) existing;
                registry.resetHints(node.id, column);
            }
            else
            {
                column = new VBox(node.spacing, Insets(node.padding));
                registry.rememberBaseHints(node.id, column);
            }
            column.setSpacing(node.spacing);
            column.setPadding(Insets(node.padding));
            updatePanelChrome(column, node);
            applyHints(column, node);
            registry.registerNode(node.id, node.type, column, node.text);
            reconcileChildWidgets(column, node, registry, previousWidgets,
                previousTypes);
            return column;
        }
        case "row":
        {
            HBox row = null;
            const reused = previousType == "row" &&
                (cast(HBox) existing) !is null;
            if (reused)
            {
                row = cast(HBox) existing;
                registry.resetHints(node.id, row);
            }
            else
            {
                row = new HBox(node.spacing, Insets(node.padding));
                registry.rememberBaseHints(node.id, row);
            }
            row.setSpacing(node.spacing);
            row.setPadding(Insets(node.padding));
            if (node.height == 0)
                row.layoutHints().preferredHeight = 44;
            updatePanelChrome(row, node);
            applyHints(row, node);
            registry.registerNode(node.id, node.type, row, node.text);
            reconcileChildWidgets(row, node, registry, previousWidgets,
                previousTypes);
            return row;
        }
        case "label":
        {
            Label label = null;
            const reused = previousType == "label" &&
                (cast(Label) existing) !is null;
            if (reused)
            {
                label = cast(Label) existing;
                registry.resetHints(node.id, label);
            }
            else
            {
                label = new Label(node.text);
                registry.rememberBaseHints(node.id, label);
            }
            label.layoutHints().preferredWidth = -1;
            label.layoutHints().preferredHeight = -1;
            label.layoutHints().flex = 0.0;
            label.setScale(node.scale);
            label.setPixelSize(node.fontSize > 0 ? node.fontSize : 0);
            if (node.hasTextColor)
                label.setColor(node.textColor);
            else
                label.useThemeColor();
            if (node.textAlign == "center")
                label.setAlignment(HorizontalAlign.center);
            else if (node.textAlign == "right")
                label.setAlignment(HorizontalAlign.right);
            else
                label.setAlignment(HorizontalAlign.left);
            const preserveText = reused &&
                registry.hasKeyedText(node.id, node.text);
            label.setText(preserveText ? toUTF8(label.text()) : node.text);
            applyHints(label, node);
            registry.registerNode(node.id, node.type, label, node.text);
            registry.rememberChromeState(node.id, label, node.type);
            return label;
        }
        case "button":
        {
            ChromeButton button = null;
            const reused = previousType == "button" &&
                (cast(ChromeButton) existing) !is null;
            if (reused)
            {
                button = cast(ChromeButton) existing;
                registry.resetHints(node.id, button);
            }
            else
            {
                button = new ChromeButton(node.text, iconForName(node.icon),
                    parseChromeStyle(node.style));
                registry.rememberBaseHints(node.id, button);
            }
            if (node.width == 0)
                button.layoutHints().preferredWidth = 96;
            if (node.height == 0)
                button.layoutHints().preferredHeight = 36;
            applyHints(button, node);
            button.setChromeStyle(parseChromeStyle(node.style));
            button.setChromeIcon(iconForName(node.icon));
            button.setPixelSize(node.fontSize > 0 ? node.fontSize : 0);
            button.setActive(node.active);
            if (node.hasTextColor)
                button.setTextColor(node.textColor);
            else
                button.clearTextColor();
            const preserveText = reused &&
                registry.hasKeyedText(node.id, node.text);
            if (!preserveText)
                button.setText(node.text);
            if (node.action.length > 0)
            {
                registry.setAction(node.id, node.action);
                button.onClick = delegate()
                {
                    registry.dispatchAction(node.id, node.action);
                };
            }
            else
            {
                button.onClick = delegate()
                {
                    registry.notifyActivated(node.id);
                };
            }
            registry.registerNode(node.id, node.type, button, node.text);
            registry.rememberChromeState(node.id, button, node.type);
            return button;
        }
        case "menu":
        {
            HostMenuButton button = null;
            const reused = previousType == "menu" &&
                (cast(HostMenuButton) existing) !is null;
            if (reused)
            {
                button = cast(HostMenuButton) existing;
                registry.resetHints(node.id, button);
            }
            else
            {
                button = new HostMenuButton(node.text,
                    parseChromeStyle(node.style, ChromeStyle.menu));
                registry.rememberBaseHints(node.id, button);
            }
            button.setChromeStyle(parseChromeStyle(node.style,
                ChromeStyle.menu));
            button.setChromeIcon(IconKind.none);
            button.setPixelSize(node.fontSize > 0 ? node.fontSize : 0);
            if (node.hasTextColor)
                button.setTextColor(node.textColor);
            else
                button.clearTextColor();
            const preserveText = reused &&
                registry.hasKeyedText(node.id, node.text);
            if (!preserveText)
                button.setText(node.text);
            applyHints(button, node);
            registry.registerNode(node.id, node.type, button, node.text);
            registry.rememberChromeState(node.id, button, node.type);
            if (node.commandLine)
            {
                button.onEmpty = null;
                button.onClick = delegate()
                {
                    button.setItems(buildCommandItems(registry, node.id));
                    button.open();
                };
                return button;
            }
            button.setItems(buildMenuItems(node.menuItems, registry, node.id));
            registry.rememberMenuItems(node.id, node.menuItems);
            button.onEmpty = delegate()
            {
                registry.notifyActivated(node.id);
            };
            button.onClick = delegate()
            {
                button.open();
            };
            return button;
        }
        case "tabs":
        {
            TabItem[] tabs;
            foreach (item; node.tabItems)
                tabs ~= TabItem(toUTF8(item.label), toUTF8(item.action),
                    item.active, item.dirty);
            TabStrip strip = null;
            const reused = previousType == "tabs" &&
                (cast(TabStrip) existing) !is null;
            if (reused)
            {
                strip = cast(TabStrip) existing;
                registry.resetHints(node.id, strip);
            }
            else
            {
                strip = new TabStrip(tabs);
                registry.rememberBaseHints(node.id, strip);
            }
            strip.setItems(tabs);
            applyHints(strip, node);
            strip.onAction = delegate(string action)
            {
                registry.dispatchAction(node.id, action);
            };
            registry.registerNode(node.id, node.type, strip, "");
            return strip;
        }
        case "separator":
        {
            const orientation = node.orientation == "vertical" ?
                Orientation.vertical : Orientation.horizontal;
            Separator separator = null;
            auto existingSeparator = cast(Separator) existing;
            const reused = previousType == "separator" &&
                existingSeparator !is null &&
                existingSeparator.orientation() == orientation;
            if (reused)
            {
                separator = existingSeparator;
                registry.resetHints(node.id, separator);
            }
            else
            {
                separator = new Separator(orientation);
                registry.rememberBaseHints(node.id, separator);
            }
            applyHints(separator, node);
            registry.registerNode(node.id, node.type, separator, "");
            return separator;
        }
        case "textArea":
        {
            auto contextExisting = cast(ContextHostTextArea) existing;
            const reused = node.menuItems.length == 0 &&
                previousType == "textArea" && contextExisting is null &&
                (cast(HostTextEditor) existing) !is null;
            HostTextEditor editor = null;
            if (reused)
            {
                editor = cast(HostTextEditor) existing;
                registry.resetHints(node.id, editor);
            }
            else
            {
                editor = node.menuItems.length > 0 ?
                    new ContextHostTextArea(node.text,
                        buildMenuItems(node.menuItems, registry, node.id)) :
                    new HostTextArea(node.text);
                registry.rememberBaseHints(node.id, editor);
            }
            if (node.hasTextColor)
                editor.setTextColor(node.textColor);
            else
                editor.clearTextColor();
            editor.setLineNumbers(node.lineNumbers);
            editor.setCurrentLineHighlight(node.highlightCurrentLine);
            editor.setReadOnly(node.readOnly);
            editor.setFontPixelSize(node.fontSize > 0 ? node.fontSize : 0);
            editor.setPlaceholder(node.placeholder);
            if (node.flex > 0 || node.height > 0)
                editor.layoutHints().flex = cast(double) node.flex;
            else
                editor.layoutHints().flex = 1.0;
            applyHints(editor, node);
            const preserveText = reused &&
                registry.hasKeyedText(node.id, node.text);
            if (!preserveText)
                editor.setText(node.text, false);
            registry.registerNode(node.id, node.type, editor, node.text);
            wireEditorEvents(editor, node, registry);
            if (node.submitAction.length > 0)
                editor.onSubmitted = delegate()
                {
                    registry.dispatchAction(node.id, node.submitAction);
                };
            else
                editor.onSubmitted = null;
            return editor;
        }
        case "textField":
        {
            auto contextExisting = cast(ContextTextField) existing;
            const reused = node.menuItems.length == 0 &&
                previousType == "textField" && contextExisting is null &&
                (cast(TextEditor) existing) !is null;
            TextEditor field = null;
            if (reused)
            {
                field = cast(TextEditor) existing;
                registry.resetHints(node.id, field);
            }
            else
            {
                field = node.menuItems.length > 0 ?
                    new ContextTextField(node.text,
                        buildMenuItems(node.menuItems, registry, node.id)) :
                    new TextField(node.text);
                registry.rememberBaseHints(node.id, field);
            }
            if (node.hasTextColor)
                field.setTextColor(node.textColor);
            else
                field.clearTextColor();
            field.setPixelSizeOverride(node.fontSize > 0 ? node.fontSize : 0);
            if (node.width == 0)
                field.layoutHints().preferredWidth = 180;
            applyHints(field, node);
            field.setPlaceholder(node.placeholder);
            const preserveText = reused &&
                registry.hasKeyedText(node.id, node.text);
            if (!preserveText)
                field.setText(node.text, false);
            registry.registerNode(node.id, node.type, field, node.text);
            wireEditorEvents(field, node, registry);
            if (node.submitAction.length > 0)
                field.onSubmitted = delegate()
                {
                    registry.dispatchAction(node.id, node.submitAction);
                };
            else
                field.onSubmitted = null;
            return field;
        }
        case "titleBar":
        {
            if (registry.decorated)
            {
                Spacer spacer = null;
                const reused = previousType == "titleBar" &&
                    (cast(Spacer) existing) !is null;
                if (reused)
                {
                    spacer = cast(Spacer) existing;
                    registry.resetHints(node.id, spacer);
                }
                else
                {
                    spacer = new Spacer(0.0);
                    registry.rememberBaseHints(node.id, spacer);
                }
                applyHints(spacer, node);
                registry.registerNode(node.id, node.type, spacer, node.text);
                return spacer;
            }
            enforce(registry.window !is null,
                "titleBar requires a window host");
            StandardCaptionBar bar = null;
            const reused = previousType == "titleBar" &&
                (cast(StandardCaptionBar) existing) !is null;
            if (reused)
            {
                bar = cast(StandardCaptionBar) existing;
                registry.resetHints(node.id, bar);
            }
            else
            {
                bar = new StandardCaptionBar(registry.window);
                registry.rememberBaseHints(node.id, bar);
            }
            bar.setTitle(node.text);
            bar.setShowIcon(true);
            if (registry.iconImage !is null)
                bar.setIconImage(registry.iconImage);
            if (node.height > 0)
                bar.setBarHeight(node.height);
            if (node.hasBackground)
                bar.setBackground(node.background);
            if (node.hasBorder)
                bar.setBorderColor(node.border);
            if (node.hasTextColor)
                bar.setTextColor(node.textColor);
            if (node.radius > 0)
                bar.setCornerRadius(node.radius);
            applyHints(bar, node);
            registry.registerNode(node.id, node.type, bar, node.text);
            return bar;
        }
        case "component":
        {
            const propsText = toJSON(node.props);
            Widget widget = null;
            const reused = previousType == "component" && existing !is null &&
                registry.matchesComponentSignature(node.id, node.component,
                    propsText);
            if (reused)
            {
                widget = existing;
                registry.resetHints(node.id, widget);
            }
            else
            {
                widget = registry.components.create(node.component,
                    ComponentContext(registry.window, registry.assetBase,
                        delegate(string action)
                        {
                            registry.dispatchAction(node.id, action);
                        }, registry.iconImage, registry.palette,
                        delegate Color(string value)
                        {
                            return registry.designColor(value);
                        },
                        delegate int(string value)
                        {
                            return registry.designMetric(value);
                        }), node.props);
                registry.rememberBaseHints(node.id, widget);
                registry.rememberComponentSignature(node.id,
                    node.component, propsText);
            }
            applyHints(widget, node);
            registry.registerNode(node.id, node.type, widget, node.text);
            return widget;
        }
        case "canvas":
        {
            CanvasWidget canvas = null;
            const reused = previousType == "canvas" &&
                (cast(CanvasWidget) existing) !is null;
            if (reused)
            {
                canvas = cast(CanvasWidget) existing;
                registry.resetHints(node.id, canvas);
                canvas.updateSpec(node.canvas);
            }
            else
            {
                canvas = new CanvasWidget(node.canvas);
                registry.rememberBaseHints(node.id, canvas);
            }
            canvas.layoutHints().preferredWidth =
                node.canvas.width > 0 ? node.canvas.width : -1;
            canvas.layoutHints().preferredHeight =
                node.canvas.height > 0 ? node.canvas.height : -1;
            canvas.layoutHints().flex = node.canvas.flex > 0 ?
                cast(double) node.canvas.flex : 0.0;
            applyHints(canvas, node);
            const eventNode = node.id;
            canvas.onInput = delegate(HostEvent event)
            {
                event.node = eventNode;
                if (registry.onEvent !is null)
                {
                    try
                        registry.onEvent(event);
                    catch (Throwable error)
                        reportCallback("canvas event", error);
                }
            };
            registry.registerNode(node.id, node.type, canvas, "");
            return canvas;
        }
        case "image":
        {
            auto source = cast(SceneNode) node;
            ImageWidget image = null;
            const reused = previousType == "image" &&
                (cast(ImageWidget) existing) !is null;
            if (reused)
            {
                image = cast(ImageWidget) existing;
                registry.resetHints(node.id, image);
                image.updateImage(source.image, source.hasBackground,
                    source.background);
            }
            else
            {
                image = new ImageWidget(source.image, source.width,
                    source.height, source.flex, source.hasBackground,
                    source.background);
                registry.rememberBaseHints(node.id, image);
            }
            const preferredWidth = node.width > 0 ? node.width :
                (source.image is null ? 0 : source.image.width());
            const preferredHeight = node.height > 0 ? node.height :
                (source.image is null ? 0 : source.image.height());
            image.layoutHints().preferredWidth =
                preferredWidth > 0 ? preferredWidth : -1;
            image.layoutHints().preferredHeight =
                preferredHeight > 0 ? preferredHeight : -1;
            image.layoutHints().flex = node.flex > 0 ?
                cast(double) node.flex : 0.0;
            applyHints(image, node);
            registry.registerNode(node.id, node.type, image, node.src);
            return image;
        }
        case "surface":
        {
            SurfaceWidget surface = null;
            auto existingSurface = cast(SurfaceWidget) existing;
            const reused = previousType == "surface" &&
                existingSurface !is null &&
                existingSurface.matchesSpec(node.surface);
            if (reused)
            {
                surface = existingSurface;
                registry.resetHints(node.id, surface);
            }
            else
            {
                surface = new SurfaceWidget(node.surface);
                registry.rememberBaseHints(node.id, surface);
            }
            const eventNode = node.id;
            surface.onInput = delegate(HostEvent event)
            {
                event.node = eventNode;
                if (registry.onEvent !is null)
                {
                    try
                        registry.onEvent(event);
                    catch (Throwable error)
                        reportCallback("surface event", error);
                }
            };
            applyHints(surface, node);
            registry.registerNode(node.id, node.type, surface,
                node.surface.path);
            return surface;
        }
        case "spacer":
        {
            Spacer spacer = null;
            const reused = previousType == "spacer" &&
                (cast(Spacer) existing) !is null;
            if (reused)
            {
                spacer = cast(Spacer) existing;
                registry.resetHints(node.id, spacer);
            }
            else
            {
                spacer = new Spacer();
                registry.rememberBaseHints(node.id, spacer);
            }
            applyHints(spacer, node);
            registry.registerNode(node.id, node.type, spacer, node.text);
            return spacer;
        }
        default:
            throw new Exception("Unsupported node type: " ~ node.type);
    }
}

GuiWindow createWindow(const Scene scene, NodeRegistry registry,
    bool startMinimized = false, bool startMaximized = false,
    bool noActivate = false)
{
    WindowOptions options;
    options.title = scene.window.title;
    options.width = scene.window.width;
    options.height = scene.window.height;
    options.minWidth = scene.window.minWidth;
    options.minHeight = scene.window.minHeight;
    options.decorated = scene.window.decorated;
    options.backgroundFirstTransitions = !scene.window.decorated;
    options.alwaysOnTop = scene.window.alwaysOnTop;
    options.targetFps = 144;
    options.startMinimized = startMinimized;
    options.startMaximized = startMaximized;
    options.startNoActivate = noActivate;
    options.noActivate = noActivate;
    options.darkTitleBar = scene.window.theme == "dark";
    auto iconPath = sceneIconPath(scene.window.iconData);
    if (iconPath.length == 0)
        iconPath = applicationIconPath();
    options.iconPath = iconPath;
    auto window = new GuiWindow(options, themeWithOverrides(scene));
    registry.window = window;
    registry.sceneSize = Size(scene.window.width, scene.window.height);
    registry.iconPath = iconPath;
    registry.iconImage = cast(RgbaImage) scene.window.iconImage;
    applyScene(window, scene, registry);
    return window;
}

void applyScene(GuiWindow window, const Scene scene, NodeRegistry registry)
{
    Widget[string] previousWidgets;
    string[string] previousTypes;
    foreach (id; registry.order())
    {
        previousWidgets[id] = registry.widget(id);
        previousTypes[id] = registry.type(id);
    }
    registry.captureKeyedState();
    auto previousRoot = window.root();
    registry.window = window;
    registry.reset();
    registry.assetBase = scene.assetBase;
    registry.palette = themeWithOverrides(scene);
    registry.design = copySceneDesign(scene.design);
    registry.decorated = scene.window.decorated;
    registry.iconImage = cast(RgbaImage) scene.window.iconImage;
    auto iconPath = sceneIconPath(scene.window.iconData);
    if (iconPath.length == 0)
        iconPath = applicationIconPath();
    if (iconPath.length > 0 && iconPath != registry.iconPath &&
        window.setIconPath(iconPath))
        registry.iconPath = iconPath;
    auto root = reconcileWidget(scene.root, registry, previousWidgets,
        previousTypes);
    collectTextClipPolicy(scene.root, registry);
    registerTooltips(scene.root, registry);
    window.setMinimumSize(scene.window.minWidth, scene.window.minHeight);
    if (previousRoot !is root)
        window.setRoot(root);
    else
    {
        root.layoutTree();
        window.invalidateComposition();
    }
    window.setTitle(scene.window.title);
    window.setDecorated(scene.window.decorated);
    window.setFrameDark(scene.window.theme == "dark");
    window.setTheme(themeWithOverrides(scene));
    if (registry.onAfterApply !is null)
    {
        try
            registry.onAfterApply();
        catch (Throwable error)
            reportCallback("after-apply", error);
    }
    registry.restoreKeyedState();
    root.layoutTree();
    // Applying a scene rebuilds widgets but does not necessarily dirty the
    // native frame. Request a full visible repaint so watcher/control reloads
    // cannot leave stale pixels from the previous layout on screen.
    window.invalidate();
}

private void registerTooltips(const SceneNode node, NodeRegistry registry)
{
    if (node.tooltip.length > 0)
        registry.setTooltip(node.id, node.tooltip);
    foreach (child; node.children)
        registerTooltips(child, registry);
}

private void collectTextClipPolicy(const SceneNode node, NodeRegistry registry)
{
    if (node.allowTextClip)
        registry.markAllowTextClip(node.id);
    foreach (child; node.children)
        collectTextClipPolicy(child, registry);
}
