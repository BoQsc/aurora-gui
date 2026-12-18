module aurorahost.ui_module;

import aurorahost.console : errLine;
import aurorahost.ui_module_abi;

import aurora : Canvas, Color, CursorKind, Event, FileDialogOptions, FontRole,
    GuiWindow, HorizontalAlign, Point, Rect, Size, TextLayout,
    TextLayoutOptions, Theme, VerticalAlign, Widget, maxInt,
    runFileDialogWindow;
import aurora.widgets.texteditor : TextArea;
import aurora.widgets.popup : PopupOverlay, PopupPlacement, showPopup;
import core.time : MonoTime, msecs;
import core.sys.windows.windows : FreeLibrary, GetProcAddress, HMODULE,
    GetCurrentProcessId, LoadLibraryW, SetErrorMode, WinExec;
import std.conv : to;
import std.datetime : SysTime;
import std.exception : enforce;
import std.file : copy, exists, removeFile = remove, tempDir,
    thisExePath, timeLastModified;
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
    private string _cachePrefix;
    private HMODULE _handle;
    private ModuleVersion _version;
    private ModuleInit _init;
    private ModuleShutdown _shutdown;
    private ModulePaint _paint;
    private ModuleTick _tick;
    private ModuleInput _input;
    private ModuleState _state;
    private ModuleRestore _restore;
    private HostApi _hostApi;
    private Color delegate(string) _token;
    private void delegate(string) _dispatch;
    private string _assetBase;
    private string _initialState;
    private PopupOverlay _popup;
    private GuiWindow _window;
    private static long _instanceSerial;
    private SysTime _stamp;
    private long _generation;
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
        _cachePrefix = buildPath(tempDir(), "aurora-ui-module-" ~
            to!string(GetCurrentProcessId()) ~ "-" ~ baseName(_sourcePath) ~
            "-" ~ to!string(_instanceSerial));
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

    void dispatchAction(string action)
    {
        if (_dispatch !is null)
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
        const changed = _input(ModuleInputKind.pointerDown, width / 2,
            height / 2, 1, 0, width, height, 0, 0);
        if (changed != 0)
            invalidate();
        return changed != 0;
    }

    bool openModulePopup(string path, int width, int height, string state)
    {
        auto popupWidget = new ModuleWidget(path, _assetBase, _token, _dispatch,
            state, _window);
        popupWidget.layoutHints().preferredWidth = width;
        popupWidget.layoutHints().preferredHeight = height;
        auto overlay = showPopup(this, Rect(0, 0, 1, 1), popupWidget,
            PopupPlacement.below, Size(width, height));
        if (overlay is null)
            return false;
        _popup = overlay;
        popupWidget._popup = overlay;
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
        const text = _state();
        return text is null ? "" : fromStringz(text).idup;
    }

    /**
     * Load the next generation from the source path. The previous generation is
     * shut down but deliberately left mapped: D runtime state cannot be safely
     * unloaded while other code may still hold module-owned resources. The host
     * window and the rest of the process never restart.
     */
    bool reload()
    {
        _needsInitialLoad = false;
        if (_popup !is null)
        {
            _popup.dismiss();
            _popup = null;
        }
        if (_loading)
            return false;
        _loading = true;
        scope (exit) _loading = false;
        const previous = state();
        try
        {
            _stamp = timeLastModified(_sourcePath);
        }
        catch (Exception error)
        {
            _lastError = "cannot stat UI module: " ~ error.msg;
            errLine("ui-module: " ~ _lastError);
            return false;
        }

        const cachePath = _cachePrefix ~ "-" ~ to!string(_generation + 1) ~
            ".dll";
        HMODULE candidate;
        try
        {
            if (exists(cachePath))
                removeFile(cachePath);
            copy(_sourcePath, cachePath);
            SetErrorMode(0x0001 | 0x8000);
            candidate = LoadLibraryW(toUTF16z(cachePath));
            enforce(candidate !is null,
                "could not load UI module: " ~ _sourcePath);
            auto versionFn = cast(ModuleVersion) GetProcAddress(candidate,
                "aurora_ui_module_version".ptr);
            auto init = cast(ModuleInit) GetProcAddress(candidate,
                "aurora_ui_module_init".ptr);
            auto shutdown = cast(ModuleShutdown) GetProcAddress(candidate,
                "aurora_ui_module_shutdown".ptr);
            auto paint = cast(ModulePaint) GetProcAddress(candidate,
                "aurora_ui_module_paint".ptr);
            auto tick = cast(ModuleTick) GetProcAddress(candidate,
                "aurora_ui_module_tick".ptr);
            auto input = cast(ModuleInput) GetProcAddress(candidate,
                "aurora_ui_module_input".ptr);
            auto stateFn = cast(ModuleState) GetProcAddress(candidate,
                "aurora_ui_module_state".ptr);
            auto restore = cast(ModuleRestore) GetProcAddress(candidate,
                "aurora_ui_module_restore".ptr);
            enforce(versionFn !is null && init !is null && shutdown !is null &&
                paint !is null && input !is null && stateFn !is null &&
                restore !is null, "UI module exports are incomplete");
            enforce(versionFn() == ModuleAbiVersion,
                "unsupported UI module ABI version");
            enforce(init(&_hostApi) == 0, "UI module init failed");

            if (previous.length > 0)
                restore(toStringz(previous));
            else if (_initialState.length > 0)
            {
                restore(toStringz(_initialState));
                _initialState = "";
            }
            if (_shutdown !is null)
                _shutdown();

            _handle = candidate;
            _version = versionFn;
            _init = init;
            _shutdown = shutdown;
            _paint = paint;
            _tick = tick;
            _input = input;
            _state = stateFn;
            _restore = restore;
            ++_generation;
            _lastError = "";
            invalidate();
            return true;
        }
        catch (Exception error)
        {
            if (candidate !is null)
                FreeLibrary(candidate);
            _lastError = error.msg;
            errLine("ui-module: " ~ _lastError);
            return false;
        }
    }

    /** Draw text through the host's font system and layout cache. */
    private void paintModuleText(Canvas canvas, Rect rect, string text,
        Color color, int pixelSize, int alignment, int wrap, int fontRole)
    {
        if (text.length == 0)
            return;
        TextLayoutOptions options;
        options.role = fontRole == 1 ? FontRole.monospace : FontRole.ui;
        options.pixelSize = pixelSize > 0 ? pixelSize : 15;
        options.wrap = wrap != 0;
        options.maxWidth = options.wrap ? maxInt(1, rect.width) : 0;
        auto layout = fontSystem().textEngine.layoutCachedIfFits(toUTF32(text), options);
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
        TextLayoutOptions options;
        options.role = fontRole == 1 ? FontRole.monospace : FontRole.ui;
        options.pixelSize = pixelSize > 0 ? pixelSize : 15;
        options.wrap = wrap != 0;
        options.maxWidth = options.wrap ? maxInt(1, maxWidth) : 0;
        auto layout = fontSystem().textEngine.layoutCachedIfFits(toUTF32(text), options);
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
        _paint(&api, width, height);
    }

    private bool forwardInput(int kind, Event event)
    {
        ensureLoaded();
        if (_input is null)
            return false;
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
        return forwardInput(ModuleInputKind.pointerDown, event);
    }

    override bool onMouseUp(ref Event event)
    {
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
        if (_needsInitialLoad)
        {
            if (MonoTime.currTime - _loadStart < 500.msecs)
                return;
            ensureLoaded();
        }
        SysTime stamp;
        try
            stamp = timeLastModified(_sourcePath);
        catch (Exception)
            return;
        if (stamp == _stamp)
        {
            if (_tick !is null && _tick(deltaSeconds) != 0)
                invalidate();
            return;
        }
        reload();
    }

    private void ensureLoaded()
    {
        if (!_needsInitialLoad || _loading)
            return;
        _needsInitialLoad = false;
        reload();
    }

    ~this()
    {
        if (_popup !is null)
            _popup.dismiss();
        if (_shutdown !is null)
            _shutdown();
        // The module handle is intentionally not freed. See reload().
    }
}
