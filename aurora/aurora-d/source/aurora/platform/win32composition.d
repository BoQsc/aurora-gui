module aurora.platform.win32composition;

version (Windows):

import aurora.types : Rect;
import core.sys.windows.windows;
import core.sys.windows.basetyps : GUID;
import std.conv : to;
import std.process : environment;

private void trace(string label)
{
    if (environment.get("AURORA_COMPOSITION_TRACE", "") != "1") return;
    import std.stdio : stderr;
    stderr.writeln("DirectComposition: ", label);
    stderr.flush();
}

// IDCompositionDevice/Visual ABI from the Windows SDK's dcomp.h. Load the
// system compositor dynamically; Vulkan remains the sole hardware renderer.
private alias CreateDevice = extern(Windows) HRESULT function(void*, const(GUID)*, void**);
private alias NoArgs = extern(Windows) HRESULT function(void*);
private alias CreateTarget = extern(Windows) HRESULT function(void*, HWND, BOOL, void**);
private alias CreateObject = extern(Windows) HRESULT function(void*, void**);
private alias WrapWindow = extern(Windows) HRESULT function(void*, HWND, void**);
private alias SetObject = extern(Windows) HRESULT function(void*, void*);
private alias SetFloat = extern(Windows) HRESULT function(void*, float);
private struct FloatRect { float left, top, right, bottom; }
private alias SetRect = extern(Windows) HRESULT function(void*, const(FloatRect)*);
private alias Release = extern(Windows) ULONG function(void*);

private T method(T)(void* object, size_t slot)
{
    return cast(T) (*cast(void***) object)[slot];
}

private void check(HRESULT result, string operation)
{
    if (result < 0)
        throw new Exception("DirectComposition " ~ operation ~ " failed (HRESULT " ~
            to!string(cast(uint) result) ~ ")");
}

final class Win32Composition
{
    private HMODULE _library;
    private void* _device;
    private void* _target;
    private void* _visual;
    private void*[size_t] _surfaces;
    private Rect _desktop;
    private HWND _source;
    private Rect _bounds;
    private bool _hasBounds;
    private bool _pendingCommit;
    private HWND _stagedSource;
    private Rect _stagedBounds;

    this(HWND canvas, Rect desktop)
    {
        _desktop = desktop;
        scope(failure) close();
        _library = LoadLibraryW("dcomp.dll"w.ptr);
        if (_library is null) throw new Exception("DirectComposition is unavailable");
        auto create = cast(CreateDevice) GetProcAddress(_library, "DCompositionCreateDevice".ptr);
        if (create is null) throw new Exception("DCompositionCreateDevice is unavailable");
        const iid = GUID(0xc37ea93a, 0xe7aa, 0x450d,
            [0xb1, 0x6f, 0x97, 0x46, 0xcb, 0x04, 0x07, 0xf3]);
        check(create(null, &iid, &_device), "device creation");
        trace("device created");
        check(method!CreateTarget(_device, 6)(_device, canvas, TRUE, &_target), "target creation");
        trace("target created");
        check(method!CreateObject(_device, 7)(_device, &_visual), "visual creation");
        trace("visual created");
        check(method!SetObject(_target, 3)(_target, _visual), "root binding");
        // Integer offsets and a 1:1 source: no visual transform or bitmap scale.
        commit();
        trace("initial commit");
    }

    void prepare(HWND source)
    {
        const key = cast(size_t) source;
        if (key in _surfaces) return;
        void* surface;
        trace("wrapping source " ~ to!string(cast(size_t) source));
        check(method!WrapWindow(_device, 11)(_device, source, &surface), "Vulkan window wrapping");
        trace("source wrapped");
        _surfaces[key] = surface;
    }

    void present(HWND source, Rect bounds)
    {
        if (_source == source && _hasBounds && _bounds == bounds) return;
        stage(source, bounds);
        presentStaged();
    }

    void stage(HWND source, Rect bounds)
    {
        prepare(source);
        trace("binding source");
        check(method!SetObject(_visual, 15)(_visual, _surfaces[cast(size_t) source]), "content binding");
        // MS COM ABI reverses each overloaded declaration group in dcomp.h:
        // animation/object first, then the scalar/rectangle overload.
        check(method!SetFloat(_visual, 4)(_visual, cast(float) (bounds.x - _desktop.x)), "horizontal placement");
        check(method!SetFloat(_visual, 6)(_visual, cast(float) (bounds.y - _desktop.y)), "vertical placement");
        const clip = FloatRect(0, 0, cast(float) bounds.width, cast(float) bounds.height);
        check(method!SetRect(_visual, 14)(_visual, &clip), "viewport clipping");
        _stagedSource = source;
        _stagedBounds = bounds;
    }

    void presentStaged()
    {
        // All property setup precedes the native resize; only this inexpensive
        // transaction submission remains in the resize-to-first-frame interval.
        commit();
        trace("visual committed");
        _source = _stagedSource;
        _bounds = _stagedBounds;
        _hasBounds = true;
    }

    void waitForCommit()
    {
        if (!_pendingCommit) return;
        check(method!NoArgs(_device, 4)(_device), "commit completion");
        _pendingCommit = false;
    }

    void forget(HWND source)
    {
        const key = cast(size_t) source;
        if (auto surface = key in _surfaces)
        {
            method!Release(*surface, 2)(*surface);
            _surfaces.remove(key);
        }
    }

    void close()
    {
        if (_visual !is null) method!Release(_visual, 2)(_visual);
        if (_target !is null) method!Release(_target, 2)(_target);
        foreach (surface; _surfaces) method!Release(surface, 2)(surface);
        _surfaces = null;
        if (_device !is null) method!Release(_device, 2)(_device);
        _visual = _target = _device = null;
        if (_library !is null) FreeLibrary(_library);
        _library = null;
    }

    private void commit()
    {
        check(method!NoArgs(_device, 3)(_device), "commit");
        _pendingCommit = true;
    }
}
