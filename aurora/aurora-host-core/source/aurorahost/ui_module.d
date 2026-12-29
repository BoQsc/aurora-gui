module aurorahost.ui_module;

import aurorahost.console : errLine;
import aurorahost.ui_module_abi;
import aurorahost.live_library : LiveLibrary, ReloadSource;

import aurora : Canvas, Color, CursorKind, Event, FileDialogOptions, FontRole,
    GuiWindow, HorizontalAlign, MouseButton, Point, Rect, Size, TextLayout,
    TextLayoutOptions, Theme, VerticalAlign, Widget, maxInt,
    runFileDialogWindow, showFileDialog;
import aurora.widgets.texteditor : TextArea;
import aurora.widgets.popup : PopupOverlay, PopupPlacement, showPopup;
import core.time : MonoTime, msecs;
import core.sys.windows.windows : GetCurrentProcessId, WinExec;
import std.conv : to;
import std.exception : enforce;
import std.file : tempDir, thisExePath;
import std.path : baseName, buildPath, dirName, isAbsolute;
import std.string : fromStringz, replace, startsWith, toStringz;
import std.utf : toUTF16z, toUTF32, toUTF8;

private struct CanvasContext
{
    ModuleWidget widget;
    Canvas canvas;
}

private Color colorFromArgb(uint value)
{
    return Color(
        cast(ubyte) ((value >> 16) & 0xff),
        cast(ubyte) ((value >> 8) & 0xff),
        cast(ubyte) (value & 0xff),
        cast(ubyte) ((value >> 24) & 0xff));
}

private extern(C) void moduleLog(void* context, const(char)* message)
{
    auto widget = cast(ModuleWidget) context;
    if (widget is null || message is null)
        return;
    errLine("ui-module: " ~ fromStringz(message).idup);
}

private extern(C) void moduleFillRect(void* context, int x, int y, int width,
    int height, uint argb)
{
    auto state = cast(CanvasContext*) context;
    if (state is null)
        return;
    state.canvas.fillRect(Rect(x, y, width, height), colorFromArgb(argb));
}

private extern(C) void moduleRoundedRect(void* context, int x, int y,
    int width, int height, int radius, uint fillArgb, uint borderArgb,
    int borderWidth)
{
    auto state = cast(CanvasContext*) context;
    if (state is null)
        return;
    state.canvas.drawRoundedRect(Rect(x, y, width, height), radius,
        colorFromArgb(fillArgb), colorFromArgb(borderArgb), borderWidth);
}

private extern(C) void moduleText(void* context, int x, int y, int width,
    int height, const(char)* utf8, uint argb, int pixelSize, int alignment,
    int wrap, int fontRole)
{
    auto state = cast(CanvasContext*) context;
    if (state is null || utf8 is null)
        return;
    state.widget.paintModuleText(state.canvas, Rect(x, y, width, height),
        fromStringz(utf8).idup, colorFromArgb(argb), pixelSize, alignment,
        wrap, fontRole);
}

private extern(C) void moduleMeasureText(void* context, const(char)* utf8,
    int pixelSize, int maxWidth, int wrap, int fontRole, int* outWidth,
    int* outHeight)
{
    auto state = cast(CanvasContext*) context;
    if (state is null || utf8 is null)
        return;
    state.widget.measureModuleText(fromStringz(utf8).idup, pixelSize,
        maxWidth, wrap, fontRole, outWidth, outHeight);
}

private extern(C) int moduleCopyText(void* context, const(char)* text)
{
    if (text is null)
        return 0;
    try
    {
        auto area = new TextArea(fromStringz(text).idup);
        area.selectAll();
        area.copyToClipboard();
        return 1;
    }
    catch (Exception)
    {
        return 0;
    }
}

private extern(C) uint moduleColor(void* context, const(char)* token)
{
    auto widget = cast(ModuleWidget) context;
    if (widget is null || token is null)
        return 0;
    return widget.tokenColor(fromStringz(token).idup).argb();
}

private extern(C) void moduleDispatch(void* context, const(char)* action)
{
    auto widget = cast(ModuleWidget) context;
    if (widget is null || action is null)
        return;
    widget.dispatchAction(fromStringz(action).idup);
}

private extern(C) int modulePopupOpen(void* context, const(char)* modulePath,
    int width, int height, const(char)* state)
{
    auto widget = cast(ModuleWidget) context;
    if (widget is null || modulePath is null)
        return 0;
    return widget.openModulePopup(fromStringz(modulePath).idup, width, height,
        state is null ? "" : fromStringz(state).idup) ? 1 : 0;
}

private extern(C) void modulePopupClose(void* context)
{
    auto widget = cast(ModuleWidget) context;
    if (widget !is null)
        widget.closeModulePopup();
}

private extern(C) int moduleOpenPath(void* context, const(char)* target)
{
    if (target is null)
        return 0;
    auto path = fromStringz(target).idup;
    path = path.replace("\"", "");
    const command = "rundll32 url.dll,FileProtocolHandler \"" ~ path ~ "\"";
    return WinExec(toStringz(command), 1) > 31 ? 1 : 0;
}

private extern(C) int moduleChooseFolder(void* context, const(char)* initial,
    char* output, int capacity)
{
    auto widget = cast(ModuleWidget) context;
    if (widget is null)
        return 0;
    return widget.chooseFolder(initial is null ? "" : fromStringz(initial).idup,
        output, capacity);
}

private extern(C) void moduleSetCursor(void* context, int cursor)
{
    auto widget = cast(ModuleWidget) context;
    if (widget !is null)
        widget.setCursor(cast(CursorKind) cursor);
}

/**
 * Host-owned widget that delegates painting and input to a reloadable UI
 * module. The host renderer, input routing, and font stack stay in this process;
 * only the module's code and private state are replaceable.
 */
final class ModuleWidget : Widget
{
    private string _sourcePath;
    private ReloadSource _reload;
    private LiveLibrary _library;
    private bool _disposed;
    private ModulePaint _paint;
    private ModuleTick _tick;
    private ModuleInput _input;
    private ModuleState _state;
    private ModuleRestore _restore;
    // Optional ABI v3 extension. Only modules explicitly supporting reset can
    // be retained after dismissal. One private instance per anchor.
    private alias PopupReset = extern(C) void function();
    private PopupReset _popupReset;
    private alias FolderSelected = extern(C) void function(const(char)*);
    private FolderSelected _folderSelected;
    private ModuleWidget _popupContent;
    private string _popupPath;
    private HostApi _hostApi;
    private Color delegate(string) _token;
    private void delegate(string) _dispatch;
    private string _assetBase;
    private string _initialState;
    private PopupOverlay _popup;
    private GuiWindow _window;
    private static long _instanceSerial;
    private long _generation;
    private long _commitMicros;
    private bool _watched;
    private bool _requested;
    private bool _loading;
    private bool _needsInitialLoad = true;
    private MonoTime _loadStart;
    private string _lastError;

    this(string path, string assetBase,
        Color delegate(string) token = null,
        void delegate(string) dispatch = null,
        string initialState = "",
        GuiWindow window = null)
    {
        if (path.startsWith("@exe/"))
            _sourcePath = buildPath(dirName(thisExePath()), path[5 .. $]);
        else
            _sourcePath = isAbsolute(path) ? path : buildPath(assetBase, path);
        _token = token;
        _dispatch = dispatch;
        _assetBase = assetBase;
        _initialState = initialState;
        _window = window;
        ++_instanceSerial;
        auto prefix = buildPath(tempDir(), "aurora-ui-module-" ~
            to!string(GetCurrentProcessId()) ~ "-" ~ baseName(_sourcePath) ~
            "-" ~ to!string(_instanceSerial));
        _reload = new ReloadSource(_sourcePath, prefix,
            window is null ? null : window.serviceWake());
        _hostApi.context = cast(void*) this;
        _hostApi.log = &moduleLog;
        _hostApi.copyText = &moduleCopyText;
        _hostApi.color = &moduleColor;
        _hostApi.dispatch = &moduleDispatch;
        _hostApi.popupOpen = &modulePopupOpen;
        _hostApi.popupClose = &modulePopupClose;
        _hostApi.openPath = &moduleOpenPath;
        _hostApi.chooseFolder = &moduleChooseFolder;
        _hostApi.setCursor = &moduleSetCursor;
        _loadStart = MonoTime.currTime;
        setFocusable(true);
        setCursor(CursorKind.arrow);
        if (initialState.length > 0)
            reload();
    }

    string sourcePath() const
    {
        return _sourcePath;
    }

    long generation() const
    {
        return _generation;
    }

    long prepareMicros() const { return _library is null ? 0 : _library.prepareMicros; }
    long commitMicros() const { return _commitMicros; }
    bool watchedReload() const { return _watched; }

    /// The inspector needs only the bounds of an open popup. Never expose
    /// form contents or the popup's private state over the control channel.
    Rect popupBounds()
    {
        if (_popupContent is null || _popup is null || _popup.dismissed())
            return Rect.init;
        const origin = _popupContent.globalOrigin();
        const size = _popupContent.bounds();
        return Rect(origin.x, origin.y, size.width, size.height);
    }
    bool reusedFile() const { return _library !is null && _library.reused; }

    string lastError() const
    {
        return _lastError;
    }

    Color tokenColor(string name)
    {
        if (_token !is null)
        {
            try
                return _token(name);
            catch (Exception)
            {
            }
        }
        return Color.rgba(0, 0, 0, 0);
    }

    /// Opt in when a module supports drags outside its paint area. Only
    /// the owning window knows how to resolve cross-widget drop targets.
    bool captureDrags;
    string delegate(string action) mapAction;

    void dispatchAction(string action)
    {
        if (mapAction !is null) action = mapAction(action);
        if (_dispatch !is null && action.length)
            _dispatch(action);
    }

    /// Programmatic activation for keyboard shortcuts and controller actions.
    /// Sends a primary-button press at the module's center; button-mode modules
    /// open their popup on pointerDown.
    bool activate()
    {
        ensureLoaded();
        if (_input is null)
            return false;
        const width = bounds().width;
        const height = bounds().height;
        if (width <= 0 || height <= 0)
            return false;
        auto call = _library.enter();
        const changed = _input(ModuleInputKind.pointerDown, width / 2,
            height / 2, 1, 0, width, height, 0, 0);
        if (changed != 0)
            invalidate();
        return changed != 0;
    }

    bool openModulePopup(string path, int width, int height, string state)
    {
        if (_popup !is null && !_popup.dismissed()) return false;
        auto popupWidget = _popupContent;
        if (popupWidget !is null && _popupPath == path && popupWidget._popupReset !is null)
        {
            if (popupWidget._reload.changed())
                popupWidget.reload();
            auto call = popupWidget._library.enter();
            popupWidget._restore(toStringz(state));
        }
        else
        {
            if (popupWidget !is null) popupWidget.dispose();
            _popupContent = null;
            popupWidget = new ModuleWidget(path, _assetBase, _token, _dispatch,
                state, _window);
            popupWidget.ensureLoaded();
            if (!popupWidget.loaded()) return false;
            _popupContent = popupWidget;
            _popupPath = path;
        }
        popupWidget.layoutHints().preferredWidth = width;
        popupWidget.layoutHints().preferredHeight = height;
        auto overlay = showPopup(this, Rect(0, 0, 1, 1), popupWidget,
            PopupPlacement.below, Size(width, height));
        if (overlay is null)
        {
            popupWidget.dispose();
            _popupContent = null;
            return false;
        }
        _popup = overlay;
        popupWidget._popup = overlay;
        overlay.onDismissed = delegate()
        {
            overlay.onDismissed = null;
            overlay.setContent(null);
            if (_popup is overlay) _popup = null;
            if (popupWidget._popup is overlay) popupWidget._popup = null;
            if (popupWidget._popupReset !is null)
            {
                auto call = popupWidget._library.enter();
                popupWidget._popupReset();
            }
            else
            {
                popupWidget.dispose();
                _popupContent = null;
            }
        };
        popupWidget.requestFocus();
        return true;
    }

    void closeModulePopup()
    {
        if (_popup !is null)
        {
            _popup.dismiss();
            _popup = null;
        }
    }

    int chooseFolder(string initial, char* output, int capacity)
    {
        if (_window is null || output is null || capacity <= 1)
            return 0;
        FileDialogOptions options;
        options.selectFolders = true;
        options.title = "Choose workspace";
        options.initialPath = initial;
        // Modules with the optional asynchronous callback keep their form
        // and focus under an in-window picker. A retired module can never
        // be called after a hot swap or dismissal.
        if (_folderSelected !is null && _popup !is null)
        {
            auto owner = _popup;
            auto generation = _generation;
            showFileDialog(this, options, delegate(string selected)
            {
                if (_disposed || _popup !is owner || owner.dismissed() ||
                    generation != _generation || _folderSelected is null) return;
                auto call = _library.enter();
                _folderSelected(toStringz(selected));
                invalidate();
            }, null, true);
            return 0;
        }
        string path;
        if (!runFileDialogWindow(_window, options, path, Theme.light()))
            return 0;
        const value = toUTF8(path);
        if (value.length + 1 > capacity)
            return 0;
        foreach (index, character; value)
            output[index] = character;
        output[value.length] = 0;
        return cast(int) value.length;
    }

    bool loaded() const
    {
        return _paint !is null;
    }

    /** Current module state as a JSON string (empty when unavailable). */
    string state()
    {
        ensureLoaded();
        if (_state is null)
            return "";
        auto call = _library.enter();
        const text = _state();
        return text is null ? "" : fromStringz(text).idup;
    }

    /// Control requests complete from the UI service callback even if this
    /// widget is hidden. Normal ticks keep serving the previous generation.
    void publicationHint(void delegate() wake)
    {
        if (!_disposed && !_requested && !_loading && loaded())
            _reload.published(wake);
    }

    void requestReload(void delegate() wake)
    {
        enforce(!_disposed && !_requested && !_loading, "module reload already pending");
        _reload.request(wake);
        _needsInitialLoad = false;
        _requested = true;
    }

    bool serviceReload(out bool loaded)
    {
        if (_loading || (_library !is null && _library.busy())) return false;
        loaded = reload(true);
        if (_reload.pending) return false;
        _requested = false;
        return true;
    }

    /// Publish only after validation, initialization and state transfer.
    bool reload(bool watched = false)
    {
        if (_disposed || _loading || (_library !is null && _library.busy()))
            return false;
        _needsInitialLoad = false;
        _loading = true;
        scope (exit) _loading = false;
        LiveLibrary candidate;
        scope (exit) if (candidate !is null) candidate.close();
        try
        {
            const start = MonoTime.currTime;
            candidate = _reload.next(watched, _requested);
            if (candidate is null) return false;
            const previous = state();
            auto versionFn = candidate.symbol!ModuleVersion("aurora_ui_module_version");
            auto init = candidate.symbol!ModuleInit("aurora_ui_module_init");
            auto shutdown = candidate.symbol!ModuleShutdown("aurora_ui_module_shutdown");
            auto paint = candidate.symbol!ModulePaint("aurora_ui_module_paint");
            auto tick = candidate.symbol!ModuleTick("aurora_ui_module_tick");
            auto input = candidate.symbol!ModuleInput("aurora_ui_module_input");
            auto stateFn = candidate.symbol!ModuleState("aurora_ui_module_state");
            auto restore = candidate.symbol!ModuleRestore("aurora_ui_module_restore");
            enforce(versionFn !is null && init !is null && shutdown !is null &&
                paint !is null && input !is null && stateFn !is null &&
                restore !is null, "UI module exports are incomplete");
            enforce(versionFn() == ModuleAbiVersion,
                "unsupported UI module ABI version");
            candidate.begin(shutdown);
            enforce(init(&_hostApi) == 0, "UI module init failed");

            if (previous.length > 0)
                restore(toStringz(previous));
            else if (_initialState.length > 0)
            {
                restore(toStringz(_initialState));
                _initialState = "";
            }
            enforce(!_disposed, "UI module detached during load");
            auto old = _library;
            _library = candidate;
            _paint = paint;
            _tick = tick;
            _input = input;
            _state = stateFn;
            _restore = restore;
            _popupReset = candidate.symbol!PopupReset("aurora_ui_module_popup_reset");
            _folderSelected = candidate.symbol!FolderSelected("aurora_ui_module_folder_selected");
            candidate = null;
            _reload.accept(old);
            _commitMicros = (MonoTime.currTime - start).total!"usecs";
            _watched = watched && !_requested;
            ++_generation;
            _lastError = "";
            invalidate();
            return true;
        }
        catch (Exception error)
        {
            _reload.reject();
            if (_lastError != error.msg)
                errLine("ui-module: " ~ error.msg);
            _lastError = error.msg;
            return false;
        }
    }

    private static TextLayoutOptions moduleTextOptions(int fontRole, int pixelSize,
        int wrap, int maxWidth)
    {
        import aurora.font : SystemFonts;
        TextLayoutOptions options;
        options.role = fontRole == ModuleFontRole.monospace ? FontRole.monospace : FontRole.ui;
        if (fontRole == ModuleFontRole.bold) options.overrideFace = SystemFonts.sansBold();
        options.pixelSize = pixelSize > 0 ? pixelSize : 15;
        options.wrap = wrap != 0;
        options.maxWidth = options.wrap ? maxInt(1, maxWidth) : 0;
        return options;
    }

    /** Draw text through the host's font system and layout cache. */
    private void paintModuleText(Canvas canvas, Rect rect, string text,
        Color color, int pixelSize, int alignment, int wrap, int fontRole)
    {
        if (text.length == 0)
            return;
        auto options = moduleTextOptions(fontRole, pixelSize, wrap, rect.width);
        auto layout = fontSystem().textEngine.layoutForPaint(toUTF32(text), options);
        const measured = layout.measuredSize();
        int x = rect.x;
        if (alignment == 1)
            x = rect.x + maxInt(0, (rect.width - measured.width) / 2);
        else if (alignment == 2)
            x = rect.x + maxInt(0, rect.width - measured.width);
        const y = rect.y + maxInt(0, (rect.height - measured.height) / 2);
        canvas.clipped(rect).drawLayout(Point(x, y), layout, color);
    }

    private void measureModuleText(string text, int pixelSize, int maxWidth,
        int wrap, int fontRole, int* outWidth, int* outHeight)
    {
        auto options = moduleTextOptions(fontRole, pixelSize, wrap, maxWidth);
        auto layout = fontSystem().textEngine.layoutForPaint(toUTF32(text), options);
        const measured = layout.measuredSize();
        if (outWidth !is null)
            *outWidth = measured.width;
        if (outHeight !is null)
            *outHeight = measured.height;
    }

    protected override void onPaint(ref Canvas canvas)
    {
        const width = bounds().width;
        const height = bounds().height;
        if (width <= 0 || height <= 0)
            return;
        if (_paint is null)
        {
            if (_needsInitialLoad)
            {
                canvas.fillRect(Rect(0, 0, width, height),
                    Color.rgb(15, 17, 23));
                return;
            }
            canvas.fillRect(Rect(0, 0, width, height),
                Color.rgb(40, 20, 20));
            canvas.drawTextInRect(Rect(8, 8, width - 16, 22),
                toUTF32("UI module error"), Color.rgb(240, 120, 120), 1,
                HorizontalAlign.left, VerticalAlign.middle, true);
            return;
        }
        CanvasContext context;
        context.widget = this;
        context.canvas = canvas;
        CanvasApi api;
        api.context = &context;
        api.fillRect = &moduleFillRect;
        api.roundedRect = &moduleRoundedRect;
        api.text = &moduleText;
        api.measureText = &moduleMeasureText;
        auto call = _library.enter();
        _paint(&api, width, height);
    }

    private bool forwardInput(int kind, Event event)
    {
        ensureLoaded();
        if (_input is null)
            return false;
        auto call = _library.enter();
        const changed = _input(kind, event.position.x, event.position.y,
            cast(int) event.button, event.wheelY, bounds().width,
            bounds().height, cast(int) event.key, cast(uint) event.modifiers);
        if (changed != 0)
            invalidate();
        return true;
    }

    override bool onMouseDown(ref Event event)
    {
        requestFocus();
        if (captureDrags && event.button == MouseButton.left) captureMouse();
        return forwardInput(ModuleInputKind.pointerDown, event);
    }

    override bool onMouseUp(ref Event event)
    {
        if (captureDrags && event.button == MouseButton.left) releaseMouse();
        return forwardInput(ModuleInputKind.pointerUp, event);
    }

    override bool onMouseMove(ref Event event)
    {
        return forwardInput(ModuleInputKind.pointerMove, event);
    }

    override bool onMouseWheel(ref Event event)
    {
        return forwardInput(ModuleInputKind.wheel, event);
    }

    override bool onKeyDown(ref Event event)
    {
        return forwardInput(ModuleInputKind.keyDown, event);
    }

    override bool onKeyUp(ref Event event)
    {
        return forwardInput(ModuleInputKind.keyUp, event);
    }

    protected override void onTick(double deltaSeconds)
    {
        if (_disposed) return;
        if (_needsInitialLoad)
        {
            if (MonoTime.currTime - _loadStart < 500.msecs)
                return;
            ensureLoaded();
        }
        if (!_requested) reload(true);
        // Keep servicing the last generation even if the DLL is being replaced.
        if (_tick !is null)
        {
            auto call = _library.enter();
            if (_tick(deltaSeconds) != 0) invalidate();
        }
    }

    private void ensureLoaded()
    {
        if (!_needsInitialLoad || _loading)
            return;
        _needsInitialLoad = false;
        reload();
    }

    /// Run on the UI thread, never from a GC finalizer.
    void dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _needsInitialLoad = false;
        closeModulePopup();
        if (_popupContent !is null) _popupContent.dispose();
        _popupContent = null;
        _paint = null;
        _tick = null;
        _input = null;
        _state = null;
        _restore = null;
        _popupReset = null;
        _folderSelected = null;
        _reload.dispose();
        if (_library !is null) _library.close();
        _library = null;
    }
}
