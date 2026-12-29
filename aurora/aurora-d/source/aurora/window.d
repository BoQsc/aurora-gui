module aurora.window;

import aurora.canvas : Canvas;
import aurora.color : Color;
import aurora.dragdrop : DragAction, DragActions, DragPayload, preferredDragAction;
import aurora.event : Event, EventType, Key, KeyModifier, MouseButton;
import aurora.font : FontFace, FontRenderMode, FontRole;
import aurora.image : RgbaImage;
import aurora.layout : Panel;
import aurora.pointer : drawSystemCursor, systemCursorHotspot,
    systemCursorSize;
import aurora.platform.select : NativeWindow, NativeWindowSink, PlatformWindow, WindowOptions;
import aurora.platform.base : NativeWindowPlacement;
import aurora.render.base : FrameProgressBackend, PreparedPresentationBackend, PreparedResizeBackend, RenderBackend, RendererPreference, RendererStats;
import aurora.render.drawlist : DrawList;
import aurora.render.scene : RenderLayer, RenderScene;
import aurora.render.select : RenderStartup, createRenderBackend;
import aurora.render.software : SoftwareRenderer;
import aurora.surface : Surface;
import aurora.text.atlas : FontSystem;
import aurora.theme : Theme;
import aurora.types : CursorKind, DisplayScale, Point, PointF, Rect, Size, maxInt;
import aurora.widget : PopupSurface, Widget, WidgetHost;
import aurora.windowmotion : WindowLayoutMotion;
import aurora.widgets.titlebar : TitleBar;
import aurora.widgets.popup : lastPointerPressClaimed, lastPointerPressGlobal;

import core.time : MonoTime;
import std.conv : to;
import std.math : isNaN;
import std.process : environment;

private enum ulong synchronizedPointerLayerId = ulong.max;
private enum double liveResizeExactFrameIntervalSeconds = 1.0 / 60.0;

/** Counters used to verify that transform-only interaction does no UI rebuild work. */
struct CompositorStats
{
    ulong frames;
    ulong baseBuilds;
    ulong layerBuilds;
    ulong layerOrderBuilds;
    ulong transformOnlyFrames;
    ulong lateLatchSamples;
    ulong lateLatchUpdates;
}

private final class LayerCache
{
    Widget widget;
    DrawList drawList;
    ulong id;
    ulong revision;
    bool dirty = true;
    Size logicalSize;
    Size framebufferSize;

    this(Widget value, DrawList list, ulong valueId)
    {
        widget = value;
        drawList = list;
        id = valueId;
    }
}

struct FrameTraceEntry
{
    long elapsedMicros;
    int width;
    int height;
    int x;
    int y;
    int outerWidth;
    int outerHeight;
    bool resizing;
    bool exact;
    ulong serial;
    long sceneMicros;
    long renderMicros;
    int sourceWidth;
    int sourceHeight;
    int sceneWidth;
    int sceneHeight;
    bool prepared;
    string presentation;
    ulong motionId;
    double motionProgress;
    int layoutWidth;
    int layoutHeight;
    ulong sceneRevision;
    int backingWidth;
    int backingHeight;
    uint background;
    long queuedMicros;
    string stage;
    long layoutMicros;
    long paintMicros;
    long prepareNativeMicros;
    long prepareSceneMicros;
    long prepareGpuMicros;
    long prepareDwmMicros;
}

struct ResizeTraceEntry
{
    long elapsedMicros;
    int oldWidth;
    int oldHeight;
    int width;
    int height;
    int framebufferWidth;
    int framebufferHeight;
    int outerWidth;
    int outerHeight;
    bool nativeResize;
    bool proxyActive;
}

/** Owns a native window, renderer backend, font system, and widget tree. */
final class GuiWindow : WidgetHost, NativeWindowSink
{
    private WindowOptions _options;
    private Theme _theme;
    private Size _clientSize;
    private Size _framebufferSize;
    private DisplayScale _displayScale;
    private Surface _snapshot;
    private NativeWindow _native;
    private FontSystem _fonts;
    private DrawList _baseDrawList;
    private DrawList _pointerDrawList;
    private DrawList _resizeProxyDrawList;
    private RenderScene _scene;
    private RenderScene _resizeProxyScene;
    private Surface _resizeSnapshot;
    private Surface _preparedResizeSurface;
    private Size _preparedResizeSize;
    private bool _preparedResizeGpu;
    private bool _preparedViewFrame;
    private MonoTime _preparedViewQueuedAt;
    private long _prepareNativeMicros;
    private long _prepareSceneMicros;
    private long _prepareGpuMicros;
    private long _prepareDwmMicros;
    private bool _retiredViewResources;
    private string _resizePreparationFallbackReason;
    private WindowLayoutMotion _layoutMotion;
    private MonoTime _layoutMotionStarted;
    private bool _layoutMotionCommitted;
    private ulong _layoutMotionId;
    private Size _paintLayoutSize;
    private RgbaImage _resizeProxyImage;
    private ulong _pointerRevision;
    private ulong _resizeProxyRevision;
    private Size _pointerFramebufferSize;
    private CursorKind _pointerCursor = CursorKind.arrow;
    private Point _pointerHotspot;
    private PointF _pointerPosition;
    private PointF _lastPointerPosition;
    private bool _hasLastPointerPosition;
    private bool _pointerLayerBuilt;
    private bool _synchronizedPointerActive;
    /** When false the Aurora-rendered system cursor is not composed. */
    private bool _systemCursorVisible = true;
    private LayerCache[Widget] _layerCaches;
    private LayerCache[] _orderedLayers;
    private Widget[] _layerScratch;
    private ulong _nextLayerId = 1;
    private ulong _baseRevision;
    private bool _baseDirty = true;
    // Layout and paint performed while rebuilding the retained scene already
    // capture the resulting widget geometry. Suppress the redundant frame
    // invalidations generated by setBounds() during that same pass.
    private bool _buildingBase;
    private bool _sceneStructureDirty = true;
    private bool _frameDirty = true;
    private bool _nativeResizeActive;
    private bool _resizeProxyActive;
    private bool _resizeProxyOneShotActive;
    private bool _resizeRenderExactNow;
    private bool _resizeExactDirty;
    private bool _resizeFinalFramePending;
    private bool _resizeFinalizePending;
    private double _resizeExactAccumulator;
    private ulong _liveResizeExactFrames;
    private long _maxLiveSceneMicros;
    private long _maxLiveRenderMicros;
    private bool _profileNextResizeFrame;
    private long _lastLayoutMicros;
    private long _lastPaintMicros;
    private long _lastSceneMicros;
    private long _lastRenderMicros;
    private CompositorStats _compositorStats;
    private ulong _nativeTickCount;
    private RenderBackend _renderer;
    private RenderStartup _rendererStartup;
    private bool _closing;
    private string _rendererFallbackReason;
    private FrameTraceEntry[] _frameTrace;
    private ResizeTraceEntry[] _resizeTrace;
    private bool _frameTraceActive;
    private MonoTime _frameTraceStart;
    private ulong _frameSerial;
    private Widget _root;
    private Widget _focused;
    private Widget _hovered;
    bool delegate(ref Event) globalKeyHandler;
    // Set for the release that follows a consumed dropdown-toggle press, so the
    // mouse-up does not re-hover (and re-light) the anchor the click closed.
    private bool _suppressHoverRefresh;
    private Widget _captured;
    private Widget _dragTarget;
    private Widget _nativeScrollSource;
    private bool _nativeFocused = true;
    private bool _syntheticPointerActive;
    private Widget _lastClickTarget;
    private MouseButton _lastClickButton;
    private long _lastClickTime;
    private Point _lastClickPosition;
    private int _clickCount;
    // Click count captured on press, re-published on the matching release so
    // widgets can detect double-clicks in onMouseUp (e.g. desktop icons, list
    // rows). Without this the up event kept its default clickCount of 1.
    private int _pressClickCount = 1;
    private Widget _pressClickTarget;
    private MouseButton _pressClickButton;

    bool delegate() onCloseRequested;
    /// Serialized non-rendering application work, including during live resize.
    void delegate(double) applicationService;
    /** Completed render submission; this does not measure display scanout. */
    void delegate() afterPaintSubmitted;

    void delegate() serviceWake() { return _native.serviceWake(); }

    override void onNativeService()
    {
        if (applicationService !is null) applicationService(0.0);
    }

    this(WindowOptions options, Theme theme = Theme.light())
    {
        _options = options;
        const rendererOverride = environment.get("AURORA_RENDERER", "");
        if (rendererOverride == "software") _options.renderer = RendererPreference.software;
        else if (rendererOverride == "vulkan") _options.renderer = RendererPreference.vulkan;
        const fontRenderOverride = environment.get("AURORA_FONT_RENDER_MODE", "");
        if (fontRenderOverride == "smooth") _options.fontRenderMode = FontRenderMode.smooth;
        else if (fontRenderOverride == "sharp") _options.fontRenderMode = FontRenderMode.sharp;
        applyBooleanOverride("AURORA_VSYNC", _options.vsync);
        applyBooleanOverride("AURORA_LOW_LATENCY", _options.lowLatency);
        applyBooleanOverride("AURORA_SYNC_DRAG_POINTER",
            _options.synchronizedDragPointer);
        applyBooleanOverride("AURORA_FULLSCREEN", _options.startFullscreen);
        _theme = theme;
        _clientSize = Size(maxInt(1, _options.width), maxInt(1, _options.height));
        _framebufferSize = _clientSize;
        _displayScale = DisplayScale.init;
        _fonts = new FontSystem(_options.uiFontPath, _options.monospaceFontPath,
            _options.fontRenderMode);
        applyThemeFonts();
        _baseDrawList = new DrawList(_fonts);
        _pointerDrawList = new DrawList(_fonts);
        _resizeProxyDrawList = new DrawList(_fonts);
        _scene = new RenderScene();
        _resizeProxyScene = new RenderScene();
        _native = new PlatformWindow(_options, this);
        synchronizeNativeMetrics();
        // Loading Vulkan before Win32/DWM initialization makes the two
        // drivers contend for the process loader lock. Overlap the Vulkan
        // work with scene construction and the first paint instead.
        _rendererStartup = RenderStartup.start(_options);
        scope (failure) if (_rendererStartup !is null) _rendererStartup.discard();
        if (_rendererStartup !is null)
            _renderer = new SoftwareRenderer(_framebufferSize, true);
        else
            _renderer = createRenderBackend(_options, _native, _framebufferSize,
                _rendererFallbackReason);
    }

    Surface surface()
    {
        ensureScene();
        if (_snapshot is null)
            _snapshot = new Surface(_framebufferSize.width, _framebufferSize.height);
        else _snapshot.resize(_framebufferSize.width, _framebufferSize.height);
        SoftwareRenderer.renderSceneInto(_scene, _snapshot);
        return _snapshot;
    }

    NativeWindow nativeWindow() @safe pure nothrow @nogc { return _native; }
    Widget root() @safe pure nothrow @nogc { return _root; }
    Widget focusedWidget() @safe pure nothrow @nogc { return _focused; }
    override FontSystem fontSystem() @safe pure nothrow @nogc { return _fonts; }
    Size logicalClientSize() const @safe pure nothrow @nogc { return _clientSize; }
    Size designedClientSize() const @safe pure nothrow @nogc
    {
        return Size(_options.width, _options.height);
    }
    Size framebufferSize() const @safe pure nothrow @nogc { return _framebufferSize; }
    DisplayScale displayScale() const @safe pure nothrow @nogc { return _displayScale; }
    bool windowBounds(out Rect bounds)
    {
        bounds = Rect.init;
        return _native !is null && _native.windowBounds(bounds);
    }

    bool setWindowPosition(Point logicalPosition)
    {
        return _native !is null && _native.setWindowPosition(logicalPosition);
    }

    bool redrawWindow()
    {
        return _native !is null && _native.redrawWindow();
    }

    bool queryPointerScreenPosition(out PointF position)
    {
        return _native !is null && _native.queryPointerScreenPosition(position);
    }

    /** Work area of the monitor under a screen point, in logical units. */
    bool queryWorkArea(Point screenPoint, out Rect workArea)
    {
        return _native !is null && _native.queryWorkArea(screenPoint, workArea);
    }

    /** Move and resize the top-level window to the given logical outer bounds. */
    bool setWindowBounds(Rect logicalBounds)
    {
        return finishBoundsChange(_native !is null && _native.setWindowBounds(logicalBounds));
    }

    bool windowPlacement(out NativeWindowPlacement placement)
    {
        return _native !is null && _native.windowPlacement(placement);
    }

    bool setWindowPlacement(NativeWindowPlacement placement)
    {
        return finishBoundsChange(_native !is null && _native.setWindowPlacement(placement));
    }

    private bool finishBoundsChange(bool completed)
    {
        if (completed || !_preparedViewFrame) return completed;
        // A rejected native transaction leaves the old view live. Cancel the
        // target GPU surface before destroying its HWND, and rebuild the old
        // layout rather than painting the prepared target into the old bounds.
        auto presentation = cast(PreparedPresentationBackend) _renderer;
        if (presentation !is null) presentation.cancelPresentationScene();
        _native.cancelPresentation();
        _preparedViewFrame = false;
        _layoutMotion.active = false;
        _layoutMotionCommitted = false;
        synchronizeNativeMetrics();
        _root.setBounds(Rect(0, 0, _clientSize.width, _clientSize.height));
        _baseDirty = true;
        requestFrame();
        return false;
    }

    /**
     * Lay out and rasterize the exact target-size frame before the native
     * window changes size. WM_SIZE then presents this surface before paying for
     * a renderer/swapchain rebuild, eliminating the stale-pixel stretch.
     */
    bool prepareResizeFrame(Rect targetBounds, NativeWindowPlacement placement = NativeWindowPlacement.init)
    {
        if (_root is null || targetBounds.width <= 0 || targetBounds.height <= 0)
            return false;
        // A new caption action may interrupt the 180 ms content motion. Finish
        // the earlier compositor ownership transfer before preparing another
        // source, without making every animation tick wait on the compositor.
        if (_retiredViewResources)
        {
            auto prior = cast(PreparedPresentationBackend) _renderer;
            if (prior !is null && _native.presentationCommitComplete() &&
                prior.finishPresentationCommit())
            {
                _native.releaseRetiredPresentations();
                _retiredViewResources = false;
            }
        }
        const targetSize = Size(targetBounds.width, targetBounds.height);
        auto targetFramebuffer = _displayScale.logicalToPhysical(targetSize);
        const currentSurface = _native.nativeSurfaceInfo();
        auto phaseStarted = MonoTime.currTime;
        auto targetSurface = _native.preparePresentation(targetBounds, placement, targetFramebuffer);
        _prepareNativeMicros = (MonoTime.currTime - phaseStarted).total!"usecs";
        const stagedView = targetSurface.handleB != currentSurface.handleB;
        if (targetFramebuffer.width <= 0 || targetFramebuffer.height <= 0)
            return false;
        // Scene generation uses these extents for its viewport and clip stack.
        // Changing only the root bounds leaves the scene at the OLD size;
        // renderSceneInto then even shrinks the target surface back to it.
        // Keep native/client state unchanged until the actual WM_SIZE commit.
        const previousClientSize = _clientSize;
        const previousFramebufferSize = _framebufferSize;
        scope (exit)
        {
            _clientSize = previousClientSize;
            _framebufferSize = previousFramebufferSize;
        }
        _clientSize = targetSize;
        _framebufferSize = targetFramebuffer;
        if (_options.backgroundFirstTransitions && targetSize != previousClientSize &&
            !_nativeResizeActive && _root.topmostPopupSurface() is null)
        {
            const previousLayout = _layoutMotion.active ? _layoutMotion.layoutSize() : previousClientSize;
            _layoutMotion.begin(previousLayout, targetSize,
                Size(_options.minWidth, _options.minHeight));
            ++_layoutMotionId;
            _layoutMotionCommitted = false;
        }
        _root.setBounds(Rect(0, 0, targetSize.width, targetSize.height));
        _baseDirty = true;
        _frameDirty = true;
        phaseStarted = MonoTime.currTime;
        ensureScene();
        _prepareSceneMicros = (MonoTime.currTime - phaseStarted).total!"usecs";
        auto preparedBackend = cast(PreparedResizeBackend) _renderer;
        auto presentationBackend = cast(PreparedPresentationBackend) _renderer;
        if (stagedView && presentationBackend !is null && preparedBackend !is null)
        {
            phaseStarted = MonoTime.currTime;
            if (!presentationBackend.preparePresentationScene(_scene, targetSurface) ||
                !preparedBackend.presentPreparedResize())
            {
                _resizePreparationFallbackReason = preparedBackend.resizePreparationFallbackReason();
                presentationBackend.cancelPresentationScene();
                _native.cancelPresentation();
                _layoutMotion.active = false;
                _baseDirty = true;
                return false;
            }
            _preparedViewFrame = true;
            _preparedViewQueuedAt = MonoTime.currTime;
            _prepareGpuMicros = (MonoTime.currTime - phaseStarted).total!"usecs";
            _preparedResizeSize = targetSize;
            _resizePreparationFallbackReason = "";
            phaseStarted = MonoTime.currTime;
            _native.markPresentationReady();
            _prepareDwmMicros = (MonoTime.currTime - phaseStarted).total!"usecs";
            const capturePrefix = environment.get("AURORA_RESIZE_CAPTURE_PREFIX", "");
            if (capturePrefix.length)
            {
                auto capture = new Surface(targetFramebuffer.width, targetFramebuffer.height);
                SoftwareRenderer.renderSceneInto(_scene, capture);
                capture.savePpm(capturePrefix ~ "-" ~ to!string(targetSize.width) ~
                    "x" ~ to!string(targetSize.height) ~ ".ppm");
            }
            return true;
        }
        if (stagedView && !hardwareAccelerated())
        {
            auto surface = new Surface(targetFramebuffer.width, targetFramebuffer.height);
            SoftwareRenderer.renderSceneInto(_scene, surface);
            _native.present(surface.pixels(), surface.width(), surface.height());
            _preparedViewFrame = true;
            _preparedViewQueuedAt = MonoTime.currTime;
            _preparedResizeSize = targetSize;
            _native.markPresentationReady();
            return true;
        }
        if (stagedView) _native.cancelPresentation();
        _preparedResizeGpu = preparedBackend !is null &&
            preparedBackend.prepareResizeScene(_scene);
        _resizePreparationFallbackReason = _preparedResizeGpu ? "" :
            (preparedBackend !is null ? preparedBackend.resizePreparationFallbackReason() :
                "The selected renderer does not support GPU resize preparation");
        _preparedResizeSize = targetSize;
        const capturePrefix = environment.get("AURORA_RESIZE_CAPTURE_PREFIX", "");
        if ((_preparedResizeGpu || _preparedViewFrame) && !capturePrefix.length) return true;
        auto surface = new Surface(targetFramebuffer.width,
            targetFramebuffer.height);
        SoftwareRenderer.renderSceneInto(_scene, surface);
        if (capturePrefix.length)
            surface.savePpm(capturePrefix ~ "-" ~ to!string(targetSize.width) ~
                "x" ~ to!string(targetSize.height) ~ ".ppm");
        if (_preparedResizeGpu || _preparedViewFrame) return true;
        _preparedResizeSurface = surface;
        _preparedResizeSize = targetSize;
        return true;
    }



    /** Set the minimum logical client size; unsupported backends return false. */
    bool setMinimumSize(int width, int height)
    {
        return _native !is null && _native.setMinimumSize(width, height);
    }

    /** Re-apply the native frame colors after a light/dark theme toggle. */
    void setFrameDark(bool dark)
    {
        if (_native !is null) _native.setFrameDark(dark);
    }
    /** Replace the application icon of this live window. */
    bool setIconPath(string path)
    {
        return _native !is null && _native.setIconPath(path);
    }
    string rendererName() const { return _renderer is null ? "None" : _renderer.name(); }
    bool rendererPending() const { return _rendererStartup !is null; }
    bool hardwareAccelerated() const { return _renderer !is null && _renderer.hardwareAccelerated(); }
    bool rendererSupportsLiveResizeScaling() const
    {
        return liveResizeScalingSupported();
    }
    string rendererFallbackReason() const { return _rendererFallbackReason; }
    string resizePreparationFallbackReason() const { return _resizePreparationFallbackReason; }
    void startFrameTrace()
    {
        _frameTrace = null;
        _resizeTrace = null;
        _frameTraceStart = MonoTime.currTime;
        _frameTraceActive = true;
    }

    const(FrameTraceEntry[]) frameTrace() const { return _frameTrace; }
    const(ResizeTraceEntry[]) resizeTrace() const { return _resizeTrace; }
    void stopFrameTrace() { _frameTraceActive = false; }

    private void recordFrameTrace(bool exact, long sceneMicros = 0,
        long renderMicros = 0, Size sourceSize = Size.init,
        bool prepared = false, string presentation = "", bool visibleCommit = false)
    {
        if (!_frameTraceActive) return;
        ++_frameSerial;
        const elapsed = (MonoTime.currTime - _frameTraceStart).total!"usecs";
        Rect outer;
        if (_native is null || !_native.windowBounds(outer)) outer = Rect.init;
        if (sourceSize.empty()) sourceSize = _framebufferSize;
        const sceneSize = _scene is null ? Size.init : _scene.viewport;
        auto preparedBackend = cast(PreparedResizeBackend) _renderer;
        const capacity = preparedBackend is null ? sourceSize : preparedBackend.presentationCapacity();
        exact = exact && sourceSize == _framebufferSize &&
            sceneSize == _framebufferSize;
        _frameTrace ~= FrameTraceEntry(elapsed, _clientSize.width,
            _clientSize.height, outer.x, outer.y, outer.width, outer.height,
            _nativeResizeActive, exact, _frameSerial, sceneMicros,
            renderMicros, sourceSize.width, sourceSize.height,
            sceneSize.width, sceneSize.height, prepared,
            presentation.length ? presentation : rendererName(),
            _layoutMotionId, _layoutMotion.progress, _paintLayoutSize.width,
            _paintLayoutSize.height, _baseRevision, capacity.width, capacity.height,
            canvasBackground().argb(), visibleCommit ?
                (_preparedViewQueuedAt - _frameTraceStart).total!"usecs" : elapsed,
            visibleCommit ? "visible-commit" : "queue-present", _lastLayoutMicros,
            _lastPaintMicros, _prepareNativeMicros, _prepareSceneMicros,
            _prepareGpuMicros, _prepareDwmMicros);
    }

    private void recordResizeTrace(Size oldSize, Size oldFramebuffer)
    {
        if (!_frameTraceActive) return;
        Rect outer;
        if (_native is null || !_native.windowBounds(outer)) outer = Rect.init;
        _resizeTrace ~= ResizeTraceEntry(
            (_frameTraceStart - MonoTime.currTime).total!"usecs" * -1,
            oldSize.width, oldSize.height, _clientSize.width,
            _clientSize.height, _framebufferSize.width,
            _framebufferSize.height, outer.width, outer.height,
            _nativeResizeActive, _resizeProxyActive);
    }

    RendererStats rendererStats() const
    {
        return _renderer is null ? RendererStats.init : _renderer.stats();
    }

    ulong nativeTickCount() const { return _nativeTickCount; }

    string rendererDeferralReason() const
    {
        auto progress = cast(const(FrameProgressBackend)) _renderer;
        return progress is null ? "" : progress.frameDeferralReason();
    }

    int rendererDeferralCode() const
    {
        auto progress = cast(const(FrameProgressBackend)) _renderer;
        return progress is null ? 0 : progress.frameDeferralCode();
    }

    void resetRendererStats()
    {
        if (_renderer !is null) _renderer.resetStats();
    }

    CompositorStats compositorStats() const @safe pure nothrow @nogc
    {
        return _compositorStats;
    }

    void resetCompositorStats() @safe nothrow @nogc
    {
        _compositorStats = CompositorStats.init;
    }

    /// Micros spent in the last base-tree layout pass (diagnostics/tests).
    long lastBaseLayoutMicros() const @safe pure nothrow @nogc
    {
        return _lastLayoutMicros;
    }

    /// Micros spent in the last base-tree paint pass (diagnostics/tests).
    long lastBasePaintMicros() const @safe pure nothrow @nogc
    {
        return _lastPaintMicros;
    }

    /// Micros spent building the last scene (diagnostics/tests).
    long lastSceneMicros() const @safe pure nothrow @nogc
    {
        return _lastSceneMicros;
    }

    /// Micros spent rendering the last scene (diagnostics/tests).
    long lastRenderMicros() const @safe pure nothrow @nogc
    {
        return _lastRenderMicros;
    }

    void setRoot(Widget widget)
    {
        if (_root !is null)
        {
            detachSubtree(_root);
            _root.attachHost(null);
        }
        _root = widget;
        _layerCaches = null;
        _orderedLayers.length = 0;
        _layerScratch.length = 0;
        _sceneStructureDirty = true;
        _nextLayerId = 1;
        if (_root !is null)
        {
            _root.attachHost(this);
            _root.setBounds(Rect(0, 0, _clientSize.width, _clientSize.height));
            _root.layoutTree();
        }
        invalidate();
    }

    void setTheme(Theme value)
    {
        _theme = value;
        applyThemeFonts();
        invalidate();
    }

    void setFonts(FontFace ui, FontFace monospace = null)
    {
        _fonts.setFaces(ui, monospace);
        _theme.uiFont = _fonts.uiFace;
        _theme.monospaceFont = _fonts.monospaceFace;
        invalidate();
    }

    void setFontRenderMode(FontRenderMode mode)
    {
        _options.fontRenderMode = mode;
        _fonts.setRenderMode(mode);
        invalidate();
    }

    /** Add an ordered fallback face for complete grapheme clusters. */
    bool addFontFallback(FontRole role, FontFace face)
    {
        const added = _fonts.addFallback(role, face);
        if (added) invalidate();
        return added;
    }

    /** Load and add an ordered fallback face from an sfnt/TTC file. */
    bool addFontFallback(FontRole role, string path, uint faceIndex = 0)
    {
        const added = _fonts.addFallback(role, path, faceIndex);
        if (added) invalidate();
        return added;
    }

    void setTitle(string title)
    {
        _native.setTitle(title);
    }

    /** True when the native operating-system frame is shown. */
    bool decorated()
    {
        return _native !is null && _native.decorated();
    }

    /** Change native decoration without recreating the window. */
    bool setDecorated(bool value)
    {
        if (_native is null) return false;
        const changed = _native.setDecorated(value);
        if (changed)
        {
            invalidate();
            _native.invalidate();
        }
        return changed;
    }

    /** Enter or leave native monitor fullscreen without changing widget coordinates. */
    void setFullscreen(bool value)
    {
        if (_native is null || _native.fullscreen() == value) return;
        _options.startFullscreen = value;
        _native.setFullscreen(value);
        invalidate();
    }

    bool fullscreen() const
    {
        return _native !is null && _native.fullscreen();
    }

    void toggleFullscreen()
    {
        setFullscreen(!fullscreen());
    }

    /** Minimize the window to the taskbar; false when unsupported. */
    bool minimize()
    {
        return _native !is null && _native.minimize();
    }

    /** Restore a minimized window; false when unsupported. */
    bool restore()
    {
        return _native !is null && _native.restore();
    }

    bool probePresentationLifecycle()
    {
        return _native !is null && _native.probePresentationLifecycle();
    }

    bool probePresentationPause(uint milliseconds)
    {
        return _native !is null && _native.probePresentationPause(milliseconds);
    }

    /** True when the window is currently minimized. */
    bool isMinimized()
    {
        return _native !is null && _native.isMinimized();
    }

    /**
     * Desktop shells set this so a stray Win+D / "Show desktop" cannot minimize
     * the shell into an unrecoverable last frame. Returns false when the
     * backend does not support it.
     */
    bool setPreventMinimize(bool prevent)
    {
        return _native !is null && _native.setPreventMinimize(prevent);
    }

    /** True when minimize requests are ignored. */
    bool preventMinimize()
    {
        return _native !is null && _native.preventMinimize();
    }

    /** Hide or show the window (minimize-to-tray); false when unsupported. */
    bool setVisible(bool visible)
    {
        return _native !is null && _native.setVisible(visible);
    }

    int run()
    {
        if (_root !is null)
        {
            _root.setBounds(Rect(0, 0, _clientSize.width, _clientSize.height));
            _root.layoutTree();
        }
        // Win32 can retain a Vulkan presentation while its HWND is hidden.
        // Build that first complete frame before exposing the client area so
        // DWM never has to compose an uninitialized window surface. Native
        // backends where hidden presentation is not reliable simply return
        // false and continue through their existing first-paint path.
        _native.prepareFirstFrame(canvasBackground());
        _native.show();
        invalidate();
        return _native.run();
    }

    void close()
    {
        _native.close();
    }

    override bool beginSystemMove()
    {
        return _native !is null && _native.beginSystemMove();
    }

    void saveScreenshot(string path)
    {
        surface().savePpm(path);
    }

    /** Render the whole scene to a full offscreen image without native state. */
    void saveSceneScreenshot(string path, Size logicalSize, DisplayScale scale)
    {
        if (_root is null || logicalSize.width <= 0 || logicalSize.height <= 0)
        {
            saveScreenshot(path);
            return;
        }
        const framebufferSize = scale.logicalToPhysical(logicalSize);
        auto drawList = new DrawList(_fonts);
        drawList.reset(logicalSize, framebufferSize, scale,
            _theme.windowBackground);
        const oldBounds = _root.bounds();
        _root.setBounds(Rect(0, 0, logicalSize.width, logicalSize.height));
        _root.layoutTree();
        auto canvas = Canvas(drawList, logicalSize.width, logicalSize.height);
        _root.paintTree(canvas);
        auto scene = new RenderScene();
        scene.reset(drawList, 1, framebufferSize);
        auto image = new Surface(framebufferSize.width, framebufferSize.height);
        SoftwareRenderer.renderSceneInto(scene, image);
        image.savePpm(path);
        _root.setBounds(oldBounds);
        _root.layoutTree();
    }

    /** Diagnostic replay of live layout geometry; never changes native bounds. */
    void saveLayoutScreenshot(string path, Size viewport, Size layout)
    {
        auto list = new DrawList(_fonts);
        list.reset(viewport, _displayScale.logicalToPhysical(viewport),
            _displayScale, canvasBackground());
        scope (exit)
        {
            _root.setBounds(Rect(0, 0, _clientSize.width, _clientSize.height));
            _root.layoutTree();
            invalidate();
        }
        layoutForFrame(viewport, layout);
        auto canvas = Canvas(list, viewport.width, viewport.height);
        _root.paintTree(canvas);
        auto scene = new RenderScene();
        scene.reset(list, 1, _displayScale.logicalToPhysical(viewport));
        auto image = new Surface(scene.viewport.width, scene.viewport.height);
        SoftwareRenderer.renderSceneInto(scene, image);
        image.savePpm(path);
    }

    override const(Theme) currentTheme() const
    {
        return _theme;
    }

    override void invalidate()
    {
        // Widget layout calls setBounds() throughout the tree. During the
        // current base rebuild those changes are painted immediately below, so
        // requesting another full frame would only repeat the same work. Layer
        // caches are still marked dirty and will be rebuilt later in this pass.
        if (_buildingBase)
        {
            foreach (cache; _layerCaches)
                cache.dirty = true;
            return;
        }

        _baseDirty = true;
        foreach (cache; _layerCaches)
            cache.dirty = true;
        requestFrame();
    }

    override void invalidateWidget(Widget widget)
    {
        if (widget is null)
        {
            invalidate();
            return;
        }
        auto layer = widget.compositorRoot();

        // Bounds changes raised by layout are already represented by the base
        // draw list being recorded and by the retained layers built afterward.
        // Do not leave a second full-window frame queued behind this one.
        if (_buildingBase)
        {
            if (layer !is null)
                layerCache(layer).dirty = true;
            return;
        }

        if (layer is null)
            _baseDirty = true;
        else
            layerCache(layer).dirty = true;
        requestFrame();
    }

    override void invalidateTransform(Widget widget)
    {
        // A transform-only invalidation is valid only for a retained layer.
        // Fall back to normal content invalidation for ordinary widgets.
        if (widget is null || widget.compositorRoot() is null)
        {
            invalidateWidget(widget);
            return;
        }
        if (_buildingBase) return;
        requestFrame();
    }

    override void invalidateComposition()
    {
        _sceneStructureDirty = true;
        if (_buildingBase) return;
        requestFrame();
    }

    private void requestFrame()
    {
        _frameDirty = true;
        if (_native !is null)
            _native.invalidate();
    }

    override void requestFocus(Widget widget)
    {
        if (widget is _focused) return;
        if (_focused !is null)
            _focused.setFocusedInternal(false);
        _focused = widget;
        if (_focused !is null && _nativeFocused)
            _focused.setFocusedInternal(true);
    }

    override void captureMouse(Widget widget)
    {
        _captured = widget;
        beginSynchronizedPointer();
        if (continuousPointerFrames()) requestFrame();
    }

    override void releaseMouse(Widget widget)
    {
        if (_captured is widget)
        {
            endSynchronizedPointer();
            _captured = null;
            requestFrame();
        }
    }

    private void beginSynchronizedPointer()
    {
        // Hide the native cursor ONLY when the Aurora-rendered overlay will
        // actually replace it: the overlay is gated on _systemCursorVisible in
        // ensureScene(). Hiding the native cursor while the overlay is disabled
        // makes the mouse vanish for the whole drag.
        if (!_systemCursorVisible ||
            !_options.lowLatency || !_options.synchronizedDragPointer ||
            _captured is null || !_captured.wantsContinuousPointerFrames() ||
            _native is null || !_native.setPointerVisible(false))
            return;
        _synchronizedPointerActive = true;
        PointF queried;
        // A backend may report success with a meaningless position (headless
        // returns NaN until a test pins it). Fall back to the last position
        // seen on the event stream so the layer never sits at NaN.
        if (!_native.queryPointerPosition(queried) || queried.x.isNaN ||
            queried.y.isNaN)
            queried = _hasLastPointerPosition ? _lastPointerPosition :
                _captured.preciseGlobalOrigin();
        _pointerPosition = queried;
        _lastPointerPosition = _pointerPosition;
        _hasLastPointerPosition = true;
        requestFrame();
    }

    private void endSynchronizedPointer()
    {
        if (!_synchronizedPointerActive) return;
        _synchronizedPointerActive = false;
        if (_native !is null) _native.setPointerVisible(true);
        requestFrame();
    }

    private bool continuousPointerFrames() const @safe pure nothrow @nogc
    {
        return _options.lowLatency && _captured !is null &&
            _captured.wantsContinuousPointerFrames();
    }

    override void updateCursor(CursorKind cursor)
    {
        setActiveCursor(cursor);
    }

    /** Show/hide the Aurora-rendered system cursor overlay. */
    void setSystemCursorVisible(bool value)
    {
        if (_systemCursorVisible == value) return;
        _systemCursorVisible = value;
        // Toggling the overlay mid-drag must keep exactly one cursor visible:
        // turning it off restores the native cursor; turning it on hands the
        // drag back to the Aurora-rendered pointer.
        if (!value)
            endSynchronizedPointer();
        else
            beginSynchronizedPointer();
        requestFrame();
    }

    bool systemCursorVisible() const @safe pure nothrow @nogc
    {
        return _systemCursorVisible;
    }

    /**
     * Single funnel for every cursor change. The native host cursor and the
     * Aurora-rendered synchronized pointer show the same kind, so a drag
     * never visibly swaps cursor styles mid-gesture.
     */
    CursorKind pointerCursor() const @safe pure nothrow @nogc
    {
        return _pointerCursor;
    }

    private void setActiveCursor(CursorKind cursor)
    {
        if (_native !is null) _native.setCursor(cursor);
        if (_pointerCursor != cursor)
        {
            _pointerCursor = cursor;
            // Force the pointer layer to rebuild with the new artwork.
            _pointerLayerBuilt = false;
        }
    }

    override void bringToFront(Widget widget)
    {
        if (_root is null || widget is null) return;
        auto layer = widget.compositorRoot();
        if (layer !is null && layer.parent() !is null)
        {
            layer.parent().bringChildToFront(layer);
            return;
        }
        auto top = widget;
        while (top.parent() !is null && top.parent() !is _root)
            top = top.parent();
        if (top.parent() is _root)
            _root.bringChildToFront(top);
    }

    override void closeHostWindow()
    {
        close();
    }

    override void synchronizeVerticalScrollInfo(Widget source, int position,
        int maximum, int pageSize)
    {
        if (_native is null || source is null || source.host() !is this)
            return;
        // Establish an initial HWND range before the first pointer event. Once
        // routing selects a source, sibling controls cannot overwrite it while
        // they animate or relayout.
        if (_nativeScrollSource is null)
            _nativeScrollSource = source;
        if (source is _nativeScrollSource)
            _native.setVerticalScrollInfo(position, maximum, pageSize);
    }

    override DragAction beginDrag(Widget source, DragPayload payload,
        DragActions allowedActions)
    {
        if (_native is null || source is null || source.host() !is this ||
            payload.empty())
            return DragAction.none;
        endSynchronizedPointer();
        _captured = null;
        return _native.beginDrag(payload.duplicate(), allowedActions);
    }

    override void detachSubtree(Widget subtree)
    {
        if (subtree is null) return;
        if (subtree.containsWidget(_focused))
            requestFocus(null);
        if (subtree.containsWidget(_captured))
        {
            endSynchronizedPointer();
            _captured = null;
        }
        if (subtree.containsWidget(_hovered))
        {
            if (_hovered !is null) _hovered.setHoveredInternal(false);
            _hovered = null;
            setActiveCursor(CursorKind.arrow);
        }
        if (subtree.containsWidget(_dragTarget))
            _dragTarget = null;
        if (subtree.containsWidget(_nativeScrollSource))
            _nativeScrollSource = null;
        if (subtree.containsWidget(_lastClickTarget))
        {
            _lastClickTarget = null;
            _clickCount = 0;
        }
    }

    override bool onNativePaint()
    {
        if (_preparedViewFrame && _preparedResizeSize == _clientSize)
        {
            _preparedViewFrame = false;
            _retiredViewResources = true;
            recordFrameTrace(true, 0, 0, _framebufferSize, true,
                hardwareAccelerated() ? "Vulkan" : "GDI", true);
            if (!hardwareAccelerated())
            {
                _renderer.resize(_framebufferSize);
                _native.releaseRetiredPresentations();
                _retiredViewResources = false;
            }
            startLayoutMotion();
            _baseDirty = true;
            requestFrame();
            return true;
        }
        if (_preparedResizeGpu && _preparedResizeSize == _clientSize)
        {
            _preparedResizeGpu = false;
            const presentStarted = MonoTime.currTime;
            const completed = (cast(PreparedResizeBackend) _renderer)
                .presentPreparedResize();
            const presentMicros = (MonoTime.currTime - presentStarted).total!"usecs";
            if (completed) recordFrameTrace(true, 0, presentMicros,
                _framebufferSize, true, "Vulkan");
            if (completed) startLayoutMotion();
            _baseDirty = true;
            requestFrame();
            return completed;
        }
        if (_preparedResizeSurface !is null &&
            _preparedResizeSize == _clientSize)
        {
            auto surface = _preparedResizeSurface;
            _preparedResizeSurface = null;
            _native.present(surface.pixels(), surface.width(), surface.height());
            recordFrameTrace(true, 0, 0, surface.size(), true, "GDI");
            startLayoutMotion();
            if (_renderer !is null)
                _renderer.resize(_framebufferSize);
            _baseDirty = true;
            requestFrame();
            return true;
        }

        // Surface-maintenance WSI stretches the current Vulkan image without
        // application work. Software and older Vulkan drivers use the cached
        // native snapshot below for the same always-filled result. A PURE MOVE
        // must NOT take this path: nothing needs stretching, and the repositioned
        // window exposes previously off-screen regions the stretched image would
        // leave black. A move keeps presenting the real scene every tick.
        if ((_nativeResizeActive || _resizeProxyOneShotActive) &&
            _resizeProxyActive && !_resizeRenderExactNow)
        {
            const completed = renderResizeProxyFrame();
            if (_resizeProxyOneShotActive)
            {
                _resizeProxyOneShotActive = false;
                scheduleOneShotResizeExactFrame();
            }
            if (completed) recordFrameTrace(false);
            return completed;
        }

        const sceneStarted = MonoTime.currTime;
        ensureScene();
        const sceneMicros = (MonoTime.currTime - sceneStarted).total!"usecs";
        const exactResizeFrame = _resizeRenderExactNow;
        const renderStarted = MonoTime.currTime;
        const completed = renderSceneToNative(_scene);
        if (completed && afterPaintSubmitted !is null) afterPaintSubmitted();
        const renderMicros = (MonoTime.currTime - renderStarted).total!"usecs";
        if (completed) recordFrameTrace(true, sceneMicros,
            renderMicros);
        _lastSceneMicros = sceneMicros;
        _lastRenderMicros = renderMicros;
        if (_nativeResizeActive && exactResizeFrame)
        {
            if (sceneMicros > _maxLiveSceneMicros)
                _maxLiveSceneMicros = sceneMicros;
            if (renderMicros > _maxLiveRenderMicros)
                _maxLiveRenderMicros = renderMicros;
        }
        if (completed && _profileNextResizeFrame)
        {
            _profileNextResizeFrame = false;
            setTitle(_options.title ~ " [resize-profile scene_us=" ~
                sceneMicros.to!string ~ " layout_us=" ~ _lastLayoutMicros.to!string ~
                " paint_us=" ~ _lastPaintMicros.to!string ~
                " render_us=" ~ renderMicros.to!string ~
                " live_frames=" ~ _liveResizeExactFrames.to!string ~
                " live_max_us=" ~ _maxLiveSceneMicros.to!string ~ "," ~
                _maxLiveRenderMicros.to!string ~ "]");
        }
        if (completed && _resizeFinalFramePending && !_nativeResizeActive)
        {
            _resizeFinalFramePending = false;
            _resizeFinalizePending = true;
        }
        if (completed && exactResizeFrame)
        {
            if (_nativeResizeActive) ++_liveResizeExactFrames;
            _resizeRenderExactNow = false;
            _resizeProxyActive = false;
        }
        if (!completed && _resizeProxyActive)
        {
            _resizeRenderExactNow = false;
            return renderResizeProxyFrame();
        }
        return completed && !continuousPointerFrames();
    }

    private bool renderSceneToNative(RenderScene scene)
    {
        bool completed;
        try
            completed = _renderer.renderScene(scene);
        catch (Exception error)
        {
            if (_options.renderer != RendererPreference.automatic ||
                _renderer is null || !_renderer.hardwareAccelerated())
                throw error;
            switchToSoftwareRenderer(error.msg);
            completed = _renderer.renderScene(scene);
        }
        // W1: NOT_READY, TIMEOUT, OUT_OF_DATE and a non-drawable surface are
        // normal presentation backpressure. Keep the hardware scene pending.
        // Only a reported backend exception above establishes fallback reason.
        if (!completed) return false;
        auto software = _renderer.softwareSurface();
        if (software !is null)
            _native.present(software.pixels(), software.width(), software.height());
        return true;
    }

    private void switchToSoftwareRenderer(string reason)
    {
        if (_renderer !is null) _renderer.shutdown();
        _rendererFallbackReason = reason;
        _renderer = new SoftwareRenderer(_framebufferSize);
    }

    private void advanceRendererStartup()
    {
        // A prepared resize, presentation swap or retained reflow must finish
        // on its original backend. Re-read the current framebuffer on handoff.
        if (_nativeResizeActive || _resizeProxyOneShotActive || _preparedViewFrame ||
            _layoutMotion.active || _closing) return;
        try
        {
            auto backend = _rendererStartup.poll(_native, _framebufferSize);
            if (backend is null) return;
            _renderer.shutdown();
            _renderer = backend;
            requestFrame();
        }
        catch (Exception error)
        {
            _rendererFallbackReason = error.msg;
            _rendererStartup.discard();
        }
        _rendererStartup = null;
    }

    override void onNativeTick(double deltaSeconds)
    {
        ++_nativeTickCount;
        if (_rendererStartup !is null) advanceRendererStartup();
        if (_retiredViewResources && !_preparedViewFrame && !_layoutMotion.active)
        {
            auto presentation = cast(PreparedPresentationBackend) _renderer;
            if (presentation !is null && _native.presentationCommitComplete() &&
                presentation.finishPresentationCommit())
            {
                _native.releaseRetiredPresentations();
                _retiredViewResources = false;
            }
        }
        // The first frame can report a NaN delta (uninitialised performance
        // counter on some drivers/platforms). A single NaN would poison every
        // `accumulator += delta` timer for the rest of the session (NaN is
        // contagious), freezing clocks, animations, autosaves and polling.
        if (deltaSeconds != deltaSeconds || deltaSeconds < 0.0)
            deltaSeconds = 0.0;
        // Application ticks can perform arbitrary work (decoding, polling,
        // layout invalidation). Do not let that work run inside Win32's modal
        // border-drag loop; the exact scene catches up after sizing ends.
        if (applicationService !is null) applicationService(deltaSeconds);
        if (!_nativeResizeActive && _root !is null)
            _root.tickTree(deltaSeconds);
        if (_layoutMotionCommitted && _layoutMotion.active)
        {
            _layoutMotion.advanceTo((MonoTime.currTime - _layoutMotionStarted).total!"usecs" / 1_000_000.0);
            _baseDirty = true;
            foreach (cache; _layerCaches) cache.dirty = true;
            requestFrame();
        }
        if (!_nativeResizeActive && _resizeFinalizePending &&
            _renderer !is null && _renderer.finalizeLiveResize())
        {
            _resizeFinalizePending = false;
            requestFrame();
        }
        if (_nativeResizeActive && _resizeExactDirty &&
            !_resizeRenderExactNow)
        {
            _resizeExactAccumulator += deltaSeconds;
            if (_resizeExactAccumulator >= liveResizeExactFrameIntervalSeconds)
                scheduleLiveResizeExactFrame();
        }
    }

    override bool onNativeContinuousPointerFrames() const
    {
        return continuousPointerFrames();
    }

    override bool onNativeCloseRequested()
    {
        if (onCloseRequested !is null && !onCloseRequested()) return false;
        _closing = true;
        return true;
    }

    override void onNativeShutdown()
    {
        endSynchronizedPointer();
        if (_rendererStartup !is null)
        {
            _rendererStartup.discard();
            _rendererStartup = null;
        }
        if (_renderer !is null)
            _renderer.shutdown();
    }

    override void onNativeEvent(ref Event event)
    {
        if (event.synthetic)
        {
            if (event.type == EventType.mouseMove || event.type == EventType.mouseDown ||
                event.type == EventType.mouseUp || event.type == EventType.mouseWheel)
                _syntheticPointerActive = true;
            else if (event.type == EventType.mouseLeave)
            {
                _syntheticPointerActive = false;
                handleMouseLeave();
                return;
            }
        }
        else if (_syntheticPointerActive)
        {
            // Deterministic control input (e.g. uiMove/hover checks) owns the
            // logical pointer until a synthetic leave or a real click/wheel.
            // Late native moves/leaves from the shared desktop must not clear
            // the synthetic hover or tooltip timer.
            if (event.type == EventType.mouseMove || event.type == EventType.mouseLeave)
                return;
            if (event.type == EventType.mouseDown || event.type == EventType.mouseUp ||
                event.type == EventType.mouseWheel)
                _syntheticPointerActive = false;
        }
        if (event.type == EventType.mouseMove || event.type == EventType.mouseDown ||
            event.type == EventType.mouseUp || event.type == EventType.mouseWheel)
        {
            _lastPointerPosition = event.hasPrecisePosition ?
                event.preciseGlobalPosition : PointF(event.globalPosition);
            _hasLastPointerPosition = true;
        }
        switch (event.type)
        {
            case EventType.resized:
                handleResize(event);
                break;
            case EventType.resizeStarted:
                beginNativeResize(event);
                break;
            case EventType.resizeEnded:
                endNativeResize(event);
                break;
            case EventType.mouseMove:
                handleMouseMove(event);
                break;
            case EventType.mouseLeave:
                handleMouseLeave();
                break;
            case EventType.mouseDown:
                handleMouseDown(event);
                break;
            case EventType.mouseUp:
                handleMouseUp(event);
                break;
            case EventType.mouseWheel:
                handleMouseWheel(event);
                break;
            case EventType.dragEntered:
            case EventType.dragMoved:
                handleDragMotion(event);
                break;
            case EventType.dragLeft:
                handleDragLeave(event);
                break;
            case EventType.dropped:
                handleDrop(event);
                break;
            case EventType.keyDown:
                handleKey(event, true);
                break;
            case EventType.keyUp:
                handleKey(event, false);
                break;
            case EventType.textInput:
                handleText(event);
                break;
            case EventType.filesDropped:
                handleFilesDropped(event);
                break;
            case EventType.focusGained:
                _nativeFocused = true;
                if (_root !is null) _root.notifyHostFocusChanged(true);
                if (_focused !is null) _focused.setFocusedInternal(true);
                break;
            case EventType.focusLost:
                _nativeFocused = false;
                if (_focused !is null) _focused.setFocusedInternal(false);
                if (_root !is null) _root.notifyHostFocusChanged(false);
                endSynchronizedPointer();
                _captured = null;
                break;
            default:
                break;
        }
    }

    override void onNativeScrollTarget(PointF position)
    {
        const logical = position.rounded();
        synchronizeNativeScrollTarget(targetAt(logical), logical);
    }

    override bool onNativeClientControlAt(Point position)
    {
        // Use the hover-aware test: a transient popup's overlay spans the whole
        // root but is only interactive over its panel (hoverTransparentAt), and
        // its full-window rectangle must not hide an edge control underneath it
        // from `claimsBorderlessResizeEdge`. Otherwise an open flyout made the
        // scrollbar's track resize the window instead of being clickable.
        auto target = _root is null ? null : _root.hitTestHover(position);
        while (target !is null)
        {
            if (target.claimsBorderlessResizeEdge(
                target.globalToLocal(position))) return true;
            target = target.parent();
        }
        return false;
    }

    private void handleResize(ref Event event)
    {
        DisplayScale scale = event.displayScale;
        Size framebuffer = event.framebufferSize;
        if (_native !is null)
        {
            scale = _native.displayScale();
            framebuffer = _native.framebufferSize();
        }
        if (scale.dpiX == 0 || scale.dpiY == 0)
            scale = DisplayScale.init;
        const width = maxInt(1, event.size.width);
        const height = maxInt(1, event.size.height);
        const previousClientSize = _clientSize;
        const previousFramebufferSize = _framebufferSize;
        const previousScale = _displayScale;
        _clientSize = Size(width, height);
        _displayScale = scale;
        if (framebuffer.empty()) framebuffer = scale.logicalToPhysical(_clientSize);
        _framebufferSize = Size(maxInt(1, framebuffer.width), maxInt(1, framebuffer.height));
        if (_clientSize == previousClientSize &&
            _framebufferSize == previousFramebufferSize &&
            _displayScale == previousScale)
            return;
        recordResizeTrace(previousClientSize, previousFramebufferSize);

        if (_preparedResizeSize != _clientSize)
        {
            _layoutMotion.active = false;
            _layoutMotion.progress = 1;
            _layoutMotionCommitted = false;
        }

        if ((_preparedResizeSurface !is null || _preparedResizeGpu || _preparedViewFrame) &&
            _preparedResizeSize == _clientSize)
        {
            _resizeProxyActive = false;
            _resizeRenderExactNow = true;
            _resizeExactDirty = false;
            if (_root !is null)
                _root.setBounds(Rect(0, 0, width, height));
            _baseDirty = true;
            requestFrame();
            return;
        }

        if (_nativeResizeActive)
        {
            // Interactive resize always reflows the retained scene at the new
            // size. Never stretch the previous frame: that makes every control
            // jump and distort until release.
            _resizeProxyActive = false;
            _resizeRenderExactNow = true;
            _resizeExactDirty = false;
            if (_renderer !is null &&
                _framebufferSize != previousFramebufferSize)
                _renderer.resize(_framebufferSize);
            if (_root !is null && _clientSize != previousClientSize)
                _root.setBounds(Rect(0, 0, width, height));
            _baseDirty = true;
            requestFrame();
            return;
        }
        if (hardwareAccelerated())
        {
            // A hardware renderer never needs the stretched software snapshot,
            // even for a single instant resize (maximize, DPI change, or
            // programmatic resize). Render the real scene at the new size.
            if (_renderer !is null && _framebufferSize != previousFramebufferSize)
                _renderer.resize(_framebufferSize);
            if (_root !is null && _clientSize != previousClientSize)
                _root.setBounds(Rect(0, 0, width, height));
            _baseDirty = true;
            requestFrame();
            return;
        }

        // Software renderer: a programmatic resize (maximize, restore, DPI
        // change) must render the exact scene at the new size immediately. The
        // stretched resize-proxy snapshot would otherwise present one distorted
        // frame (e.g. oversized text) during the maximize/restore transition.
        // The proxy is only needed while the user is interactively dragging a
        // border, and that path is armed by beginNativeResize; WM_SIZE during
        // that drag already returned above.
        if (_renderer !is null && _framebufferSize != previousFramebufferSize)
            _renderer.resize(_framebufferSize);
        if (_root !is null && _clientSize != previousClientSize)
            _root.setBounds(Rect(0, 0, width, height));
        _baseDirty = true;
        requestFrame();
    }

    private void beginNativeResize(ref Event event)
    {
        if (_nativeResizeActive) return;
        ensureScene();
        _nativeResizeActive = true;
        if (_renderer !is null)
            _renderer.setLiveResize(true);
        // Interactive resize is exact-layout only. No resize snapshot or WSI
        // stretch is permitted: those are the frames that visibly distort all
        // contents until the drag is released.
        _resizeProxyActive = false;
        _resizeProxyOneShotActive = false;
        _resizeRenderExactNow = true;
        _resizeExactDirty = false;
        _resizeFinalFramePending = false;
        _resizeFinalizePending = false;
        // Make the first changed size eligible on the next native timer tick.
        _resizeExactAccumulator = liveResizeExactFrameIntervalSeconds;
        _liveResizeExactFrames = 0;
        _maxLiveSceneMicros = 0;
        _maxLiveRenderMicros = 0;
    }

    private void endNativeResize(ref Event event)
    {
        if (!_nativeResizeActive) return;
        _profileNextResizeFrame = environment.get("AURORA_RESIZE_PROFILE", "") == "1";
        if (_renderer !is null)
            _renderer.setLiveResize(false);
        _resizeFinalFramePending = liveResizeScalingSupported();
        _nativeResizeActive = false;
        _resizeProxyActive = false;
        _resizeProxyOneShotActive = false;
        _resizeRenderExactNow = false;
        _resizeExactDirty = false;
        _resizeExactAccumulator = 0.0;
        // Present the exact final layout immediately through the stable
        // drag-time extent. Native-resolution swapchain resources are rebuilt
        // later, after presentation fences report idle.
        if (_root !is null)
            _root.setBounds(Rect(0, 0, _clientSize.width, _clientSize.height));
        _baseDirty = true;
        if (_renderer !is null)
            _renderer.resize(_framebufferSize);
        requestFrame();
    }

    private bool liveResizeScalingSupported() const
    {
        return _renderer !is null && _renderer.hardwareAccelerated() &&
            _renderer.supportsLiveResizeScaling();
    }

    private void scheduleLiveResizeExactFrame()
    {
        // Hardware renderers with WSI surface scaling reflow on the native
        // timer. Software and non-scaling Vulkan renderers get the same bounded
        // cadence so the window shows real content at the current size between
        // stretched proxy frames instead of freezing on the pre-resize frame.
        if (!_nativeResizeActive) return;
        if (_root !is null)
            _root.setBounds(Rect(0, 0, _clientSize.width, _clientSize.height));
        _baseDirty = true;
        if (_renderer !is null)
            _renderer.resize(_framebufferSize);
        _resizeRenderExactNow = true;
        _resizeExactDirty = false;
        _resizeExactAccumulator = 0.0;
        requestFrame();
    }

    private void scheduleOneShotResizeExactFrame()
    {
        if (_root !is null)
            _root.setBounds(Rect(0, 0, _clientSize.width, _clientSize.height));
        _baseDirty = true;
        if (_renderer !is null)
            _renderer.resize(_framebufferSize);
        _resizeRenderExactNow = true;
        _resizeExactDirty = false;
        requestFrame();
    }

    private bool renderResizeProxyFrame()
    {
        if (presentNativeResizeProxyFrame())
            return true;
        if (!ensureResizeProxyImage())
            return false;
        if (_renderer !is null)
            _renderer.resize(_framebufferSize);
        _resizeProxyDrawList.reset(_clientSize, _framebufferSize, _displayScale,
            _theme.windowBackground);
        auto canvas = Canvas(_resizeProxyDrawList, _clientSize.width, _clientSize.height);
        canvas.drawImage(Rect(0, 0, _clientSize.width, _clientSize.height),
            _resizeProxyImage, true);
        ++_resizeProxyRevision;
        if (_resizeProxyRevision == 0) ++_resizeProxyRevision;
        _resizeProxyScene.reset(_resizeProxyDrawList, _resizeProxyRevision,
            _framebufferSize);
        return renderSceneToNative(_resizeProxyScene);
    }

    private void refreshResizeProxyFromScene()
    {
        if (_scene is null || _scene.base is null) return;
        if (_resizeSnapshot is null)
            _resizeSnapshot = new Surface(_framebufferSize.width, _framebufferSize.height);
        // The software backend already owns the exact pixels that were just
        // presented. Reuse them directly instead of rasterizing the complete
        // widget tree again when the user grabs a border. The pixels must be
        // COPIED into the privately-owned snapshot surface: aliasing the
        // renderer's live surface here means the snapshot silently becomes
        // garbage when the renderer resizes that surface to the next
        // framebuffer size during the resize/move loop.
        auto softwareFrame = _renderer is null ? null : _renderer.softwareSurface();
        if (softwareFrame !is null && softwareFrame.width() > 0 &&
            softwareFrame.height() > 0)
        {
            _resizeSnapshot.resize(softwareFrame.width(), softwareFrame.height());
            const count = cast(size_t) softwareFrame.width() *
                cast(size_t) softwareFrame.height();
            _resizeSnapshot.pixels()[0 .. count] =
                softwareFrame.pixels()[0 .. count];
            _resizeProxyActive = true;
            if (_resizeProxyImage !is null) ensureResizeProxyImage();
            return;
        }
        SoftwareRenderer.renderSceneInto(_scene, _resizeSnapshot);
        _resizeProxyActive = _resizeSnapshot !is null &&
            _resizeSnapshot.width() > 0 && _resizeSnapshot.height() > 0;
        if (_resizeProxyActive && _resizeProxyImage !is null)
            ensureResizeProxyImage();
    }

    private bool presentNativeResizeProxyFrame()
    {
        if (_native is null || _resizeSnapshot is null ||
            _resizeSnapshot.width() <= 0 || _resizeSnapshot.height() <= 0 ||
            _framebufferSize.width <= 0 || _framebufferSize.height <= 0)
            return false;
        return _native.presentScaledResizeFrame(_resizeSnapshot.pixels(),
            _resizeSnapshot.width(), _resizeSnapshot.height(),
            _framebufferSize.width, _framebufferSize.height);
    }

    private bool ensureResizeProxyImage()
    {
        if (_resizeSnapshot is null ||
            _resizeSnapshot.width() <= 0 || _resizeSnapshot.height() <= 0)
            return false;
        auto rgba = surfaceToRgba(_resizeSnapshot);
        if (rgba.length == 0) return false;
        if (_resizeProxyImage is null)
            _resizeProxyImage = new RgbaImage(_resizeSnapshot.width(),
                _resizeSnapshot.height(), rgba);
        else
            _resizeProxyImage.reset(_resizeSnapshot.width(),
                _resizeSnapshot.height(), rgba);
        return true;
    }

    private static ubyte[] surfaceToRgba(Surface surface)
    {
        ubyte[] rgba;
        if (surface is null) return rgba;
        const count = cast(size_t) surface.width() * cast(size_t) surface.height();
        if (count == 0) return rgba;
        rgba.length = count * 4;
        const pixels = surface.pixels();
        foreach (index, pixel; pixels[0 .. count])
        {
            const offset = index * 4;
            rgba[offset] = cast(ubyte) ((pixel >> 16) & 0xff);
            rgba[offset + 1] = cast(ubyte) ((pixel >> 8) & 0xff);
            rgba[offset + 2] = cast(ubyte) (pixel & 0xff);
            rgba[offset + 3] = cast(ubyte) ((pixel >> 24) & 0xff);
        }
        return rgba;
    }

    private LayerCache layerCache(Widget widget)
    {
        auto existing = widget in _layerCaches;
        if (existing !is null)
            return *existing;
        auto created = new LayerCache(widget, new DrawList(_fonts), _nextLayerId++);
        _layerCaches[widget] = created;
        return created;
    }

    private void rebuildLayerOrder()
    {
        _layerScratch.length = 0;
        if (_root !is null)
            _root.collectComposited(_layerScratch);
        _orderedLayers.length = 0;
        foreach (layer; _layerScratch)
            _orderedLayers ~= layerCache(layer);

        // Detached widgets release their CPU-side retained geometry. Hidden
        // layers keep their cache and can reappear without repainting content.
        Widget[] stale;
        foreach (widget, cache; _layerCaches)
            if (widget is null || widget.host() !is this)
                stale ~= widget;
        foreach (widget; stale)
            _layerCaches.remove(widget);

        _sceneStructureDirty = false;
        ++_compositorStats.layerOrderBuilds;
    }

    private Color canvasBackground()
    {
        auto panel = cast(Panel) _root;
        return panel !is null && panel.background().a == 255 ?
            panel.background() : _theme.windowBackground;
    }

    private void startLayoutMotion()
    {
        if (!_layoutMotion.active || _layoutMotion.target != _clientSize) return;
        _layoutMotionStarted = MonoTime.currTime;
        _layoutMotionCommitted = true;
    }

    private void layoutForFrame(Size viewport, Size layout)
    {
        _root.setBounds(Rect(0, 0, layout.width, layout.height));
        _root.layoutTree();
        // W16: background and native chrome commit immediately. Caption hit
        // targets stay at the final edge; only live content reflows afterward.
        _root.setBounds(Rect(0, 0, viewport.width, viewport.height));
        foreach (child; _root.children())
        {
            if (cast(TitleBar) child !is null)
            {
                auto rect = child.bounds();
                rect.width = viewport.width;
                child.setBounds(rect);
                child.layoutTree();
            }
            else if (child.layoutHints().overlayFillParent)
            {
                child.setBounds(Rect(0, 0, viewport.width, viewport.height));
                child.layoutTree();
            }
        }
    }

    private void ensureScene()
    {
        if (!_frameDirty && _scene.base !is null) return;

        bool rebuiltContent;
        if (_baseDirty)
        {
            _baseDirty = false;
            _baseDrawList.resetForReuse(_clientSize, _framebufferSize, _displayScale,
                canvasBackground());
            if (_root !is null)
            {
                _buildingBase = true;
                scope (exit) _buildingBase = false;
                const layoutStarted = MonoTime.currTime;
                _paintLayoutSize = _layoutMotion.active && _layoutMotion.target == _clientSize ?
                    _layoutMotion.layoutSize() : _clientSize;
                layoutForFrame(_clientSize, _paintLayoutSize);
                _lastLayoutMicros = (MonoTime.currTime - layoutStarted).total!"usecs";
                auto canvas = Canvas(_baseDrawList, _clientSize.width, _clientSize.height);
                const paintStarted = MonoTime.currTime;
                _root.paintTreeSkippingComposited(canvas);
                _lastPaintMicros = (MonoTime.currTime - paintStarted).total!"usecs";
            }
            ++_baseRevision;
            ++_compositorStats.baseBuilds;
            rebuiltContent = true;
        }

        if (_sceneStructureDirty)
            rebuildLayerOrder();

        _scene.reset(_baseDrawList, _baseRevision, _framebufferSize);
        foreach (cache; _orderedLayers)
        {
            auto layer = cache.widget;
            if (layer is null) continue;
            const logicalSize = Size(maxInt(1, layer.bounds().width),
                maxInt(1, layer.bounds().height));
            const physicalSize = _displayScale.logicalToPhysical(logicalSize);
            if (cache.logicalSize != logicalSize || cache.framebufferSize != physicalSize)
                cache.dirty = true;

            if (layer.visible() && cache.dirty)
            {
                cache.dirty = false;
                // Live-resize stretch: keep the cached content and let the
                // renderer scale it (layer geometry is NDC-relative, so the new
                // viewport stretches it) instead of re-running layout + paint on
                // every pointer sample. The final size rebuilds once the drag
                // ends and the widget clears the flag.
                const stretch = layer.resizeStretch() &&
                    cache.drawList !is null && cache.logicalSize.width > 0 &&
                    cache.logicalSize.height > 0;
                cache.logicalSize = logicalSize;
                cache.framebufferSize = physicalSize;
                if (!stretch)
                {
                    cache.drawList.resetForReuse(logicalSize, physicalSize, _displayScale,
                        Color.rgba(0, 0, 0, 0));
                    layer.layoutTree();
                    auto canvas = Canvas(cache.drawList, logicalSize.width, logicalSize.height)
                        .translated(-layer.bounds().x, -layer.bounds().y);
                    layer.paintTree(canvas);
                    ++cache.revision;
                    ++_compositorStats.layerBuilds;
                    rebuiltContent = true;
                }
            }

            const origin = layer.preciseGlobalOrigin();
            RenderLayer rendered;
            rendered.id = cache.id;
            rendered.revision = cache.revision;
            rendered.drawList = cache.drawList;
            const deviceOrigin = _displayScale.logicalToPhysical(origin);
            rendered.deviceBounds = Rect(deviceOrigin.x, deviceOrigin.y,
                physicalSize.width, physicalSize.height);
            rendered.visible = layer.visible();
            rendered.opaque = layer.compositedOpaque();
            _scene.addLayer(rendered);
        }

        if ((_synchronizedPointerActive || _pointerLayerBuilt) &&
            _systemCursorVisible)
        {
            ensurePointerDrawList();
            RenderLayer pointerLayer;
            pointerLayer.id = synchronizedPointerLayerId;
            pointerLayer.revision = _pointerRevision;
            pointerLayer.drawList = _pointerDrawList;
            const pointerDevice = _displayScale.logicalToPhysical(_pointerPosition);
            const hotDevice = _displayScale.logicalToPhysical(_pointerHotspot);
            pointerLayer.deviceBounds = Rect(pointerDevice.x - hotDevice.x,
                pointerDevice.y - hotDevice.y,
                _pointerFramebufferSize.width, _pointerFramebufferSize.height);
            pointerLayer.visible = _synchronizedPointerActive;
            _scene.addLayer(pointerLayer);
        }

        _scene.setLateLatch(&lateLatchScene);
        ++_compositorStats.frames;
        if (!rebuiltContent)
            ++_compositorStats.transformOnlyFrames;
        _frameDirty = false;
    }

    /**
     * Re-sample the captured pointer after a swapchain image is available and
     * update only retained layer transforms. No widget layout or paint occurs.
     */
    private void lateLatchScene()
    {
        if (_captured is null || _native is null) return;
        PointF latest;
        if (!_native.queryPointerPosition(latest)) return;
        if (latest.x.isNaN || latest.y.isNaN) return;
        _lastPointerPosition = latest;
        _hasLastPointerPosition = true;
        ++_compositorStats.lateLatchSamples;
        bool changed = _captured.onPointerLatch(latest);
        if (_synchronizedPointerActive && _pointerPosition != latest)
        {
            _pointerPosition = latest;
            changed = true;
        }
        if (!changed) return;
        ++_compositorStats.lateLatchUpdates;
        refreshSceneTransforms();
    }

    private void refreshSceneTransforms()
    {
        foreach (cache; _orderedLayers)
        {
            auto layer = cache.widget;
            if (layer is null) continue;
            foreach (ref rendered; _scene.layers)
            {
                if (rendered.id != cache.id) continue;
                const device = _displayScale.logicalToPhysical(
                    layer.preciseGlobalOrigin());
                rendered.deviceBounds.x = device.x;
                rendered.deviceBounds.y = device.y;
                break;
            }
        }
        if (_pointerLayerBuilt)
        {
            const device = _displayScale.logicalToPhysical(_pointerPosition);
            const hot = _displayScale.logicalToPhysical(_pointerHotspot);
            foreach (ref rendered; _scene.layers)
            {
                if (rendered.id != synchronizedPointerLayerId) continue;
                rendered.deviceBounds.x = device.x - hot.x;
                rendered.deviceBounds.y = device.y - hot.y;
                rendered.visible = _synchronizedPointerActive;
                break;
            }
        }
    }

    private void ensurePointerDrawList()
    {
        // Aurora-rendered Windows-10-style cursor. Drawing it as an Aurora
        // layer keeps the visible cursor and dragged window in the same
        // submitted frame, removing the apparent trail behind a hardware
        // cursor — and the artwork now matches the native cursor style, so a
        // drag no longer visibly swaps cursor designs mid-gesture.
        const logicalSize = systemCursorSize;
        const physicalSize = _displayScale.logicalToPhysical(logicalSize);
        if (_pointerLayerBuilt && _pointerFramebufferSize == physicalSize) return;
        _pointerFramebufferSize = physicalSize;
        _pointerDrawList.reset(logicalSize, physicalSize, _displayScale,
            Color.rgba(0, 0, 0, 0));
        auto canvas = Canvas(_pointerDrawList, logicalSize.width,
            logicalSize.height);
        drawSystemCursor(canvas, _pointerCursor);
        _pointerHotspot = systemCursorHotspot(_pointerCursor);
        _pointerLayerBuilt = true;
        ++_pointerRevision;
        if (_pointerRevision == 0) ++_pointerRevision;
    }

    private static void applyBooleanOverride(string name, ref bool value)
    {
        const setting = environment.get(name, "");
        switch (setting)
        {
            case "1": case "true": case "TRUE": case "on": case "ON":
            case "yes": case "YES":
                value = true;
                break;
            case "0": case "false": case "FALSE": case "off": case "OFF":
            case "no": case "NO":
                value = false;
                break;
            default:
                break;
        }
    }

    private void applyThemeFonts()
    {
        if (_theme.uiFont is null) _theme.uiFont = _fonts.uiFace;
        if (_theme.monospaceFont is null) _theme.monospaceFont = _fonts.monospaceFace;
    }

    private void synchronizeNativeMetrics()
    {
        if (_native is null) return;
        _clientSize = _native.clientSize();
        _framebufferSize = _native.framebufferSize();
        _displayScale = _native.displayScale();
        if (_clientSize.empty())
            _clientSize = Size(maxInt(1, _options.width), maxInt(1, _options.height));
        if (_framebufferSize.empty())
            _framebufferSize = _displayScale.logicalToPhysical(_clientSize);
    }

    private Widget targetAt(Point point)
    {
        return _root is null ? null : _root.hitTest(point);
    }

    private void updateHover(Point point)
    {
        // Hover uses the popup-aware hit test so an open flyout does not block
        // taskbar/task hover outside its panel (clicks still use hitTest).
        auto next = _root is null ? null : _root.hitTestHover(point);
        synchronizeNativeScrollTarget(next, point);
        if (next is _hovered) return;
        if (_hovered !is null) _hovered.setHoveredInternal(false);
        _hovered = next;
        if (_hovered !is null)
        {
            _hovered.setHoveredInternal(true);
            setActiveCursor(_hovered.cursor());
        }
        else
        {
            setActiveCursor(CursorKind.arrow);
        }
    }

    private void synchronizeNativeScrollTarget(Widget target, Point globalPosition)
    {
        if (_native is null || !_options.nativeVerticalScrollHost) return;
        auto current = target;
        while (current !is null)
        {
            Widget source;
            int position;
            int maximum;
            int pageSize;
            if (current.nativeVerticalScrollInfo(
                current.globalToLocal(globalPosition), source, position, maximum,
                pageSize))
            {
                _nativeScrollSource = source is null ? current : source;
                _native.setVerticalScrollInfo(position, maximum, pageSize);
                return;
            }
            current = current.parent();
        }
        _nativeScrollSource = null;
        _native.setVerticalScrollInfo(0, 0, 1);
    }

    private Widget nearestFocusable(Widget widget)
    {
        auto current = widget;
        while (current !is null)
        {
            if (current.focusable()) return current;
            current = current.parent();
        }
        return null;
    }

    private void updateClickCount(Widget target, ref Event event)
    {
        // The OS generated this press as a native double-click (respecting the
        // user's system double-click time/area), so the click count is known.
        if (event.nativeDoubleClick)
        {
            _clickCount = 2;
            _lastClickTarget = target;
            _lastClickButton = event.button;
            _lastClickTime = event.timestampMs;
            _lastClickPosition = event.globalPosition;
            event.clickCount = _clickCount;
            return;
        }
        const dx = event.globalPosition.x - _lastClickPosition.x;
        const dy = event.globalPosition.y - _lastClickPosition.y;
        const closeEnough = dx * dx + dy * dy <= 36;
        const timeDelta = event.timestampMs - _lastClickTime;
        if (target is _lastClickTarget && event.button == _lastClickButton &&
            closeEnough && timeDelta >= 0 && timeDelta <= 500)
            _clickCount = _clickCount >= 3 ? 1 : _clickCount + 1;
        else
            _clickCount = 1;
        _lastClickTarget = target;
        _lastClickButton = event.button;
        _lastClickTime = event.timestampMs;
        _lastClickPosition = event.globalPosition;
        event.clickCount = _clickCount;
    }

    private bool dispatchToBubble(Widget target, ref Event event)
    {
        auto current = target;
        while (current !is null)
        {
            event.position = current.globalToLocal(event.globalPosition);
            bool handled;
            switch (event.type)
            {
                case EventType.mouseMove: handled = current.onMouseMove(event); break;
                case EventType.mouseDown: handled = current.onMouseDown(event); break;
                case EventType.mouseUp: handled = current.onMouseUp(event); break;
                case EventType.mouseWheel: handled = current.onMouseWheel(event); break;
                case EventType.dragEntered: handled = current.onDragEnter(event); break;
                case EventType.dragMoved: handled = current.onDragMove(event); break;
                case EventType.dropped: handled = current.onDrop(event); break;
                case EventType.filesDropped: handled = current.onFilesDropped(event); break;
                case EventType.keyDown: handled = current.onKeyDown(event); break;
                case EventType.keyUp: handled = current.onKeyUp(event); break;
                case EventType.textInput: handled = current.onTextInput(event); break;
                default: break;
            }
            if (handled) return true;
            current = current.parent();
        }
        return false;
    }

    private void handleMouseMove(ref Event event)
    {
        // Mouse capture fixes the target for a drag. Re-running a full-tree hit
        // test and changing hover state behind that target only creates extra
        // invalidations and can make pointer-driven motion feel one frame late.
        if (_captured is null)
            updateHover(event.globalPosition);
        auto target = _captured !is null ? _captured : _hovered;
        if (target !is null)
            dispatchToBubble(target, event);
    }

    private void handleMouseLeave()
    {
        // Windows stops sending mouse-move messages once the pointer crosses
        // the client edge, so hover must be cleared from WM_MOUSELEAVE or the
        // last hovered widget keeps its highlight and hover tooltip open.
        if (_hovered !is null)
        {
            _hovered.setHoveredInternal(false);
            _hovered = null;
        }
        synchronizeNativeScrollTarget(null, Point.init);
        setActiveCursor(CursorKind.arrow);
    }

    private void handleMouseDown(ref Event event)
    {
        // Remember where this press landed: a popup opened by it (or by a
        // widget activation it triggers) matches that point to swallow the
        // closing press, so dropdowns toggle instead of reopening.
        lastPointerPressGlobal = event.globalPosition;
        // Self-managed toggles read this to tell their own opening press from a
        // later press at the same coordinates; it is set true once this press
        // has been handled, so any opener that captures it sees the live press.
        lastPointerPressClaimed = false;
        scope (exit) lastPointerPressClaimed = true;
        if (dismissOutsidePopups(event)) return;

        updateHover(event.globalPosition);
        auto target = _captured !is null ? _captured : _hovered;
        updateClickCount(target, event);
        _pressClickCount = event.clickCount;
        _pressClickTarget = target;
        _pressClickButton = event.button;
        if (target !is null)
        {
            auto focusTarget = nearestFocusable(target);
            // Clicking a widget that has no focusable ancestor must release
            // keyboard focus (e.g. an empty title bar or window background).
            if (focusTarget !is null) requestFocus(focusTarget);
            else requestFocus(null);
            dispatchToBubble(target, event);
        }
        else
        {
            requestFocus(null);
        }
    }

    private void handleMouseUp(ref Event event)
    {
        // A consumed closing press (a dropdown toggle) cleared hover on the way
        // down; re-hovering here would immediately re-light the anchor button
        // the release lands on and leave it stuck until the pointer moved.
        const rehover = _captured !is null || !_suppressHoverRefresh;
        if (_captured is null && rehover)
            updateHover(event.globalPosition);
        auto target = _captured !is null ? _captured : _hovered;
        // Republish the press click count so onMouseUp can detect a double-click
        // (the platform only sets it on the down event).
        event.clickCount = target is _pressClickTarget &&
            event.button == _pressClickButton ? _pressClickCount : 1;
        if (target !is null)
            dispatchToBubble(target, event);
        // A press must never leave the window captured after its release.
        // Widgets normally release capture themselves, but a missed or
        // exceptional drag path must not swallow every subsequent click.
        if (_captured !is null && event.button == MouseButton.left)
        {
            endSynchronizedPointer();
            _captured = null;
            requestFrame();
        }
        // A captured widget commonly releases capture from onMouseUp. Refresh
        // hover once, after dispatch, at the final pointer position.
        if (_captured is null && rehover)
            updateHover(event.globalPosition);
        _suppressHoverRefresh = false;
    }

    private void handleMouseWheel(ref Event event)
    {
        updateHover(event.globalPosition);
        if (_hovered !is null)
            dispatchToBubble(_hovered, event);
    }

    private void handleDragMotion(ref Event event)
    {
        auto next = targetAt(event.globalPosition);
        if (next !is _dragTarget)
        {
            if (_dragTarget !is null)
            {
                auto leave = event;
                leave.type = EventType.dragLeft;
                dispatchDragLeave(_dragTarget, leave);
            }
            _dragTarget = next;
            if (_dragTarget !is null)
            {
                event.type = EventType.dragEntered;
                event.dragAction = DragAction.none;
                const handled = dispatchToBubble(_dragTarget, event);
                if (handled && event.dragAction == DragAction.none)
                    event.dragAction = preferredDragAction(
                        event.allowedDragActions, DragAction.copy);
            }
            return;
        }
        if (_dragTarget !is null)
        {
            event.type = EventType.dragMoved;
            event.dragAction = DragAction.none;
            const handled = dispatchToBubble(_dragTarget, event);
            if (handled && event.dragAction == DragAction.none)
                event.dragAction = preferredDragAction(
                    event.allowedDragActions, DragAction.copy);
        }
    }

    private void handleDragLeave(ref Event event)
    {
        if (_dragTarget is null) return;
        dispatchDragLeave(_dragTarget, event);
        _dragTarget = null;
    }

    private void dispatchDragLeave(Widget target, ref Event event)
    {
        auto current = target;
        while (current !is null)
        {
            event.position = current.globalToLocal(event.globalPosition);
            current.onDragLeave(event);
            current = current.parent();
        }
    }

    private void handleDrop(ref Event event)
    {
        auto target = targetAt(event.globalPosition);
        if (target is null) target = _dragTarget;
        event.dragAction = DragAction.none;
        if (target !is null)
        {
            const handled = dispatchToBubble(target, event);
            if (handled && event.dragAction == DragAction.none)
                event.dragAction = preferredDragAction(
                    event.allowedDragActions, DragAction.copy);
        }
        if (_dragTarget !is null)
        {
            auto leave = event;
            leave.type = EventType.dragLeft;
            dispatchDragLeave(_dragTarget, leave);
        }
        _dragTarget = null;
    }

    private void handleFilesDropped(ref Event event)
    {
        updateHover(event.globalPosition);
        auto target = targetAt(event.globalPosition);
        if (target !is null)
            dispatchToBubble(target, event);
    }

    private void cycleFocus(bool reverse)
    {
        if (_root is null) return;
        Widget[] focusable;
        _root.collectFocusable(focusable);
        if (focusable.length == 0) return;
        int current = -1;
        foreach (index, widget; focusable)
            if (widget is _focused) current = cast(int) index;
        int next;
        if (reverse)
            next = current <= 0 ? cast(int) focusable.length - 1 : current - 1;
        else
            next = current < 0 || current + 1 >= cast(int) focusable.length ? 0 : current + 1;
        requestFocus(focusable[cast(size_t) next]);
    }

    private void handleKey(ref Event event, bool down)
    {
        // Transient UI gets the first Escape.  This keeps Escape from leaving
        // fullscreen while a start/context menu is still open and mirrors
        // established desktop behavior.
        if (down && event.key == Key.escape && !event.control() && !event.alt() &&
            !event.meta())
        {
            auto popup = _root is null ? null : _root.topmostPopupSurface();
            if (popup !is null)
            {
                popup.dismissPopup();
                updateHover(event.globalPosition);
                return;
            }
        }
        if (_options.enableFullscreenShortcut)
        {
            const toggleKey = event.key == Key.f11 ||
                (event.key == Key.enter && event.alt() && !event.control() && !event.meta());
            if (toggleKey)
            {
                if (down && !event.repeat) toggleFullscreen();
                return;
            }
            if (event.key == Key.escape && fullscreen() && !event.control() &&
                !event.alt() && !event.meta())
            {
                if (down) setFullscreen(false);
                return;
            }
        }
        if (down && globalKeyHandler !is null && globalKeyHandler(event))
            return;
        auto target = _focused !is null ? _focused : _root;
        // Tab: offer the key to the focused widget first. A text editor inserts
        // a tab, and an embedded page view moves focus between the page's own
        // controls (like a browser, which keeps Tab inside the page). The window
        // only cycles widget focus when the widget does not handle the key.
        bool handled = false;
        if (target !is null)
            handled = dispatchToBubble(target, event);
        if (!handled && down && event.key == Key.tab && !event.control() &&
            !event.alt() && !event.meta())
        {
            cycleFocus(event.shift());
            return;
        }
    }

    private void handleText(ref Event event)
    {
        auto target = _focused !is null ? _focused : _root;
        if (target !is null)
            dispatchToBubble(target, event);
    }

    /**
     * Close every topmost popup that does not contain this press.  Dismissed
     * popups are removed/hidden before the normal hit test, allowing the same
     * click to activate an underlying window or taskbar button.  A popup can
     * consume the event for its own anchor (the Start button is the canonical
     * example) so a close click does not immediately reopen it.
     */
    private bool dismissOutsidePopups(ref Event event)
    {
        if (_root is null) return false;
        foreach (_; 0 .. 32)
        {
            auto popup = _root.topmostPopupSurface();
            if (popup is null || popup.popupContains(event.globalPosition))
                return false;

            auto popupWidget = cast(Widget) popup;
            const consumed = popup.dismissPopupForPointer(event.globalPosition,
                event.button);
            if (consumed)
            {
                // The press was swallowed by the toggle, so re-hovering the
                // point would light up the anchor button the press landed on -
                // and that highlight would stick until the pointer moved,
                // because no further input arrives. Clear hover instead; the
                // next move re-hovers normally.
                if (_hovered !is null)
                {
                    _hovered.setHoveredInternal(false);
                    _hovered = null;
                }
                setActiveCursor(CursorKind.arrow);
                // Keep the release from re-hovering the same point (see
                // handleMouseUp): the whole click is the toggle and must leave
                // the anchor unlit until the pointer actually moves.
                _suppressHoverRefresh = true;
                // The press was consumed before any widget saw it, so mark the
                // control under the pointer as pointer-focused. Otherwise an
                // anchor button that the focus landed on keeps drawing its
                // keyboard focus ring after the menu closes.
                if (auto under = targetAt(event.globalPosition))
                    under.markPointerFocus();
                return true;
            }

            // A malformed popup must not make input dispatch spin forever.
            auto next = _root.topmostPopupSurface();
            if (next is popup || (popupWidget !is null && popupWidget.visible() &&
                    popupWidget.parent() !is null))
                return false;
        }
        return false;
    }
}
