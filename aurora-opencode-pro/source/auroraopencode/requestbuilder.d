module auroraopencode.requestbuilder;

import auroraopencode.core : ChatMessage, ChatSession, ChatRequestMessage,
    OpenCodeToolCall, activeMessagePath;
import auroraopencode.imagehistory : requestHistoryImageIndices, isScreenshot;
import auroraopencode.imagecontext : retiredImageIds, imageReferenceId;
import std.algorithm : canFind;
import std.conv : to;
import std.json : JSONType, parseJSON;
import auroraopencode.outputguard : outputFailurePrefix, outputRecoveryMarker;
import std.string : startsWith;
import auroraopencode.grepformat : compactGrepHistory;
import auroraopencode.controlhistory : controlHistoryBoundary,
    durableTaskCheckpointPrefix, internalControlInstructionPrefix,
    turnControlState;


// Wire projection is independent of widgets, settings, and provider I/O.
/// A control record that can open the current automatic turn: a goal resume or
/// continuation, an output-recovery directive, or progress guidance. Task-state
/// checkpoints, compaction boundaries and retired plan-reconciliation
/// checkpoints are history, not live instructions.
private bool liveControlInstruction(const ref ChatMessage message)
{
    if (!message.internal || message.images.length) return false;
    if (message.content.startsWith(durableTaskCheckpointPrefix) ||
        message.content.startsWith(controlHistoryBoundary) ||
        message.content.startsWith("Plan progress checkpoint: ") ||
        message.content.startsWith("Plan review reminder: ")) return false;
    return turnControlState(message);
}

/// Tool-call arguments travel on the wire as a JSON object string. Strict
/// providers reject the entire conversation when a historical failed call
/// still carries malformed arguments, so repair only the projected copy. The
/// saved transcript keeps the original failure evidence.
private OpenCodeToolCall[] repairedOutgoingToolCalls(
    const(OpenCodeToolCall)[] calls)
{
    auto projected = calls.dup;
    foreach (ref call; projected)
    {
        bool validObject;
        try
        {
            const value = parseJSON(call.arguments);
            validObject = value.type == JSONType.object;
        }
        catch (Exception) {}
        if (!validObject) call.arguments = "{}";
    }
    return projected;
}

public ChatRequestMessage[] projectRequestMessages(
        const ref ChatSession session, string afterMessageId = "",
        bool orchestratorSummaryView = false, size_t imageLimit = 2,
        size_t[]* sourcePositions = null)
    {
        ChatRequestMessage[] messages;
        if (sourcePositions !is null) *sourcePositions = null;
        const path = activeMessagePath(session);
        // Keep rejected no-action answers in saved history without teaching
        // subsequent requests to reproduce them. Preserve paired tool results.
        bool[size_t] supersededAnswers;
        bool repairing;
        import auroraopencode.taskstate : taskControlMessage;
        foreach_reverse (index; path)
        {
            const ref message = session.messages[index];
            if ((message.role == "tool" && !message.failed && !taskControlMessage(message)) ||
                (message.role == "user" && !message.internal)) repairing = false;
            if (message.internal && (message.content.startsWith(outputRecoveryMarker) ||
                message.content.startsWith("Execution recovery: "))) repairing = true;
            if (repairing && message.role == "assistant" && !message.toolCalls.length)
                supersededAnswers[index] = true;
        }
        size_t slot = 0;
        if (afterMessageId.length)
            foreach (i, index; path)
                if (session.messages[index].id == afterMessageId) { slot = i + 1; break; }
        auto historyImages = requestHistoryImageIndices(session, path, slot,
            imageLimit);
        const retired = retiredImageIds(session, path);
        // An automatic turn is opened by an internal control instruction, and
        // that message is normally filtered as superseded policy state. When it
        // follows the last user/assistant/tool message it is the only thing
        // saying why this request exists. Deliver the newest such instruction as
        // the turn's user message: a system-only tail left the request ending on
        // the assistant's own answer, so chat templates that hoist system
        // content showed the model no new turn. The reported goal resume then
        // reasoned "There is no user" and answered "Nothing further changed",
        // and recovery prompts were re-answered instead of acted on.
        size_t lastConversation = size_t.max;
        foreach_reverse (index; path)
            if (!session.messages[index].internal)
            { lastConversation = index; break; }
        size_t liveInstruction = size_t.max;
        if (lastConversation != size_t.max &&
            session.messages[lastConversation].role != "user")
            foreach_reverse (index; path)
            {
                if (index <= lastConversation) break;
                if (liveControlInstruction(session.messages[index]))
                { liveInstruction = index; break; }
            }
        while (slot < path.length)
        {
            const message = session.messages[path[slot]];
            if (path[slot] in supersededAnswers) { ++slot; continue; }
            // One current native state replaces policy-bearing checkpoints.
            // The append-only saved transcript is never rewritten.
            if (turnControlState(message) || (message.internal && message.content.startsWith(controlHistoryBoundary)))
            {
                if (path[slot] != liveInstruction) { ++slot; continue; }
            }
            // Keep failed output in the transcript, but do not teach recovery
            // requests to imitate leaked XML or looping prose.
            if (message.role == "assistant" && message.failed &&
                message.error.startsWith(outputFailurePrefix))
            {
                ++slot;
                continue;
            }
            // experimental: orchestrator - the orchestrator does not read the
            // sub-agents' shared context (their tool rounds are a separate
            // "subchat"); it sees only each sub-agent's prose result. This keeps
            // the orchestrator's request small instead of re-sending everything.
            if (orchestratorSummaryView && message.authorId.length > 0 &&
                !isRouterAgent(session, message.authorId) &&
                !(message.role == "assistant" &&
                    message.toolCalls.length == 0))
            {
                ++slot;
                continue;
            }
            if (message.role == "assistant" && message.toolCalls.length > 0)
            {
                bool[string] outstanding;
                foreach (call; message.toolCalls)
                    outstanding[call.id] = true;
                size_t replyEnd = slot + 1;
                while (replyEnd < path.length &&
                    session.messages[path[replyEnd]].role == "tool")
                {
                    const replyId = session.messages[path[replyEnd]].toolCallId;
                    if (replyId in outstanding) outstanding.remove(replyId);
                    ++replyEnd;
                }
                if (outstanding.length == 0)
                {
                    ChatRequestMessage request;
                    request.role = message.role;
                    request.content = message.content;
                    request.reasoningContent = message.reasoning;
                    request.toolCalls = repairedOutgoingToolCalls(message.toolCalls);
                    messages ~= request;
                    if (sourcePositions !is null) *sourcePositions ~= slot;
                    foreach (k; slot + 1 .. replyEnd)
                    {
                        const reply = session.messages[path[k]];
                        ChatRequestMessage tool;
                        tool.role = reply.role;
                        tool.content = reply.toolName == "grep" ? compactGrepHistory(reply.content) : reply.content;
                        tool.toolCallId = reply.toolCallId;
                        messages ~= tool;
                        if (sourcePositions !is null) *sourcePositions ~= k;
                    }
                }
                else if (message.content.length > 0 ||
                    message.reasoning.length > 0)
                {
                    ChatRequestMessage request;
                    request.role = message.role;
                    request.content = message.content;
                    request.reasoningContent = message.reasoning;
                    messages ~= request;
                    if (sourcePositions !is null) *sourcePositions ~= slot;
                }
                slot = replyEnd;
                continue;
            }
            if (message.role == "tool")
            {
                // Orphan reply that does not follow a kept tool_calls message.
                ++slot;
                continue;
            }
            ChatRequestMessage request;
            // Recovery/finalization guidance is application control state, not
            // something the user said. Keep it in the durable graph for replay,
            // but send it under the system role so it cannot overwrite or
            // impersonate the user's intent in later model turns.
            // A view_image payload is hidden from the transcript as internal,
            // but must stay a user-role multimodal message on the wire. System
            // messages are folded together by the client and most vision chat
            // templates accept image parts only on user messages.
            const internalImage = message.internal && message.images.length > 0;
            const liveTurn = path[slot] == liveInstruction;
            request.role = message.internal && !internalImage
                ? (liveTurn ? "user" : "system") : message.role;
            request.content = message.internal && !internalImage
                ? internalControlInstructionPrefix ~ "\n" ~ message.content
                : message.content;
            if (message.role == "assistant")
                request.reasoningContent = message.reasoning;
            request.toolCallId = message.toolCallId;
            foreach (i; historyImages[slot]) request.images ~= message.images[i];
            foreach (i, image; message.images)
            {
                if (isScreenshot(message, image) && image.base64Data.length == 0) continue;
                const id = imageReferenceId(session, path[slot], i);
                const status = id in retired ? "retired; use recorded findings and reload the original for visual details absent from the answer or summary" :
                    canFind(historyImages[slot], i) ? "pixels attached" : "pixels omitted by image window or request budget";
                request.content ~= "\n[Image " ~ id ~ ": " ~ image.name ~ "; " ~ status;
                if (image.originalWidth > 0 && image.originalHeight > 0)
                    request.content ~= "; original dimensions " ~ to!string(image.originalWidth) ~ "x" ~
                        to!string(image.originalHeight) ~ ", transmitted " ~ to!string(image.width) ~ "x" ~ to!string(image.height);
                const original = image.originalBlob.length ? image.originalBlob : image.blob;
                if (original.length) request.content ~= "; original available via view_image attachmentBlob=" ~ original;
                request.content ~= "]";
            }
            messages ~= request;
            if (sourcePositions !is null) *sourcePositions ~= slot;
            ++slot;
        }
        return messages;
    }

private bool isRouterAgent(const ref ChatSession session, string id)
{
    foreach (agent; session.agents) if (agent.id == id) return agent.router;
    return false;
}
