module commandcode_session_header_contracts;

// CommandCode rejects provider requests without a CommandCode-Session-Id
// header carrying one stable value per conversation. OpenCode Go keeps its
// existing x-opencode-session contract; unrelated endpoints receive neither.

import auroraopencode.core : ChatMessage, ChatSession, commandcodeBaseUrl,
    isCommandCodeApiBaseUrl, isOpenCodeApiBaseUrl, opencodeGoBaseUrl,
    providerSessionHeader, sessionRoutingKey;
import auroraopencode.opencode_client : OpenCodeClient;
import core.time : seconds;
import auroraopencode.retrypolicy : ProviderRetryPolicy;
import auroraopencode.workerbudget : WorkerBudget;
import std.stdio : writeln;

int main()
{
    assert(isCommandCodeApiBaseUrl(commandcodeBaseUrl));
    assert(isCommandCodeApiBaseUrl(" HTTPS://API.COMMANDCODE.AI/provider/v1/ "));
    assert(!isCommandCodeApiBaseUrl(opencodeGoBaseUrl));
    assert(isOpenCodeApiBaseUrl(opencodeGoBaseUrl));

    assert(providerSessionHeader(commandcodeBaseUrl, "aurora-conv-1") ==
        "CommandCode-Session-Id: aurora-conv-1\r\n");
    assert(providerSessionHeader(opencodeGoBaseUrl, "aurora-conv-1") ==
        "x-opencode-session: aurora-conv-1\r\n");
    assert(providerSessionHeader("https://example.com/v1", "aurora-conv-1") == "");
    assert(providerSessionHeader(commandcodeBaseUrl, "") == "");

    ChatSession session;
    ChatMessage first;
    first.id = "msg-first";
    first.role = "user";
    first.content = "hello";
    session.messages ~= first;
    const key = sessionRoutingKey(session);
    assert(key == "aurora-msg-first");
    // Adding turns keeps the same per-conversation value.
    ChatMessage reply;
    reply.id = "msg-reply";
    reply.role = "assistant";
    reply.content = "hi";
    session.messages ~= reply;
    assert(sessionRoutingKey(session) == key);
    assert(providerSessionHeader(commandcodeBaseUrl, key) ==
        "CommandCode-Session-Id: aurora-msg-first\r\n");

    ChatSession other;
    ChatMessage otherFirst;
    otherFirst.id = "msg-other";
    otherFirst.role = "user";
    other.messages ~= otherFirst;
    assert(sessionRoutingKey(other) != key);

    auto budget = new WorkerBudget(1);
    auto client = new OpenCodeClient(commandcodeBaseUrl, "fixture-key",
        ProviderRetryPolicy(5.seconds), budget);
    scope (exit) client.closeSession();
    client.setOpenCodeSession(key);
    assert(client.openCodeSession() == key);
    client.setOpenCodeSession("");
    assert(client.openCodeSession() == key,
        "empty session override must keep the stable conversation id");

    writeln("commandcode_session_header_contracts: PASS");
    return 0;
}
