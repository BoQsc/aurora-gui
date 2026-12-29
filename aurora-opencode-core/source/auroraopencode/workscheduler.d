module auroraopencode.workscheduler;

import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : MonoTime, msecs;
import std.path : buildNormalizedPath;
import std.string : toLower;
import auroraopencode.checkout : checkoutIdentity;
import auroraopencode.uipriority : demoteBackgroundThread;

public abstract class WorkItem
{
    string workspace;
    string resource;
    bool exclusive;
    bool changed;
    string label;
    abstract void execute();
    abstract void settle(ulong workspaceRevision);
    bool abandonQueued() { return false; }
    void queueAbandoned() {}
}

private struct Lease { size_t readers; bool writer; ulong revision; }

public enum WorkAdmission { accepted, capacity, closed }

public struct WorkStatus
{
    string tool, workspace;
    bool exclusive;
    long elapsedMs;
}

/// Bounded workers and writer-preferring workspace leases. A cancelled task
/// keeps its physical lease until execute returns; logical Stop cannot let a
/// later edit overtake an effect that is still running.
public final class WorkScheduler
{
    private Mutex _mutex;
    private Condition _wake;
    private WorkItem[] _pending;
    private MonoTime[WorkItem] _running;
    private Lease[string] _leases;
    private string[string] _identities;
    private bool[string] _resources;
    private Thread[] _workers;
    private bool _closed;
    private size_t _capacity;

    this(size_t workers = 4, size_t capacity = 512)
    {
        assert(workers > 0 && capacity > 0);
        _capacity = capacity;
        _mutex = new Mutex();
        _wake = new Condition(_mutex);
        foreach (_; 0 .. workers)
        {
            auto worker = new Thread(&run);
            worker.isDaemon = true;
            worker.start();
            _workers ~= worker;
        }
        auto watchdog = new Thread(&watchQueue);
        watchdog.isDaemon = true;
        watchdog.start();
        _workers ~= watchdog;
    }

    bool submit(WorkItem item)
    {
        return admit(item) == WorkAdmission.accepted;
    }

    WorkAdmission admit(WorkItem item)
    {
        // Resolve the checkout identity without the scheduler mutex: it touches
        // the filesystem, and the UI thread reads revisions under this mutex.
        // Reuse the cached identity so repeated batches do no filesystem work.
        string identity;
        bool known;
        synchronized (_mutex)
            if (auto cached = item.workspace in _identities)
            {
                identity = *cached;
                known = true;
            }
        if (!known) identity = checkoutIdentity(item.workspace);
        synchronized (_mutex)
        {
            if (_closed) return WorkAdmission.closed;
            if (_pending.length >= _capacity) return WorkAdmission.capacity;
            _identities[item.workspace] = identity;
            _pending ~= item;
            _wake.notifyAll();
            return WorkAdmission.accepted;
        }
    }

    ulong revision(string workspace)
    {
        synchronized (_mutex)
        {
            // Read-only query used by the UI thread: never perform filesystem
            // work (checkoutIdentity) here. An unknown workspace has no lease.
            auto identity = workspace in _identities;
            if (identity is null) return 0;
            auto lease = *identity in _leases;
            return lease is null ? 0 : lease.revision;
        }
    }

    void invalidate(string workspace)
    {
        string identity;
        bool known;
        synchronized (_mutex)
            if (auto cached = workspace in _identities)
            {
                identity = *cached;
                known = true;
            }
        if (!known) identity = checkoutIdentity(workspace);
        synchronized (_mutex)
        {
            _identities[workspace] = identity;
            if (identity !in _leases) _leases[identity] = Lease.init;
            ++_leases[identity].revision;
        }
    }

    size_t pending()
    {
        synchronized (_mutex) return _pending.length;
    }

    WorkStatus[] status()
    {
        synchronized (_mutex)
        {
            WorkStatus[] result;
            foreach (item, started; _running)
                result ~= WorkStatus(item.label, item.workspace, item.exclusive,
                    (MonoTime.currTime - started).total!"msecs");
            return result;
        }
    }

    /// True while at least one worker is executing. A queued tool uses this
    /// to distinguish a legitimate resource wait from a scheduler that has
    /// made no progress at all.
    bool active()
    {
        synchronized (_mutex) return _running.length > 0;
    }

    /// A closed pool never runs queued work again; a queued item must settle
    /// instead of waiting for a deadline that can no longer be met.
    bool closed()
    {
        synchronized (_mutex) return _closed;
    }

    /// Drain accepted work, then release the worker threads. The caller must
    /// cancel/release effects it owns before joining this standalone scheduler.
    void close()
    {
        synchronized (_mutex)
        {
            if (_closed) return;
            _closed = true;
            _wake.notifyAll();
        }
        foreach (worker; _workers) worker.join();
    }

    private string key(string workspace)
    {
        // Called only while holding _mutex. `admit` records every queued item's
        // identity before publishing it, so this lookup never touches disk.
        if (auto known = workspace in _identities) return *known;
        return workspace;
    }

    // Independent of the worker pool: even all-busy workers must not prevent
    // queued cancellation or a queue deadline from returning a terminal result.
    private void watchQueue()
    {
        demoteBackgroundThread();
        while (true)
        {
            WorkItem[] abandoned;
            synchronized (_mutex)
            {
                if (_closed && !_pending.length) return;
                for (size_t i; i < _pending.length;)
                {
                    if (!_pending[i].abandonQueued()) { ++i; continue; }
                    abandoned ~= _pending[i];
                    _pending = _pending[0 .. i] ~ _pending[i + 1 .. $];
                }
                if (abandoned.length) _wake.notifyAll();
            }
            foreach (item; abandoned)
            {
                try
                {
                    item.queueAbandoned();
                    item.settle(revision(item.workspace));
                }
                catch (Throwable) {}
            }
            Thread.sleep(100.msecs);
        }
    }

    private size_t nextEligible()
    {
        bool[string] waitingWriter;
        foreach (i, item; _pending)
        {
            if (item.resource.length && item.resource in _resources) continue;
            const workspace = key(item.workspace);
            if (workspace !in _leases) _leases[workspace] = Lease.init;
            auto lease = &_leases[workspace];
            if (item.exclusive)
            {
                waitingWriter[workspace] = true;
                if (!lease.writer && !lease.readers) return i;
            }
            else if (!lease.writer && workspace !in waitingWriter) return i;
        }
        return size_t.max;
    }

    private void run()
    {
        demoteBackgroundThread();
        while (true)
        {
            _mutex.lock();
            size_t slot;
            while ((slot = nextEligible()) == size_t.max && !_closed) _wake.wait();
            if (slot == size_t.max && _closed) { _mutex.unlock(); return; }
            auto item = _pending[slot];
            _pending = _pending[0 .. slot] ~ _pending[slot + 1 .. $];
            const workspace = key(item.workspace);
            auto lease = &_leases[workspace];
            if (item.exclusive) lease.writer = true;
            else ++lease.readers;
            if (item.resource.length) _resources[item.resource] = true;
            _running[item] = MonoTime.currTime;
            _mutex.unlock();
            // WorkItem implementations must turn failures into terminal values.
            try
            {
                // A newly available worker must not overtake cancellation or
                // a queue deadline between watchdog passes.
                if (item.abandonQueued()) item.queueAbandoned();
                else item.execute();
            }
            catch (Throwable) {}
            _mutex.lock();
            lease = &_leases[workspace];
            if (item.changed) ++lease.revision;
            const revision = lease.revision;
            if (item.exclusive) lease.writer = false;
            else --lease.readers;
            if (item.resource.length) _resources.remove(item.resource);
            _running.remove(item);
            _wake.notifyAll();
            _mutex.unlock();
            try item.settle(revision);
            catch (Throwable) {}
        }
    }
}
