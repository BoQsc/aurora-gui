module opencodelite.controller;

import opencodelite.clipboard : copyText;
import opencodelite.messages : parseTranscript;
import opencodelite.session : ChatMessage, ChatSession, SessionEventKind;
import opencodelite.settings : LiteSettings, isOpenAiBaseUrl,
    isOpenCodeBaseUrl, loadSettings, openAiBaseUrl, openAiModel,
    openCodeBaseUrl, openCodeModel, saveSettings;
import opencodelite.workspaceopen : openWorkspace;
import opencodelite.store : LiteMessage, LiteSession, SessionStore,
    activeIndex, activeSessionId, loadStore, makeMessage, makeSession,
    saveStore, sessionIndex, sessionsPath, sessionTitle, touchSession;
import opencodelite.http : ModelsResult, fetchModels;
import std.conv : to;
import std.datetime : Clock;
import aurorahost.background : BackgroundTask;
import aurorahost.text_preview : previewText;
import core.time : MonoTime, msecs;
import std.file : FileException, exists, mkdirRecurse, readText, write;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : baseName, buildPath, dirName, extension, stripExtension;
import std.string : indexOf, join, splitLines, startsWith, strip, toLower;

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
    string pickFile(string title, string initialPath);
    bool closeHost();
}

/// Owns the active chat. Worker threads hand results back through service().
final class LiteController
{
    private LiteView _view;
    private LiteSettings _settings;
    private ChatSession _session;
    private SessionStore _store;
    private string _status = "Ready";
    private bool _lastFailed;
    private string _streamingId;
    private string _toolActivity;
    private string[] _promptHistory;
    private int _historyIndex;
    private string[] _availableModels;
    private string _lastSearch;
    private bool _clearAllPending;
    private bool _searchRestored;
    private int _searchIndex;
    private int _searchTotal;
    private string _queuedPrompt;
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
    private string _observedDraft;
    private bool _connectionDetails;

    this(LiteView view, LiteSettings settings, bool watchDraft = true)
    {
        _view = view;
        _settings = settings;
        _watchDraft = watchDraft;
        const existing = exists(sessionsPath());
        _store = loadStore(existing);
        // A replaced controller cannot inherit a worker or approval request.
        bool recovered;
        foreach (ref chat; _store.sessions)
            if (chat.messages.length && chat.messages[$ - 1].status == "streaming")
            {
                chat.messages[$ - 1].status = "stopped";
                recovered = true;
            }
        if (!existing || recovered) persist();
        applyActivePreferences();
        _session = new ChatSession(_settings);
        restoreHistory();
        int restored = active();
        if (restored >= 0 && _store.sessions[cast(size_t) restored].draft.length > 0 &&
            !safeText("lite-input").length)
            safeSetText("lite-input",
                _store.sessions[cast(size_t) restored].draft);
        if (_settings.apiKey.length == 0)
            _status = "Add an API key in Settings";
        refreshView();
    }

    private int active()
    {
        return activeIndex(_store);
    }


    private void saveActivePreferences()
    {
        int index = active();
        if (index < 0)
            return;
        ref session = _store.sessions[cast(size_t) index];
        session.model = _settings.model;
        session.thinkingOn = _settings.thinkingOn;
        session.thinkingSet = true;
    }

    private void applyActivePreferences()
    {
        int index = active();
        if (index < 0)
            return;
        ref session = _store.sessions[cast(size_t) index];
        if (session.model.length == 0)
            session.model = _settings.model;
        if (!session.thinkingSet)
        {
            session.thinkingOn = _settings.thinkingOn;
            session.thinkingSet = true;
        }
        _settings.model = session.model;
        _settings.thinkingOn = session.thinkingOn;
    }

    private void restoreHistory()
    {
        int index = active();
        if (index < 0)
            return;
        auto persisted = decodeProviderHistory(
            _store.sessions[cast(size_t) index].providerHistory);
        if (persisted.length > 0)
        {
            _session.restore(persisted);
            return;
        }
        ChatMessage[] history;
        foreach (message; _store.sessions[cast(size_t) index].messages)
            if (message.role == "user" || message.role == "assistant")
                history ~= ChatMessage(message.role, message.content,
                    message.reasoning);
        _session.restore(history);
    }

    private ChatMessage[] decodeProviderHistory(string json)
    {
        ChatMessage[] result;
        if (json.length == 0)
            return result;
        try
        {
            const document = parseJSON(json);
            if (document.type != JSONType.array)
                return result;
            foreach (item; document.array)
            {
                if (item.type != JSONType.object)
                    continue;
                string role;
                string content;
                string reasoning;
                string toolCallsJson;
                string toolCallId;
                if (auto field = "role" in item.object)
                    if (field.type == JSONType.string)
                        role = field.str;
                if (auto field = "content" in item.object)
                    if (field.type == JSONType.string)
                        content = field.str;
                if (auto field = "reasoning" in item.object)
                    if (field.type == JSONType.string)
                        reasoning = field.str;
                if (auto field = "toolCallsJson" in item.object)
                    if (field.type == JSONType.string)
                        toolCallsJson = field.str;
                if (auto field = "toolCallId" in item.object)
                    if (field.type == JSONType.string)
                        toolCallId = field.str;
                if (role.length > 0)
                    result ~= ChatMessage(role, content, reasoning,
                        toolCallsJson, toolCallId);
            }
        }
        catch (Exception)
        {
        }
        return result;
    }

    private string encodeProviderHistory(ChatMessage[] messages)
    {
        JSONValue[] encoded;
        foreach (message; messages)
        {
            JSONValue item;
            item["role"] = message.role;
            item["content"] = message.content;
            item["reasoning"] = message.reasoning;
            item["toolCallsJson"] = message.toolCallsJson;
            item["toolCallId"] = message.toolCallId;
            encoded ~= JSONValue(item);
        }
        return JSONValue(encoded).toString();
    }

    private void saveProviderHistory()
    {
        int index = active();
        if (index < 0)
            return;
        _store.sessions[cast(size_t) index].providerHistory =
            encodeProviderHistory(_session.messages());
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

    private void markStreamingStopped()
    {
        if (_streamingId.length == 0)
            return;
        if (auto message = messageById(_streamingId))
        {
            message.status = "stopped";
            message.error = "";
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
        return !_savePending && !busy() && _modelsJob is null && ChatSession.workersIdle();
    }

    private string draftText()
    {
        const input = safeText("lite-input");
        if (!_queuedPrompt.length) return input;
        return _queuedPrompt ~ (input.length ? "\n\n" ~ input : "");
    }

    private void restoreQueue()
    {
        if (!_queuedPrompt.length) return;
        const text = draftText();
        _queuedPrompt = "";
        safeSetText("lite-input", text);
        const index = active();
        if (index >= 0) _store.sessions[cast(size_t) index].draft = text;
    }

    private void leaveChat()
    {
        const index = active();
        if (index >= 0)
        {
            _store.sessions[cast(size_t) index].draft = draftText();
            saveActivePreferences();
        }
        if (busy()) _session.cancel();
        markStreamingStopped();
        _pendingStream = false;
        _promptHistory = null;
        _historyIndex = 0;
        _lastFailed = false;
        _queuedPrompt = "";
        _approvalText = "";
        _toolActivity = "";
        _observedDraft = "";
    }

    private void enterChat(string status)
    {
        applyActivePreferences();
        persist();
        _session = new ChatSession(_settings);
        restoreHistory();
        const index = active();
        safeSetText("lite-input", index >= 0
            ? _store.sessions[cast(size_t) index].draft : "");
        setStatus(status);
        refreshView();
    }

    private void checkDraft(MonoTime now)
    {
        if (!_watchDraft || now < _nextDraftCheck) return;
        _nextDraftCheck = now + 300.msecs;
        const index = active();
        if (index < 0) return;
        const draft = draftText();
        if (draft != _observedDraft)
        {
            _observedDraft = draft;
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
            if (_savePending && _status == "Save pending") setStatus("Saved");
            _savePending = false;
        }
        catch (FileException error)
        {
            // An external reader may still deny replacement. Retain the newest
            // in-memory revision and delay controller retirement until commit.
            _savePending = true;
            _retrySave = MonoTime.currTime + 500.msecs;
            setStatus("Save pending");
        }
    }

    void handleAction(string node, string action)
    {
        if (action != "clear-all-chats")
            _clearAllPending = false;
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
        else if (action == "session-new" || action == "new-chat")
            newSession();
        else if (action == "focus-composer")
        {
            safeActivate("lite-input");
            setStatus("Composer focused");
        }
        else if (action == "focus-search")
        {
            safeActivate("lite-search");
            setStatus("Session search focused");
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
            refreshView();
            setStatus(_connectionDetails
                ? "Connection details shown" : "Connection details hidden");
        }
        else if (action == "import")
            importSession();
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
        else if (action == "clear-queue")
            clearQueue();
        else if (action == "approve-write")
        {
            _session.approveWrite(true);
            _approvalText = "";
            refreshView();
            setStatus("Write approved");
        }
        else if (action == "deny-write")
        {
            _session.approveWrite(false);
            _approvalText = "";
            refreshView();
            setStatus("Write denied");
        }
        else if (action == "toggle-thinking")
            toggleThinking();
        else if (action == "toggle-tools")
            toggleTools();
        else if (action == "toggle-writes")
            toggleWrites();
        else if (action == "toggle-commands")
            toggleCommands();
        else if (action == "toggle-plan")
            togglePlan();
        else if (action == "regenerate")
            retry();
        else if (action == "about")
            setStatus("Aurora OpenCode Lite · single-window chat client");
        else if (action == "refresh")
            refreshView();
        else if (action == "help")
            setStatus("Enter sends · Shift+Enter adds a line · search selects a conversation");
        else if (action.startsWith("starter-prompt:"))
        {
            const prompt = action["starter-prompt:".length .. $];
            const workspace = _settings.workspace.strip;
            if (prompt == "Summarize this file" &&
                (workspace.length == 0 || !exists(workspace)))
            {
                if (!safeActivate("settings-button"))
                    setStatus(workspace.length == 0
                        ? "Set a workspace to summarize files"
                        : "Choose an existing workspace");
                refreshView();
                return;
            }
            if (prompt == "Summarize this file" && !_settings.toolsOn)
                toggleTools();
            safeSetText("lite-input", prompt);
            safeActivate("lite-input");
            setStatus("Starter prompt ready");
            refreshView();
        }
        else if (action == "preset-opencode")
            applyPreset(true);
        else if (action == "preset-openai")
            applyPreset(false);
        else if (action == "settings-changed")
        {
            auto next = loadSettings();
            if (next.baseUrl != _settings.baseUrl || next.apiKey != _settings.apiKey)
                resetConnection();
            _settings = next;
            saveActivePreferences();
            persist();
            _session.updateSettings(_settings);
            setStatus(_settings.apiKey.length > 0
                ? "Settings saved" : "Add an API key in Settings");
            refreshView();
        }
        else if (action == "history-prev")
            historyPrevious();
        else if (action == "history-next")
            historyNext();
        else if (action.startsWith("session-select:"))
            selectSession(action["session-select:".length .. $]);
        else if (action.startsWith("session-rename:"))
            renameSession(action["session-rename:".length .. $]);
        else if (action.startsWith("model-select:"))
            selectModel(action["model-select:".length .. $]);
    }

    private void searchSessions()
    {
        const query = safeText("lite-search").strip;
        safeSetVisible("search-clear", query.length != 0);
        safeSetVisible("search-results", query.length != 0);
        if (_store.search != query)
        {
            _store.search = query;
            persist();
        }
        if (query.length == 0)
        {
            _lastSearch = "";
            _searchIndex = 0;
            _searchTotal = 0;
            safeSetText("search-results", "");
            setStatus("Search is empty");
            return;
        }
        const needle = query.toLower;
        if (query != _lastSearch)
        {
            _lastSearch = query;
            _searchIndex = 0;
        }
        int[] matches;
        foreach (i, session; _store.sessions)
        {
            bool found = sessionTitle(session).toLower.indexOf(needle) >= 0;
            if (!found)
                foreach (message; session.messages)
                    if (message.content.toLower.indexOf(needle) >= 0)
                    {
                        found = true;
                        break;
                    }
            if (found)
                matches ~= cast(int) i;
        }
        if (matches.length == 0)
        {
            safeSetText("search-results", "No matches");
            setStatus("No conversations match \"" ~ query ~ "\"");
            return;
        }
        _searchTotal = cast(int) matches.length;
        if (_searchIndex >= matches.length)
            _searchIndex = 0;
        const target = matches[cast(size_t) _searchIndex];
        ++_searchIndex;
        const id = _store.sessions[cast(size_t) target].id;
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
        if (!key.length)
        {
            setStatus(test ? "Add an API key before testing the connection"
                : "Add an API key before loading models");
            return;
        }
        _lookupStart = MonoTime.currTime;
        _modelsJob = new BackgroundTask!ModelsResult(delegate ModelsResult()
        {
            return fetchModels(base, key);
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
                setStatus((test ? "Connected · " : "Loaded ") ~
                    to!string(result.models.length) ~ " models");
            }
            else
                setStatus((test ? "Connection failed: " : "Model list failed: ") ~ result.error);
        }
        refreshView();
    }

    private void applyPreset(bool openCode)
    {
        resetConnection();
        if (openCode)
        {
            _settings.baseUrl = openCodeBaseUrl;
            _settings.model = _settings.openCodeModelName.length > 0
                ? _settings.openCodeModelName : openCodeModel;
            _settings.apiKey = _settings.openCodeKey;
        }
        else
        {
            _settings.baseUrl = openAiBaseUrl;
            _settings.model = _settings.openAiModelName.length > 0
                ? _settings.openAiModelName : openAiModel;
            _settings.apiKey = _settings.openAiKey;
        }
        try
        {
            saveSettings(_settings);
            _session.updateSettings(_settings);
            saveActivePreferences();
            persist();
            refreshView();
            setStatus(openCode ? "OpenCode profile selected"
                : "OpenAI profile selected");
        }
        catch (Exception error)
            setStatus("Settings error: " ~ error.msg);
    }

    private void selectModel(string model)
    {
        const name = model.strip;
        if (name.length == 0)
            return;
        _settings.model = name;
        _modelFilter = "";
        safeSetText("model-filter", "");
        if (isOpenCodeBaseUrl(_settings.baseUrl))
            _settings.openCodeModelName = name;
        else if (isOpenAiBaseUrl(_settings.baseUrl))
            _settings.openAiModelName = name;
        try
        {
            saveSettings(_settings);
            _session.updateSettings(_settings);
            saveActivePreferences();
            persist();
            refreshView();
            setStatus("Model: " ~ name);
        }
        catch (Exception error)
            setStatus("Model save failed: " ~ error.msg);
    }

    private void toggleThinking()
    {
        _settings.thinkingOn = !_settings.thinkingOn;
        try
        {
            saveSettings(_settings);
            _session.updateSettings(_settings);
            saveActivePreferences();
            persist();
            refreshView();
            setStatus(_settings.thinkingOn ? "Thinking enabled"
                : "Thinking disabled");
        }
        catch (Exception error)
            setStatus("Thinking save failed: " ~ error.msg);
    }

    private void toggleTools()
    {
        _settings.toolsOn = !_settings.toolsOn;
        try
        {
            saveSettings(_settings);
            _session.updateSettings(_settings);
            saveActivePreferences();
            persist();
            refreshView();
            setStatus(_settings.toolsOn
                ? "Workspace tools enabled" : "Workspace tools disabled");
        }
        catch (Exception error)
            setStatus("Tools save failed: " ~ error.msg);
    }

    private void toggleWrites()
    {
        if (_settings.planOn)
        {
            setStatus("Plan mode is read-only; turn Plan off first");
            return;
        }
        _settings.allowWrites = !_settings.allowWrites;
        try
        {
            saveSettings(_settings);
            _session.updateSettings(_settings);
            refreshView();
            setStatus(_settings.allowWrites
                ? "Workspace writes enabled" : "Workspace writes disabled");
        }
        catch (Exception error)
            setStatus("Writes save failed: " ~ error.msg);
    }

    private void toggleCommands()
    {
        if (_settings.planOn)
        {
            setStatus("Plan mode is read-only; turn Plan off first");
            return;
        }
        if (_settings.workspace.strip.length == 0)
        {
            setStatus("Set a workspace before enabling commands");
            return;
        }
        _settings.commandsOn = !_settings.commandsOn;
        try
        {
            saveSettings(_settings);
            _session.updateSettings(_settings);
            refreshView();
            setStatus(_settings.commandsOn
                ? "Commands enabled — each command needs approval"
                : "Commands disabled");
        }
        catch (Exception error)
            setStatus("Commands save failed: " ~ error.msg);
    }

    private void togglePlan()
    {
        _settings.planOn = !_settings.planOn;
        try
        {
            saveSettings(_settings);
            _session.updateSettings(_settings);
            refreshView();
            setStatus(_settings.planOn
                ? "Plan mode enabled" : "Plan mode disabled");
        }
        catch (Exception error)
            setStatus("Plan save failed: " ~ error.msg);
    }

    private void queuePrompt()
    {
        if (!busy())
        {
            send();
            return;
        }
        const prompt = safeText("lite-input").strip;
        if (prompt.length == 0)
            return;
        if (_queuedPrompt.length)
        {
            setStatus("One follow-up is queued. Clear it to replace it.");
            return;
        }
        _queuedPrompt = prompt;
        safeSetText("lite-input", "");
        setStatus("Follow-up queued; it will send after this reply");
        refreshView();
    }

    private void clearQueue()
    {
        if (_queuedPrompt.length == 0)
        {
            setStatus("Queue is already empty");
            return;
        }
        _queuedPrompt = "";
        refreshView();
        setStatus("Queued follow-up cleared");
    }

    private void refreshModelMenu()
    {
        JSONValue[] items;
        void addItem(string label, string action)
        {
            JSONValue item;
            item["label"] = label;
            item["action"] = action;
            items ~= item;
        }
        void addSeparator()
        {
            JSONValue item;
            item["separator"] = true;
            items ~= item;
        }
        const filter = _modelFilter.toLower;
        bool matched;
        foreach (model; _availableModels)
        {
            if (filter.length > 0 && model.toLower.indexOf(filter) < 0)
                continue;
            JSONValue item;
            item["label"] = model;
            item["action"] = "model-select:" ~ model;
            if (model == _settings.model)
                item["checked"] = true;
            items ~= item;
            matched = true;
        }
        if (!matched && _availableModels.length > 0)
            addItem("No matching models", "refresh-models");
        if (_availableModels.length > 0)
            addSeparator();
        addItem("Refresh model list", "refresh-models");
        try
        {
            _view.setMenu("model-menu", items);
            _view.setText("model-menu", _settings.model);
        }
        catch (Exception)
        {
        }
        string meta = _availableModels.length == 0
            ? "No model list yet"
            : to!string(_availableModels.length) ~
                (_availableModels.length == 1 ? " model" : " models") ~
                " · " ~ _settings.model;
        if (_modelFilter.length > 0)
            meta ~= " · filter: " ~ _modelFilter;
        safeSetText("model-meta", meta);
    }

    private void filterModels()
    {
        _modelFilter = safeText("model-filter").strip;
        refreshModelMenu();
        setStatus(_modelFilter.length == 0
            ? "Model filter cleared"
            : "Filtering models: " ~ _modelFilter);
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
        foreach (session; _store.sessions)
        {
            const blank = session.messages.length == 0 &&
                session.draft.strip.length == 0 &&
                session.name.strip == "New chat" &&
                !session.pinned && !session.archived;
            if (blank && session.id != _store.activeId)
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
        if (!_clearAllPending)
        {
            _clearAllPending = true;
            setStatus("Run Clear all conversations again to confirm");
            return;
        }
        _clearAllPending = false;
        leaveChat();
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

    private void importSession()
    {
        importSession(_view.pickFile("Import conversation", ""));
    }

    private void importSession(string path)
    {
        if (path.length == 0)
            return;
        try
        {
            const content = readText(path);
            auto messages = parseImported(content, path);
            if (messages.length == 0)
            {
                setStatus("Import found no messages");
                return;
            }
            auto session = makeSession(stripExtension(baseName(path)));
            session.messages = messages;
            session.model = _settings.model;
            session.thinkingOn = _settings.thinkingOn;
            session.thinkingSet = true;
            session.createdAt = Clock.currTime().toString();
            session.updatedAt = session.createdAt;
            leaveChat();
            _store.sessions ~= session;
            _store.activeId = session.id;
            enterChat("Imported " ~ to!string(messages.length) ~ " messages");
        }
        catch (Exception error)
            setStatus("Import failed: " ~ error.msg);
    }

    private LiteMessage[] parseImported(string content, string path)
    {
        LiteMessage[] messages;
        if (extension(path) == ".json")
        {
            try
            {
                const document = parseJSON(content);
                JSONValue[] rows;
                if (document.type == JSONType.array)
                    rows = document.array.dup;
                else if (auto value = "messages" in document.object)
                    if (value.type == JSONType.array)
                        rows = value.array.dup;
                foreach (row; rows)
                {
                    if (row.type != JSONType.object)
                        continue;
                    string role;
                    string text;
                    if (auto value = "role" in row.object)
                        if (value.type == JSONType.string)
                            role = value.str;
                    if (auto value = "content" in row.object)
                        if (value.type == JSONType.string)
                            text = value.str;
                    if (role.length == 0 || text.length == 0)
                        continue;
                    messages ~= makeMessage(role == "user" ? "user" : "assistant",
                        text);
                }
                if (messages.length > 0)
                    return messages;
            }
            catch (Exception)
            {
            }
        }

        string role;
        string body;
        void flush()
        {
            const text = body.strip;
            if (text.length > 0)
                messages ~= makeMessage(role == "user" ? "user" : "assistant",
                    text);
            body = "";
        }
        foreach (line; content.splitLines)
        {
            const header = line.strip;
            if (header == "## You" || header == "You:")
            {
                flush();
                role = "user";
            }
            else if (header == "## Aurora" || header == "## Assistant" ||
                header == "Assistant:")
            {
                flush();
                role = "assistant";
            }
            else
                body ~= line ~ "\n";
        }
        flush();
        if (messages.length > 0)
            return messages;

        foreach (message; parseTranscript(content))
            messages ~= makeMessage(
                message.role == "user" ? "user" : "assistant", message.body);
        return messages;
    }

    private void send()
    {
        if (busy())
            return;
        const prompt = safeText("lite-input").strip;
        if (prompt.length == 0)
            return;
        sendPrompt(prompt);
    }

    private void sendPrompt(string prompt)
    {
        if (_settings.apiKey.length == 0)
        {
            setStatus("Add an API key in Settings");
            return;
        }
        int index = active();
        if (index < 0)
        {
            newSession();
            index = active();
        }
        saveActivePreferences();
        restoreHistory();
        ref session = _store.sessions[cast(size_t) index];
        session.draft = "";
        if (session.name.length == 0 || session.name == "New chat")
            session.name = titleFromPrompt(prompt);
        session.messages ~= makeMessage("user", prompt, "done");
        auto placeholder = makeMessage("assistant", "", "streaming");
        _streamingId = placeholder.id;
        session.messages ~= placeholder;
        touchSession(session);
        _lastFailed = false;
        if (_promptHistory.length == 0 ||
            _promptHistory[$ - 1] != prompt)
            _promptHistory ~= prompt;
        _historyIndex = cast(int) _promptHistory.length;
        persist();
        safeSetText("lite-input", "");
        setStatus("Generating…");
        _session.send(prompt);
        refreshView();
    }

    private void retry()
    {
        if (busy())
            return;
        int index = active();
        if (index < 0)
            return;
        ref session = _store.sessions[cast(size_t) index];
        int lastUser = -1;
        foreach (i, message; session.messages)
            if (message.role == "user")
                lastUser = cast(int) i;
        if (lastUser < 0)
            return;
        const prompt = session.messages[cast(size_t) lastUser].content;
        if (lastUser + 1 < cast(int) session.messages.length)
            session.messages = session.messages[0 .. cast(size_t) lastUser + 1];
        ChatMessage[] history;
        foreach (message; session.messages)
            if (message.role == "user" || message.role == "assistant")
                history ~= ChatMessage(message.role, message.content);
        _session = new ChatSession(_settings);
        _session.restore(history);
        auto placeholder = makeMessage("assistant", "", "streaming");
        _streamingId = placeholder.id;
        session.messages ~= placeholder;
        touchSession(session);
        _lastFailed = false;
        persist();
        setStatus("Retrying…");
        _session.send(prompt, false);
        refreshView();
    }

    private void stop()
    {
        if (!busy())
            return;
        _session.cancel();
        // WinHTTP can still be waiting for a slow sender. Its detached
        // worker no longer owns any part of the active conversation.
        restoreQueue();
        markStreamingStopped();
        _pendingStream = false;
        _approvalText = "";
        _session = new ChatSession(_settings);
        restoreHistory();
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
        session.messages = null;
        session.providerHistory = "";
        session.draft = "";
        session.name = "New chat";
        touchSession(session);
        enterChat("New conversation");
    }

    private void newSession()
    {
        const current = active();
        if (current >= 0)
        {
            ref chat = _store.sessions[cast(size_t) current];
            if (!chat.messages.length && !draftText().length &&
                chat.name.strip == "New chat" && !chat.pinned && !chat.archived)
            {
                setStatus("Already on a new conversation");
                return;
            }
        }
        leaveChat();
        auto session = makeSession();
        _store.sessions ~= session;
        _store.activeId = session.id;
        enterChat("New conversation");
    }

    private void selectSession(string id)
    {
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
        _store.sessions = _store.sessions[0 .. cast(size_t) index] ~
            _store.sessions[cast(size_t) index + 1 .. $];
        if (_store.sessions.length == 0)
            _store.sessions ~= makeSession();
        _store.activeId = _store.sessions[0].id;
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
            after.messages = before.messages;
            after.providerHistory = before.providerHistory;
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
        int index = active();
        if (index < 0)
            return;
        try
        {
            const directory = buildPath(dirName(sessionsPathForExport()), "exports");
            if (!exists(directory))
                mkdirRecurse(directory);
            const path = buildPath(directory,
                "session-" ~ _store.sessions[cast(size_t) index].id ~ ".md");
            string[] parts;
            foreach (message; _store.sessions[cast(size_t) index].messages)
            {
                const role = message.role == "user" ? "You" : "Aurora";
                parts ~= "## " ~ role;
                if (message.content.length > 0)
                    parts ~= message.content;
                if (message.error.length > 0)
                    parts ~= "> Error: " ~ message.error;
            }
            write(path, parts.join("\n\n") ~ "\n");
            setStatus("Exported " ~ path);
        }
        catch (Exception error)
            setStatus("Export failed: " ~ error.msg);
    }

    private static string sessionsPathForExport()
    {
        return buildPath(dirName(loadSettingsPath()), "sessions.json");
    }

    private static string loadSettingsPath()
    {
        // Keep the export directory beside the settings and sessions files.
        import opencodelite.settings : defaultSettingsPath;
        return defaultSettingsPath();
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
        const now = MonoTime.currTime;
        if (_savePending && now >= _retrySave) persist();
        checkDraft(now);
        bool flush, finished, continueQueue;
        foreach (event; _session.drain())
        {
            switch (event.kind)
            {
                case SessionEventKind.delta:
                    if (auto message = messageById(_streamingId))
                    {
                        message.content ~= event.text;
                        _pendingStream = true;
                    }
                    break;
                case SessionEventKind.reasoning:
                    if (auto message = messageById(_streamingId))
                    {
                        message.reasoning ~= event.text;
                        _pendingStream = true;
                    }
                    break;
                case SessionEventKind.tool:
                    _toolActivity = "Tool result added";
                    flush = true;
                    if (auto message = messageById(_streamingId))
                    {
                        message.reasoning ~= event.text;
                        message.content ~= event.text;
                        _pendingStream = true;
                    }
                    break;
                case SessionEventKind.approval:
                    _approvalText = event.text;
                    setStatus("Approval required");
                    flush = true;
                    break;
                case SessionEventKind.done:
                    if (auto message = messageById(_streamingId))
                    {
                        message.status = event.text == "Stopped"
                            ? "stopped" : "done";
                        message.error = "";
                    }
                    saveProviderHistory();
                    _streamingId = "";
                    _toolActivity = "";
                    _lastFailed = false;
                    _approvalText = "";
                    continueQueue = event.text == "Complete" && _settings.apiKey.length;
                    finished = true;
                    setStatus(event.text);
                    _pendingStream = true;
                    break;
                case SessionEventKind.failed:
                    if (auto message = messageById(_streamingId))
                    {
                        message.status = "failed";
                        message.error = event.text;
                    }
                    _streamingId = "";
                    _toolActivity = "";
                    _lastFailed = true;
                    _approvalText = "";
                    finished = true;
                    setStatus("Request failed");
                    _pendingStream = true;
                    break;
                default:
                    break;
            }
        }
        if (finished && !continueQueue) restoreQueue();
        if (_pendingStream && (flush || finished || now >= _nextFlush))
        {
            const index = active();
            if (index >= 0)
            {
                touchSession(_store.sessions[cast(size_t) index]);
                persist();
            }
            _pendingStream = false;
            _nextFlush = now + 100.msecs;
        }
        if (flush || finished) refreshView();
        if (continueQueue && _queuedPrompt.length)
        {
            const queued = _queuedPrompt;
            const input = safeText("lite-input");
            _queuedPrompt = "";
            sendPrompt(queued);
            if (input.length) safeSetText("lite-input", input);
        }
    }

    /// Reapply controller-owned values after a scene reload or controller
    /// attach. This method must remain safe to call before the first action.
    void refreshView()
    {
        safeSetVisible("menu-bar", false);
        safeSetVisible("status-kind", false);
        safeSetVisible("search-results", _store.search.length > 0);
        int index = active();
        const hasSession = index >= 0;
        string title = "New chat";
        string meta = "No conversation yet";
        int count;
        if (hasSession)
        {
            auto session = _store.sessions[cast(size_t) index];
            title = sessionTitle(session);
            count = cast(int) session.messages.length;
            meta = to!string(count) ~ (count == 1 ? " message" : " messages") ~
                "  ·  " ~ _settings.model;
            const totalTokens = _session.totalTokens();
            if (totalTokens > 0)
                meta ~= "  ·  " ~ to!string(totalTokens) ~ " tokens";
        }
        safeSetText("session-title", title);
        safeSetText("session-meta", meta);
        safeSetVisible("session-header", hasSession && count > 0);
        safeSetVisible("session-meta", hasSession && count > 0);
        safeSetText("app-status", _status);
        safeSetText("lite-send", busy() ? "Stop" : "Send");
        safeSetEnabled("lite-send", true);
        safeSetEnabled("retry", _lastFailed || hasSession);
        safeSetText("composer-hint", _queuedPrompt.length > 0
            ? "Queued: " ~ _queuedPrompt ~ " · Clear queue to cancel"
            : "Enter sends · Shift+Enter adds a line");
        safeSetVisible("composer-retry", _lastFailed);
        safeSetEnabled("composer-retry", _lastFailed && !busy());
        safeSetText("tool-activity", _toolActivity);
        safeSetVisible("tool-activity", _toolActivity.length > 0);
        safeSetHeight("session-header", _toolActivity.length ? 86 : 62);
        safeSetText("thinking-toggle",
            "Thinking: " ~ (_settings.thinkingOn ? "On" : "Off"));
        safeSetActive("thinking-toggle", _settings.thinkingOn);
        safeSetText("tools-toggle",
            "Tools: " ~ (_settings.toolsOn ? "On" : "Off"));
        safeSetActive("tools-toggle", _settings.toolsOn);
        safeSetText("write-toggle",
            "Writes: " ~ (_settings.allowWrites ? "On" : "Off"));
        safeSetActive("write-toggle", _settings.allowWrites);
        safeSetVisible("write-toggle", _settings.toolsOn);
        safeSetEnabled("write-toggle", _settings.toolsOn && !_settings.planOn);
        safeSetText("commands-toggle",
            "Commands: " ~ (_settings.commandsOn ? "On" : "Off"));
        safeSetActive("commands-toggle", _settings.commandsOn);
        safeSetVisible("commands-toggle", _settings.toolsOn);
        safeSetEnabled("commands-toggle",
            _settings.toolsOn && !_settings.planOn);
        safeSetText("plan-toggle",
            "Plan: " ~ (_settings.planOn ? "On" : "Off"));
        safeSetActive("plan-toggle", _settings.planOn);
        safeSetText("queue",
            "Queue" ~ (_queuedPrompt.length > 0 ? " (1)" : ""));
        safeSetEnabled("queue", busy());
        safeSetVisible("queue", busy());
        safeSetEnabled("queue-clear", _queuedPrompt.length > 0);
        safeSetVisible("queue-clear", _queuedPrompt.length > 0);
        safeSetText("approval-text", _approvalText.length > 0
            ? _approvalText : "No write awaiting approval");
        safeSetEnabled("approve-write", _approvalText.length > 0);
        safeSetEnabled("deny-write", _approvalText.length > 0);
        safeSetVisible("approval-row", _approvalText.length > 0);
        safeSetHeight("composer-area", _approvalText.length ? 234 : 198);
        safeSetEnabled("connection-test",
            _settings.apiKey.length > 0 && _modelsJob is null);
        safeSetText("connection-details",
            _connectionDetails ? "Hide details" : "Details");
        safeSetVisible("model-filter-label", _connectionDetails);
        safeSetVisible("model-filter", _connectionDetails);
        safeSetVisible("model-meta", _connectionDetails);
        safeSetVisible("connection-test", _connectionDetails);
        safeSetVisible("connection-latency", _connectionDetails);
        const workspace = _settings.workspace.strip;
        safeSetText("workspace-label", workspace.length == 0
            ? "No workspace"
            : exists(workspace) ? baseName(workspace) : "Workspace missing");
        safeSetVisible("workspace-actions", workspace.length > 0 &&
            exists(workspace));
        safeSetVisible("tools-hint", workspace.length > 0);
        safeSetText("tools-hint", !_settings.toolsOn
            ? "Tools off — enable for workspace files"
            : _settings.planOn
                ? "Plan mode — read-only planning"
                : workspace.length == 0
                    ? "Tools on — choose a workspace"
                    : "Tools on — workspace ready");
        safeSetText("workspace-action", workspace.length == 0
            ? "Set workspace" : "Change workspace");
        safeSetText("session-count",
            to!string(_store.sessions.length) ~
            (_store.sessions.length == 1 ? " conversation" : " conversations"));
        const provider = isOpenCodeBaseUrl(_settings.baseUrl) ? "OpenCode" :
            isOpenAiBaseUrl(_settings.baseUrl) ? "OpenAI" : "Custom provider";
        const connected = _settings.apiKey.length > 0;
        safeSetVisible("connection-hint", !connected);
        int cardHeight = 104;
        if (!connected) cardHeight += 24;
        if (workspace.length > 0) cardHeight += 24;
        if (workspace.length > 0 && exists(workspace)) cardHeight += 34;
        safeSetHeight("connection-card", _connectionDetails ? 320 : cardHeight);
        safeSetText("connection-title",
            connected ? (_verified ? provider ~ " connected" : provider) : "Connect a provider");
        safeSetText("connection-hint", connected
            ? "Key set"
            : "Add an API key to start.");
        safeSetText("footer-model", "");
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
        safeSetVisible("search-clear",
            safeText("lite-search").strip.length > 0 ||
            _store.search.length > 0);
        refreshModelMenu();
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
