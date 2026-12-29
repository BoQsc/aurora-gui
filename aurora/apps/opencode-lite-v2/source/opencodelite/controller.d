module opencodelite.controller;

import opencodelite.clipboard : copyText;
import opencodelite.transfer : copyProThread, exportConversation, exportFolder, importConversation, proThreadsFolder;
import opencodelite.session : ChatMessage, ChatSession, SessionEventKind;
import opencodelite.settings;
import opencodelite.projects;
import opencodelite.links;
import opencodelite.passage : Passage, findPassages;
import opencodelite.usage : flashSchedule, grouped, totalTime, usageReport;
import opencodelite.changes : ChangeSet;
import opencodelite.checkpoints : Checkpoints;
import opencodelite.context : TurnContext, decodeHistory, encodeHistory, planText;
import opencodelite.attachments : attachFile, attachScreenshot;
import opencodelite.workspace : workspaceReady;
import std.algorithm.comparison : min, max;
import opencodelite.workspaceopen : openWorkspace;
import opencodelite.store : LiteMessage, LiteSession, SessionStore, QueuedPrompt,
    Attachment, duplicateChat, includesChat, newId, removeChat, stampKey,
    activeIndex, activeSessionId, loadStore, makeMessage, makeSession,
    saveStore, searchSnippet, sessionIndex, sessionsPath, sessionTitle, touchSession;
import opencodelite.http : Cancellation, ModelsResult, fetchModels;
import std.conv : to;
import aurorahost.background : BackgroundTask;
import aurorahost.text_preview : previewText;
import core.time : MonoTime, msecs;
import std.file : FileException, exists;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : baseName, buildPath;
import std.string : indexOf, join, replace, split, splitLines, startsWith, strip, toLower;

enum FilePurpose : string
{
    workspace = "Choose workspace",
    attach = "Attach text or image",
    summarize = "Summarize a file",
    conversation = "Import conversation",
}

string fileAction(FilePurpose purpose)
{
    final switch (purpose)
    {
        case FilePurpose.workspace: return "workspace-path:";
        case FilePurpose.attach: return "attach-path:";
        case FilePurpose.summarize: return "summarize-path:";
        case FilePurpose.conversation: return "import-path:";
    }
}

/// The small host-facing surface the controller needs.
interface LiteView
{
    string text(string id);
    bool setText(string id, string text);
    bool setEnabled(string id, bool enabled);
    bool setVisible(string id, bool visible);
    bool setHeight(string id, int height);
    bool setActive(string id, bool active);
    bool activate(string id);
    bool setMenu(string id, JSONValue[] items);
    string pickFile(FilePurpose purpose, string initialPath);
    bool closeHost();
}

/// Owns the active chat. Worker threads hand results back through service().
final class LiteController
{
    private LiteView _view;
    private LiteSettings _settings;
    private ChatSession _session;
    private SessionStore _store;
    private Projects _projects;
    private ThreadTitle[] _titles;
    private ThreadTitle _openingTitle;
    private string _originChat;
    private bool _manualRefresh;
    private BackgroundTask!(ThreadTitle[]) _titlesJob;
    private BackgroundTask!LiteSession _openJob;
    private string _projectEdit, _changingProject;
    private bool _removeProject;
    private string _status = "Ready";
    private bool _lastFailed;
    private string _streamingId;
    private string _toolActivity;
    private string _outputLine;
    private string[] _promptHistory;
    private int _historyIndex;
    private string[] _availableModels;
    private string _lastSearch;
    private bool _clearAllPending;
    private bool _searchRestored;
    private int _searchIndex;
    private int _searchTotal;
    private int[string] _modelLimits;
    private enum Review { none, plan, undo, help, clearCheckpoints, restoreFiles, build, output, profile, find }
    private Passage[] _matches;
    private int _matchIndex;
    private string _findQuery;
    private size_t _findMessages, _findTailSize;
    private BackgroundTask!string _usageJob;
    private string _usageReport;
    private string _source, _buildResult, _buildCommand;
    private BackgroundTask!string _buildJob;
    private Cancellation _buildCancel;
    private Checkpoints _checkpoints;
    private ChangeSet _restore;
    private string _journalError;
    private size_t _restoreIndex;
    private Review _review;
    private bool _showGoal, _showDetails, _showReminders;
    private MonoTime _nextSchedule;
    private string _scheduleModel;
    private long _totalElapsed;
    private bool _queuePaused;
    private ChangeSet _undo;
    private string _undoChat;
    private MonoTime _turnStart, _nextTimer;
    private int _modelPage;
    private int _editQueuePosition = -1;
    private string _approvalText;
    private string _modelFilter;
    private BackgroundTask!ModelsResult _modelsJob;
    private bool _testingConnection;
    private bool _verified;
    private string _lookupBase, _lookupKey;
    private MonoTime _lookupStart;
    private MonoTime _nextFlush, _nextDraftCheck;
    private bool _pendingStream;
    private bool _savePending;
    private MonoTime _retrySave;
    private bool _watchDraft;
    private string _observedDraft, _observedSearch;
    private bool _connectionDetails;

    this(LiteView view, LiteSettings settings, bool watchDraft = true)
    {
        _view = view;
        _source = liteSourceRoot();
        _settings = settings;
        _watchDraft = watchDraft;
        const existing = exists(sessionsPath());
        _store = loadStore(existing);
        // A replaced controller cannot inherit a worker or approval request.
        bool recovered;
        foreach (ref chat; _store.sessions)
            if (chat.interrupted)
            {
                chat.messages[$ - 1].status = "stopped";
                // During a stream the transcript is checkpointed more often
                // than provider history. Rebuild only this interrupted turn.
                if (chat.messages.length >= 2 && chat.messages[$ - 2].role == "user")
                {
                    const start = chat.messages[$ - 2].historyStart;
                    auto history = decodeHistory(chat.providerHistory);
                    if (start >= 0 && start <= history.length)
                        chat.providerHistory = encodeHistory(history[0 .. start] ~
                            transcriptHistory(chat.messages[$ - 2 .. $]));
                    else chat.providerHistory = "";
                }
                recovered = true;
            }
        applyActivePreferences();
        const hadProjects = exists(projectsPath());
        initializeProjects();
        refreshLinked();
        if (!existing || recovered || !hadProjects || _store.highlight.message.length)
        {
            _store.highlight = Passage.init;
            persist();
        }
        restoreChat();
        int restored = active();
        if (restored >= 0 && _store.sessions[cast(size_t) restored].draft.length > 0 &&
            !safeText("lite-input").length)
            safeSetText("lite-input",
                _store.sessions[cast(size_t) restored].draft);
        if (!providerReady(_settings))
            _status = "Add an API key in Settings";
        else if (_queuePaused)
            _status = "Queue paused";
        refreshView();
    }

    private int active()
    {
        return activeIndex(_store);
    }


    private ref LiteSession chat()
    {
        return _store.sessions[active()];
    }

    private void restoreChat()
    {
        _session = new ChatSession(_settings, chat.id);
        restoreHistory();
        _queuePaused = chat.queue.length != 0;
        _lastFailed = chat.messages.length && chat.messages[$ - 1].status == "failed";
        _review = Review.none;
        _showGoal = _showReminders = false;
        _outputLine = "";
        safeSetText("goal-input", chat.goal);
    }

    private void saveActivePreferences()
    {
        int index = active();
        if (index < 0)
            return;
        ref session = _store.sessions[cast(size_t) index];
        session.model = _settings.model;
        session.workspace = _settings.workspace;
        session.provider = _settings.baseUrl;
        session.planOn = _settings.planOn;
        session.effort = _settings.effort;
        session.thinkingOn = _settings.thinkingOn;
        session.thinkingSet = true;
    }

    private void applyActivePreferences()
    {
        int index = active();
        if (index < 0)
            return;
        ref session = _store.sessions[cast(size_t) index];
        if ((session.provider.length || session.workspace.length) &&
            !sameWorkspace(_settings.workspace, session.workspace))
        {
            _settings.allowWrites = _settings.commandsOn = false;
            rememberWorkspace(_settings, session.workspace);
        }
        if (session.provider.length)
        {
            _settings.planOn = session.planOn;
            _settings.effort = session.effort;
        }
        // The provider is chosen explicitly in Settings. Restore a chat's
        // model only when it belongs to that endpoint.
        if (session.model.length && (!session.provider.length || session.provider == _settings.baseUrl))
            _settings.model = session.model;
        else session.contextLimit = 0;
        if (session.thinkingSet) _settings.thinkingOn = session.thinkingOn;
        saveActivePreferences();
    }

    private void restoreHistory()
    {
        auto history = decodeHistory(chat.providerHistory);
        if (!history.length) history = transcriptHistory(chat.messages);
        _session.restore(history);
    }

    private static ChatMessage[] transcriptHistory(LiteMessage[] messages)
    {
        ChatMessage[] history;
        foreach (ref message; messages)
            if ((message.role == "user" || message.role == "assistant") &&
                (message.content.length || message.attachments.length))
                history ~= ChatMessage(message.role, message.content,
                    message.reasoning, "", "", message.attachments);
        return history;
    }

    private void saveProviderHistory()
    {
        chat.providerHistory = encodeHistory(_session.messages());
    }

    private LiteMessage* messageById(string id)
    {
        int index = active();
        if (index < 0)
            return null;
        foreach_reverse (ref message; _store.sessions[cast(size_t) index].messages)
            if (message.id == id)
                return &message;
        return null;
    }

    private void saveInterruptedHistory(LiteMessage message)
    {
        auto history = _session.messages();
        // An interrupted tool batch cannot be replayed with missing results.
        // Fall back to the last complete exchange plus the interrupted prompt.
        size_t end = history.length;
        while (end && history[end - 1].role == "tool") --end;
        if (end && history[end - 1].toolCallsJson.length)
        {
            if (parseJSON(history[end - 1].toolCallsJson).array.length != history.length - end)
                history = history[0 .. end - 1];
        }
        // The visible reply combines text from multiple tool rounds. Keep
        // only its unfinished tail after the last complete tool exchange.
        auto tail = message.content;
        size_t first = history.length;
        while (first && history[first - 1].role != "user") --first;
        foreach (ref part; history[first .. $])
            if (part.role == "assistant" && part.content.length && tail.startsWith(part.content))
            {
                tail = tail[part.content.length .. $];
                if (tail.startsWith("\n\n")) tail = tail[2 .. $];
            }
        if (tail.strip.length && history.length)
            history ~= ChatMessage("assistant", tail);
        chat.providerHistory = encodeHistory(history);
    }

    private int turnTime()
    {
        return cast(int) (MonoTime.currTime - _turnStart).total!"msecs";
    }

    private void markStreamingStopped()
    {
        if (_streamingId.length == 0)
            return;
        if (auto message = messageById(_streamingId))
        {
            message.status = "stopped";
            message.elapsedMs = turnTime();
            message.error = "";
            saveInterruptedHistory(*message);
        }
        _streamingId = "";
        _toolActivity = "";
    }

    bool busy()
    {
        // The worker can finish before service() drains its last event.
        return _streamingId.length != 0 || _session.busy();
    }

    bool canReload()
    {
        return !_savePending && !busy() && _modelsJob is null && _titlesJob is null &&
            _openJob is null && _buildJob is null && _usageJob is null && ChatSession.workersIdle();
    }

    /// Called only on window exit, never when retiring a live controller.
    /// The editor is still readable even if the debounce has not fired.
    void prepareClose()
    {
        if (_buildJob !is null)
        {
            _buildCancel.cancel();
            _buildJob.finish();
        }
        if (_titlesJob !is null) _titlesJob.finish();
        if (_openJob !is null) _openJob.finish();
        if (_usageJob !is null) _usageJob.finish();
        if (_store.highlight.message.length)
        {
            _store.highlight = Passage.init;
            persist();
        }
        if (active() < 0) return;
        const draft = draftText();
        if (!busy() && !_savePending && draft == chat.draft) return;
        leaveChat();
        persist();
    }

    private string draftText()
    {
        return safeText("lite-input");
    }

    private void leaveChat()
    {
        _store.highlight = Passage.init;
        resetFind();
        if (active() >= 0)
        {
            chat.draft = draftText();
            saveActivePreferences();
        }
        if (busy()) _session.cancel();
        markStreamingStopped();
        _pendingStream = false;
        _promptHistory = null;
        _historyIndex = 0;
        _lastFailed = false;
        _editQueuePosition = -1;
        _approvalText = "";
        _toolActivity = "";
        _observedDraft = "";
    }

    private void enterChat(string status)
    {
        applyActivePreferences();
        syncProject();
        persist();
        restoreChat();
        safeSetText("lite-input", chat.draft);
        setStatus(_queuePaused ? "Queue paused" : status);
        // Settings is also read by the sidecar form and the standalone build.
        if (exists(defaultSettingsPath()))
        {
            try saveSettings(_settings);
            catch (Exception) setStatus("Could not save chat preferences");
        }
        refreshView();
    }

    private void checkDraft(MonoTime now)
    {
        if (!_watchDraft || now < _nextDraftCheck) return;
        _nextDraftCheck = now + 300.msecs;
        const index = active();
        if (index < 0) return;
        if (_review == Review.find && !_approvalText.length)
            updateFind(0);
        const search = safeText("lite-search").strip;
        if (search != _observedSearch)
        {
            _observedSearch = search;
            safeSetVisible("search-clear", search.length != 0);
        }
        else if (search != _store.search)
            searchSessions(false);
        if (_connectionDetails)
        {
            const filter = safeText("model-filter").strip;
            if (filter != _modelFilter)
            {
                _modelFilter = filter;
                _modelPage = 0;
                refreshModelMenu();
            }
        }
        const draft = draftText();
        if (draft != _observedDraft)
        {
            _observedDraft = draft;
            if (canContinue()) safeSetText("lite-send",
                !draft.strip.length && !chat.attachments.length ? "Continue" : "Send");
            return;
        }
        ref chat = _store.sessions[cast(size_t) index];
        if (draft == chat.draft) return;
        chat.draft = draft;
        persist();
    }

    private void persist()
    {
        try
        {
            saveStore(_store);
            if (_savePending)
            {
                _savePending = false;
                setStatus(_status);
            }
        }
        catch (FileException error)
        {
            // An external reader may still deny replacement. Retain the newest
            // in-memory revision and delay controller retirement until commit.
            _savePending = true;
            _retrySave = MonoTime.currTime + 500.msecs;
            setStatus(_status);
        }
    }

    void handleAction(string node, string action)
    {
        if (action != "clear-all-chats")
            _clearAllPending = false;
        // Commands, keyboard shortcuts and menus share the same disabled
        // state as the composer. A streaming turn has fixed model settings.
        if ((action == "toggle-thinking" || action.startsWith("effort:") ||
            action.startsWith("model-select:")) && busy())
        {
            setStatus("Wait for the reply before changing the model or Thinking");
            return;
        }
        if (action == "send")
        {
            if (busy() && node == "lite-input")
                queuePrompt();
            else if (busy())
                stop();
            else
                send();
        }
        else if (action == "stop")
            stop();
        else if (action == "retry")
            retry();
        else if (action == "clear")
            clearSession();
        else if (action == "export")
            exportSession();
        else if (action == "open-exports")
        {
            if (!exists(exportFolder())) setStatus("Export a chat first");
            else setStatus(openWorkspace(exportFolder()) ? "Opened exports" : "Could not open exports");
        }
        else if (action == "session-new" || action == "new-chat")
            newSession();
        else if (action == "focus-composer")
        {
            safeActivate("lite-input");
            setStatus("Composer focused");
        }
        else if (action == "focus-search" && chat.messages.length && !_approvalText.length)
        {
            _review = Review.find;
            refreshView();
            safeActivate("find-input");
            updateFind(0);
        }
        else if (action == "find-next" || action == "find-previous")
        {
            if (_review == Review.find && !_approvalText.length)
            {
                updateFind(action == "find-next" ? 1 : -1);
                safeActivate("find-input");
            }
        }
        else if (action == "focus-search" || action == "focus-chat-search")
        {
            showSidebar();
            safeActivate("lite-search");
            setStatus("Session search focused");
        }
        else if (action == "toggle-sidebar")
        {
            _settings.railHidden = !_settings.railHidden;
            saveModes(_settings.railHidden ? "Chats hidden" : "Ready");
        }
        else if (action.startsWith("build-"))
            buildAction(action);
        else if (action.startsWith("project-"))
            projectAction(action);
        else if (action == "workspace-browse")
        {
            if (busy()) { setStatus("Stop the response before changing projects"); return; }
            _changingProject = "";
            pick(FilePurpose.workspace, _settings.workspace);
        }
        else if (action == "toggle-project-chats")
        {
            _store.projectOnly = !_store.projectOnly;
            _searchIndex = 0;
            persist();
            showSidebar();
            if (_store.search.length) searchSessions(false);
            setStatus(_store.projectOnly ? "Showing this project's chats" : "Showing all chats");
        }
        else if (action.startsWith("workspace-path:"))
        {
            const folder = action["workspace-path:".length .. $];
            if (_changingProject.length) changeProjectFolder(folder);
            else chooseWorkspace(folder);
        }
        else if (action.startsWith("workspace-switch:"))
        {
            const paths = _settings.recentWorkspaces.splitLines;
            foreach (i, path; paths)
                if (action == "workspace-switch:" ~ to!string(i)) chooseWorkspace(path);
        }
        else if (action == "attach")
            pick(FilePurpose.attach, _settings.workspace);
        else if (action.startsWith("summarize-path:"))
        {
            if (attach(action["summarize-path:".length .. $]) && !draftText().strip.length)
            {
                safeSetText("lite-input", "Summarize this file.");
                setStatus("Starter prompt ready");
            }
        }
        else if (action.startsWith("attach-path:"))
            attach(action["attach-path:".length .. $]);
        else if (action.startsWith("attach-image:"))
            attach(action["attach-image:".length .. $], true);
        else if (action.startsWith("attach-error:"))
            setStatus(action["attach-error:".length .. $]);
        else if (action.startsWith("detach:") || action == "detach-all")
        {
            Attachment[] kept;
            foreach (ref file; chat.attachments)
                if (action != "detach-all" && action != "detach:" ~ file.id) kept ~= file;
            chat.attachments = kept;
            persist();
            refreshView();
            setStatus("Attachment removed");
        }
        else if (action == "toggle-chat-details")
        {
            _showDetails = !_showDetails;
            refreshView();
        }
        else if (action == "voice-input")
        {
            safeActivate("lite-input");
            setStatus("Windows voice typing · Win+H");
        }
        else if (action == "peak-schedule")
        {
            _showDetails = !_showDetails;
            refreshView();
            setStatus(_showDetails ? "Flash schedule · weekdays 01–04 and 06–10 UTC, excluding holidays" : "Ready");
        }
        else if (action == "toggle-reminders")
        {
            _showReminders = !_showReminders;
            if (_showReminders) safeSetText("reminder-input", chat.reminder);
            refreshView();
            if (_showReminders) safeActivate("reminder-input");
            else safeActivate("lite-input");
        }
        else if (action == "set-reminder" || action == "clear-reminder")
        {
            auto reminder = action == "clear-reminder" ? "" : safeText("reminder-input").strip;
            if (reminder.length > 4096) { setStatus("Shorten the reminder to 4 KB"); return; }
            chat.reminder = reminder;
            _showReminders = false;
            persist();
            refreshView();
            setStatus(reminder.length ? "Reminder saved for this chat" : "Reminder cleared");
            safeActivate("lite-input");
        }
        else if (action == "toggle-goal")
        {
            _showGoal = !_showGoal;
            if (_showGoal) safeSetText("goal-input", chat.goal);
            refreshView();
            if (_showGoal) safeActivate("goal-input");
        }
        else if (action == "set-goal" || action == "clear-goal")
        {
            const goal = action == "clear-goal" ? "" : safeText("goal-input").strip;
            if (goal.length > 2000) { setStatus("Shorten the goal to 2 KB"); return; }
            chat.goal = goal;
            _showGoal = false;
            persist();
            refreshView();
            setStatus(goal.length ? "Goal saved for this chat" : "Goal cleared");
        }
        else if (action == "toggle-plan-view")
        {
            if (!chat.plan.length) { setStatus("No plan steps in this chat"); return; }
            _review = _review == Review.plan ? Review.none : Review.plan;
            refreshView();
        }
        else if (action == "approve-plan" || action == "adjust-plan" || action == "dismiss-plan")
            reviewPlan(action);
        else if (action == "compact-context")
            compactContext();
        else if (action == "continue")
            continueReply();
        else if (action.startsWith("fork:") || action.startsWith("edit-prompt:") ||
            action.startsWith("regenerate:"))
            branch(action);
        else if (action.startsWith("checkpoint-") || action == "confirm-undo" &&
            (_review == Review.restoreFiles || _review == Review.clearCheckpoints))
            checkpointAction(action);
        else if (action == "review-undo" || action == "confirm-undo" || action == "close-review")
            reviewChange(action);
        else if (action == "focus-model-filter")
        {
            _connectionDetails = true;
            showSidebar();
            safeActivate("model-filter");
            setStatus("Filter the model list");
        }
        else if (action == "model-prev" || action == "model-next")
        {
            _modelPage += action == "model-next" ? 1 : -1;
            refreshModelMenu();
            safeActivate("model-menu");
        }
        else if (action == "session-delete")
            deleteSession();
        else if (action == "session-changed")
            sessionChanged();
        else if (action == "settings-open")
            safeActivate("settings-button");
        else if (action == "session-search")
            searchSessions();
        else if (action == "refresh-models")
            loadModels();
        else if (action == "model-filter")
            filterModels();
        else if (action == "test-connection")
            testConnection();
        else if (action == "toggle-connection-details")
        {
            _connectionDetails = !_connectionDetails;
            if (_connectionDetails) _settings.railHidden = false;
            refreshView();
            setStatus(_connectionDetails
                ? "Connection details shown" : "Connection details hidden");
        }
        else if (action == "import" || action == "import-pro")
        {
            if (busy()) { setStatus("Stop the response before importing"); return; }
            pick(FilePurpose.conversation, action == "import-pro" ? proThreadsFolder() : "");
        }
        else if (action.startsWith("import-path:"))
            importSession(action["import-path:".length .. $]);
        else if (action == "copy-last")
            copyLastReply();
        else if (action == "copy-transcript")
            copyTranscript();
        else if (action == "copy-workspace")
        {
            const workspace = _settings.workspace.strip;
            if (workspace.length == 0 || !exists(workspace))
            {
                setStatus(workspace.length == 0
                    ? "Set a workspace first"
                    : "Choose an existing workspace");
                refreshView();
                return;
            }
            setStatus(copyText(workspace)
                ? "Copied workspace path" : "Clipboard unavailable");
        }
        else if (action == "open-workspace")
        {
            const workspace = _settings.workspace.strip;
            if (workspace.length == 0 || !exists(workspace))
            {
                setStatus(workspace.length == 0
                    ? "Set a workspace first"
                    : "Choose an existing workspace");
                refreshView();
                return;
            }
            setStatus(openWorkspace(workspace)
                ? "Opened workspace folder" : "Could not open workspace");
        }
        else if (action == "clear-search")
            clearSearch();
        else if (action == "clear-empty-chats")
            clearEmptyChats();
        else if (action == "clear-all-chats")
            clearAllChats();
        else if (action == "queue-prompt")
            queuePrompt();
        else if (action.startsWith("queue-edit:") || action.startsWith("queue-remove:") ||
            action.startsWith("queue-move:"))
            changeQueue(action);
        else if (action == "clear-queue")
            clearQueue();
        else if (action == "approve-write" || action == "deny-write")
        {
            if (!_approvalText.length || !busy()) return;
            const approved = action == "approve-write";
            _session.approveWrite(approved);
            _approvalText = "";
            setStatus(approved ? "Approved" : "Denied");
            refreshView();
        }
        else if (action.startsWith("effort:"))
            setEffort(action["effort:".length .. $]);
        else if (action == "toggle-thinking")
            toggleThinking();
        else if (action == "toggle-tools")
            toggleTools();
        else if (action == "toggle-writes")
            togglePermission(false);
        else if (action == "toggle-commands")
            togglePermission(true);
        else if (action == "toggle-plan")
            togglePlan();
        else if (action == "regenerate")
            branch("regenerate:");
        else if (action == "about")
            setStatus("Aurora OpenCode Lite · single-window chat client");
        else if (action == "refresh")
            refreshView();
        else if (action == "profile-usage")
        {
            if (_approvalText.length) { setStatus("Review the pending request first"); return; }
            if (_usageJob !is null) return;
            import std.datetime : Clock, Date;
            const month = (cast(Date)Clock.currTime()).toISOExtString()[0 .. 7];
            const folder = _settings.workspace, id = chat.id;
            _usageReport = "Reading saved usage…";
            _review = Review.profile;
            _usageJob = new BackgroundTask!string(delegate string()
            {
                return usageReport(folder, id, month);
            });
            refreshView();
        }
        else if (action == "help")
        {
            if (_approvalText.length) { setStatus("Review the pending request first"); return; }
            _review = _review == Review.help ? Review.none : Review.help;
            refreshView();
        }
        else if (action.startsWith("starter-prompt:"))
        {
            const prompt = action["starter-prompt:".length .. $];
            const prefix = prompt == "Search the web" ? prompt ~ " " : prompt ~ ": ";
            if (draftText().strip == prefix.strip)
            {
                safeSetText("lite-input", "");
                safeActivate("lite-input");
                return;
            }
            if (draftText().strip.length) { safeActivate("lite-input"); return; }
            if (prompt == "Fix Aurora OpenCode" || prompt == "General Aurora OpenCode" ||
                prompt == "Aurora project")
            {
                import std.path : dirName;
                string path = liteSourceRoot();
                if (!path.length || busy()) return;
                if (prompt == "Aurora project") path = dirName(dirName(dirName(path)));
                if (!sameWorkspace(path, _settings.workspace)) chooseWorkspace(path);
                if (!sameWorkspace(path, _settings.workspace)) return;
                if (draftText().strip.length) newSession();
            }
            if (prompt == "Summarize this file")
            {
                pick(FilePurpose.summarize, _settings.workspace);
                return;
            }
            if (prompt == "Draft a plan" && !_settings.planOn) togglePlan();
            safeSetText("lite-input", prefix);
            safeActivate("lite-input");
            setStatus(prompt == "Search the web" && !_settings.toolsOn ?
                "Enable Tools for web search · each lookup needs approval" : "Starter prompt ready");
            refreshView();
        }
        else if (action == "preset-opencode") applyPreset(openCodeBaseUrl);
        else if (action == "preset-openai") applyPreset(openAiBaseUrl);
        else if (action == "preset-commandcode") applyPreset(commandCodeBaseUrl);
        else if (action == "preset-local") applyPreset(localBaseUrl);
        else if (action == "settings-changed")
        {
            auto next = loadSettings();
            const endpoint = next.baseUrl != _settings.baseUrl || next.apiKey != _settings.apiKey;
            const projectChanged = !sameWorkspace(next.workspace, _settings.workspace);
            const accessChanged = endpoint || projectChanged ||
                next.toolsOn != _settings.toolsOn || next.allowWrites != _settings.allowWrites ||
                next.commandsOn != _settings.commandsOn || next.planOn != _settings.planOn;
            if (accessChanged && busy()) stop();
            if (endpoint) resetConnection();
            if (projectChanged && !unusedChat())
            {
                // Changing the project through Settings must not transfer
                // messages or unsent prompts to the new workspace either.
                leaveChat();
                auto target = latestChat(next.workspace);
                if (!target.length)
                {
                    auto created = makeSession();
                    _store.sessions ~= created;
                    target = created.id;
                }
                _store.activeId = target;
                if (_store.search.length) clearSearch();
                _settings = next;
                chat.contextLimit = _modelLimits.get(next.model, 0);
                if (!next.planOn) chat.planReview = false;
                saveActivePreferences();
                enterChat(providerReady(next) ? "Settings saved" : "Add an API key in Settings");
                return;
            }
            if (endpoint || next.model != _settings.model)
                chat.contextLimit = _modelLimits.get(next.model, 0);
            if (!next.planOn) chat.planReview = false;
            _settings = next;
            syncProject();
            saveActivePreferences();
            persist();
            _session.updateSettings(_settings);
            setStatus(providerReady(_settings) ? "Settings saved" : "Add an API key in Settings");
            refreshView();
        }
        else if (action == "history-prev")
            historyPrevious();
        else if (action == "history-next")
            historyNext();
        else if (action.startsWith("session-move:") || action.startsWith("session-reference:") ||
            action.startsWith("session-folder:"))
            dropSession(action);
        else if (action.startsWith("session-select:"))
            selectSession(action["session-select:".length .. $]);
        else if (action.startsWith("session-rename:"))
            renameSession(action["session-rename:".length .. $]);
        else if (action.startsWith("model-select:"))
            selectModel(action["model-select:".length .. $]);
    }

    private void showSidebar()
    {
        if (_settings.railHidden)
        {
            _settings.railHidden = false;
            saveSettings(_settings);
        }
        refreshView();
    }

    private bool unusedChat()
    {
        return !chat.messages.length && !draftText().length && !chat.queue.length &&
            !chat.attachments.length && !chat.goal.length && !chat.reminder.length && !chat.plan.length &&
            chat.name.strip == "New chat" && !chat.pinned && !chat.archived;
    }

    private void refreshLinked(bool manual = false)
    {
        if (!_projects.showPro || _titlesJob !is null) return;
        const root = proDirectory();
        if (!root.length) return;
        const path = buildPath(root, "threads.index.json");
        if (!exists(path)) return;
        _manualRefresh = manual;
        const cache = titleCache();
        _titlesJob = new BackgroundTask!(ThreadTitle[])(delegate ThreadTitle[]()
        {
            return refreshTitles(path, cache);
        });
    }

    private void openLinked(string id)
    {
        if (!threadId(id) || !_projects.showPro) return;
        if (busy() || _openJob !is null)
        {
            setStatus("Wait for the current request before opening a Pro chat");
            return;
        }
        foreach (ref session; _store.sessions)
            if (session.proSource == id) { selectSession(session.id); return; }
        const root = proDirectory();
        if (!root.length) return;
        foreach (ref title; _titles)
        {
            if (title.id != id) continue;
            foreach (ref project; _projects.items)
            {
                if (project.source != title.project) continue;
                const source = title.project;
                _openingTitle = title;
                _originChat = chat.id;
                _openJob = new BackgroundTask!LiteSession(
                    delegate LiteSession() { return copyProThread(root, id, source); });
                setStatus("Opening a local copy…");
                return;
            }
        }
        setStatus(_titlesJob is null ? "Refresh the Pro chat list" : "Loading Pro chat titles…");
    }

    private void serviceLinked()
    {
        if (_titlesJob !is null)
        {
            try
            {
                if (_titlesJob.take(_titles))
                {
                    _titlesJob = null;
                    persist(); // Notify the independently loaded sessions module.
                    if (_store.search.length) searchSessions(false);
                    if (_manualRefresh) setStatus("Updated Pro chat list");
                }
            }
            catch (Exception)
            {
                _titlesJob = null;
                if (_manualRefresh) setStatus("Could not read the Pro chat list");
            }
        }
        if (_openJob is null) return;
        LiteSession copy;
        try
        {
            if (!_openJob.take(copy)) return;
            _openJob = null;
            if (chat.id != _originChat || busy() || !_projects.showPro) return;
            foreach (ref project; _projects.items)
            {
                if (project.source != _openingTitle.project) continue;
                copy.workspace = project.path;
                copy.name = _openingTitle.title;
                copy.proSource = _openingTitle.id;
                copy.provider = _settings.baseUrl;
                copy.planOn = _settings.planOn;
                copy.effort = _settings.effort;
                if (_openingTitle.stamp.length) copy.updatedAt = _openingTitle.stamp;
                leaveChat();
                _store.sessions ~= copy;
                _store.activeId = copy.id;
                _store.archiveView = false;
                enterChat("Local copy · Pro original unchanged");
                return;
            }
        }
        catch (Exception)
        {
            _openJob = null;
            setStatus("Could not open this Pro chat. Refresh the list or check the original (128 MiB max).");
        }
    }

    private void initializeProjects()
    {
        const path = projectsPath();
        try
        {
            const fresh = !exists(path);
            _projects = fresh ? initialProjects(_settings, chat.hasMessages || chat.draft.length ||
                chat.goal.length || chat.reminder.length || chat.attachments.length || chat.queue.length) : readProjects(path);
            if (fresh && _projects.active.length)
            {
                const first = _projects.items[_projects.index(_projects.active)];
                if (!_settings.workspace.length && !chat.hasMessages && !chat.draft.length &&
                    first.path.length && workspaceReady(first.path))
                {
                    rememberWorkspace(_settings, first.path);
                    _settings.allowWrites = _settings.commandsOn = false;
                    chat.workspace = first.path;
                    chat.provider = _settings.baseUrl;
                    if (exists(defaultSettingsPath())) saveSettings(_settings);
                }
                _store.projectOnly = true;
            }
            const previous = _projects.active;
            _projects.active = _projects.add(_settings.workspace);
            if (fresh || previous != _projects.active) saveProjects(_projects);
        }
        catch (Exception)
        {
            _projects.active = _projects.add(_settings.workspace);
            _status = "Could not load projects";
        }
    }

    private void syncProject()
    {
        const id = _projects.add(_settings.workspace);
        if (id == _projects.active) return;
        _projects.active = id;
        try saveProjects(_projects);
        catch (Exception) { _status = "Could not save projects"; }
    }

    private void showProject(string id, bool create = false)
    {
        const selected = _projects.index(id);
        if (selected < 0) return;
        const project = _projects.items[selected];
        if (busy() && (create || id != _projects.active))
        {
            setStatus("Stop the response before changing projects");
            return;
        }
        if (_store.search.length) clearSearch();
        _store.projectOnly = true;
        _store.archiveView = false;
        _settings.railHidden = false;
        _projectEdit = "";
        if (!sameWorkspace(project.path, _settings.workspace))
        {
            leaveChat();
            const target = latestChat(project.path);
            rememberWorkspace(_settings, project.path);
            _settings.allowWrites = _settings.commandsOn = false;
            if (target.length && !create)
                _store.activeId = target;
            else
            {
                auto fresh = makeSession();
                fresh.workspace = project.path;
                _store.sessions ~= fresh;
                _store.activeId = fresh.id;
            }
            enterChat("Ready");
        }
        else if (create) newSession();
        syncProject();
        saveModes(project.path.length && !workspaceReady(project.path) ?
            "Folder unavailable · use Change folder" : "Ready");
        safeActivate("lite-input");
    }

    private void changeProjectFolder(string path)
    {
        const index = _projects.index(_changingProject);
        _changingProject = "";
        if (busy() || index < 0 || !workspaceReady(path)) return;
        const previous = _projects.items[index];
        if (sameWorkspace(path, previous.path)) return;
        if (_projects.byFolder(path) >= 0)
        {
            setStatus("This folder already has a project");
            return;
        }
        _projects.items[index].path = path;
        _projects.items[index].source = "";
        saveProjects(_projects);
        // Changing a project's folder deliberately carries its chats along.
        // Grants and undo records always refer to the original root.
        foreach (ref item; _store.sessions)
            if (sameWorkspace(item.workspace, previous.path)) item.workspace = path;
        if (previous.id == _projects.active)
        {
            rememberWorkspace(_settings, path);
            _settings.allowWrites = _settings.commandsOn = false;
        }
        if (_undo.root == previous.path)
        {
            _undo = ChangeSet.init;
            _undoChat = "";
        }
        saveModes("Changed folder · " ~ previous.name);
    }

    private void projectAction(string action)
    {
        try
        {
            if (action.startsWith("project-number:"))
            {
                const at = to!size_t(action["project-number:".length .. $]);
                if (at < _projects.items.length) showProject(_projects.items[at].id);
                return;
            }
            if (action.startsWith("project-open:"))
            {
                const i = _projects.index(action["project-open:".length .. $]);
                if (i >= 0 && !openWorkspace(_projects.items[i].path))
                    setStatus("The project folder is unavailable");
                return;
            }
            if (action == "project-linked")
            {
                _projects.showPro = !_projects.showPro;
                saveProjects(_projects);
                if (_projects.showPro) refreshLinked(true);
                persist();
                if (_store.search.length) searchSessions(false);
                setStatus(_projects.showPro ? "Showing linked Pro chats" : "Showing Lite chats only");
            }
            else if (action == "project-sync")
            {
                const root = proDirectory();
                if (!root.length || busy()) return;
                const current = readProjects(buildPath(root, "projects.json"), true);
                const before = _projects.items.length;
                foreach (ref project; current.items)
                {
                    bool linked;
                    foreach (ref local; _projects.items)
                        if (local.source == project.source) { linked = true; break; }
                    if (linked) continue;
                    const id = _projects.add(project.path, project.name, project.source, project.console);
                    _projects.items[_projects.index(id)].source = project.source;
                }
                saveProjects(_projects);
                refreshLinked();
                persist();
                setStatus("Added " ~ to!string(_projects.items.length - before) ~ " projects from Pro");
            }
            else if (action == "project-refresh")
            {
                refreshLinked(true);
                return;
            }
            else if (action == "project-expand")
                _projects.collapsed = !_projects.collapsed;
            else if (action == "project-archive")
            {
                _store.archiveView = !_store.archiveView;
                persist();
                setStatus(_store.archiveView ? "Archived chats" : "Active chats");
            }
            else if (action == "project-cancel")
                _projectEdit = "";
            else if (action == "project-new")
            {
                if (busy()) { setStatus("Stop the response before changing projects"); return; }
                const id = _projects.newSandbox();
                saveProjects(_projects);
                showProject(id);
                return;
            }
            else if (action.startsWith("project-select:") || action.startsWith("project-chat:"))
            {
                showProject(action[action.indexOf(':') + 1 .. $], action.startsWith("project-chat:"));
                return;
            }
            else if (action.startsWith("project-order:"))
            {
                const fields = action.split(":");
                if (fields.length == 3) _projects.reorder(fields[1], fields[2]);
            }
            else if (action.startsWith("project-ratio:"))
            {
                auto ratio = to!double(action["project-ratio:".length .. $]);
                if (ratio >= 0.05 && ratio <= 0.6) _projects.ratio = ratio;
            }
            else if (action.startsWith("project-folder:"))
            {
                if (busy()) { setStatus("Stop the response before changing projects"); return; }
                _changingProject = action["project-folder:".length .. $];
                const index = _projects.index(_changingProject);
                if (index >= 0) pick(FilePurpose.workspace, _projects.items[index].path);
                return;
            }
            else if (action.startsWith("project-rename:") || action.startsWith("project-remove:"))
            {
                const id = action[action.indexOf(':') + 1 .. $];
                const index = _projects.index(id);
                if (index < 0 || _projects.items[index].console) return;
                _projectEdit = id;
                _removeProject = action.startsWith("project-remove:");
                safeSetText("project-name", _projects.items[index].name);
                refreshView();
                if (!_removeProject) safeActivate("project-name");
                return;
            }
            else if (action == "project-save")
            {
                const i = _projects.index(_projectEdit);
                if (i < 0) return;
                if (_removeProject)
                {
                    if (busy()) { setStatus("Stop the response before changing projects"); return; }
                    const active = _projects.active == _projectEdit;
                    _projects.forget(_projectEdit);
                    _projectEdit = "";
                    saveProjects(_projects);
                    if (active) showProject(_projects.active);
                    setStatus("Project removed · folder and chats kept");
                }
                else
                {
                    const name = safeText("project-name").strip;
                    if (name.length == 0 || name.length > 120 || name == consoleProjectName)
                    {
                        setStatus("Choose a short project name");
                        return;
                    }
                    _projects.items[i].name = name;
                    _projectEdit = "";
                    setStatus("Project renamed");
                }
            }
            else return;
            saveProjects(_projects);
            refreshView();
        }
        catch (Exception problem)
            setStatus("Project · " ~ problem.msg);
    }

    private string latestChat(string path)
    {
        string target, stamp;
        foreach (ref item; _store.sessions)
            if (!item.archived && sameWorkspace(item.workspace, path) &&
                (!target.length || stampKey(item.updatedAt) > stamp))
            {
                target = item.id;
                stamp = stampKey(item.updatedAt);
            }
        return target;
    }

    private void chooseWorkspace(string path)
    {
        path = path.strip;
        if (!path.length) return;
        if (!workspaceReady(path)) { setStatus("Choose an existing folder"); return; }
        if (sameWorkspace(_settings.workspace, path)) return;
        if (busy()) { setStatus("Stop the response before changing projects"); return; }
        if (_store.search.length) clearSearch();
        // Switching projects goes to its latest chat or a blank chat. Never
        // send another project's history to an agent with a different root.
        const target = latestChat(path);
        if (target.length)
            selectSession(target);
        else
        {
            if (!unusedChat() || chat.workspace.length) createChat();
            _settings.workspace = path;
            _settings.allowWrites = false;
            _settings.commandsOn = false;
        }
        rememberWorkspace(_settings, path);
        saveModes("Workspace · " ~ baseName(path));
    }

    private void pick(FilePurpose purpose, string initialPath)
    {
        // Modern hosts dispatch the selection after dismissing the overlay.
        // Older and synchronous transports can return a path directly.
        const path = _view.pickFile(purpose, initialPath);
        if (path.length) handleAction("lite-input", fileAction(purpose) ~ path);
    }

    private bool attach(string path, bool screenshot = false)
    {
        if (!path.length) return false;
        try
        {
            auto file = screenshot ? attachScreenshot(path, chat.attachments) :
                attachFile(path, chat.attachments);
            chat.attachments ~= file;
            chat.draft = draftText();
            persist();
            refreshView();
            safeActivate("lite-input");
            setStatus("Attached " ~ file.name);
            return true;
        }
        catch (Exception error) { setStatus(error.msg); return false; }
    }

    private void updateMenu()
    {
        const ready = _buildJob is null && !busy();
        safeSetVisible("rebuild-menu", _source.length != 0);
        JSONValue[] updates;
        if (_source.length)
        {
            JSONValue[] builds;
            builds ~= menuItem("Stage host for next launch…", "build-stage", ready);
            builds ~= menuItem("Build standalone…", "build-standalone", ready);
            builds ~= menuItem("Open build folder", "build-open");
            if (_buildJob !is null) builds ~= menuItem("Cancel build", "build-cancel");
            if (_buildResult.length) builds ~= menuItem("Last build output", "build-log");
            _view.setMenu("rebuild-menu", builds);
            updates ~= menuItem("Update live modules from source…", "build-modules", ready);
        }
        if (proDirectory().length)
        {
            updates ~= menuItem("Find new Pro projects", "project-sync", ready);
            if (_projects.showPro) updates ~= menuItem("Refresh Pro chats", "project-refresh");
        }
        updates ~= menuItem("Refresh available models", "refresh-models", _modelsJob is null);
        updates ~= menuItem("Test connection", "test-connection", providerReady(_settings) && _modelsJob is null);
        _view.setMenu("update-menu", updates);
    }

    private void buildAction(string action)
    {
        if (!_source.length) return;
        if (action == "build-open") { openWorkspace(buildPath(_source, "build")); return; }
        if (action == "build-cancel")
        {
            if (_buildCancel !is null) _buildCancel.cancel();
            return;
        }
        if (_buildJob !is null || busy()) { setStatus("Wait for the current task"); return; }
        if (action == "build-log" && _buildResult.length)
            _review = Review.output;
        else if (action == "build-start" && _review == Review.build && _buildCommand.length)
        {
            import opencodelite.command : runWorkspaceCommand;
            const source = _source;
            const command = _buildCommand;
            auto cancel = _buildCancel = new Cancellation();
            _buildJob = new BackgroundTask!string(delegate string()
            {
                return runWorkspaceCommand(source, command, 120, cancel);
            });
            _review = Review.none;
            setStatus("Building Lite…");
        }
        else
        {
            // Fixed commands from the running developer checkout. Never
            // execute a project-provided string as a maintenance command.
            switch (action)
            {
                case "build-stage": _buildCommand = "python -B tools/run_live.py --stage-host"; break;
                case "build-standalone": _buildCommand = "python -B tools/build_standalone.py"; break;
                case "build-modules": _buildCommand = "python -B tools/live_dev.py --once --target all"; break;
                default: return;
            }
            _review = Review.build;
        }
        refreshView();
    }

    private void serviceBuild()
    {
        if (_buildJob is null) return;
        try
        {
            if (!_buildJob.take(_buildResult)) return;
        }
        catch (Exception problem) _buildResult = problem.msg;
        _buildJob = null;
        _buildCancel = null;
        if (_buildResult.startsWith("Exit code: 0\n"))
            setStatus(_buildCommand.indexOf("--stage-host") >= 0 ?
                "Host ready for the next launch" : "Build complete");
        else
        {
            if (!busy()) _review = Review.output;
            setStatus("Build stopped · see Rebuild for the output");
        }
        refreshView();
    }

    private void updateCheckpoints()
    {
        if (sameWorkspace(_checkpoints.root, _settings.workspace)) return;
        _review = Review.none;
        _restore = ChangeSet.init;
        _journalError = "";
        try _checkpoints = Checkpoints.open(_settings.workspace);
        catch (Exception problem)
        {
            _checkpoints = Checkpoints.init;
            _checkpoints.root = _settings.workspace;
            _journalError = "Could not read checkpoints";
        }
    }

    private void noteEdit(in ChangeSet edit, bool reverse = false)
    {
        if (_journalError.length) return;
        try _checkpoints.record(edit, reverse);
        catch (Exception problem)
        {
            // The workspace edit already succeeded. Never report it as
            // failed or retry it because the optional journal was full.
            _journalError = "Checkpoint tracking stopped · " ~ problem.msg;
        }
    }

    private void checkpointMenu()
    {
        updateCheckpoints();
        const ready = !busy() && workspaceReady(_settings.workspace);
        JSONValue[] menu;
        menu ~= menuItem("Save file checkpoint", "checkpoint-save", ready && !_journalError.length);
        if (_journalError.length) menu ~= menuItem(_journalError, "", false);
        if (_undo.files.length && _undoChat == chat.id)
            menu ~= menuItem("Review last change…", "review-undo", ready && !_settings.planOn);
        if (_checkpoints.marks.length)
        {
            menu ~= separator();
            foreach_reverse (i, ref mark; _checkpoints.marks)
                menu ~= menuItem("Return to " ~ mark.label ~ "…", "checkpoint-review:" ~ to!string(i),
                    ready && !_settings.planOn && !_journalError.length);
            menu ~= menuItem("Clear checkpoints…", "checkpoint-clear", !busy());
        }
        menu ~= separator();
        menu ~= menuItem("Export chat…", "export", chat.hasMessages);
        if (exists(exportFolder())) menu ~= menuItem("Open exports folder", "open-exports");
        _view.setMenu("checkpoint-menu", menu);
    }

    private void checkpointAction(string action)
    {
        if (busy()) { setStatus("Wait for the reply before changing checkpoints"); return; }
        updateCheckpoints();
        try
        {
            if (action == "checkpoint-clear")
            {
                if (!_checkpoints.marks.length) return;
                _review = Review.clearCheckpoints;
            }
            else if (action == "confirm-undo" && _review == Review.clearCheckpoints)
            {
                _checkpoints.clear();
                _journalError = "";
                _review = Review.none;
                setStatus("Cleared file checkpoints");
            }
            else if (_journalError.length) setStatus(_journalError);
            else if (!workspaceReady(_settings.workspace)) setStatus("Choose a project folder first");
            else if (action == "checkpoint-save")
            {
                _checkpoints.mark(previewText(sessionTitle(chat), 32));
                _review = Review.none;
                setStatus("Checkpoint saved · tracks Lite edits in this project");
            }
            else if (_settings.planOn) setStatus("Turn off Plan to restore changes");
            else if (action.startsWith("checkpoint-review:"))
            {
                _restoreIndex = to!size_t(action["checkpoint-review:".length .. $]);
                _restore = _checkpoints.review(_restoreIndex);
                _review = Review.restoreFiles;
            }
            else if (action == "confirm-undo" && _review == Review.restoreFiles)
            {
                _checkpoints.restore(_restoreIndex, _restore);
                _review = Review.none;
                _restore = _undo = ChangeSet.init;
                _undoChat = "";
                recordRestore("Returned the project to a file checkpoint.");
                setStatus("File checkpoint restored");
            }
        }
        catch (Exception problem)
        {
            _review = Review.none;
            setStatus(problem.msg);
        }
        refreshView();
    }

    private void recordRestore(string description)
    {
        chat.messages ~= makeMessage("system", description);
        auto history = _session.messages();
        history ~= ChatMessage("user", description ~ " Read affected files again before editing.");
        _session.restore(history);
        saveProviderHistory();
        persist();
    }

    private void reviewChange(string action)
    {
        if (action == "close-review")
        {
            const finding = _review == Review.find;
            _review = Review.none;
            refreshView();
            if (finding) safeActivate("lite-input");
            return;
        }
        if (busy() || _settings.planOn || _undoChat != chat.id || !_undo.files.length ||
            _undo.root != _settings.workspace)
        {
            setStatus("No reversible change in this workspace");
            return;
        }
        if (action == "confirm-undo" && _review == Review.undo)
        {
            try
            {
                _undo.commit(true);
                noteEdit(_undo, true);
                _undo = ChangeSet.init;
                _undoChat = "";
                recordRestore("I undid the last workspace change.");
                setStatus("Change undone");
            }
            catch (Exception error) setStatus(error.msg);
            _review = Review.none;
        }
        else _review = Review.undo;
        refreshView();
    }

    private void reviewPlan(string action)
    {
        if (busy() || !chat.planReview) return;
        _review = Review.none;
        if (action == "approve-plan")
        {
            if (!providerReady(_settings)) { setStatus("Add an API key in Settings"); return; }
            chat.planReview = false;
            _settings.planOn = false;
            saveModes("Plan approved");
            sendPrompt("Proceed with the proposed plan. Verify the result and report any remaining work.", null, true);
            return;
        }
        chat.planReview = false;
        if (action == "adjust-plan")
        {
            if (!draftText().length) safeSetText("lite-input", "Revise the plan: ");
            safeActivate("lite-input");
            setStatus("Describe the changes to the plan");
        }
        else
        {
            chat.plan = null;
            setStatus("Plan dismissed · still read-only");
        }
        persist();
        refreshView();
    }

    private void compactContext()
    {
        if (busy()) return;
        auto history = _session.messages();
        if (history.length < 3) { setStatus("No older turns to compact"); return; }
        size_t first = history.length - 1;
        while (first && history[first].role != "user") --first;
        if (!first || chat.compactFrom == first)
        {
            setStatus("Keeping the latest turn");
            return;
        }
        chat.compactFrom = cast(int) first;
        persist();
        refreshView();
        setStatus("Context shortened · full chat kept");
    }

    private void resetFind()
    {
        _matches = null;
        _matchIndex = 0;
        _findQuery = "";
        _findMessages = _findTailSize = 0;
        if (safeText("find-input").length) safeSetText("find-input", "");
    }

    private void updateFind(int direction)
    {
        const query = safeText("find-input").strip;
        const tail = chat.messages.length ? chat.messages[$ - 1].content.length : 0;
        const changed = query != _findQuery;
        const rebuild = changed || _findMessages != chat.messages.length || _findTailSize != tail;
        if (!rebuild && !direction) return;
        if (rebuild)
        {
            _findQuery = query;
            _findMessages = chat.messages.length;
            _findTailSize = tail;
            _matches = findPassages(chat.messages, query);
            if (changed || _matchIndex >= _matches.length) _matchIndex = 0;
        }
        const count = cast(int) _matches.length;
        if (!changed && count && direction) _matchIndex = (_matchIndex + direction + count) % count;
        const target = count ? _matches[_matchIndex] : Passage.init;
        if (_store.highlight != target)
        {
            _store.highlight = target;
            persist();
        }
        safeSetText("find-count", count ? to!string(_matchIndex + 1) ~ " / " ~ to!string(count) :
            query.length ? "No matches" : "");
        foreach (button; ["find-next", "find-previous"])
            safeSetEnabled(button, count != 0);
    }

    // Typing narrows the rail without interrupting an active turn. Only
    // Enter (or selecting a row) opens a different conversation.
    private void searchSessions(bool selectNext = true)
    {
        const query = safeText("lite-search").strip;
        safeSetVisible("search-clear", query.length != 0);
        safeSetVisible("search-results", query.length != 0);
        const changed = _store.search != query;
        _store.search = query;
        bool switching;
        // Opening a different chat publishes the new filter with the selection.
        // Avoid writing the entire history twice for the same Enter press.
        scope (exit) if (changed && !switching) persist();
        if (query.length == 0)
        {
            _lastSearch = "";
            _searchIndex = 0;
            _searchTotal = 0;
            safeSetText("search-results", "");
            if (selectNext) setStatus("Search is empty");
            return;
        }
        if (query != _lastSearch)
        {
            _lastSearch = query;
            _searchIndex = 0;
        }
        string[] matches;
        foreach (ref session; _store.sessions)
            if (includesChat(_store, session) && searchSnippet(session, query).length)
                matches ~= session.id;
        foreach (link; visibleTitles(_titles, _projects, _store))
            matches ~= "pro/" ~ link.id;
        _searchTotal = cast(int) matches.length;
        if (matches.length == 0)
        {
            safeSetText("search-results", "No matches");
            if (selectNext) setStatus("No conversations match \"" ~ query ~ "\"");
            return;
        }
        if (!selectNext)
        {
            safeSetText("search-results", to!string(matches.length) ~
                (matches.length == 1 ? " match · Enter to open" : " matches · Enter to cycle"));
            return;
        }
        if (_searchIndex >= matches.length)
            _searchIndex = 0;
        const id = matches[cast(size_t) _searchIndex];
        ++_searchIndex;
        switching = _store.activeId != id && !id.startsWith("pro/");
        selectSession(id);
        safeSetText("search-results",
            "Match " ~ to!string(_searchIndex) ~ "/" ~
            to!string(matches.length) ~ " · " ~ query);
        setStatus("Search: " ~ query);
    }

    private void resetConnection()
    {
        _verified = false;
        _availableModels = null;
        _modelFilter = "";
        _modelLimits = null;
        _modelPage = 0;
        safeSetText("model-filter", "");
        safeSetText("connection-latency", "Connection untested");
    }

    private void loadModels() { startLookup(false); }
    private void testConnection() { startLookup(true); }

    private void startLookup(bool test)
    {
        if (_modelsJob !is null) return;
        const base = _settings.baseUrl;
        const key = _settings.apiKey;
        if (!providerReady(_settings))
        {
            setStatus(test ? "Add an API key before testing the connection"
                : "Add an API key before loading models");
            return;
        }
        const id = "aurora-lite-" ~ chat.id;
        _lookupStart = MonoTime.currTime;
        _modelsJob = new BackgroundTask!ModelsResult(delegate ModelsResult()
        {
            return fetchModels(base, key, id);
        });
        _lookupBase = base;
        _lookupKey = key;
        _testingConnection = test;
        safeSetEnabled("connection-test", false);
        if (test)
        {
            safeSetText("connection-test", "Testing…");
            safeSetText("connection-latency", "Testing connection…");
        }
        setStatus(test ? "Testing connection…" : "Loading models…");
    }

    private void serviceLookup()
    {
        if (_modelsJob is null) return;
        ModelsResult result;
        try
        {
            if (!_modelsJob.take(result)) return;
        }
        catch (Exception error)
            result.error = error.msg;
        _modelsJob = null;
        const current = _lookupBase == _settings.baseUrl && _lookupKey == _settings.apiKey;
        _lookupKey = null;
        const test = _testingConnection;
        _testingConnection = false;
        safeSetText("connection-test", "Test connection");
        if (current)
        {
            _verified = !result.error.length;
            const elapsed = (MonoTime.currTime - _lookupStart).total!"msecs";
            safeSetText("connection-latency", (_verified ? "Connected in " : "Failed in ")
                ~ to!string(elapsed) ~ " ms");
            if (_verified)
            {
                _availableModels = result.models;
                _modelLimits = result.limits;
                _modelPage = 0;
                chat.contextLimit = _modelLimits.get(_settings.model, 0);
                persist();
                setStatus((test ? "Connected · " : "Loaded ") ~
                    to!string(result.models.length) ~ " models");
            }
            else
                setStatus((test ? "Connection failed: " : "Model list failed: ") ~ result.error);
        }
        refreshView();
    }

    private void applyPreset(string base)
    {
        if (busy()) { setStatus("Stop the response before switching providers"); return; }
        resetConnection();
        _settings.apiKey = providerKey(_settings, base);
        _settings.baseUrl = base;
        _settings.model = presetModel(_settings, base);
        _settings.keylessLocal = isLoopback(base);
        chat.contextLimit = 0;
        saveModes(providerLabel(base) ~ " profile selected");
    }

    private void saveModes(string status)
    {
        try
        {
            syncProject();
            saveSettings(_settings);
            _session.updateSettings(_settings);
            saveActivePreferences();
            persist();
            refreshView();
            setStatus(status);
        }
        catch (Exception error) setStatus("Settings error: " ~ error.msg);
    }

    private void selectModel(string model)
    {
        const name = model.strip;
        if (name.length == 0)
            return;
        _settings.model = name;
        _modelFilter = "";
        safeSetText("model-filter", "");
        _modelPage = 0;
        rememberProvider(_settings);
        chat.contextLimit = _modelLimits.get(name, 0);
        saveModes("Model: " ~ name);
    }

    private void toggleThinking()
    {
        _settings.thinkingOn = !_settings.thinkingOn;
        saveModes(_settings.thinkingOn ? "Thinking enabled" : "Thinking disabled");
    }

    private void setEffort(string level)
    {
        if (level != "low" && level != "medium" && level != "high" && level != "off") return;
        _settings.thinkingOn = level != "off";
        if (_settings.thinkingOn) _settings.effort = level;
        saveModes("Thinking: " ~ level);
    }

    private void toggleTools()
    {
        if (busy()) { setStatus("Stop the response before changing permissions"); return; }
        _settings.toolsOn = !_settings.toolsOn;
        saveModes(_settings.toolsOn ? "Workspace tools enabled" : "Workspace tools disabled");
    }

    private void togglePermission(bool commands)
    {
        if (busy()) { setStatus("Stop the response before changing permissions"); return; }
        if (_settings.planOn)
        {
            setStatus("Plan mode is read-only; turn Plan off first");
            return;
        }
        if (!_settings.toolsOn || !workspaceReady(_settings.workspace))
        {
            setStatus("Choose a workspace and enable Tools first");
            return;
        }
        if (commands)
        {
            _settings.commandsOn = !_settings.commandsOn;
            saveModes(_settings.commandsOn ? "Commands enabled — each command needs approval" : "Commands disabled");
        }
        else
        {
            _settings.allowWrites = !_settings.allowWrites;
            saveModes(_settings.allowWrites ? "Workspace writes enabled" : "Workspace writes disabled");
        }
    }

    private void togglePlan()
    {
        if (busy()) { setStatus("Stop the response before changing modes"); return; }
        _settings.planOn = !_settings.planOn;
        chat.planReview = false;
        saveModes(_settings.planOn ? "Plan mode enabled" : "Plan mode disabled");
    }

    private void queuePrompt()
    {
        if (!busy() && chat.queue.length)
        {
            if (!providerReady(_settings)) { setStatus("Add an API key in Settings"); return; }
            _queuePaused = false;
            advanceQueue();
            return;
        }
        if (!busy()) { send(); return; }
        const prompt = draftText().strip;
        if (!prompt.length && !chat.attachments.length)
        {
            setStatus("Type a follow-up to queue");
            return;
        }
        if (chat.queue.length >= 12)
        {
            setStatus("Queue full · 12 follow-ups");
            return;
        }
        auto item = QueuedPrompt(newId("queue"), prompt, chat.attachments);
        const pos = _editQueuePosition < 0 ? chat.queue.length :
            min(chat.queue.length, cast(size_t) _editQueuePosition);
        chat.queue = chat.queue[0 .. pos] ~ item ~ chat.queue[pos .. $];
        _editQueuePosition = -1;
        chat.attachments = null;
        chat.draft = "";
        safeSetText("lite-input", "");
        persist();
        setStatus("Follow-up queued");
        refreshView();
    }

    private void advanceQueue()
    {
        if (_queuePaused || !chat.queue.length || busy() || !providerReady(_settings)) return;
        auto next = chat.queue[0];
        chat.queue = chat.queue[1 .. $];
        sendPrompt(next.text, next.attachments, true);
    }

    private void changeQueue(string action)
    {
        auto parts = action.split(":");
        if (parts.length < 2) return;
        foreach (index, item; chat.queue)
        {
            if (item.id != parts[1]) continue;
            auto remaining = chat.queue[0 .. index] ~ chat.queue[index + 1 .. $];
            if (parts[0] == "queue-edit")
            {
                if (draftText().length || chat.attachments.length)
                {
                    setStatus("Finish the current draft before editing the queue");
                    return;
                }
                chat.queue = remaining;
                chat.attachments = item.attachments;
                chat.draft = item.text;
                _editQueuePosition = cast(int) index;
                safeSetText("lite-input", item.text);
                safeActivate("lite-input");
                setStatus("Follow-up moved to the composer");
            }
            else if (parts[0] == "queue-remove")
            {
                chat.queue = remaining;
                setStatus("Removed queued prompt");
            }
            else if (parts[0] == "queue-move" && parts.length == 3)
            {
                auto toIndex = index;
                foreach (j, ref other; chat.queue)
                    if (other.id == parts[2]) toIndex = j;
                if (toIndex == index) return;
                chat.queue = remaining[0 .. toIndex] ~ item ~ remaining[toIndex .. $];
                setStatus("Queue reordered");
            }
            if (!chat.queue.length) _queuePaused = false;
            persist();
            refreshView();
            return;
        }
    }

    private void clearQueue()
    {
        if (!chat.queue.length) { setStatus("Queue is already empty"); return; }
        chat.queue = null;
        _queuePaused = false;
        persist();
        refreshView();
        setStatus("Queued follow-up cleared");
    }

    private static JSONValue menuItem(string label, string action, bool enabled = true, bool checked = false)
    {
        JSONValue item;
        item["label"] = label;
        if (action.length) item["action"] = action;
        if (!enabled) item["enabled"] = false;
        if (checked) item["checked"] = true;
        return item;
    }

    private static JSONValue separator()
    {
        JSONValue item;
        item["separator"] = true;
        return item;
    }

    private void refreshModelMenu()
    {
        const filter = _modelFilter.toLower;
        string[] matched;
        foreach (model; _availableModels)
            if (!filter.length || model.toLower.indexOf(filter) >= 0)
                matched ~= model;
        enum pageSize = 12;
        if (_modelPage < 0 || _modelPage * pageSize >= matched.length) _modelPage = 0;
        const start = cast(size_t) _modelPage * pageSize;
        const end = min(matched.length, start + pageSize);
        JSONValue[] items;
        if (_modelPage) items ~= menuItem("Previous models", "model-prev");
        foreach (model; matched[start .. end])
            items ~= menuItem(model, "model-select:" ~ model, true, model == _settings.model);
        if (end < matched.length) items ~= menuItem("Next models", "model-next");
        if (!matched.length && _availableModels.length)
            items ~= menuItem("No matching models", "", false);
        if (items.length) items ~= separator();
        items ~= menuItem("Filter models…", "focus-model-filter");
        items ~= menuItem("Refresh model list", "refresh-models", _modelsJob is null);
        items ~= menuItem("Change provider…", "settings-open");
        _view.setMenu("model-menu", items);
        safeSetText("model-menu", _settings.model);
        string meta = _availableModels.length == 0 ? "Refresh to load models" :
            to!string(matched.length) ~ " of " ~ to!string(_availableModels.length) ~ " models";
        if (chat.contextLimit) meta ~= " · " ~ to!string(chat.contextLimit) ~ " context";
        safeSetText("model-meta", meta);
    }

    private void filterModels()
    {
        _modelPage = 0;
        _modelFilter = safeText("model-filter").strip;
        refreshModelMenu();
        setStatus(_modelFilter.length == 0
            ? "Model filter cleared" : "Filtering models: " ~ _modelFilter);
    }

    private void refreshActions()
    {
        JSONValue[] workspace;
        const projectIndex = _projects.index(_projects.active);
        workspace ~= menuItem("New project", "project-new", !busy());
        workspace ~= menuItem("Add existing folder…", "workspace-browse", !busy());
        workspace ~= menuItem("Change folder…", "project-folder:" ~ _projects.active, !busy());
        if (projectIndex >= 0 && !_projects.items[projectIndex].console)
        {
            workspace ~= menuItem("Rename project…", "project-rename:" ~ _projects.active);
            workspace ~= menuItem("Remove from list…", "project-remove:" ~ _projects.active,
                !busy() && _projects.normalCount > 1);
        }
        workspace ~= separator();
        workspace ~= menuItem("Only this project's chats", "toggle-project-chats", true,
            _store.projectOnly);
        if (proDirectory().length)
        {
            workspace ~= menuItem("Show Pro chats", "project-linked", true, _projects.showPro);
            if (_projects.showPro) workspace ~= menuItem("Refresh Pro chats", "project-refresh");
        }
        workspace ~= menuItem("Open in Explorer", "open-workspace", workspaceReady(_settings.workspace));
        workspace ~= menuItem("Copy path", "copy-workspace", workspaceReady(_settings.workspace));
        if (_settings.recentWorkspaces.length) workspace ~= separator();
        foreach (i, path; _settings.recentWorkspaces.splitLines)
            if (path.length && i < 8)
                workspace ~= menuItem(path, "workspace-switch:" ~ to!string(i), true,
                    path == _settings.workspace);
        _view.setMenu("workspace-menu", workspace);
        checkpointMenu();
        updateMenu();
        JSONValue[] profile;
        const provider = providerLabel(_settings.baseUrl);
        profile ~= menuItem(provider ~ " · " ~ (providerReady(_settings) ? "Configured" : "No key"),
            "toggle-connection-details");
        long total;
        foreach (ref message; chat.messages) total += message.totalTokens;
        profile ~= menuItem(grouped(total) ~ " tokens in this chat", "toggle-chat-details");
        profile ~= menuItem("Usage across projects…", "profile-usage", _usageJob is null);
        profile ~= separator();
        profile ~= menuItem("CommandCode", "preset-commandcode", !busy(), _settings.baseUrl == commandCodeBaseUrl);
        profile ~= menuItem("OpenCode", "preset-opencode", !busy(), _settings.baseUrl == openCodeBaseUrl);
        profile ~= menuItem("OpenAI", "preset-openai", !busy(), _settings.baseUrl == openAiBaseUrl);
        profile ~= menuItem("Local", "preset-local", !busy(), _settings.baseUrl == localBaseUrl);
        profile ~= separator();
        profile ~= menuItem("Settings…", "settings-open");
        profile ~= menuItem("Test connection", "test-connection", providerReady(_settings) && _modelsJob is null);
        _view.setMenu("profile-menu", profile);
        JSONValue[] more;
        if (chat.messages.length) more ~= menuItem("Find in chat…", "focus-search");
        more ~= menuItem(chat.goal.length ? "View or edit goal…" : "Set a goal…", "toggle-goal");
        more ~= menuItem("Reminders…", "toggle-reminders", true, chat.reminder.length != 0);
        if (chat.plan.length) more ~= menuItem("View plan", "toggle-plan-view");
        more ~= menuItem("Usage and timing", "toggle-chat-details", true, _showDetails);
        more ~= menuItem("Tools and permissions", "toggle-connection-details", true, _connectionDetails);
        if (_undo.files.length && _undoChat == chat.id)
            more ~= menuItem("Review last change…", "review-undo", !busy() && !_settings.planOn);
        more ~= menuItem("Compact context", "compact-context", !busy() && chat.messages.length > 2);
        more ~= separator();
        more ~= menuItem("Regenerate in new chat", "regenerate", !busy() && chat.messages.length != 0);
        more ~= menuItem("Copy last reply", "copy-last", chat.messages.length != 0);
        more ~= menuItem("Copy transcript", "copy-transcript", chat.messages.length != 0);
        more ~= menuItem("Export transcript", "export", chat.messages.length != 0);
        if (exists(exportFolder())) more ~= menuItem("Open exports folder", "open-exports");
        more ~= menuItem("Import conversation…", "import", !busy());
        _view.setMenu("composer-more", more);
        JSONValue[] thinking;
        const current = effectiveEffort(_settings);
        thinking ~= menuItem("Off", "effort:off", true, !_settings.thinkingOn);
        foreach (level; ["Low", "Medium", "High"])
            thinking ~= menuItem(level, "effort:" ~ level.toLower, true, current == level.toLower);
        _view.setMenu("thinking-toggle", thinking);
        if (chat.attachments.length)
        {
            JSONValue[] files;
            foreach (i, file; chat.attachments)
                files ~= menuItem("Remove " ~ file.name, "detach:" ~ file.id);
            files ~= separator();
            files ~= menuItem("Remove all attachments", "detach-all");
            _view.setMenu("attachment-menu", files);
        }
        if (chat.queue.length)
        {
            JSONValue[] queue;
            foreach (i, item; chat.queue)
            {
                const label = item.text.length ? item.text : "Attachment";
                auto row = menuItem(to!string(i + 1) ~ " · " ~ previewText(label.splitLines[0], 38), "");
                JSONValue[] actions;
                actions ~= menuItem("Edit in composer", "queue-edit:" ~ item.id);
                if (i) actions ~= menuItem("Move up", "queue-move:" ~ item.id ~ ":" ~ chat.queue[i - 1].id);
                if (i + 1 < chat.queue.length)
                    actions ~= menuItem("Move down", "queue-move:" ~ item.id ~ ":" ~ chat.queue[i + 1].id);
                actions ~= menuItem("Remove", "queue-remove:" ~ item.id);
                row["children"] = actions;
                queue ~= row;
            }
            queue ~= separator();
            queue ~= menuItem("Clear queue", "clear-queue");
            _view.setMenu("queue-clear", queue);
        }
    }

    private void copyLastReply()
    {
        int index = active();
        if (index < 0)
            return;
        foreach_reverse (message; _store.sessions[cast(size_t) index].messages)
            if (message.role == "assistant" && message.content.length > 0)
            {
                setStatus(copyText(message.content)
                    ? "Copied last reply" : "Clipboard unavailable");
                return;
            }
        setStatus("No assistant reply to copy");
    }

    private void copyTranscript()
    {
        int index = active();
        if (index < 0)
        {
            setStatus("No conversation to copy");
            return;
        }
        string[] parts;
        foreach (message; _store.sessions[cast(size_t) index].messages)
        {
            const role = message.role == "user" ? "You" : "Aurora";
            parts ~= "## " ~ role ~ "\n\n" ~ message.content;
            if (message.error.length > 0)
                parts ~= "> Error: " ~ message.error;
        }
        if (parts.length == 0)
        {
            setStatus("No conversation to copy");
            return;
        }
        setStatus(copyText(parts.join("\n\n"))
            ? "Copied transcript" : "Clipboard unavailable");
    }

    private void clearSearch()
    {
        _lastSearch = "";
        _searchIndex = 0;
        _searchTotal = 0;
        if (_store.search.length > 0)
        {
            _store.search = "";
            persist();
        }
        safeSetText("search-results", "");
        safeSetText("lite-search", "");
        safeSetVisible("search-results", false);
        safeSetVisible("search-clear", false);
        setStatus("Search cleared");
    }

    private void clearEmptyChats()
    {
        int removed;
        SessionStore next;
        next.activeId = _store.activeId;
        next.search = _store.search;
        next.projectOnly = _store.projectOnly;
        next.archiveView = _store.archiveView;
        foreach (session; _store.sessions)
        {
            const blank = !session.hasMessages && !session.queue.length &&
                !session.attachments.length && !session.goal.length && !session.reminder.length &&
                session.draft.strip.length == 0 &&
                session.name.strip == "New chat" &&
                !session.pinned && !session.archived;
            if (blank && session.id != _store.activeId && includesChat(_store, session))
            {
                ++removed;
                continue;
            }
            next.sessions ~= session;
        }
        if (removed == 0)
        {
            setStatus("No empty conversations to clear");
            return;
        }
        _store = next;
        persist();
        refreshView();
        setStatus("Removed " ~ to!string(removed) ~ " empty conversations");
    }

    private void clearAllChats()
    {
        if (_store.projectOnly || _store.archiveView || _store.search.length)
        {
            setStatus("Show all chats before clearing all conversations");
            return;
        }
        if (!_clearAllPending)
        {
            _clearAllPending = true;
            setStatus("Run Clear all conversations again to confirm");
            return;
        }
        _clearAllPending = false;
        leaveChat();
        _undoChat = "";
        _undo = ChangeSet.init;
        auto fresh = makeSession();
        fresh.model = _settings.model;
        fresh.thinkingOn = _settings.thinkingOn;
        fresh.thinkingSet = true;
        SessionStore next;
        next.activeId = fresh.id;
        next.sessions ~= fresh;
        _store = next;
        _store.search = "";
        _lastSearch = "";
        _searchIndex = 0;
        _searchTotal = 0;
        safeSetText("lite-search", "");
        safeSetText("search-results", "");
        enterChat("All conversations cleared");
    }

    private void importSession(string path)
    {
        if (!path.length || busy()) return;
        try
        {
            auto session = importConversation(path);
            if (!session.messages.length)
            {
                setStatus("Import found no messages");
                return;
            }
            leaveChat();
            _store.sessions ~= session;
            _store.activeId = session.id;
            if (_store.search.length) clearSearch();
            enterChat("Imported " ~ to!string(session.messages.length) ~ " messages");
        }
        catch (Exception error)
            setStatus("Import failed: " ~ error.msg);
    }

    private void send()
    {
        if (busy()) return;
        const prompt = draftText().strip;
        if (!prompt.length && !chat.attachments.length)
        {
            if (canContinue()) continueReply();
            return;
        }
        sendPrompt(prompt, chat.attachments);
    }

    private bool canContinue()
    {
        if (busy() || !chat.messages.length) return false;
        const last = chat.messages[$ - 1];
        return last.status == "stopped" || last.status == "limited" ||
            (last.status == "failed" && (last.content.length || last.activity.length));
    }

    private void continueReply()
    {
        if (!canContinue()) { setStatus("Nothing to continue"); return; }
        sendPrompt("Continue from where you stopped. Check prior tool results before repeating work.", null, true);
    }

    private void sendPrompt(string prompt, Attachment[] files = null, bool keepDraft = false)
    {
        if (!providerReady(_settings)) { setStatus("Add an API key in Settings"); return; }
        if (busy()) return;
        if (!prompt.length && files.length) prompt = "Review the attached files.";
        if (!prompt.strip.length) return;
        if (!keepDraft)
        {
            chat.draft = "";
            chat.attachments = null;
            safeSetText("lite-input", "");
            _editQueuePosition = -1;
        }
        else chat.draft = draftText();
        if (chat.name.length == 0 || chat.name == "New chat")
            chat.name = titleFromPrompt(prompt);
        auto user = makeMessage("user", prompt);
        user.attachments = files;
        user.historyStart = cast(int) _session.messages().length;
        chat.messages ~= user;
        if (_promptHistory.length == 0 || _promptHistory[$ - 1] != prompt)
            _promptHistory ~= prompt;
        _historyIndex = cast(int) _promptHistory.length;
        startReply(user, "Generating…");
    }

    private void startReply(LiteMessage user, string status)
    {
        saveActivePreferences();
        auto placeholder = makeMessage("assistant", "", "streaming");
        _streamingId = placeholder.id;
        _turnStart = MonoTime.currTime;
        _nextTimer = _turnStart + 1000.msecs;
        _toolActivity = "";
        _review = Review.none;
        _lastFailed = false;
        chat.planReview = false;
        chat.messages ~= placeholder;
        touchSession(chat);
        persist();
        setStatus(status);
        _session.send(user.content, true, user.attachments,
            TurnContext(chat.goal, chat.plan, chat.contextLimit, chat.compactFrom, chat.reminder));
        refreshView();
    }

    private ChatMessage[] historyBefore(size_t index)
    {
        const first = index < chat.messages.length ? chat.messages[index].historyStart : -1;
        auto history = _session.messages();
        if (first >= 0 && first <= history.length)
            return history[0 .. first];
        return transcriptHistory(chat.messages[0 .. index]);
    }

    private void retry()
    {
        if (busy() || !chat.messages.length) return;
        if (!providerReady(_settings)) { setStatus("Add an API key in Settings"); return; }
        if (chat.messages[$ - 1].status != "failed" || chat.messages[$ - 1].content.length ||
            chat.messages[$ - 1].activity.length)
        {
            branch("regenerate:");
            return;
        }
        if (chat.messages.length < 2 || chat.messages[$ - 2].role != "user") return;
        auto user = chat.messages[$ - 2];
        _session.restore(historyBefore(chat.messages.length - 2));
        chat.messages = chat.messages[0 .. $ - 1];
        saveProviderHistory();
        startReply(user, "Retrying…");
    }

    /// Editing or regenerating creates an independent continuation. The
    /// source keeps its replies, tool history and any unsent draft.
    private void branch(string action)
    {
        if (busy()) { setStatus("Stop the response before branching"); return; }
        const id = action[action.indexOf(':') + 1 .. $];
        const edit = action.startsWith("edit-prompt:");
        const regenerate = action.startsWith("regenerate:");
        size_t end = chat.messages.length;
        if (id.length)
        {
            while (end && chat.messages[end - 1].id != id) --end;
            if (!end) { setStatus("Message no longer available"); return; }
        }
        if (edit || regenerate)
        {
            while (end && chat.messages[end - 1].role != "user") --end;
            if (!end) { setStatus("No prompt to regenerate"); return; }
            --end;
        }
        auto history = historyBefore(end);
        if (end == chat.messages.length) history = _session.messages();
        auto forked = duplicateChat(chat);
        forked.name = previewText(sessionTitle(chat), 32) ~ " · Branch";
        forked.messages = forked.messages[0 .. end];
        forked.providerHistory = encodeHistory(history);
        forked.plan = null;
        forked.planReview = false;
        forked.compactFrom = min(forked.compactFrom, cast(int) history.length);
        forked.draft = "";
        forked.attachments = null;
        if (edit || regenerate)
        {
            forked.draft = chat.messages[end].content;
            forked.attachments = chat.messages[end].attachments;
        }
        leaveChat();
        _store.sessions ~= forked;
        _store.activeId = forked.id;
        enterChat("Opened a branch · original chat kept");
        safeActivate("lite-input");
        if (regenerate) send();
    }

    private void stop()
    {
        if (!busy())
            return;
        _session.cancel();
        // WinHTTP can still be waiting for a slow sender. Its detached
        // worker no longer owns any part of the active conversation.
        _queuePaused = chat.queue.length != 0;
        markStreamingStopped();
        _pendingStream = false;
        _approvalText = "";
        restoreChat();
        persist();
        setStatus("Stopped");
        refreshView();
    }

    private void clearSession()
    {
        int index = active();
        if (index < 0)
            return;
        leaveChat();
        ref session = _store.sessions[cast(size_t) index];
        if (_undoChat == session.id)
        {
            _undoChat = "";
            _undo = ChangeSet.init;
        }
        session.messages = null;
        session.providerHistory = "";
        session.plan = null;
        session.goal = "";
        session.reminder = "";
        session.planReview = false;
        session.compactFrom = 0;
        session.queue = null;
        session.attachments = null;
        session.draft = "";
        session.name = "New chat";
        touchSession(session);
        enterChat("New conversation");
    }

    private void newSession()
    {
        if (_store.archiveView)
        {
            _store.archiveView = false;
            persist();
            refreshView();
        }
        const current = active();
        if (current >= 0)
        {
            if (unusedChat())
            {
                setStatus("Already on a new conversation");
                safeActivate("lite-input");
                return;
            }
        }
        createChat();
    }

    private void createChat()
    {
        leaveChat();
        auto session = makeSession();
        _store.sessions ~= session;
        _store.activeId = session.id;
        if (_store.search.length) clearSearch();
        enterChat("New conversation");
        safeActivate("lite-input");
    }

    private void dropSession(string action)
    {
        const fields = action.split(":");
        const id = fields[$ - 1];
        if (id.startsWith("pro/")) { setStatus("Open a Lite copy before moving or attaching it"); return; }
        const index = sessionIndex(_store, id);
        if (index < 0) return;
        ref source = _store.sessions[index];
        if (fields[0] == "session-folder")
        {
            setStatus(workspaceReady(source.workspace) && openWorkspace(source.workspace)
                ? "Opened chat folder" : "Chat folder unavailable");
            return;
        }
        if (fields[0] == "session-reference")
        {
            if (id == chat.id) { setStatus("Choose another chat to attach"); return; }
            import opencodelite.attachments : attachReference;
            import opencodelite.transfer : conversationText;
            try
            {
                chat.attachments ~= attachReference(conversationText(source), chat.attachments);
                persist();
                setStatus("Attached chat · " ~ sessionTitle(source));
                refreshView();
            }
            catch (Exception problem) setStatus(problem.msg);
            return;
        }
        if (fields.length != 3 || busy()) { setStatus("Stop the response before moving chats"); return; }
        const target = _projects.index(fields[1]);
        if (target < 0) return;
        const project = _projects.items[target];
        if (sameWorkspace(source.workspace, project.path)) return;
        if (id == chat.id) leaveChat();
        source.workspace = project.path;
        if (!source.provider.length) source.provider = _settings.baseUrl;
        if (_undoChat == id) { _undo = ChangeSet.init; _undoChat = ""; }
        const status = "Moved chat to " ~ project.name;
        if (id == chat.id)
        {
            _settings.allowWrites = _settings.commandsOn = false;
            enterChat(status);
        }
        else
        {
            persist();
            setStatus(status);
            refreshView();
        }
    }

    private void selectSession(string id)
    {
        if (id.startsWith("pro/")) { openLinked(id[4 .. $]); return; }
        if (id == _store.activeId || sessionIndex(_store, id) < 0) return;
        leaveChat();
        _store.activeId = id;
        enterChat("Ready");
    }

    private void renameSession(string name)
    {
        const trimmed = name.strip;
        if (trimmed.length == 0)
            return;
        int index = active();
        if (index < 0)
            return;
        _store.sessions[cast(size_t) index].name = trimmed;
        touchSession(_store.sessions[cast(size_t) index]);
        persist();
        refreshView();
    }

    private void deleteSession()
    {
        int index = active();
        if (index < 0)
            return;
        leaveChat();
        removeChat(_store, index);
        enterChat("Conversation deleted");
    }

    private void sessionChanged()
    {
        auto next = loadStore(true);
        const changed = next.activeId != _store.activeId;
        if (changed) leaveChat();
        // Keep unpublished deltas when the rail edits a title, pin or archive.
        const source = active();
        const destination = sessionIndex(next, _store.activeId);
        if (source >= 0 && destination >= 0)
        {
            ref before = _store.sessions[cast(size_t) source];
            ref after = next.sessions[cast(size_t) destination];
            // The rail owns only these three properties.
            const name = after.name;
            const pinned = after.pinned;
            const archived = after.archived;
            after = before;
            after.name = name;
            after.pinned = pinned;
            after.archived = archived;
            after.draft = changed ? before.draft : draftText();
        }
        _store = next;
        if (changed) enterChat("Ready");
        else
        {
            persist();
            refreshView();
        }
    }

    private void historyPrevious()
    {
        if (_promptHistory.length == 0)
            return;
        if (_historyIndex > 0)
            --_historyIndex;
        safeSetText("lite-input",
            _promptHistory[cast(size_t) _historyIndex]);
    }

    private void historyNext()
    {
        if (_promptHistory.length == 0)
            return;
        if (_historyIndex < cast(int) _promptHistory.length)
            ++_historyIndex;
        safeSetText("lite-input",
            _historyIndex == cast(int) _promptHistory.length
                ? "" : _promptHistory[cast(size_t) _historyIndex]);
    }

    private void exportSession()
    {
        if (active() < 0 || !chat.messages.length) { setStatus("No messages to export"); return; }
        try
        {
            exportConversation(chat);
            refreshActions();
            setStatus("Exported · More → Open exports folder");
        }
        catch (Exception error) setStatus("Export failed: " ~ error.msg);
    }

    private static string titleFromPrompt(string prompt)
    {
        foreach (line; prompt.splitLines)
        {
            const text = line.strip;
            if (text.length == 0)
                continue;
            return previewText(text, 42);
        }
        return "New chat";
    }

    void service(double deltaSeconds)
    {
        serviceLookup();
        serviceLinked();
        serviceBuild();
        if (_usageJob !is null)
        {
            bool done;
            try done = _usageJob.take(_usageReport);
            catch (Exception)
            {
                _usageReport = "Could not read saved usage.";
                done = true;
            }
            if (done)
            {
                _usageJob = null;
                refreshView();
            }
        }
        const now = MonoTime.currTime;
        if (now >= _nextSchedule) updateSchedule();
        if (_savePending && now >= _retrySave) persist();
        checkDraft(now);
        bool flush, finished, continueQueue;
        foreach (event; _session.drain())
        {
            auto message = messageById(_streamingId);
            if (message is null) continue;
            final switch (event.kind)
            {
                case SessionEventKind.delta:
                    message.content ~= event.text;
                    _pendingStream = true;
                    break;
                case SessionEventKind.reasoning:
                    message.reasoning ~= event.text;
                    _pendingStream = true;
                    break;
                case SessionEventKind.progress:
                    _toolActivity = event.text;
                    refreshProgress();
                    break;
                case SessionEventKind.output:
                    _outputLine = event.text;
                    safeSetText("composer-hint", _outputLine);
                    break;
                case SessionEventKind.usage:
                    if (event.totalTokens)
                    {
                        message.usageProvider = providerLabel(_settings.baseUrl);
                        message.contextTokens = event.totalTokens;
                        message.promptTokens += event.promptTokens;
                        message.completionTokens += event.completionTokens;
                        message.totalTokens += event.totalTokens;
                    }
                    message.compacted |= event.compacted;
                    _pendingStream = true;
                    break;
                case SessionEventKind.tool:
                    _outputLine = "";
                    message.activity ~= event.activity;
                    if (event.plan.length) chat.plan = event.plan;
                    if (event.change.files.length)
                    {
                        noteEdit(event.change);
                        _undo = event.change;
                        _undoChat = chat.id;
                    }
                    _pendingStream = true;
                    flush = true;
                    break;
                case SessionEventKind.approval:
                    _approvalText = event.text;
                    setStatus("Approval required");
                    flush = true;
                    break;
                case SessionEventKind.done:
                case SessionEventKind.failed:
                    _lastFailed = event.kind == SessionEventKind.failed;
                    const complete = !_lastFailed && event.text == "Complete";
                    message.status = _lastFailed ? "failed" : complete ? "done" :
                        event.text == "Stopped" ? "stopped" : "limited";
                    message.error = _lastFailed ? event.text : "";
                    message.elapsedMs = turnTime();
                    if (_lastFailed)
                    {
                        saveInterruptedHistory(*message);
                        restoreHistory();
                    }
                    else saveProviderHistory();
                    _streamingId = "";
                    _outputLine = "";
                    _toolActivity = "";
                    _approvalText = "";
                    chat.planReview = complete && _settings.planOn && message.content.strip.length;
                    continueQueue = complete && !chat.planReview && providerReady(_settings);
                    finished = true;
                    setStatus(_lastFailed ? "Request failed" : event.text);
                    _pendingStream = true;
                    break;
            }
        }
        if (finished && !continueQueue) _queuePaused = chat.queue.length != 0;
        if (_pendingStream && (flush || finished || now >= _nextFlush))
        {
            touchSession(chat);
            persist();
            _pendingStream = false;
            _nextFlush = now + 100.msecs;
        }
        if (flush || finished) refreshView();
        if (continueQueue) advanceQueue();
        if (busy() && now >= _nextTimer)
        {
            refreshProgress();
            _nextTimer = now + 1000.msecs;
        }
    }

    private void updateSchedule()
    {
        import std.datetime : Clock;
        const now = Clock.currTime();
        _nextSchedule = MonoTime.currTime + msecs((60 - now.second) * 1000);
        _scheduleModel = _settings.model;
        safeSetText("peak-badge", flashSchedule(_settings.model, now));
    }

    private void refreshProgress()
    {
        const active = busy();
        safeSetText("time-total", "Total " ~ totalTime(_totalElapsed + (active ? turnTime() : 0)));
        safeSetVisible("tool-activity", active && !_approvalText.length);
        safeSetVisible("app-status", _savePending || !active || _approvalText.length > 0 ||
            _status != "Generating…" && _status != "Retrying…" && _status != "Follow-up queued");
        safeSetText("tool-activity", active ? (_toolActivity.length ? _toolActivity :
            "Working") ~ " · " ~ to!string(turnTime() / 1000) ~ "s" : "");
    }

    /// Reapply controller-owned values after a scene reload or controller
    /// attach. This method must remain safe to call before the first action.
    void refreshView()
    {
        if (_review != Review.find && (_findMessages || _store.highlight.message.length))
        {
            resetFind();
            if (_store.highlight.message.length)
            {
                _store.highlight = Passage.init;
                persist();
            }
        }
        const running = busy();
        safeSetVisible("menu-bar", false);
        safeSetVisible("sidebar", !_settings.railHidden);
        safeSetVisible("rail-divider", !_settings.railHidden);
        safeSetText("sidebar-toggle", "☰");
        safeSetActive("sidebar-toggle", _settings.railHidden);
        safeSetVisible("search-results", _store.search.length > 0);
        const count = chat.messages.length;
        int tokens;
        _totalElapsed = 0;
        foreach (ref message; chat.messages)
            if (message.role == "assistant" && message.status != "streaming")
                _totalElapsed += message.elapsedMs;
        if (_scheduleModel != _settings.model) updateSchedule();
        // Keep the last measured count while a new reply is still streaming.
        foreach_reverse (ref message; chat.messages)
            if (message.totalTokens > 0)
            {
                tokens = message.contextTokens ? message.contextTokens : message.totalTokens;
                break;
            }
        string meta = to!string(count) ~ (count == 1 ? " message" : " messages") ~
            "  ·  " ~ _settings.model;
        string meter = count ? "—" : "0%";
        if (tokens > 0)
        {
            meta ~= "  ·  " ~ to!string(tokens) ~ " tokens";
            meter = tokens < 1000 ? to!string(tokens) ~ " tok" :
                to!string(tokens / 1000) ~ "k tok";
            if (chat.contextLimit)
            {
                meter = to!string(cast(long) tokens * 100 / chat.contextLimit) ~ "%";
                meta ~= " of " ~ to!string(chat.contextLimit);
            }
        }
        if (chat.compactFrom || (count && chat.messages[$ - 1].compacted)) meta ~= "  ·  shortened";
        meta ~= "  ·  Total " ~ totalTime(_totalElapsed);
        safeSetText("context-meter", meter);
        safeSetText("session-title", sessionTitle(chat));
        safeSetText("session-meta", meta);
        safeSetVisible("session-header", _showDetails);
        setStatus(_status);
        refreshProgress();
        safeSetText("lite-send", running ? "Stop" : canContinue() &&
            !draftText().strip.length && !chat.attachments.length ? "Continue" : "Send");
        safeSetEnabled("lite-send", true);
        safeSetVisible("composer-retry", _lastFailed);
        safeSetEnabled("composer-retry", _lastFailed && !running);
        const effort = effectiveEffort(_settings);
        safeSetText("thinking-toggle", "Thinking: " ~ (!_settings.thinkingOn ? "Off" :
            effort == "medium" ? "Med" : effort == "low" ? "Low" : effort == "high" ? "High" : "On"));
        safeSetText("tools-toggle", "Tools: " ~ (_settings.toolsOn ? "On" : "Off"));
        safeSetActive("tools-toggle", _settings.toolsOn);
        safeSetEnabled("tools-toggle", !running);
        safeSetText("write-toggle", "Writes: " ~ (_settings.allowWrites && !_settings.planOn ? "On" : "Off"));
        safeSetActive("write-toggle", _settings.allowWrites && !_settings.planOn);
        safeSetText("commands-toggle", "Commands: " ~ (_settings.commandsOn && !_settings.planOn ? "On" : "Off"));
        safeSetActive("commands-toggle", _settings.commandsOn && !_settings.planOn);
        safeSetVisible("permissions", _settings.toolsOn);
        const canChange = !running && _settings.toolsOn && !_settings.planOn && workspaceReady(_settings.workspace);
        safeSetEnabled("write-toggle", canChange);
        safeSetEnabled("commands-toggle", canChange);
        safeSetText("plan-toggle", "Plan: " ~ (_settings.planOn ? "On" : "Off"));
        safeSetActive("plan-toggle", _settings.planOn);
        safeSetEnabled("plan-toggle", !running);
        safeSetEnabled("model-menu", !running);
        safeSetEnabled("thinking-toggle", !running);

        refreshComposer(running);
        refreshWorkspace();
        size_t visible;
        foreach (ref session; _store.sessions)
            if (includesChat(_store, session)) ++visible;
        safeSetText("session-count", to!string(visible) ~
            (_store.projectOnly ? (visible == 1 ? " project chat" : " project chats") :
                visible == 1 ? " conversation" : " conversations"));
        if (!_searchRestored)
        {
            _searchRestored = true;
            if (_store.search.length > 0)
            {
                _lastSearch = _store.search;
                safeSetText("lite-search", _store.search);
                setStatus("Search: " ~ _store.search);
                safeSetText("search-results", "Search · " ~ _store.search);
            }
        }
        safeSetVisible("search-clear", safeText("lite-search").strip.length > 0 ||
            _store.search.length > 0);
        refreshModelMenu();
        refreshActions();
    }

    private void refreshComposer(bool running)
    {
        const queued = chat.queue.length;
        const attached = chat.attachments.length;
        const extra = running || queued || attached || _lastFailed;
        safeSetVisible("composer-context", extra);
        safeSetHeight("composer-area", extra ? 149 : 116);
        safeSetHeight("composer", extra ? 149 : 116);
        safeSetText("composer-hint", _outputLine.length ? _outputLine :
            queued ? (_queuePaused ? "Queue paused" :
            queued > 1 ? "Drag to reorder · Enter to queue" : "Enter to queue another") :
            _lastFailed ? "Request failed" : running ? "Enter queues a follow-up" :
            "Attached to the next message");
        safeSetVisible("attachment-menu", attached != 0);
        if (attached) safeSetText("attachment-menu", attached > 1 ?
            to!string(attached) ~ " files" : previewText(chat.attachments[0].name, 17));
        safeSetText("queue", (running ? "Queue" : queued ? "Resume" : "Queue") ~
            (queued ? " (" ~ to!string(queued) ~ ")" : ""));
        safeSetVisible("queue", running || queued);
        safeSetEnabled("queue", running || queued);
        safeSetVisible("queue-clear", queued != 0);
        safeSetVisible("reminder-row", _showReminders);
        safeSetVisible("reminder-clear", chat.reminder.length != 0);
        safeSetActive("request-reminders", _showReminders || chat.reminder.length != 0);
        safeSetVisible("goal-row", _showGoal && !_showReminders);
        safeSetVisible("goal-clear", chat.goal.length != 0);
        const hasPlan = chat.plan.length != 0;
        const hasGoal = chat.goal.length != 0;
        const review = chat.planReview && !running;
        safeSetVisible("task-row", hasPlan || review);
        safeSetVisible("goal-area", !_showGoal && !_showReminders);
        safeSetVisible("goal-summary", true);
        safeSetText("goal-text", hasGoal ? chat.goal : "Set a persistent goal for this chat");
        safeSetText("goal-summary", hasGoal ? "Edit goal" : "Set goal");
        safeSetVisible("plan-summary", hasPlan);
        safeSetVisible("task-summary", hasPlan || review);
        string current;
        int completed;
        foreach (ref item; chat.plan)
            if (item.status == "completed") ++completed;
            else if (!current.length || item.status == "in_progress") current = item.step;
        if (!current.length) current = "Plan complete";
        safeSetText("plan-summary", to!string(completed) ~ "/" ~ to!string(chat.plan.length) ~ " steps");
        safeSetText("task-summary", review ? "Review the proposed plan" : current);
        foreach (id; ["approve-plan", "adjust-plan", "dismiss-plan"])
            safeSetVisible(id, review);

        const approving = _approvalText.length > 0;
        const restoreFiles = _review == Review.restoreFiles && !approving;
        const clearPoints = _review == Review.clearCheckpoints && !approving;
        const undo = (_review == Review.undo || restoreFiles || clearPoints) && !approving;
        safeSetText("undo-confirm", restoreFiles ? "Restore files" : clearPoints ? "Clear" : "Undo change");
        const plan = _review == Review.plan && hasPlan && !approving;
        const help = _review == Review.help && !approving;
        const usage = _review == Review.profile && !approving;
        const finding = _review == Review.find && !approving;
        safeSetVisible("find-row", finding);
        const build = !approving && (_review == Review.build || _review == Review.output);
        safeSetVisible("build-start", build && _review == Review.build);
        const reviewing = undo || plan || help || build || usage;
        safeSetVisible("approval-row", approving || reviewing);
        safeSetVisible("approve-write", approving);
        safeSetVisible("deny-write", approving);
        safeSetVisible("undo-confirm", undo);
        // The global Escape handler uses this flag for the active panel.
        // During Find, the review row stays hidden and the top bar has its own ×.
        safeSetVisible("review-close", reviewing || finding);
        const command = _approvalText.startsWith("Run command in ") || _approvalText.startsWith("Verify in ");
        const web = _approvalText.startsWith("Send ");
        safeSetText("review-title", approving ? (web ? "Review web request" :
            command ? "Review command" : "Review file changes") :
            build ? (_review == Review.build ? "Run this local build?" : "Build output") :
            restoreFiles ? "Restore this checkpoint?" : clearPoints ? "Clear file checkpoints?" :
            undo ? "Undo this change?" : help ? "Keyboard & workflow" :
            usage ? "Profile · Token usage" : "Current plan");
        enum quickHelp = "Ctrl+K  Commands     Ctrl+,  Settings     Ctrl+N  New chat     Ctrl+B  Show or hide chats\n" ~
            "Ctrl+F  Find in chat     Ctrl+L  Focus message     Ctrl+O  Attach a file     F1  This guide\n" ~
            "Drop files or paste a screenshot in the message box. Shift+Enter adds a line.\n" ~
            "Enter sends or queues a follow-up. Drag queued prompts to reorder them. Esc stops a reply.\n" ~
            "Use the message menu to copy, edit or branch. Open a tool summary to see its output.\n" ~
            "Plan is read-only. Choose a folder and enable Tools for files. Review each edit, command or web request.";
        const detail = approving ? _approvalText :
            build ? (_review == Review.build ? _source ~ "\n\n" ~ _buildCommand ~
                "\n\nHost builds take effect on the next launch. Live modules update this window." : _buildResult) :
            restoreFiles ? _restore.review() :
            clearPoints ? "Delete the saved checkpoints for this project? Your files and chats will stay." :
            undo ? _undo.review() :
            plan ? planText(chat.plan) : help ? quickHelp : usage ? _usageReport : "";
        const shown = detail.replace("\r", "").replace("\t", "    ");
        const reviewHeight = plan ? min(178, max(130, 80 + cast(int) chat.plan.length * 18)) :
            (command || web) && shown.length < 190 && shown.splitLines.length <= 4 ? 132 : 178;
        safeSetHeight("approval-text", reviewHeight - 50);
        safeSetHeight("approval-row", reviewHeight);
        if (safeText("approval-text") != shown) safeSetText("approval-text", shown);
    }

    private void refreshWorkspace()
    {
        const workspace = _settings.workspace.strip;
        const ready = workspaceReady(workspace);
        const connected = providerReady(_settings);
        const provider = providerLabel(_settings.baseUrl);
        const folder = !workspace.length ? "No workspace" : ready ?
            (baseName(workspace).length ? baseName(workspace) : workspace) : "Workspace missing";
        safeSetText("workspace-label", folder);
        const projectIndex = _projects.index(_projects.active);
        const title = projectIndex < 0 ? folder : _projects.items[projectIndex].name;
        safeSetText("workspace-menu", title);
        safeSetText("project-path", ready ? workspace : "Choose folder…");
        safeSetActive("project-archive", _store.archiveView);
        safeSetVisible("project-edit", _projectEdit.length != 0);
        const edit = _projects.index(_projectEdit);
        if (edit >= 0)
        {
            safeSetText("project-edit-label", _removeProject ?
                "Remove " ~ _projects.items[edit].name ~ " from the list? Files and chats stay." : "Rename project");
            safeSetVisible("project-name", !_removeProject);
            safeSetText("project-save", _removeProject ? "Remove" : "Save");
        }
        safeSetVisible("workspace-action", !ready);
        safeSetVisible("workspace-open", ready);
        safeSetVisible("tools-hint", _settings.toolsOn || _connectionDetails);
        safeSetText("tools-hint", !_settings.toolsOn ? "Tools off · Chat only" :
            !ready ? "Choose a folder for file tools" : _settings.planOn ?
            "Plan mode — read-only planning" :
            _settings.allowWrites || _settings.commandsOn ? "Approval required for each action" :
            "Read and search only");
        safeSetEnabled("connection-test", connected && _modelsJob is null);
        safeSetVisible("connection-card", _connectionDetails);
        safeSetText("connection-details", !connected ? "No key" : _verified ? "Online" : "Ready");
        safeSetActive("connection-details", _connectionDetails);
        safeSetVisible("provider-details", _connectionDetails);
        safeSetVisible("workspace-actions", ready && _connectionDetails);
        safeSetVisible("model-filter-label", false);
        safeSetVisible("connection-hint", !connected);
        safeSetText("connection-title", connected ? (_verified ? provider ~ " connected" : provider) :
            "Connect a provider");
        safeSetText("connection-hint", connected ? "Key set" : "Add a key in Settings");
        safeSetText("footer-model", "");
        const height = 126 + (ready ? 31 : 0) + (_settings.toolsOn ? 33 : 0);
        safeSetHeight("connection-card", 44 + (connected ? 0 : 20) + height);
        safeSetHeight("provider-details", height);
    }

    private void safeSetText(string id, string value)
    {
        try _view.setText(id, value);
        catch (Exception) {}
    }

    private string safeText(string id)
    {
        try return _view.text(id);
        catch (Exception) return "";
    }

    private void safeSetEnabled(string id, bool enabled)
    {
        try _view.setEnabled(id, enabled);
        catch (Exception) {}
    }

    private void safeSetVisible(string id, bool visible)
    {
        try _view.setVisible(id, visible);
        catch (Exception) {}
    }

    private void safeSetActive(string id, bool active)
    {
        try _view.setActive(id, active);
        catch (Exception) {}
    }

    private void safeSetHeight(string id, int height)
    {
        try _view.setHeight(id, height);
        catch (Exception) {}
    }

    private bool safeActivate(string id)
    {
        try return _view.activate(id);
        catch (Exception) return false;
    }

    private void setStatus(string value)
    {
        _status = value;
        if (_savePending) value = "Save pending";
        safeSetText("app-status", value);
        safeSetText("status-kind", statusKind(value));
    }

    private static string statusKind(string value)
    {
        const lower = value.toLower;
        if (lower.indexOf("cleared") >= 0)
            return "OK";
        if (lower.indexOf("failed") >= 0 || lower.indexOf("error") >= 0 ||
            lower.indexOf("unavailable") >= 0 || lower.indexOf("missing") >= 0)
            return "ERR";
        if (lower.indexOf("queued") >= 0)
            return "QUEUE";
        if (lower.indexOf("generating") >= 0 ||
            lower.indexOf("loading") >= 0 || lower.indexOf("testing") >= 0)
            return "RUN";
        return "OK";
    }
}
