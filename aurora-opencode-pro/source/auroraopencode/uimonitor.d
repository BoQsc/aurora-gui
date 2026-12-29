module auroraopencode.uimonitor;

// ===========================================================================
// Always-on UI-thread phase monitor and whole-process stall attribution.
//
// The emergency watchdog (see emergency.d) can tell that the UI heartbeat
// stopped, but its only clue used to be the last `noteActivity` marker - a
// label written before whatever actually blocked, often a paint from the
// previous frame. This module records what the UI thread is doing *now*:
//
//   * nested phase scopes (`uiMonitorPush` / `uiMonitorPop`) keep the active
//     call path and its start time with no per-frame allocation;
//   * a completed phase slower than `uiSlowOperationMs` is recorded in a small
//     in-memory ring and queued to the log as `ui-slow: ...`;
//   * the watchdog reads a snapshot under the same lock. Because the UI thread
//     releases the lock between phases, a frozen UI still leaves the blocking
//     phase and its elapsed time readable;
//   * watchdog wake gaps (when the *whole process* stopped, e.g. a GC
//     stop-the-world pause or system suspension) are recorded separately with
//     the GC pause delta that explains them.
//
// The cost of always-on monitoring is two timestamp/lock operations per phase
// plus one sleeping thread that already exists for the freeze watchdog.
// ===========================================================================

import auroraopencode.core : opencodeStateDirectory;
import auroraopencode.logging : logInfo;
import core.memory : GC;
import core.sync.mutex : Mutex;
import core.time : Duration, MonoTime;
import std.conv : to;
import std.datetime : Clock, SysTime;
import std.file : append, exists, getSize, mkdirRecurse, remove, rename;
import std.path : buildPath;
import std.array : appender;

/// A completed UI phase at or above this many milliseconds is recorded as a
/// slow operation. Kept low enough to expose sub-freeze hitches that precede a
/// full stall, while staying above ordinary frame work.
public enum double uiSlowOperationMs = 150.0;

/// Track this explicitly in the log: longer phases are written asynchronously
/// through the normal logger; the ring keeps them for the freeze report.
private enum size_t maxPhaseDepth = 32;
private enum size_t slowRingSize = 48;
private enum ulong monitorLogMaxBytes = 1 * 1024 * 1024;

private struct UiPhaseFrame
{
    string name;
    string detail;
    MonoTime started;
}

private struct SlowUiOperation
{
    string path;
    double ms;
    SysTime at;
}

private __gshared Mutex _mutex;
private __gshared UiPhaseFrame[maxPhaseDepth] _phases;
private __gshared size_t _depth;
private __gshared SlowUiOperation[slowRingSize] _slow;
private __gshared size_t _slowCount;
private __gshared size_t _slowNext;
private __gshared ulong _phaseCount;
private __gshared double _lastTickMs;

shared static this()
{
    _mutex = new Mutex();
}

private double elapsedMs(MonoTime started)
{
    return (MonoTime.currTime - started).total!"usecs" / 1000.0;
}

private string formatMs(double ms)
{
    const rounded = cast(long)(ms + 0.5);
    return to!string(rounded) ~ " ms";
}

private string formatSeconds(double ms)
{
    const tenths = cast(long)(ms / 100.0);
    return to!string(tenths / 10) ~ "." ~ to!string(tenths % 10) ~ " s";
}

private string joinPhasePathLocked(size_t upTo, string withDetail)
{
    auto text = appender!string();
    foreach (i; 0 .. upTo)
    {
        if (i > 0) text.put(" > ");
        text.put(_phases[i].name);
    }
    if (withDetail.length)
    {
        text.put(" [");
        text.put(withDetail);
        text.put("]");
    }
    return text.data;
}

/// UI thread: begin a named operation. Pairs with `uiMonitorPop` via
/// `scope (exit)`. Safe from any thread, though only the UI thread's phases
/// are meaningful to the freeze watchdog.
public void uiMonitorPush(string name, string detail = "") nothrow
{
    try
    {
        _mutex.lock();
        scope (exit) _mutex.unlock();
        ++_phaseCount;
        if (_depth < maxPhaseDepth)
        {
            _phases[_depth].name = name;
            _phases[_depth].detail = detail;
            _phases[_depth].started = MonoTime.currTime;
            ++_depth;
        }
    }
    catch (Throwable) {}
}

/// UI thread: finish the innermost phase and record it when it was slow.
public void uiMonitorPop() nothrow
{
    try
    {
        string path, detail;
        double ms;
        bool record;
        _mutex.lock();
        if (_depth == 0)
        {
            _mutex.unlock();
            return;
        }
        const index = _depth - 1;
        ms = elapsedMs(_phases[index].started);
        detail = _phases[index].detail;
        if (index == 0)
        {
            // Top-level tick frame duration is useful even when fast.
        }
        if (ms >= uiSlowOperationMs)
        {
            path = joinPhasePathLocked(_depth, detail);
            SlowUiOperation op;
            op.path = path;
            op.ms = ms;
            op.at = Clock.currTime;
            _slow[_slowNext] = op;
            _slowNext = (_slowNext + 1) % slowRingSize;
            if (_slowCount < slowRingSize) ++_slowCount;
            record = true;
        }
        if (_depth == 1 && _phases[0].name == "onTick")
            _lastTickMs = ms;
        _phases[index].name = "";
        _phases[index].detail = "";
        --_depth;
        _mutex.unlock();
        if (record)
        {
            // logInfo only queues; it never performs disk I/O on this thread.
            try logInfo("ui-slow: " ~ path ~ " " ~ formatMs(ms));
            catch (Throwable) {}
        }
    }
    catch (Throwable) {}
}

/// Snapshot of the monitor for a freeze report.
public struct UiMonitorSnapshot
{
    bool hasPhase;
    string path;
    string detail;
    double currentMs;
    string[] recentSlow;
    ulong phaseCount;
    double lastTickMs;
}

/// Watchdog thread: read the current UI phase path and recent slow operations.
public UiMonitorSnapshot uiMonitorSnapshot()
{
    UiMonitorSnapshot result;
    try
    {
        _mutex.lock();
        scope (exit) _mutex.unlock();
        result.phaseCount = _phaseCount;
        result.lastTickMs = _lastTickMs;
        if (_depth > 0)
        {
            result.hasPhase = true;
            result.path = joinPhasePathLocked(_depth, "");
            result.detail = _phases[_depth - 1].detail;
            result.currentMs = elapsedMs(_phases[_depth - 1].started);
        }
        const count = cast(size_t) _slowCount;
        if (count > 0)
        {
            result.recentSlow.reserve(count);
            const first = (_slowNext + slowRingSize - count) % slowRingSize;
            foreach (offset; 0 .. count)
            {
                const op = _slow[(first + offset) % slowRingSize];
                result.recentSlow ~= op.path ~ ": " ~ formatMs(op.ms);
            }
        }
    }
    catch (Throwable) {}
    return result;
}

/// Human-readable monitor section appended to the emergency report.
public string uiMonitorReportText()
{
    auto text = appender!string();
    const snapshot = uiMonitorSnapshot();
    text.put("ui monitor:\n");
    if (snapshot.hasPhase)
    {
        text.put("  active phase: ");
        text.put(snapshot.path);
        if (snapshot.detail.length)
        {
            text.put(" [");
            text.put(snapshot.detail);
            text.put("]");
        }
        text.put(" (running ");
        text.put(formatSeconds(snapshot.currentMs));
        text.put(")\n");
    }
    else
        text.put("  active phase: (none recorded)\n");
    text.put("  completed phases: " ~ to!string(snapshot.phaseCount) ~
        "; last tick: " ~ formatMs(snapshot.lastTickMs) ~ "\n");
    if (snapshot.recentSlow.length)
    {
        text.put("  recent slow UI operations (newest last):\n");
        foreach (line; snapshot.recentSlow)
        {
            text.put("    - ");
            text.put(line);
            text.put("\n");
        }
    }
    else
        text.put("  recent slow UI operations: none above " ~
            formatMs(uiSlowOperationMs) ~ "\n");
    return text.data;
}

/// GC pause accounting for whole-process stalls. A stop-the-world collection
/// pauses the watchdog too, so the UI-gap detector alone cannot tell it apart
/// from a system suspend without this counter.
public Duration uiGcPauseTotal() nothrow
{
    try return GC.profileStats.totalPauseTime;
    catch (Throwable) return Duration.zero;
}

public string uiGcStatsText() nothrow
{
    try
    {
        const stats = GC.profileStats();
        return "gc: collections=" ~ to!string(stats.numCollections) ~
            " totalPause=" ~ to!string(stats.totalPauseTime.total!"msecs") ~
            " ms maxPause=" ~ to!string(stats.maxPauseTime.total!"msecs") ~
            " ms maxCollection=" ~
            to!string(stats.maxCollectionTime.total!"msecs") ~ " ms";
    }
    catch (Throwable) return "gc: unavailable";
}

private string monitorLogPath()
{
    return buildPath(opencodeStateDirectory(), "logs", "freeze-monitor.log");
}

/// Append one line to `logs/freeze-monitor.log`. Called from the watchdog
/// thread (never from the UI paint path). Best-effort and size-bounded.
public void uiMonitorAppendLine(string line) nothrow
{
    try
    {
        const path = monitorLogPath();
        mkdirRecurse(buildPath(opencodeStateDirectory(), "logs"));
        if (exists(path) && getSize(path) >= monitorLogMaxBytes)
        {
            const previous = path ~ ".previous";
            if (exists(previous)) remove(previous);
            rename(path, previous);
        }
        append(path, Clock.currTime.toISOExtString() ~ " " ~ line ~ "\n");
    }
    catch (Throwable) {}
}

/// Watchdog thread: the gap between two of its own wakes exceeded the freeze
/// threshold, so the *whole process* was not running. Attribute what we can:
/// a D GC stop-the-world pause explains the gap when its pause time grew by a
/// comparable amount; otherwise record it as an external/whole-process stall.
public void uiMonitorRecordProcessStall(double gapSeconds,
    double gcPauseSeconds, string context, string activity)
{
    const gcExplains = gcPauseSeconds >= 0.5 && gcPauseSeconds >= gapSeconds * 0.5;
    const cause = gcExplains
        ? "GC stop-the-world pause"
        : "whole process was not scheduled (system sleep, debugger pause, or blocking stop-the-world hold)";
    auto line = appender!string();
    line.put("process-stall: watchdog gap=");
    line.put(to!string(cast(long)(gapSeconds * 100 + 0.5) / 100.0));
    line.put(" s; gcPauseDelta=");
    line.put(to!string(cast(long)(gcPauseSeconds * 100 + 0.5) / 100.0));
    line.put(" s; cause=");
    line.put(cause);
    line.put("; context=");
    line.put(context);
    line.put("; last activity=");
    line.put(activity);
    const text = line.data;
    uiMonitorAppendLine(text);
    try logInfo("freeze-monitor: " ~ text);
    catch (Throwable) {}
}

/// Test-only: clear in-memory state so isolated fixtures start clean.
public void resetUiMonitorForTesting()
{
    try
    {
        _mutex.lock();
        scope (exit) _mutex.unlock();
        foreach (ref frame; _phases)
        {
            frame.name = "";
            frame.detail = "";
        }
        _depth = 0;
        foreach (ref op; _slow)
        {
            op.path = "";
            op.ms = 0;
        }
        _slowCount = 0;
        _slowNext = 0;
        _phaseCount = 0;
        _lastTickMs = 0;
    }
    catch (Throwable) {}
}

unittest
{
    resetUiMonitorForTesting();
    uiMonitorPush("tick");
    uiMonitorPush("service", "tool");
    auto snapshot = uiMonitorSnapshot();
    assert(snapshot.hasPhase && snapshot.path == "tick > service" &&
        snapshot.detail == "tool", "active phase path was not recorded");
    uiMonitorPop();
    snapshot = uiMonitorSnapshot();
    assert(snapshot.path == "tick" && snapshot.detail.length == 0,
        "nested phase pop did not restore the parent");
    uiMonitorPop();
    snapshot = uiMonitorSnapshot();
    assert(!snapshot.hasPhase, "phase stack was not empty after pop");
}
