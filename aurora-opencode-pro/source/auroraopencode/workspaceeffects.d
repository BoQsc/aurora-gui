module auroraopencode.workspaceeffects;

import auroraopencode.core : ChatMessage;

/// workspaceChanged is deliberately conservative: it invalidates receipts even
/// when observation was incomplete. It is not proof that an artifact was edited.
bool observedWorkspaceMutation(const ref ChatMessage message)
{
    if (message.workspaceEffect.length) return message.workspaceEffect == "changed";
    // Legacy command receipts had no observation provenance. Keep their
    // conservative invalidation, without inventing a confirmed artifact edit.
    if (message.toolName == "run" || message.toolName == "bash")
        return message.diffAdditions > 0 || message.diffDeletions > 0 || message.toolDiff.length > 0;
    return message.workspaceChanged;
}

bool uncertainWorkspaceEffect(const ref ChatMessage message)
{
    return message.workspaceEffect == "unknown" ||
        (!message.workspaceEffect.length && message.workspaceChanged &&
            (message.toolName == "run" || message.toolName == "bash"));
}
