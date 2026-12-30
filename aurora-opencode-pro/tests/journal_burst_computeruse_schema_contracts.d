module journal_burst_computeruse_schema_contracts;

// A healthy journal backlog is backpressure, never a storage failure, and the
// model-facing `steps` schema carries the same field descriptions as the
// top-level computer arguments so batch steps are filled correctly.

import auroraopencode.repository;
import auroraopencode.runtime;
import auroraopencode.computeruse : experimentalComputerUseTools, setComputerUseSetting;
import core.sync.semaphore : Semaphore;
import core.thread : Thread;
import core.time : MonoTime, msecs;
import std.conv : to;
import std.file : mkdirRecurse;
import std.json : parseJSON;
import std.path : buildPath;
import std.stdio : writeln;

int main()
{
    const state = buildPath(".", "journal-burst-state");
    mkdirRecurse(state);
    auto repository = new ConversationRepository();
    scope (exit) repository.close();
    auto entered = new Semaphore();
    auto release = new Semaphore();
    assert(repository.submit({ entered.notify(); release.wait(); }));
    entered.wait();
    // A fallback release makes regressions fail instead of hanging the runner.
    auto rescue = new Thread({ Thread.sleep(1200.msecs); release.notify(); });
    rescue.start();
    scope (exit) rescue.join();
    auto runtime = new RepositoryRuntime(repository,
        buildPath(state, "runtime-events.jsonl"));
    const started = MonoTime.currTime;
    foreach (i; 0 .. 240)
    {
        AgentRuntimeEvent event;
        event.kind = AgentEventKind.threadUpdated;
        event.threadId = "burst";
        event.payloadJson = `{"i":` ~ to!string(i) ~ `}`;
        assert(runtime.enqueue(event),
            "a queued journal event was rejected while the worker was busy");
    }
    assert((MonoTime.currTime - started).total!"msecs" < 100,
        "enqueueing a journal burst blocked the caller");
    assert(!runtime.effectsBlocked(),
        "a healthy journal backlog was latched as a storage failure");
    assert(runtime.lastError().length == 0, runtime.lastError());
    release.notify();
    repository.flush();
    assert(runtime.history().length == 240,
        "a journal event from the accepted burst was dropped");
    assert(!runtime.effectsBlocked() && runtime.lastError().length == 0,
        "journal burst recovery left the runtime blocked");

    setComputerUseSetting(true);
    scope (exit) setComputerUseSetting(false);
    auto tools = experimentalComputerUseTools();
    assert(tools.length == 1);
    auto schema = parseJSON(tools[0].parametersJson);
    auto item = schema["properties"]["steps"]["items"]["properties"];
    assert(item["name"]["description"].str.length > 0,
        "steps item `name` lost its description");
    assert(item["text"]["description"].str.length > 0,
        "steps item `text` lost its description");
    assert(item["name"]["description"].str ==
        schema["properties"]["name"]["description"].str);
    assert(item["window"]["description"].str.length > 0,
        "steps item `window` lost its description");
    writeln("PASS 240-event journal burst accepted without storage block and ",
        "nested steps schema keeps field descriptions");
    return 0;
}
