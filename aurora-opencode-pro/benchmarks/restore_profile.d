module restore_profile;

// Offline fixture for measuring the storage work that overlaps window creation.
import auroraopencode.restorestore : readRestoreBundle, readThreadHistory,
    readThreadHistoryPreview;
import auroraopencode.runtime : DurableAgentRuntime;
import core.memory : GC;
import core.time : MonoTime;
import std.algorithm : sort;
import std.array : appender, join, replicate;
import std.conv : text;
import std.datetime : Clock;
import std.file : getSize, mkdirRecurse, rmdirRecurse, tempDir, write;
import std.path : buildPath;
import std.stdio : writeln;

private void measure(string name, void delegate() run)
{
    long[] samples;
    ulong[] allocated;
    foreach (_; 0 .. 5)
    {
        GC.collect();
        const before = GC.allocatedInCurrentThread();
        const start = MonoTime.currTime;
        run();
        samples ~= (MonoTime.currTime - start).total!"usecs";
        allocated ~= GC.allocatedInCurrentThread() - before;
    }
    samples.sort();
    allocated.sort();
    writeln(name, " median_us=", samples[2], " allocated_bytes=", allocated[2],
        " samples_us=", samples);
}

int main()
{
    const state = buildPath(tempDir(), text("pro-restore-", Clock.currTime.stdTime));
    mkdirRecurse(buildPath(state, "threads"));
    scope (exit) rmdirRecurse(state);
    const step = `{"id":"s1","text":"Measure the time from the first click to the visible transcript.","status":"completed","evidence":["isolated run"]}`;
    const plan = `{"at":1700000000,"objective":"Open chats quickly","source":"model","status":"completed","steps":[` ~ step ~ `],"nestedPlans":[]}`;
    const plans = [plan].replicate(56).join(",");
    const archive = `{\"evidence\":\"old task\"}`.replicate(120);
    auto index = appender!string();
    index.put(`{"version":2,"currentId":"t0","sessions":[`);
    foreach (i; 0 .. 512)
    {
        if (i) index.put(',');
        index.put(text(`{"id":"t`, i, `","title":"Chat `, i,
            `","activeLeaf":"m599","planHistory":[`, plans,
            `],"taskArchive":["`, archive, `"]}`));
    }
    index.put("]}");
    const indexPath = buildPath(state, "threads.index.json");
    write(indexPath, index.data);

    const line = `A long tool output with \"quotes\", C:\\project\\file.d and some UTF-8 — 文本.\n`;
    const body = line.replicate(64);
    auto thread = appender!string();
    thread.put(`{"messages":[`);
    foreach (i; 0 .. 600)
    {
        if (i) thread.put(',');
        thread.put(text(`{"id":"m`, i, `","parentId":"`, i ? text("m", i - 1) : "",
            `","createdAt":1700000000,"role":"assistant","content":"`, body, `"}`));
    }
    thread.put("]}");
    const path = buildPath(state, "threads", "t0.json");
    write(path, thread.data);
    writeln("index_bytes=", getSize(indexPath), " thread_bytes=", getSize(path));
    auto runtime = new DurableAgentRuntime(buildPath(state, "runtime-events.jsonl"));
    measure("restore", {
        auto bundle = readRestoreBundle(state, runtime);
        assert(!bundle.journalError.length && bundle.sessions.length == 512);
        assert(bundle.sessions[$ - 1].planHistory.length == 56);
        assert(bundle.histories["t0"].messages.length == 600);
    });
    measure("history", {
        auto history = readThreadHistory(state, "t0");
        assert(!history.error.length && history.messages.length == 600);
    });
    measure("preview", {
        auto page = readThreadHistoryPreview(state, "t0", "m599", 120);
        assert(page.messages.length == 120 && page.hasOlder);
    });
    return 0;
}
