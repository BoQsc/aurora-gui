module auroraopencode.queuedprompts;

import auroraopencode.core : ChatSession, ChatPromptContext;

public void queuePrompt(ref ChatSession session, string text, ChatPromptContext context, bool steering)
{
    auto texts = steering ? &session.queuedGuidance : &session.queuedFollowUps;
    auto contexts = steering ? &session.queuedGuidanceContext : &session.queuedFollowUpContext;
    // Legacy text additions need no attachment slots until one is supplied.
    if (context.text.length || context.images.length || context.inputId.length)
    { (*contexts).length = (*texts).length; *contexts ~= context; }
    *texts ~= text;
}

public struct QueuedPrompt { string text; ChatPromptContext context; }

public QueuedPrompt takeQueuedPrompt(ref ChatSession session, bool steering, size_t index = 0)
{
    auto texts = steering ? &session.queuedGuidance : &session.queuedFollowUps;
    auto contexts = steering ? &session.queuedGuidanceContext : &session.queuedFollowUpContext;
    if (index >= (*texts).length) throw new Exception("Pending prompt is unavailable");
    QueuedPrompt result; result.text = (*texts)[index];
    if (index < (*contexts).length)
    {
        result.context = (*contexts)[index];
        *contexts = (*contexts)[0 .. index] ~ (*contexts)[index + 1 .. $];
    }
    *texts = (*texts)[0 .. index] ~ (*texts)[index + 1 .. $];
    return result;
}

/// Move a still-pending prompt from one queue position to another, keeping its
/// saved input/attachment context aligned with the text. Returns false for an
/// out-of-range or no-op move.
private T[] moveQueuedItem(T)(T[] items, size_t source, size_t target)
{
    T moved = items[source];
    items = items[0 .. source] ~ items[source + 1 .. $];
    return items[0 .. target] ~ moved ~ items[target .. $];
}

public bool moveQueuedPrompt(ref ChatSession session, bool steering,
    size_t from, size_t to)
{
    auto texts = steering ? &session.queuedGuidance : &session.queuedFollowUps;
    auto contexts = steering ? &session.queuedGuidanceContext : &session.queuedFollowUpContext;
    const count = (*texts).length;
    if (from >= count || to >= count || from == to) return false;
    *texts = moveQueuedItem(*texts, from, to);
    if ((*contexts).length > 0)
    {
        // Legacy text-only additions may have left the context list shorter
        // than the text list. Align it first so the moved item keeps its own
        // context instead of shifting another entry's context.
        if ((*contexts).length < count) (*contexts).length = count;
        if (from < (*contexts).length && to < (*contexts).length)
            *contexts = moveQueuedItem(*contexts, from, to);
    }
    return true;
}
