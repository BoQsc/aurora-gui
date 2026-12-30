module time_perception_contracts;

import auroraopencode.core : ChatMessage, ChatSession;
import auroraopencode.requestpolicy : RequestPolicy, prepareAgentRequest;
import auroraopencode.timecontext : timePerceptionContext;
import core.time : minutes;
import std.datetime : Clock, DateTime, SimpleTimeZone, SysTime, UTC;
import std.stdio : writeln;
import std.string : indexOf;

void main()
{
    const instant = SysTime(DateTime(2026, 12, 30, 13, 4, 5), UTC());
    const nowUnix = instant.toUnixTime();
    immutable ist = new immutable SimpleTimeZone(minutes(330), "IST");
    const localNow = instant.toOtherTZ(ist);

    ChatSession session;
    ChatMessage human;
    human.id = "u1"; human.role = "user"; human.content = "hello";
    human.createdAt = nowUnix - 90;
    ChatMessage assistant;
    assistant.id = "a1"; assistant.parentId = "u1";
    assistant.role = "assistant"; assistant.content = "working";
    assistant.createdAt = nowUnix - 45;
    ChatMessage tool;
    tool.id = "t1"; tool.parentId = "a1";
    tool.role = "tool"; tool.toolName = "run"; tool.toolCallId = "c1";
    tool.content = "ok"; tool.createdAt = nowUnix - 20; tool.toolElapsedMs = 1500;
    ChatMessage control;
    control.id = "i1"; control.parentId = "t1";
    control.role = "user"; control.internal = true; control.content = "control";
    control.createdAt = nowUnix - 5;
    session.messages = [human, assistant, tool, control];
    session.activeLeafId = "i1";
    session.goal = "Ship it";
    session.goalStatus = "active";
    session.goalStartedAt = nowUnix - 3600;

    const context = timePerceptionContext(session, localNow);
    assert(context.indexOf(
        "Clock snapshot (request preparation): Wednesday, 2026-12-30 18:34:05 local") >= 0,
        context);
    assert(context.indexOf("Local timezone: UTC+05:30 (IST)") >= 0, context);
    assert(context.indexOf("UTC time: 2026-12-30T13:04:05Z") >= 0, context);
    assert(context.indexOf(
        "Latest human message: 2026-12-30 18:32:35 local (1m 30s ago)") >= 0, context);
    assert(context.indexOf(
        "Latest assistant message: 2026-12-30 18:33:20 local (45s ago)") >= 0, context);
    assert(context.indexOf(
        "Latest tool result: 2026-12-30 18:33:45 local (20s ago; tool took 1.5s)") >= 0,
        context);
    assert(context.indexOf(
        "Active goal started: 2026-12-30 17:34:05 local (1h ago)") >= 0, context);
    assert(context.indexOf("does not advance while you think or stream") >= 0, context);

    const later = SysTime.fromUnixTime(nowUnix + 10, ist);
    const updated = timePerceptionContext(session, later);
    assert(updated.indexOf("UTC time: 2026-12-30T13:04:15Z") >= 0, updated);
    assert(updated.indexOf(
        "Latest human message: 2026-12-30 18:32:35 local (1m 40s ago)") >= 0, updated);
    assert(updated.indexOf(
        "Latest assistant message: 2026-12-30 18:33:20 local (55s ago)") >= 0, updated);
    assert(updated.indexOf(
        "Latest tool result: 2026-12-30 18:33:45 local (30s ago; tool took 1.5s)") >= 0,
        updated);
    assert(updated != context, "advancing the clock must refresh the time snapshot");

    immutable est = new immutable SimpleTimeZone(minutes(-300), "EST");
    ChatSession legacy;
    ChatMessage old;
    old.id = "legacy-1"; old.role = "user"; old.content = "old";
    old.time = "12:00"; old.createdAt = 0;
    legacy.messages = [old];
    legacy.activeLeafId = old.id;
    const legacyContext = timePerceptionContext(legacy, instant.toOtherTZ(est));
    assert(legacyContext.indexOf("Local timezone: UTC-05:00 (EST)") >= 0, legacyContext);
    assert(legacyContext.indexOf(
        "No timestamped conversation events are recorded in the active branch.") >= 0,
        legacyContext);
    assert(legacyContext.indexOf("Latest human message") < 0, legacyContext);

    RequestPolicy policy;
    policy.toolsEnabled = false;
    policy.baseSystemPrompt = "BASE-STABLE";
    ChatSession request;
    ChatMessage question;
    question.id = "q1"; question.role = "user"; question.content = "what time is it?";
    question.createdAt = Clock.currTime.toUnixTime();
    request.messages = [question];
    request.activeLeafId = question.id;
    const prepared = prepareAgentRequest(request, policy);
    assert(prepared.messages.length == 3, "expected base prompt, user message and time context");
    assert(prepared.messages[0].role == "system" &&
        prepared.messages[0].content == "BASE-STABLE",
        "the cache-stable system prompt must not include the dynamic clock");
    assert(prepared.messages[1].role == "user" &&
        prepared.messages[1].content == "what time is it?");
    assert(prepared.messages[$ - 1].role == "system" &&
        prepared.messages[$ - 1].content.indexOf("# Time perception") >= 0,
        "the time snapshot must be a late system message after conversation history");

    writeln("PASS agent time perception: timezone, UTC, ages, freshness, legacy fallback, late request context");
}