module request_reminder_contracts;

import auroraopencode.core : ChatSession, ChatMessage, ChatRequestMessage;
import auroraopencode.hostreminder : registerAuroraHostReminderProfile;
import auroraopencode.requestpolicy : RequestPolicy, prepareAgentRequest;
import auroraopencode.taskpolicy : taskWorkspace;
import auroraopencode.requestreminder : RequestReminderProfile, RequestReminderView,
    activeRequestReminders, appendRequestReminders, clearRequestReminderProfiles,
    formatRequestReminderText, registerRequestReminderProfile,
    inspectRequestReminders, requestReminderErrors, requestReminderMessages,
    requestReminderProfiles, saveRequestReminderDefinition,
    unregisterRequestReminderProfile;
import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
import std.functional : toDelegate;
import std.path : buildPath;
import std.string : indexOf;
import std.stdio : writeln;
import std.uuid : randomUUID;

private void require(bool condition, string message)
{
    if (!condition)
        throw new Exception(message);
}

private RequestReminderView findReminderView(RequestReminderView[] views, string id)
{
    foreach (view; views)
        if (view.definition.id == id)
            return view;
    throw new Exception("reminder view not found: " ~ id);
}

private bool alwaysActive(const ref ChatSession session, string workspace)
{
    return true;
}

private bool demoWorkspaceActive(const ref ChatSession session, string workspace)
{
    return workspace == "C:/demo";
}

private string firstText(const ref ChatSession session, string workspace)
{
    return "Inspect the complete workflow before stopping.";
}

private string secondText(const ref ChatSession session, string workspace)
{
    return "Second profile reminder.";
}

private string emptyText(const ref ChatSession session, string workspace)
{
    return "   ";
}

private bool containsReminder(const(ChatRequestMessage)[] messages, string id)
{
    const needle = "[Request reminder: " ~ id ~ "]";
    foreach (message; messages)
        if (message.role == "system" && message.content.indexOf(needle) >= 0)
            return true;
    return false;
}

int main()
{
    clearRequestReminderProfiles();

    RequestReminderProfile profile;
    profile.id = "alpha";
    profile.label = "Alpha";
    profile.order = 20;
    profile.active = toDelegate(&alwaysActive);
    profile.render = toDelegate(&firstText);
    registerRequestReminderProfile(profile);
    profile.id = "beta";
    profile.label = "Beta";
    profile.order = 10;
    profile.active = toDelegate(&alwaysActive);
    profile.render = toDelegate(&secondText);
    registerRequestReminderProfile(profile);
    profile.id = "inactive";
    profile.order = 15;
    profile.active = toDelegate(&demoWorkspaceActive);
    profile.render = toDelegate(&firstText);
    registerRequestReminderProfile(profile);
    profile.id = "empty";
    profile.order = 30;
    profile.active = toDelegate(&alwaysActive);
    profile.render = toDelegate(&emptyText);
    registerRequestReminderProfile(profile);

    auto profiles = requestReminderProfiles();
    require(profiles.length == 4 && profiles[0].id == "beta" &&
        profiles[1].id == "inactive" && profiles[2].id == "alpha",
        "request reminder profiles must be ordered deterministically");

    ChatSession session;
    session.contract.workspace = "C:/demo";
    auto reminders = activeRequestReminders(session, "C:/demo");
    require(reminders.length == 3 &&
        reminders[0].id == "beta" && reminders[1].id == "inactive" &&
        reminders[2].id == "alpha",
        "active request reminders must respect profile order and active predicates");
    require(formatRequestReminderText(reminders[0]).indexOf(
        "[Request reminder: beta]") == 0,
        "reminder messages must carry a stable profile header");

    auto messages = requestReminderMessages(session, "C:/other");
    require(messages.length == 2 && messages[0].role == "system" &&
        messages[0].content.indexOf("Second profile reminder.") >= 0,
        "request reminder messages must be role system and exclude inactive/empty profiles");
    ChatRequestMessage[] appended;
    require(appendRequestReminders(appended, session, "C:/demo") == 3 &&
        appended.length == 3,
        "appendRequestReminders did not append the active reminders");

    // Re-registering same id replaces it without duplicating the profile.
    profile.id = "alpha";
    profile.order = 20;
    profile.active = toDelegate(&alwaysActive);
    profile.render = toDelegate(&secondText);
    registerRequestReminderProfile(profile);
    require(requestReminderProfiles().length == 4,
        "registering an existing profile id duplicated it");
    require(activeRequestReminders(session, "C:/other")[1].text == "Second profile reminder.",
        "replacement profile text did not take effect");
    unregisterRequestReminderProfile("empty");
    require(requestReminderProfiles().length == 3,
        "unregisterRequestReminderProfile did not remove the profile");

    // Integration: the generic hook must appear in the actual assembled
    // request, follow the workspace predicate, and never mutate saved history.
    clearRequestReminderProfiles();
    profile.id = "scoped";
    profile.label = "Scoped";
    profile.order = 1;
    profile.active = toDelegate(&demoWorkspaceActive);
    profile.render = toDelegate(&firstText);
    registerRequestReminderProfile(profile);
    ChatSession requestSession;
    requestSession.contract.workspace = "C:/demo";
    RequestPolicy policy;
    policy.baseSystemPrompt = "base prompt";
    policy.toolsEnabled = false;
    policy.contextLimit = 0;
    // Reminders are opt-in: a default policy must not attach them.
    require(!containsReminder(prepareAgentRequest(requestSession, policy).messages,
        "scoped"), "request reminders were attached while disabled by default");
    policy.requestReminders = true;
    auto prepared = prepareAgentRequest(requestSession, policy);
    require(containsReminder(prepared.messages, "scoped"),
        "prepareAgentRequest did not append the active generic reminder");
    require(requestSession.messages.length == 0,
        "request reminders leaked into saved conversation history");
    auto preparedAgain = prepareAgentRequest(requestSession, policy);
    require(containsReminder(preparedAgain.messages, "scoped"),
        "request reminder was not attached to a later request");
    require(requestSession.messages.length == 0,
        "repeated request assembly mutated saved conversation history");

    requestSession.contract.workspace = "C:/other";
    auto preparedInactive = prepareAgentRequest(requestSession, policy);
    require(!containsReminder(preparedInactive.messages, "scoped"),
        "inactive profile was appended to an unrelated request");

    // Aurora Host is a profile on the same generic mechanism.
    clearRequestReminderProfiles();
    registerAuroraHostReminderProfile();
    ChatSession hostSession;
    hostSession.contract.workspace = "C:/repo/aurora/aurora-host-core";
    auto hostReminders = activeRequestReminders(hostSession,
        hostSession.contract.workspace);
    require(hostReminders.length == 1 && hostReminders[0].id == "aurora-host" &&
        hostReminders[0].text.indexOf("Aurora Host itself") >= 0,
        "Aurora Host profile did not activate for an Aurora Host workspace");

    ChatSession promptSession;
    ChatMessage userMessage;
    userMessage.id = "request-aurora-host";
    userMessage.role = "user";
    userMessage.content = "Fix the live reload behavior in Aurora Host itself.";
    promptSession.messages ~= userMessage;
    promptSession.activeLeafId = userMessage.id;
    require(activeRequestReminders(promptSession, "").length == 1,
        "Aurora Host profile did not activate from the user's request subject");

    ChatSession unrelated;
    userMessage.id = "request-other";
    userMessage.content = "Rename a variable in the local parser.";
    unrelated.messages ~= userMessage;
    unrelated.activeLeafId = userMessage.id;
    require(activeRequestReminders(unrelated, "C:/repo/other").length == 0,
        "Aurora Host profile leaked into an unrelated request");

    // Quick Windows GUI requests should point at the sibling aurora project's
    // Aurora Host, and an aurora-gui workspace activates the same reminder.
    ChatSession guiSession;
    ChatMessage guiMessage;
    guiMessage.id = "request-quick-gui";
    guiMessage.role = "user";
    guiMessage.content = "Make a quick GUI for Windows to rename files in bulk.";
    guiSession.messages ~= guiMessage;
    guiSession.activeLeafId = guiMessage.id;
    auto guiReminders = activeRequestReminders(guiSession, "C:/repo/other");
    require(guiReminders.length == 1 &&
        guiReminders[0].id == "aurora-host-quick-gui",
        "quick GUI reminder did not activate for a quick Windows GUI request");
    require(guiReminders[0].text.indexOf("Aurora Host") >= 0 &&
        guiReminders[0].text.indexOf("aurora-gui") >= 0 &&
        guiReminders[0].text.indexOf("quick GUIs for Windows") >= 0,
        "quick GUI reminder does not name Aurora Host and the sibling aurora project");

    ChatSession guiWorkspaceSession;
    guiWorkspaceSession.contract.workspace = "C:/repo/aurora-gui/aurora";
    auto guiWorkspaceReminders = activeRequestReminders(guiWorkspaceSession,
        guiWorkspaceSession.contract.workspace);
    require(guiWorkspaceReminders.length == 1 &&
        guiWorkspaceReminders[0].id == "aurora-host-quick-gui",
        "quick GUI reminder did not activate in an aurora-gui workspace");

    // A fresh conversation's opening request must resolve its project
    // workspace before request preparation, as the UI and actor paths do.
    // Otherwise a workspace-scoped reminder only arrives after the first tool
    // batch and the opening request is left without it.
    ChatSession freshWorkspaceSession;
    ChatMessage freshWorkspaceMessage;
    freshWorkspaceMessage.id = "fresh-workspace-request";
    freshWorkspaceMessage.role = "user";
    freshWorkspaceMessage.content = "Describe the repository layout.";
    freshWorkspaceSession.messages ~= freshWorkspaceMessage;
    freshWorkspaceSession.activeLeafId = freshWorkspaceMessage.id;
    RequestPolicy freshPolicy;
    freshPolicy.baseSystemPrompt = "base prompt";
    freshPolicy.toolsEnabled = false;
    freshPolicy.requestReminders = true;
    require(!containsReminder(prepareAgentRequest(freshWorkspaceSession,
        freshPolicy).messages, "aurora-host-quick-gui"),
        "workspace reminder activated without a workspace");
    freshWorkspaceSession.contract.workspace = taskWorkspace(
        freshWorkspaceSession, "C:/repo/aurora-gui/aurora");
    require(containsReminder(prepareAgentRequest(freshWorkspaceSession,
        freshPolicy).messages, "aurora-host-quick-gui"),
        "workspace reminder was missing from a fresh conversation's opening request");

    // A request about making GUI programs should carry the explicit reminder
    // that Aurora Host can be used for making GUI programs.
    ChatSession guiProgramSession;
    ChatMessage guiProgramMessage;
    guiProgramMessage.id = "request-gui-program";
    guiProgramMessage.role = "user";
    guiProgramMessage.content = "I need to make GUI programs for Windows that rename files in bulk.";
    guiProgramSession.messages ~= guiProgramMessage;
    guiProgramSession.activeLeafId = guiProgramMessage.id;
    auto guiProgramReminders = activeRequestReminders(guiProgramSession, "C:/repo/other");
    require(guiProgramReminders.length == 1 &&
        guiProgramReminders[0].id == "aurora-host-gui-programs",
        "GUI program reminder did not activate for a GUI programs request");
    require(guiProgramReminders[0].text.indexOf(
        "Aurora Host can be used for making GUI programs") >= 0,
        "GUI program reminder does not explicitly state that Aurora Host can be used for making GUI programs");
    auto guiProgramViews = inspectRequestReminders(guiProgramSession, "C:/repo/other");
    auto guiProgramView = findReminderView(guiProgramViews, "aurora-host-gui-programs");
    require(guiProgramView.source == "built-in" && guiProgramView.active,
        "GUI program reminder is not reported as an active built-in reminder");

    // Asking how reminders are created, edited, or managed should surface the
    // built-in guide with storage locations, JSON fields, and UI entry points.
    ChatSession reminderGuideSession;
    ChatMessage reminderGuideMessage;
    reminderGuideMessage.id = "request-reminder-guide";
    reminderGuideMessage.role = "user";
    reminderGuideMessage.content = "How do I create, edit, and manage reminders?";
    reminderGuideSession.messages ~= reminderGuideMessage;
    reminderGuideSession.activeLeafId = reminderGuideMessage.id;
    auto reminderGuideReminders = activeRequestReminders(reminderGuideSession,
        "C:/repo/other");
    require(reminderGuideReminders.length == 1 &&
        reminderGuideReminders[0].id == "request-reminder-howto",
        "reminder guide did not activate for a reminder management request");
    auto reminderGuideText = reminderGuideReminders[0].text;
    require(reminderGuideText.indexOf("assets/reminders") >= 0 &&
        reminderGuideText.indexOf(".aurora") >= 0 &&
        reminderGuideText.indexOf("hostreminder.d") >= 0 &&
        reminderGuideText.indexOf("registerRequestReminderDefinition") >= 0 &&
        reminderGuideText.indexOf("Reminders") >= 0 &&
        reminderGuideText.indexOf("Request reminders") >= 0 &&
        reminderGuideText.indexOf("APPDATA") >= 0,
        "reminder guide does not explain where and how reminders are created, edited, and managed");
    auto reminderGuideViews = inspectRequestReminders(reminderGuideSession,
        "C:/repo/other");
    auto reminderGuideView = findReminderView(reminderGuideViews,
        "request-reminder-howto");
    require(reminderGuideView.source == "built-in" && reminderGuideView.active,
        "reminder guide is not reported as an active built-in reminder");

    // Editable project-local definitions load live, can be changed between
    // requests, isolate malformed files, and can override a built-in profile.
    const root = buildPath(tempDir(), "aurora-reminders-" ~ randomUUID().toString());
    void cleanup()
    {
        try { rmdirRecurse(root); }
        catch (Exception) {}
    }
    scope (exit) cleanup();
    const workspace = buildPath(root, "workspace");
    const definitions = buildPath(workspace, ".aurora", "reminders");
    mkdirRecurse(definitions);
    write(buildPath(definitions, "project-rule.json"),
        `{
          "id": "project-rule",
          "title": "Project Rule",
          "order": 5,
          "match": {"keywords": ["special project"]},
          "text": "Project-file reminder text."
        }`);
    write(buildPath(definitions, "broken.json"), `{"id":`);
    ChatSession fileSession;
    ChatMessage fileMessage;
    fileMessage.id = "file-request";
    fileMessage.role = "user";
    fileMessage.content = "Work on the special project today.";
    fileSession.messages ~= fileMessage;
    fileSession.activeLeafId = fileMessage.id;
    auto fileReminders = activeRequestReminders(fileSession, workspace);
    require(fileReminders.length == 1 && fileReminders[0].id == "project-rule" &&
        fileReminders[0].text == "Project-file reminder text.",
        "project-local reminder definition did not load and activate from JSON");
    require(requestReminderErrors.length == 1 &&
        requestReminderErrors[0].indexOf("broken.json") >= 0,
        "malformed reminder definition was not isolated and reported");

    // Keyword matching must not require the exact literal phrase. Punctuation,
    // separators, word order, and ordinary wording variants still activate
    // the reminder.
    write(buildPath(definitions, "variants.json"),
        `{
          "id": "variants",
          "order": 6,
          "match": {"keywords": ["change log", "quick gui"]},
          "text": "Variant wording activated this reminder."
        }`);
    ChatSession hyphenSession;
    ChatMessage hyphenMessage;
    hyphenMessage.id = "hyphen-request";
    hyphenMessage.role = "user";
    hyphenMessage.content = "Please update the change-log.";
    hyphenSession.messages ~= hyphenMessage;
    hyphenSession.activeLeafId = hyphenMessage.id;
    auto hyphenReminders = activeRequestReminders(hyphenSession, workspace);
    require(hyphenReminders.length == 1 && hyphenReminders[0].id == "variants",
        "a punctuated keyword variant (change-log vs change log) did not activate the reminder");
    ChatMessage orderMessage;
    orderMessage.id = "order-request";
    orderMessage.role = "user";
    orderMessage.content = "The GUI is quick to open.";
    ChatSession orderSession;
    orderSession.messages ~= hyphenMessage;
    orderSession.messages ~= orderMessage;
    orderSession.activeLeafId = orderMessage.id;
    auto orderReminders = activeRequestReminders(orderSession, workspace);
    bool orderMatched;
    foreach (reminder; orderReminders)
        if (reminder.id == "variants")
            orderMatched = true;
    require(orderMatched,
        "a reordered keyword phrase (quick gui vs GUI ... quick) did not activate the reminder");

    // Natural "remind me"/"remember" wording reaches the reminder guide even
    // when the literal word "reminder" never appears.
    ChatSession remindSession;
    ChatMessage remindMessage;
    remindMessage.id = "remind-request";
    remindMessage.role = "user";
    remindMessage.content = "Please remind me to run the tests.";
    remindSession.messages ~= remindMessage;
    remindSession.activeLeafId = remindMessage.id;
    auto remindReminders = activeRequestReminders(remindSession, "C:/repo/other");
    require(remindReminders.length == 1 &&
        remindReminders[0].id == "request-reminder-howto",
        "natural remind-me wording did not activate the reminder guide");
    ChatMessage rememberMessage;
    rememberMessage.id = "remember-request";
    rememberMessage.role = "user";
    rememberMessage.content = "Remember that this project keeps notes in docs.";
    ChatSession rememberSession;
    rememberSession.messages ~= rememberMessage;
    rememberSession.activeLeafId = rememberMessage.id;
    auto rememberReminders = activeRequestReminders(rememberSession, "C:/repo/other");
    require(rememberReminders.length == 1 &&
        rememberReminders[0].id == "request-reminder-howto",
        "natural remember wording did not activate the reminder guide");

    // Aurora Host's depth reminder still applies when the user names the host
    // runtime directly instead of spelling out "Aurora Host".
    ChatSession runtimeSession;
    ChatMessage runtimeMessage;
    runtimeMessage.id = "runtime-request";
    runtimeMessage.role = "user";
    runtimeMessage.content = "Fix the live reload behavior in the host runtime.";
    runtimeSession.messages ~= runtimeMessage;
    runtimeSession.activeLeafId = runtimeMessage.id;
    auto runtimeReminders = activeRequestReminders(runtimeSession, "C:/repo/other");
    require(runtimeReminders.length == 1 &&
        runtimeReminders[0].id == "aurora-host",
        "host-runtime wording did not activate the Aurora Host reminder");

    write(buildPath(definitions, "disabled.json"),
        `{
          "id": "disabled-rule",
          "order": 1,
          "enabled": false,
          "match": {"keywords": ["special project"]},
          "text": "This disabled rule must not appear."
        }`);
    write(buildPath(definitions, "project-rule.json"),
        `{
          "id": "project-rule",
          "order": 5,
          "match": {"keywords": ["special project"]},
          "text": "Edited project reminder text."
        }`);
    auto editedReminders = activeRequestReminders(fileSession, workspace);
    require(editedReminders.length == 1 &&
        editedReminders[0].text == "Edited project reminder text.",
        "editing a reminder definition did not take effect on the next request");

    write(buildPath(definitions, "aurora-host.json"),
        `{
          "id": "aurora-host",
          "title": "Project Aurora Host",
          "order": 100,
          "match": {"keywords": ["aurora host"]},
          "text": "Project-specific Aurora Host reminder."
        }`);
    ChatSession overrideSession;
    ChatMessage overrideMessage;
    overrideMessage.id = "override-request";
    overrideMessage.role = "user";
    overrideMessage.content = "Deepen Aurora Host itself.";
    overrideSession.messages ~= overrideMessage;
    overrideSession.activeLeafId = overrideMessage.id;
    auto overrideReminders = activeRequestReminders(overrideSession, workspace);
    require(overrideReminders.length == 1 &&
        overrideReminders[0].id == "aurora-host" &&
        overrideReminders[0].text == "Project-specific Aurora Host reminder.",
        "project-local definition did not override built-in Aurora Host profile");

    // The UI-facing inspection exposes effective source/file/active state, and
    // saving a toggled definition changes both the file and the next tracked state.
    auto inspected = inspectRequestReminders(overrideSession, workspace);
    auto hostView = findReminderView(inspected, "aurora-host");
    require(hostView.source == "project" && hostView.active &&
        hostView.filePath == buildPath(definitions, "aurora-host.json"),
        "inspectRequestReminders did not report effective project source/file/active state");
    auto toggled = hostView.definition;
    toggled.enabled = false;
    saveRequestReminderDefinition(hostView.filePath, toggled);
    auto afterToggle = inspectRequestReminders(overrideSession, workspace);
    auto toggledView = findReminderView(afterToggle, "aurora-host");
    require(toggledView.definition.enabled == false && toggledView.active == false,
        "saved disabled reminder definition did not update tracked state");
    toggled.enabled = true;
    toggled.text = "Edited from the UI contract.";
    saveRequestReminderDefinition(hostView.filePath, toggled);
    auto afterEdit = inspectRequestReminders(overrideSession, workspace);
    auto editedView = findReminderView(afterEdit, "aurora-host");
    require(editedView.active &&
        editedView.definition.text == "Edited from the UI contract.",
        "saved edited reminder text did not update tracked state");

    clearRequestReminderProfiles();
    writeln("PASS request reminders: generic registry, per-request injection, history isolation, editable definitions, project override, Aurora Host profile");
    return 0;
}