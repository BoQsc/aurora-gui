module aurorahost.file_watch;

import core.time : MonoTime, msecs;
import std.datetime : SysTime;
import std.file : timeLastModified;

/// Poll at a bounded rate independent of rendering and input frequency.
/// Accept only after a successful load. A partially written revision gets
/// two retries even if the writer preserves its modification time.
struct FileWatch
{
    private MonoTime _next;
    private SysTime _accepted;
    private SysTime _failed;
    private bool _ready;
    private int _failures;
    private MonoTime _retry;
    private ulong _checks;

    ulong checks() const { return _checks; }

    bool changed(string path, out SysTime stamp, uint intervalMs = 100)
    {
        const now = MonoTime.currTime;
        if (now < _next)
            return false;
        _next = now + intervalMs.msecs;
        ++_checks;
        try
            stamp = timeLastModified(path);
        catch (Exception)
            return false; // a replace may temporarily remove the source
        if (_ready && stamp == _accepted)
            return false;
        return !_failures || stamp != _failed ||
            (_failures < 3 && now >= _retry);
    }

    bool accepted(SysTime stamp) const { return _ready && stamp == _accepted; }

    void accept(SysTime stamp)
    {
        _accepted = stamp;
        _ready = true;
        _failures = 0;
    }

    void reject(SysTime stamp)
    {
        if (stamp != _failed)
            _failures = 0;
        _failed = stamp;
        ++_failures;
        _retry = MonoTime.currTime + 150.msecs;
    }
}
