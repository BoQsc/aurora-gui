module freeze_monitor_contracts;

// Focused probe for the UI freeze monitor:
//   * nested phases are visible to the watchdog while the UI is blocked;
//   * slow completed phases enter the report ring;
//   * the emergency report names the active phase instead of only a stale
//     activity marker;
//   * whole-process stalls are recorded with GC-pause attribution.

import auroraopencode.core : setOpencodeStateDirectoryForTesting;
import auroraopencode.emergency : emergencyLastReportPath, emergencyTrigger;
import auroraopencode.uimonitor : resetUiMonitorForTesting,
    uiMonitorPush, uiMonitorPop, uiMonitorRecordProcessStall,
    uiMonitorReportText, uiMonitorSnapshot;
import core.thread : Thread;
import core.time : msecs;
import std.algorithm : canFind;
import std.conv : to;
import std.datetime : Clock;
import std.file : mkdirRecurse, readText, write;
import std.path : buildPath;
import std.stdio : writeln;

int main()
{
    const state = buildPath("tmp", "freeze-monitor-state-" ~
        to!string(Clock.currTime.stdTime));
    mkdirRecurse(buildPath(state, "logs"));
    setOpencodeStateDirectoryForTesting(state);
    resetUiMonitorForTesting();

    // Nested phases: the watchdog sees the full path while the UI is inside it.
    uiMonitorPush("onTick");
    uiMonitorPush("serviceExecution");
    {
        auto snapshot = uiMonitorSnapshot();
        assert(snapshot.hasPhase, "watchdog snapshot lost the active phase");
        assert(snapshot.path == "onTick > serviceExecution",
            "watchdog snapshot named the wrong path: " ~ snapshot.path);
        assert(snapshot.detail.length == 0, "unexpected detail");
    }
    uiMonitorPush("applyToolResult", "run");
    auto nested = uiMonitorSnapshot();
    assert(nested.path == "onTick > serviceExecution > applyToolResult",
        "nested path was not recorded: " ~ nested.path);
    assert(nested.detail == "run", "detail was not recorded");

    // An emergency raised while the phase stack is active names that phase in
    // the durable report.
    emergencyTrigger("monitor contract freeze");
    const reportPath = emergencyLastReportPath();
    assert(reportPath.length > 0, "emergency report path was not recorded");
    const report = readText(reportPath);
    assert(report.canFind("ui monitor:"),
        "emergency report is missing the monitor section");
    assert(report.canFind("active phase: onTick > serviceExecution > applyToolResult [run]"),
        "emergency report did not name the active UI phase:\n" ~ report);
    uiMonitorPop();
    uiMonitorPop();
    uiMonitorPop();
    assert(!uiMonitorSnapshot().hasPhase, "phase stack did not unwind");

    // A completed slow phase enters the ring exposed to the report.
    uiMonitorPush("slowPhase");
    Thread.sleep(180.msecs);
    uiMonitorPop();
    const slow = uiMonitorSnapshot();
    assert(slow.recentSlow.length > 0,
        "a slow UI phase was not recorded in the report ring");
    bool sawSlow;
    foreach (line; slow.recentSlow)
        if (line.canFind("slowPhase")) sawSlow = true;
    assert(sawSlow, "the slow phase was not named in the ring");
    assert(uiMonitorReportText().canFind("slowPhase"),
        "report text omitted the slow phase");

    // Whole-process stalls name a GC pause when the GC pause counter explains
    // the gap, and otherwise record an external/whole-process stall.
    uiMonitorRecordProcessStall(8.0, 7.5, "idle", "paintMarkdown");
    uiMonitorRecordProcessStall(8.0, 0.1, "idle", "paintMarkdown");
    const monitorLog = readText(buildPath(state, "logs", "freeze-monitor.log"));
    assert(monitorLog.canFind("process-stall:") &&
        monitorLog.canFind("GC stop-the-world pause"),
        "GC-attributed whole-process stall was not recorded:\n" ~ monitorLog);
    assert(monitorLog.canFind("whole process was not scheduled"),
        "external whole-process stall was not recorded:\n" ~ monitorLog);

    writeln("PASS freeze monitor records active phases, slow operations and whole-process stalls");
    return 0;
}
