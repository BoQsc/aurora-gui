module aurorahost.background;

import aurorahost.file_watch : FileWatch;
import core.thread : Thread;
import core.atomic : atomicLoad, atomicStore;
import std.datetime : SysTime;
import std.file : timeLastModified;

/// Track UI-launched workers across replacement of the object that started
/// them. Cancellation may return before a thread has finished executing DLL
/// code. Poll on the owning thread before permitting a live replacement.
struct WorkerGroup
{
    private Thread[] _workers;

    void start(void delegate() work)
    {
        idle();
        auto worker = new Thread(work);
        worker.isDaemon = true;
        _workers ~= worker;
        scope (failure) _workers = _workers[0 .. $ - 1];
        worker.start();
    }

    bool idle()
    {
        size_t active;
        foreach (worker; _workers)
        {
            if (worker.isRunning)
                _workers[active++] = worker;
            else
                worker.join(false);
        }
        _workers[active .. $] = null;
        _workers = _workers[0 .. active];
        return active == 0;
    }
}

/// One outstanding job with single-owner result handoff. The UI polls take()
/// from its service callback. Work must not touch widgets or host callbacks.
final class BackgroundTask(T)
{
    private Thread _thread;
    private T _result;
    private Exception _error;
    private shared bool _finished;

    this(T delegate() work, void delegate() notify = null)
    {
        _thread = new Thread(delegate()
        {
            try _result = work();
            catch (Exception failure) _error = failure;
            // Publish before waking the UI. The owner still joins before
            // consuming a result or unloading any code from this thread.
            atomicStore(_finished, true);
            if (notify !is null) notify();
        });
        _thread.isDaemon = true;
        _thread.start();
    }

    bool take(ref T result)
    {
        if (_thread is null || (!atomicLoad(_finished) && _thread.isRunning)) return false;
        _thread.join();
        _thread = null;
        if (_error !is null) throw _error;
        result = _result;
        _result = T.init;
        return true;
    }

    void finish()
    {
        if (_thread !is null)
            _thread.join();
        _thread = null;
        _result = T.init;
    }
}

/// Coalesce saves while a file is being decoded. Never publish an obsolete
/// revision or run two decoders at once. A failed parse leaves the caller's
/// last good value intact and follows FileWatch's bounded retry policy.
struct FileSnapshot(T)
{
    private FileWatch _watch;
    private BackgroundTask!T _task;
    private SysTime _stamp;

    bool pending() const { return _task !is null; }

    bool poll(string path, T function() decode, ref T current, uint intervalMs = 100)
    {
        if (_task is null)
        {
            if (!_watch.changed(path, _stamp, intervalMs)) return false;
            _task = new BackgroundTask!T(delegate T() { return decode(); });
            return false;
        }
        try
        {
            T candidate;
            if (!_task.take(candidate)) return false;
            _task = null;
            if (timeLastModified(path) != _stamp) return false;
            _watch.accept(_stamp);
            current = candidate;
            return true;
        }
        catch (Exception error)
        {
            _task = null;
            _watch.reject(_stamp);
            throw error;
        }
    }

    void finish()
    {
        if (_task !is null) _task.finish();
        _task = null;
    }
}
