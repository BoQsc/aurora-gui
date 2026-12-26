module aurorahost.live_library;

import aurorahost.console : errLine;
import aurorahost.background : BackgroundTask;
import aurorahost.file_watch : FileWatch;
import core.sys.windows.windows : CloseHandle, CreateFileW, FILE_SHARE_DELETE,
    FILE_SHARE_READ, FreeLibrary, GENERIC_READ, GetProcAddress, HANDLE, HMODULE,
    INVALID_HANDLE_VALUE, LoadLibraryW, OPEN_EXISTING, ReadFile;
import core.time : MonoTime;
import std.conv : to;
import std.datetime : SysTime;
import std.exception : enforce;
import std.file : copy, exists, remove, timeLastModified;
import std.utf : toUTF16z;

private extern(Windows) int SetThreadErrorMode(uint mode, uint* previous);

private void discard(string path)
{
    if (!path.length) return;
    try
    {
        if (exists(path)) remove(path);
    }
    catch (Exception error)
        errLine("live DLL cleanup: " ~ error.msg);
}

/// Compare all bytes, including when a tool preserves timestamps. The cached
/// file remains read-locked from comparison through LoadLibrary.
private bool matches(HANDLE cached, string source)
{
    import core.stdc.string : memcmp;
    auto input = CreateFileW(toUTF16z(source), GENERIC_READ,
        FILE_SHARE_READ | FILE_SHARE_DELETE, null, OPEN_EXISTING, 0, null);
    if (input == INVALID_HANDLE_VALUE) return false;
    scope (exit) CloseHandle(input);
    ubyte[32 * 1024] a = void, b = void;
    for (;;)
    {
        uint n, m;
        if (!ReadFile(input, a.ptr, a.length, &n, null) ||
            !ReadFile(cached, b.ptr, b.length, &m, null) ||
            n != m || memcmp(a.ptr, b.ptr, n) != 0) return false;
        if (n == 0) return true;
    }
}

/// One staging job per owner. Only file I/O runs on the worker. Loading the
/// image and calling its exports remain on the host's UI thread.
final class ReloadSource
{
    private string _source, _prefix, _spare;
    private FileWatch _watch;
    private ulong _serial;
    private SysTime _stamp;
    private LiveLibrary _pending;
    private BackgroundTask!bool _work;
    private void delegate() _wake;

    this(string source, string cachePrefix, void delegate() wake = null)
    {
        _wake = wake;
        _source = source;
        _prefix = cachePrefix;
    }

    bool changed()
    {
        SysTime stamp;
        return _watch.changed(_source, stamp, 0);
    }

    private LiveLibrary allocate()
    {
        auto image = new LiveLibrary(_source, _prefix ~ "-" ~ to!string(++_serial) ~ ".dll",
            _spare);
        _spare = null;
        return image;
    }

    bool pending() const { return _pending !is null; }

    /// A concurrent watch and control request share the same in-flight copy.
    void request(void delegate() notify)
    {
        if (notify !is null) _wake = notify;
        if (pending) return;
        _stamp = timeLastModified(_source);
        start();
    }

    /// A publisher can wake the watcher as soon as its atomic rename returns.
    /// Keep the normal timestamp, retry and supersession rules.
    void published(void delegate() notify)
    {
        if (pending || !_watch.changed(_source, _stamp, 0)) return;
        if (notify !is null) _wake = notify;
        start();
    }

    private void start()
    {
        auto stage = allocate();
        scope (failure) stage.close();
        _work = new BackgroundTask!bool(&stage.prepare, _wake);
        _pending = stage;
    }

    /// Return null until a watched revision is ready. Capture widget state
    /// only after this call to include input received while staging.
    LiveLibrary next(bool watched, bool requested = false)
    {
        LiveLibrary image;
        scope (failure) if (image !is null) image.close();
        if (!watched)
        {
            // Initial construction and direct in-process callers are synchronous.
            cancel();
            _stamp = timeLastModified(_source);
            image = allocate();
            image.prepare();
        }
        else if (_pending is null)
        {
            if (!_watch.changed(_source, _stamp, 16)) return null;
            start();
            return null;
        }
        else
        {
            bool ready;
            Exception failure;
            try
            {
                if (!_work.take(ready)) return null;
            }
            catch (Exception error) failure = error;
            image = _pending;
            _work = null;
            _pending = null;
            // Another publication can supersede even a failed copy. Keep a
            // queued request attached to the latest revision, never publish
            // stale code or report an obsolete failure to that client.
            const current = timeLastModified(_source);
            if (current != _stamp)
            {
                image.close();
                if (requested || !_watch.accepted(current))
                {
                    _stamp = current;
                    start();
                }
                return null;
            }
            if (failure !is null) throw failure;
        }
        image.load();
        return image;
    }

    void accept(LiveLibrary old)
    {
        // Only repeated explicit reloads of the current revision benefit
        // from a second slot. New builds shed the previous copy immediately.
        if (old !is null)
            _spare = old.close(_watch.accepted(_stamp));
        _watch.accept(_stamp);
    }

    void reject() { _watch.reject(_stamp); }

    private void cancel()
    {
        if (_work !is null) _work.finish();
        _work = null;
        if (_pending !is null) _pending.close();
        _pending = null;
    }

    void dispose()
    {
        cancel();
        discard(_spare);
        _spare = null;
    }
}

/// UI-thread ownership of one private image, including a rejected candidate.
/// A library without the retirement contract may still own native callbacks.
/// Never FreeLibrary such an image once initialization has been entered.
final class LiveLibrary
{
    alias Shutdown = extern(C) void function();
    private alias Retire = extern(C) int function();
    private HMODULE _image;
    private string _path;
    private Shutdown _shutdown;
    private Retire _retire;
    private bool _started;
    private bool _closing;
    private size_t _calls;

    private string _source, _spare;
    private HANDLE _file = INVALID_HANDLE_VALUE;
    private long _prepareMicros;
    private bool _reused;

    private this(string source, string cachePath, string spare)
    {
        _source = source;
        _path = cachePath;
        _spare = spare;
    }

    long prepareMicros() const { return _prepareMicros; }
    bool reused() const { return _reused; }

    private void unlock()
    {
        if (_file != INVALID_HANDLE_VALUE) CloseHandle(_file);
        _file = INVALID_HANDLE_VALUE;
    }

    private bool prepare()
    {
        const start = MonoTime.currTime;
        scope (exit) _prepareMicros = (MonoTime.currTime - start).total!"usecs";
        if (_spare.length)
        {
            _file = CreateFileW(toUTF16z(_spare), GENERIC_READ, FILE_SHARE_READ,
                null, OPEN_EXISTING, 0, null);
            if (_file != INVALID_HANDLE_VALUE && matches(_file, _source))
            {
                _path = _spare;
                _spare = null;
                _reused = true;
                return true;
            }
            unlock();
            discard(_spare);
            _spare = null;
        }
        if (exists(_path)) remove(_path);
        copy(_source, _path);
        // Opening a freshly written DLL for the first read can take much
        // longer than loading it. Do this before taking the loader lock.
        _file = CreateFileW(toUTF16z(_path), GENERIC_READ, FILE_SHARE_READ,
            null, OPEN_EXISTING, 0, null);
        char[2] header;
        uint count;
        enforce(_file != INVALID_HANDLE_VALUE &&
            ReadFile(_file, header.ptr, 2, &count, null) && count == 2 && header[] == "MZ",
            "could not load DLL: " ~ _source);
        return true;
    }

    private void load()
    {
        scope (exit) unlock();
        uint previous;
        const changed = SetThreadErrorMode(0x0001 | 0x8000, &previous);
        scope (exit) if (changed) SetThreadErrorMode(previous, null);
        _image = LoadLibraryW(toUTF16z(_path));
        enforce(_image !is null, "could not load DLL: " ~ _source);
        _retire = symbol!Retire("aurora_module_retire");
    }

    T symbol(T)(const(char)* name)
    {
        return cast(T) GetProcAddress(_image, name);
    }

    /// Call immediately before init. Shutdown must tolerate partial init.
    void begin(Shutdown shutdown)
    {
        _started = true;
        _shutdown = shutdown;
    }

    bool busy() const { return _calls != 0; }

    /// A callback may enter a nested message loop or dismiss its own widget.
    /// Keep code mapped until the outermost call has returned to the host.
    struct Call
    {
        private LiveLibrary _owner;
        @disable this(this);
        ~this()
        {
            if (_owner !is null && --_owner._calls == 0 && _owner._closing)
                _owner.finish();
        }
    }

    Call enter()
    {
        assert(!_closing);
        ++_calls;
        return Call(this);
    }

    string close(bool keepFile = false)
    {
        if (_closing) return null;
        _closing = true;
        return busy() ? null : finish(keepFile);
    }

    private string finish(bool keepFile = false)
    {
        unlock();
        discard(_spare);
        if (_started)
        {
            try
            {
                if (_shutdown !is null) _shutdown();
                if (_retire is null || _retire() != 1)
                {
                    errLine("live DLL retained (retirement unavailable): " ~ _path);
                    return null;
                }
            }
            catch (Throwable)
            {
                errLine("live DLL retained (shutdown failed): " ~ _path);
                return null;
            }
        }
        if (_image !is null && !FreeLibrary(_image))
        {
            errLine("live DLL unload failed: " ~ _path);
            return null;
        }
        _image = null;
        if (keepFile) return _path;
        discard(_path);
        return null;
    }
}
