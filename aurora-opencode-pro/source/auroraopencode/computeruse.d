module auroraopencode.computeruse;

// ===========================================================================
// EXPERIMENTAL: computer use - drive the local desktop from the model.
//
// Highly experimental and OPT-IN: OFF by default. Set AURORA_COMPUTER_USE to
// 1/on/true/yes/enabled/y to expose the `computer` tool; anything unset or in
// the disable list keeps it hidden from both the toolset and the prompt.
//
// Design: a two-level agent. The "computer loop" takes one tiny action at a time
// - screen, click, double_click, type, key, scroll, wait_for_change - with
// no/low model reasoning so each step is immediate. `action: "subagent"` runs
// that loop itself over a STREAMED provider reply: every round attaches the
// current frame, the model answers with one short sentence about that frame and
// exactly one action, and the loop shows the sentence the moment it decodes,
// then runs the action as soon as the message closes. Sentence cutting, the
// action-readiness rule, the discipline prompt and pace accounting live in
// sentenceloop.d; the SSE decode is the chat transport's own
// ProviderStreamDecoder, so the loop reads provider output like the transcript.
// Only when the model is genuinely stuck ("which installer option?", "why did
// this fail?") should it escalate to normal planning; that steering lives in
// systemprompt.d.
//
// The entire feature lives in this file plus deliberately tiny, greppable hooks
// elsewhere (all tagged `experimental: computer use`):
//   * source/auroraopencode/tools.d        - import, toolset registration, dispatch
//   * source/auroraopencode/systemprompt.d - one steering sentence
//   * source/auroraopencode/appui.d        - UI titles/subtitle, one settings switch
//   * source/auroraopencode/sentenceloop.d - sentence discipline, pace, shared switch
//   * tests/test_computeruse_nested.py     - scripted SSE end-to-end loop coverage
// To drop the feature: delete this file and delete the tagged hooks. Nothing
// else references it.
//
// Windows: GDI screen capture + SendInput for input. Other platforms report a
// clear "not supported" result instead of failing silently.
// ===========================================================================

import auroraopencode.core : ChatImageAttachment, OpenCodeToolCall, OpenCodeToolDef,
    providerSessionHeader;
import auroraopencode.screenshotimage : encodeScreenshotJpeg, inlineImageMaxEdge;
import aurora.platform.gdi : ScreenCapture;
import auroraopencode.computerprogress : DesktopClickProgress, DesktopDragProgress,
    observeDesktop, desktopVisiblyChanged, cropDesktop;
import auroraopencode.requestintent : diagnosticFollowUpRequest;
import auroraopencode.attachments : attachmentImageForData;
// experimental: streaming sentence loop - sentence cutting, action readiness and
// the loop's sentence discipline live in sentenceloop.d; the SSE decoder is the
// same one the chat transport uses, so the loop reads provider output exactly
// like the transcript does.
import auroraopencode.sentenceloop : SentencePace, actionArgumentsReady,
    experimentalSentenceLoopEnabled, millisecondsText, sentenceLoopPrompt,
    sentencePaceText, takeSentences;
import auroraopencode.events : OpenCodeEvent, OpenCodeEventKind;
import auroraopencode.providerstream : ProviderStreamDecoder;
import std.algorithm : canFind, min;
import std.array : appender;
import std.conv : to;
import std.json : JSONType, JSONValue, parseJSON, toJSON;
import std.file : exists, readText;
import std.process : environment;
import std.path : baseName, stripExtension;
import std.string : indexOf, lastIndexOf, split, startsWith, strip, toLower;
import core.stdc.string : memset;
import std.base64 : Base64;
import std.utf : toUTF16z;
import core.thread : Thread;
import auroraopencode.uipriority : demoteBackgroundThread;
import core.time : msecs, MonoTime;
import core.sync.mutex : Mutex;

/// Env switch. Off by default: the feature is opt-in. Only these values enable
/// it, so an unset variable (the common case) leaves computer use disabled.
private enum enableValues = ["1", "on", "true", "yes", "y", "enabled",
    "enable"];

/// Whether the experimental computer-use tool is active. Read on every call so
/// tests (and a relaunch with a different environment) see the current value.
public bool experimentalComputerUseEnabled()
{
    if (computerUseEnabledBySetting) return true;
    const raw = strip(toLower(environment.get("AURORA_COMPUTER_USE", "")));
    if (raw.length == 0) return false;
    return enableValues.canFind(raw);
}

/// Set by the host app from the persisted Settings checkbox. `__gshared` is
/// required: the app writes it on the UI thread while tool workers read it.
public __gshared bool computerUseEnabledBySetting = false;
private __gshared bool screenCaptureEnabledBySetting;

/// Independent opt-in: reading pixels never grants desktop input. Legacy
/// computer-use opt-in continues to include capture.
public bool experimentalScreenCaptureEnabled()
{ return screenCaptureEnabledBySetting || experimentalComputerUseEnabled(); }
public void setScreenCaptureSetting(bool value)
{ screenCaptureEnabledBySetting = value; }

/// Apply the Settings choice. Called on load and whenever the checkbox changes,
/// so the next toolset/prompt build reflects the new value.
public void setComputerUseSetting(bool value)
{
    computerUseEnabledBySetting = value;
    version (Windows)
    {
        // Keep the ghost-cursor overlay in step with the master switch: it only
        // makes sense while computer use itself is enabled.
        if (value && computerUseVirtualPointerBySetting) startVirtualOverlay();
        else if (!value) stopVirtualOverlay();
    }
}

/// Experimental ghost mouse mode: the agent draws its own cursor and delivers
/// input with posted window messages instead of moving the single system
/// pointer / stealing focus, so a person keeps using mouse and keyboard.
/// Off by default: native mouse and keyboard control is the primary mode.
public __gshared bool computerUseVirtualPointerBySetting = false;

public bool computerUseGhostModeEnabled()
{
    return computerUseVirtualPointerBySetting;
}

/// Backward-compatible name for callers that predate the ghost-mode label.
public bool computerUseVirtualPointerEnabled()
{
    return computerUseGhostModeEnabled();
}

/// Apply the ghost-mouse choice and (on Windows) start or stop the cursor
/// overlay. Called on load and whenever the checkbox changes.
public void setComputerUseGhostMode(bool value)
{
    computerUseVirtualPointerBySetting = value;
    version (Windows)
    {
        if (value && computerUseEnabledBySetting) startVirtualOverlay();
        else if (!value) stopVirtualOverlay();
    }
}

/// Backward-compatible setter used by existing callers and tests.
public void setComputerUseVirtualPointer(bool value)
{
    setComputerUseGhostMode(value);
}

/// Set how long (ms) the ghost cursor may sit idle before it hides itself, so
/// the experimental virtual pointer never lingers forever once the agent stops.
/// 0 disables the auto-hide. Default 10000.
public void setComputerUseVirtualPointerIdleHide(int milliseconds)
{
    version (Windows) overlayIdleHideMs = milliseconds < 0 ? 0 : milliseconds;
}

// ---------------------------------------------------------------------------
// Kill switch. A global hotkey the human can press to stop the agent at once,
// even while a fullscreen game owns the keyboard. The hotkey thread sets a flag
// the tool worker polls between every step; nothing the agent does can ignore
// it. `__gshared` because the two run on different threads.
// ---------------------------------------------------------------------------

/// Human-facing chord that stops the agent. The label is what the model and the
/// UI show; the actual VK/modifiers live in the Windows section below.
public enum string computerUseKillSwitchChord = "Ctrl+Alt+Shift+K";

/// Set by the hotkey thread, read by the tool worker. Sticky: once the human
/// presses the chord, every later computer call is refused until a genuine new
/// user message clears it (clearComputerUseAbort). It is NOT cleared at the
/// start of a computer call, because a press that lands while the model is
/// between calls was previously forgotten and the next call resumed as if the
/// stop never happened.
private __gshared bool computerUseAbortFlag = false;

/// Workspace directory of the current call, so a `macro` can be loaded from
/// `<workspace>/computer-macros.json`. Set at the start of every call.
private __gshared string computerUseWorkspace;

/// True once the human has pressed the kill switch during the current call.
public bool computerUseAbortActive()
{
    return computerUseAbortFlag;
}

/// Called from the hotkey thread when the chord is pressed. Only sets the flag:
/// the tool worker notices it between steps and returns, and its own
/// `scope (exit) releaseHeldInputs()` releases anything held - so no input is
/// injected from inside a keyboard-hook callback.
public void requestComputerUseAbort()
{
    computerUseAbortFlag = true;
}

/// Clear the sticky kill-switch latch. Called when the human sends a new
/// message, which is the explicit signal that they want computer use again.
public void clearComputerUseAbort()
{
    computerUseAbortFlag = false;
}

/// Why a running computer call must stop at its next step, or null while it may
/// continue. The Settings switch is read live, so turning computer use off while
/// a call is already driving the desktop stops its input exactly like the kill
/// switch - the call cannot keep controlling the machine until its own time
/// budget runs out. Unlike the kill-switch latch this check needs no new user
/// message to recover: turning the switch back on is enough.
private string computerUseStopReason()
{
    if (computerUseCancelled()) return "tool cancellation";
    if (computerUseAbortActive())
        return "the kill switch (" ~ computerUseKillSwitchChord ~ ")";
    if (!experimentalComputerUseEnabled())
        return "computer use being switched off in Settings";
    return null;
}

private __gshared bool computerUseExplanationOnly;
private __gshared uint computerUseRequestGeneration;
private __gshared uint computerUseObservedGeneration;
private __gshared string computerUseProgressSession;
private __gshared DesktopClickProgress desktopClickProgress;
private __gshared DesktopDragProgress desktopDragProgress;
private __gshared ulong computerUseLastFrameSignature;
private __gshared int computerUseLastFrameWidth;
private __gshared int computerUseLastFrameHeight;
private __gshared bool computerUseHasLastFrame;
/// Set by the most recent delivered frame when it matched the frame before it
/// in this conversation: width, height and every pixel byte are compared.
private __gshared bool computerUseLastFrameUnchanged;
/// The previous call's input identity, so the "repeated on a frozen frame"
/// warning is only given when the same input action was actually repeated.
private __gshared bool computerUseLastCallHadInput;
private __gshared string computerUseLastCallSignature;

/// A diagnostic follow-up must neither lift a stop nor resume desktop input.
/// Advance the generation here; the worker resets its state under its mutex.
public void beginComputerUseUserRequest(string text)
{
    if (text.strip().length == 0) return;
    computerUseExplanationOnly = diagnosticFollowUpRequest(text);
    ++computerUseRequestGeneration;
    computerUseHasLastFrame = false;
    computerUseLastFrameUnchanged = false;
    computerUseLastCallHadInput = false;
    computerUseLastCallSignature = "";
    if (!computerUseExplanationOnly) clearComputerUseAbort();
}

public void setComputerUseExplanationOnly(bool value)
{
    computerUseExplanationOnly = value;
}

/// Start the background thread that owns the global kill-switch hotkey. No-op
/// when computer use is not compiled for this platform.
public void startComputerUseKillSwitch()
{
    version (Windows) startKillSwitchThread();
}

/// Unregister the chord and stop the hotkey thread (called on app shutdown).
public void stopComputerUseKillSwitch()
{
    version (Windows) stopKillSwitchThread();
}

// ---------------------------------------------------------------------------
// Provider config for the `subagent` action. The nested model loop needs a
// base URL, an API key and a model; the app already has these in Settings, so it
// pushes them here (like the enabled flag) instead of computer use reading the
// settings file itself.
// ---------------------------------------------------------------------------

/// Immutable identity/configuration captured when a conversation schedules work.
public struct ComputerUseContext
{
    bool present;
    string route, baseUrl, apiKey, model;
    bool explanationOnly;
    uint generation;
    import auroraopencode.desktopaccess : DesktopRoute;
    DesktopRoute desktop;
    bool delegate() cancelled;
}
private ComputerUseContext _threadComputerContext;
private string _desktopInputWindow;
// A batch may target by process name instead of a mutable title. Kept beside
// the title so every primitive step inherits the same identity.
private string _desktopInputApp;
// The window a `steps` batch is scoped to, resolved once when the batch starts.
// A browser title changes on navigation; the HWND does not, so pinning it keeps
// later steps on the window the batch was created for.
private void* computerUseBatchTarget;
private bool _releasingHeldInputs;
private bool computerUseCancelled()
{ return _threadComputerContext.cancelled !is null && _threadComputerContext.cancelled(); }
import auroraopencode.desktopaccess : desktopCallError, desktopPolicyRefusalPrefix, desktopNativeInputAllowed, desktopPolicyRefused;

/// Read-only arguments are whitelisted before entering any desktop machinery.
public ComputerUseResult screenCaptureExecute(string args, string workspace)
{
    JSONValue value;
    try value = parseJSON(args);
    catch (Exception) return failedResult("Error: screen requires a JSON object.");
    if (value.type != JSONType.object) return failedResult("Error: screen requires an object.");
    foreach (key, item; value.object)
        if (!["window", "title", "app", "full_screen", "list_windows", "region"].canFind(key))
            return failedResult(desktopPolicyRefusalPrefix ~ "screen is read-only; unsupported field: " ~ key);
    value["action"] = "screen";
    return experimentalComputerUseExecute(value.toString(), workspace);
}

public OpenCodeToolDef[] screenCaptureTools()
{
    if (!experimentalScreenCaptureEnabled()) return null;
    return [OpenCodeToolDef("screen",
        "Read-only live screen observation when the task requires pixels. Prefer files, APIs, CLI and headless checks. " ~
        "Capture the relevant window/title or app without moving the pointer, typing, activating windows or changing focus. " ~
        "A named window that is minimized is restored without activation so it has pixels to show. " ~
        "Default: one current window. `full_screen:true` captures the whole desktop; `list_windows:true` lists the visible windows - filter list_windows by window/title or app to narrow them, or leave it unfiltered. " ~
        "This is the sanctioned screenshot route: never create or run a PowerShell, Python or other screenshot script. " ~
        "A disabled setting is not a capture failure. Images are evidence of appearance, not proof that an edit or test passed.",
        `{"type":"object","additionalProperties":false,"properties":{"window":{"type":"string"},"title":{"type":"string"},"app":{"type":"string"},"full_screen":{"type":"boolean"},"list_windows":{"type":"boolean"},"region":{"type":"object","properties":{"x":{"type":"integer"},"y":{"type":"integer"},"w":{"type":"integer"},"h":{"type":"integer"}},"required":["x","y","w","h"]}}}`)];
}

public ComputerUseContext installComputerUseContext(ComputerUseContext context)
{
    auto previous = _threadComputerContext;
    _threadComputerContext = context;
    return previous;
}

private string effectiveComputerBaseUrl()
{ return _threadComputerContext.present ? _threadComputerContext.baseUrl : computerUseProviderBaseUrl; }
private string effectiveComputerApiKey()
{ return _threadComputerContext.present ? _threadComputerContext.apiKey : computerUseProviderApiKey; }
private string effectiveComputerModel()
{ return _threadComputerContext.present ? _threadComputerContext.model : computerUseProviderModel; }
private uint effectiveComputerGeneration()
{ return _threadComputerContext.present ? _threadComputerContext.generation : computerUseRequestGeneration; }

public __gshared string computerUseProviderBaseUrl;
public __gshared string computerUseProviderApiKey;
public __gshared string computerUseProviderModel;

// The selected application model is used unless a call explicitly overrides it.

/// Thinking level for computer-use model rounds: "", "off", "low", "medium" or
/// "high". Empty follows the conversation's own Thinking mode (the historical
/// behavior); an explicit level is sent for requests that continue a computer
/// tool batch and for the streaming loop's rounds. The app pushes it from
/// Settings, like the provider config above.
public __gshared string computerUseThinkingMode;

public void setComputerUseThinking(string mode)
{
    const level = strip(toLower(mode));
    computerUseThinkingMode =
        (level == "off" || level == "low" || level == "medium" ||
         level == "high") ? level : "";
}

/// The wire fragment for one loop round's Thinking level. Only the standard
/// low/medium/high efforts are forwarded. The OpenCode DeepSeek route now
/// accepts `none`/`off` (measured HTTP 200), but a frame round still reasons
/// under them, so sending those values bought no speed; the loop omits the
/// field and lets the route use its own default instead.
public string computerUseReasoningField(string mode)
{
    const level = strip(toLower(mode));
    return (level == "low" || level == "medium" || level == "high")
        ? `"reasoning_effort":` ~ jsonQuote(level) ~ `,` : ``;
}

/// Stable routing id sent as `x-opencode-session` on every nested-loop request.
/// The OpenCode Go gateway keeps prompt caching and scheduling coherent per id,
/// so a route id that changes request to request (or is shared by unrelated
/// callers) forces a cold, uncached path and adds the multi-second wait the
/// nested computer-use loop used to show.
private __gshared string _computerUseSession;
private __gshared bool _computerUseSessionSet;

/// The id the nested loop sends, seeding a fresh one on first use so it stays
/// stable for the process (and can be overridden by the app for one conversation).
public string computerUseRoutingSession()
{
    if (_threadComputerContext.present) return _threadComputerContext.route;
    if (!_computerUseSessionSet || _computerUseSession.length == 0)
    {
        _computerUseSession = "aurora-computer-use-" ~
            to!string(MonoTime.currTime.ticks);
        _computerUseSessionSet = true;
    }
    return _computerUseSession;
}

/// Pin the nested loop's routing id to the active conversation's key so its
/// requests share the same cache route as the rest of the app.
public void setComputerUseSession(string value)
{
    if (value.length > 0)
    {
        _computerUseSession = value;
        _computerUseSessionSet = true;
    }
}

/// Called by the app on load and whenever Settings change.
public void setComputerUseProvider(string baseUrl, string apiKey, string model)
{
    computerUseProviderBaseUrl = baseUrl;
    computerUseProviderApiKey = apiKey;
    computerUseProviderModel = model;
}

/// How many of the newest image-carrying messages keep their pixels in a model
/// request. A computer-use loop adds a screenshot per step, and every request
/// resends the whole conversation, so an unbounded history paid for every
/// earlier frame on every turn. Older images stay in the transcript (and are
/// still rendered there); only the wire payload is bounded. 0 disables the
/// limit; override with AURORA_IMAGE_HISTORY.
public size_t experimentalImageHistoryLimit()
{
    const raw = strip(environment.get("AURORA_IMAGE_HISTORY", ""));
    if (raw.length == 0) return imageHistoryLimit;
    try
    {
        const parsed = to!long(raw);
        if (parsed >= 0 && parsed <= 32) return cast(size_t) parsed;
    }
    catch (Exception) {}
    return imageHistoryLimit;
}

/// Two frames is enough for "act on the result of the last step" while keeping
/// a multi-step loop's payload flat instead of growing with every screenshot.
private enum size_t imageHistoryLimit = 2;

/// Tool definition to append to a toolset. Returns an empty array when the
/// experiment is disabled, so registration needs no conditional in the caller.
public OpenCodeToolDef[] experimentalComputerUseTools()
{
    if (!experimentalComputerUseEnabled()) return null;
    auto tools = [
        OpenCodeToolDef(
            "computer",
            "Last resort: use this only when the outcome genuinely requires " ~
            "the desktop (GUI-only application, rendered pixels, no CLI, API " ~
            "or file route); prefer reading/editing code and running a probe " ~
            "or test to establish the same fact. This is the only sanctioned " ~
            "route for pointer and keyboard input: never hand-roll PowerShell, " ~
            "Python or AutoHotkey input scripts to click, type, drag or scroll. " ~
            "Drive the local desktop like a person at the keyboard: `screen` " ~
            "suggests one window - the input target, or the one named with " ~
            "`window`/`title`/`app` - which keeps unrelated content out of the frame. " ~
            "Choosing that window, a different one, or, when the task needs " ~
            "the whole desktop, `full_screen:true` is yours to decide from " ~
            "what the task needs. " ~
            "`list_windows:true` returns matching visible windows with their " ~
            "size so you can pick one; filter it with `window`/`title` or " ~
            "`app` (for example `app:\"notepad\"`), or leave it unfiltered, " ~
            "and `app` can also select an app's window. " ~
            "A default `screen` lists the candidates after the frame. " ~
            "`click`, `double_click`, `right_click`, " ~
            "`mouse_move`, `drag`, `type`, `key`, `key_down`, `key_up`, " ~
            "`scroll` and `wait_for_change` act on it. Coordinates are in the " ~
            "screenshot's own pixel space (x right, y down): pass the x,y you " ~
            "read off the latest `screen` image and they are scaled to the " ~
            "real desktop automatically. Use `mouse_move` to hover without " ~
            "clicking (e.g. edge-pan), `drag` for box-select, order and camera " ~
            "drags, and `key_down`/`key_up` to hold a key down (camera pan, " ~
            "shift-queue). `click` and `double_click` accept `button`: left " ~
            "(default), right or middle; `click` with button=right is equivalent " ~
            "to `right_click`. A blocked retry returns a target crop plus an " ~
            "instruction strip; map crop pixels using the reported desktop origin. " ~
            "`focus` brings a window to the front by title " ~
            "substring (invisible format characters are ignored) or `app` " ~
            "name, and every action reports the window it landed in so " ~
            "you can tell where input actually went. INPUT IS TARGETED: every " ~
            "action that sends input resolves a target window first - an " ~
            "explicit `window`/`title`/`app` argument, else the target you last " ~
            "committed with `focus` or a click, else the current foreground - " ~
            "and REFUSES (does nothing, with an error) when the only candidate " ~
            "would be this app's own window or when no window can be resolved. " ~
            "So `type`/`key` never leak into the wrong app: to be sure, pass " ~
            "`window` (or `app`, or `focus` first), and a click always reports which " ~
            "window it hit. `macro` runs a named sequence of " ~
            "steps from computer-macros.json in the workspace - one call, no " ~
            "per-action reasoning, for learned routines; `loop` repeats a " ~
            "macro for `seconds` at `interval_ms` with no model turns at all. " ~
            "`type` text may " ~
            "contain a literal newline for Enter " ~
            "and a tab character. `screen` accepts a `region` {x,y,w,h} in " ~
             "the current frame's pixels for a magnified native-resolution " ~
             "crop; the crop becomes the current frame, so a point read in it " ~
             "can be clicked directly. For small dense controls (browser tabs, " ~
             "toolbar icons) take a region crop first instead of guessing on a " ~
             "downscaled main frame. Every plain action costs a full model " ~
             "turn, so drive any multi-step desktop task with the `loop` action " ~
             "(`subagent`) rather than issuing one click per call: a single call " ~
             "covers the whole sequence and streams a sentence per frame. Plain " ~
            "actions are for a single decisive input, a deliberate `screen` " ~
            "crop, or a `steps` batch whose controls are already known. A " ~
            "`steps` batch pins the named window for the whole batch, so a " ~
            "title change during its steps (browser navigation) does not " ~
            "re-target later steps; a step's own `window`/`app` overrides it. The " ~
            "loop takes a `task` (optionally `window`, " ~
            "`frame`, `reasoning`, `max_steps`, `seconds`); it is an " ~
            "experimental streaming " ~
            "sentence loop - every round attaches the current frame, the model " ~
            "answers with one short sentence about it and exactly one action, " ~
            "the sentences appear as they decode, and the result reports " ~
            "measured ms per sentence. Its Settings switch is off by default, " ~
            "so it refuses until the operator enables it. `screenshot` " ~
            "decides whether a fresh capture comes back (default: yes for " ~
            "input and `steps`, always for `screen`). Aim from the " ~
            "latest `screen`: coordinates come from the frame you last saw. " ~
            "The human can stop everything at any time with " ~
            computerUseKillSwitchChord ~ ". Keep reasoning minimal; only stop " ~
            "to plan when genuinely stuck (an unexpected dialog, a choice that " ~
            "needs judgement). A posted virtual action only confirms queue delivery, " ~
            "not an application response. Native mouse and keyboard control is the default. The Settings switch selects one input mode for every call; a call cannot mix native pointer actions with ghost posted input. Ghost mouse mode is available only while its Settings switch is on; it queues window messages for the target window without moving the real pointer. " ~
            "Verify progress in the latest " ~
            "screenshot; never treat an attempted action as proof of success. Windows only.",
            `{"type":"object","properties":{"input_mode":{"type":"string","enum":["native","virtual"],"description":"Input mode for this call and its batch/nested actions. The mode is selected once in Settings: Native is the default and sends real OS mouse and keyboard input. Virtual (ghost mouse mode) queues window messages for the target window, does not move the real pointer, and is available only while ghost mouse mode is enabled in Settings. This argument may only confirm that Settings mode; a call cannot switch modes or mix native and virtual actions. Application response must be verified. Omit input_mode to use the Settings mode. Nested calls inherit the mode."},"action":{"type":"string","enum":["screen","click","double_click","right_click","mouse_move","drag","focus","macro","loop","subagent","key","key_down","key_up","type","scroll","wait_for_change","wait"],"description":"Action to perform; omit when using steps"},"x":{"type":"integer","description":"Screenshot x (click/double_click/right_click/mouse_move/drag/scroll)"},"y":{"type":"integer","description":"Screenshot y (click/double_click/right_click/mouse_move/drag/scroll)"},"x2":{"type":"integer","description":"Drag end x (screenshot pixels)"},"y2":{"type":"integer","description":"Drag end y (screenshot pixels)"},"text":{"type":"string","description":"Text to type (type); a newline presses Enter"},"name":{"type":"string","description":"Key for key/key_down/key_up (e.g. \"enter\", \"shift\", \"t\", \"ctrl+s\"; key_down key_up hold it until the matching key_up) OR the macro name for macro"},"amount":{"type":"integer","description":"Scroll wheel delta; negative scrolls down (default -120)"},"duration_ms":{"type":"integer","description":"wait: full dwell 1..10000 ms (default 1000); drag: movement duration (default 400)"},"button":{"type":"string","enum":["left","right","middle"],"description":"click/double_click/drag: mouse button (default left); right_click always uses right"},"title":{"type":"string","description":"focus: window title substring to bring to the front, e.g. \"Notepad\"; screen (and input actions) treat it like window; matching ignores invisible format characters and extra whitespace"},"window":{"type":"string","description":"Window title substring (case-insensitive; invisible format characters and extra whitespace are ignored): input (type/key/click/drag) targets it; screen captures that window, or filters the list_windows list by title; subagent binds the loop to it. A browser's tab title changes on navigation; name app instead when that matters"},"app":{"type":"string","description":"Case-insensitive process/app name, e.g. notepad or chrome: screen/list_windows filter or target that app's topmost window; input actions (focus/click/drag/type/key/scroll) use it when no window/title is given, and it stays valid across browser navigation"},"full_screen":{"type":"boolean","description":"screen: capture the whole desktop instead of one window. Window capture is only the default suggestion; choose the full screen whenever the task needs multiple windows or the desktop as a whole"},"list_windows":{"type":"boolean","description":"screen: return matching visible windows (title, app, size, minimized state) so you can choose one with window, without capturing an image; filter with app or window/title, or leave it unfiltered"},"repeat":{"type":"integer","description":"macro: how many times to run the sequence (default 1, max 64)"},"delay_ms":{"type":"integer","description":"macro: pause between repeats, in ms"},"seconds":{"type":"integer","description":"loop/subagent: time budget in seconds (loop default 10; subagent default 60)"},"task":{"type":"string","description":"subagent: the goal for the nested computer-use loop"},"max_steps":{"type":"integer","description":"subagent: how many model steps the nested loop may take (default 4, max 16)"},"frame":{"type":"string","enum":["full","half","quarter","tiny","diff"],"description":"subagent: per-step view - full/half/quarter (downscaled) or diff (only changed tiles at native scale with origins, fastest + most accurate coordinates; default half)"},"model":{"type":"string","description":"subagent: explicit model override; omission uses the selected application model"},"reasoning":{"type":"string","enum":["none","default"],"description":"subagent: per-call override - none (fast) or default (slower, better spatial judgement); omit to use the operator's Computer use Thinking level"},"region":{"type":"object","description":"screen: crop {x,y,w,h} in desktop pixels for a zoomed detail view of one area; add the reported frame offset to a point read in the crop","properties":{"x":{"type":"integer"},"y":{"type":"integer"},"w":{"type":"integer"},"h":{"type":"integer"}}},"timeout_ms":{"type":"integer","description":"wait_for_change: how long to wait for the screen to change (default 5000)"},"interval_ms":{"type":"integer","description":"wait_for_change: how often to re-check, in ms (default 250)"},"screenshot":{"type":"boolean","description":"Return a fresh screenshot after the action(s) as an image"},"steps":{"type":"array","maxItems":32,"description":"Actions run in order in this one call, followed by a single screenshot","items":{"type":"object","properties":{"action":{"type":"string","enum":["screen","click","double_click","right_click","mouse_move","drag","focus","macro","loop","subagent","key","key_down","key_up","type","scroll","wait_for_change","wait"]},"x":{"type":"integer"},"y":{"type":"integer"},"x2":{"type":"integer"},"y2":{"type":"integer"},"text":{"type":"string"},"name":{"type":"string"},"amount":{"type":"integer"},"duration_ms":{"type":"integer"},"button":{"type":"string","enum":["left","right","middle"],"description":"Mouse button for click/double_click/drag (default left); right_click uses right"},"title":{"type":"string"},"window":{"type":"string"},"app":{"type":"string"},"repeat":{"type":"integer"},"delay_ms":{"type":"integer"},"seconds":{"type":"integer"},"task":{"type":"string"},"max_steps":{"type":"integer"},"frame":{"type":"string"},"model":{"type":"string"},"region":{"type":"object"},"timeout_ms":{"type":"integer"},"interval_ms":{"type":"integer"}},"required":["action"]}}},"required":[]}`
        ),
    ];
    // `steps` re-declares the same fields; without descriptions the model
    // mis-fills step objects (a `key` step without `name`, a `type` step
    // without `text`). Copy each top-level description into the matching item
    // property so the batch schema carries the same contract.
    try
    {
        auto schema = parseJSON(tools[0].parametersJson);
        auto properties = schema["properties"];
        auto stepsField = properties["steps"];
        auto items = stepsField["items"];
        auto itemProperties = items["properties"];
        foreach (name, prop; properties.object)
        {
            if (name == "steps" || prop.type != JSONType.object ||
                "description" !in prop.object || name !in itemProperties.object)
                continue;
            auto target = itemProperties[name];
            if (target.type == JSONType.object && "description" !in target.object)
            {
                target["description"] = prop["description"];
                itemProperties[name] = target;
            }
        }
        items["properties"] = itemProperties;
        stepsField["items"] = items;
        properties["steps"] = stepsField;
        schema["properties"] = properties;
        tools[0].parametersJson = schema.toString();
    }
    catch (Exception) {}
    return tools;
}

/// Serializes computer-use desktop work across the whole process. The desktop
/// is one global resource, but each conversation runs its tools on its own
/// worker thread, so without this lock a call from one chat could interleave
/// with a call from another (or with a `subagent` nested loop) and the two
/// would fight over focus, the pointer, and the shared committed target. The
/// model in one chat would see the other chat's clicks land and read them as
/// "my action did that".
///
/// Created eagerly via a module constructor: a lazy `synchronized` guard would
/// call druntime on a null object (`rt.monitor_.ensureMonitor(null)`), which
/// faults. Never `synchronized` a possibly-null `__gshared` reference.
private __gshared Mutex computerUseProcessMutex;
/// Re-entry depth belongs to the current thread. Nested computer actions may
/// enter again without re-locking the global desktop mutex; other threads
/// acquire that mutex and never read or modify another thread's depth.

private int computerUseMutexDepth;

shared static this()
{
    computerUseProcessMutex = new Mutex();
}

/// Enter the process-wide computer-use critical section. Re-entrant for the
/// owning thread so nested `subagent`/`loop` calls do not deadlock.
version (Windows)
private void lockComputerUseProcess()
{
    if (computerUseMutexDepth > 0)
    {
        ++computerUseMutexDepth;
        return;
    }
    computerUseProcessMutex.lock();
    computerUseMutexDepth = 1;
}

/// Leave the critical section, releasing the mutex only on the outermost exit.
version (Windows)
private void unlockComputerUseProcess()
{
    if (computerUseMutexDepth <= 0) return;
    if (--computerUseMutexDepth > 0) return;
    computerUseProcessMutex.unlock();
}

/// Execute a `computer` call. The desktop work happens here; registration,
/// dispatch and UI live in the caller so this module stays the single drop
/// point. Screenshots come back as image attachments in `images`.
public ComputerUseResult experimentalComputerUseExecute(string args,
    string workspace, void delegate(string) observer)
{
    // Live sentence lines for the tool row while the loop runs. Computer work is
    // serialized process-wide, so one sink is never used by two calls at once;
    // it is restored afterwards so a nested call cannot outlive its owner.
    const previous = computerUseProgressSink;
    computerUseProgressSink = observer;
    scope (exit) computerUseProgressSink = previous;
    return experimentalComputerUseExecute(args, workspace);
}

/// Sink the streaming loop writes sentence and action lines to. Null means the
/// loop only records them in its result text.
private __gshared void delegate(string) computerUseProgressSink;

private void computerUseProgressLine(string text)
{
    if (computerUseProgressSink !is null) computerUseProgressSink(text);
}

/// True when an earlier click or focus committed a non-ambient input target,
/// so a following keystroke may inherit it instead of naming the window again.
private bool hasCommittedInputTarget()
{
    version (Windows) return targetUsable(computerUseFocusTarget);
    else return false;
}

public ComputerUseResult experimentalComputerUseExecute(string args,
    string workspace)
{
    version (Windows)
    {
        // One computer call drives the desktop at a time, process-wide: a
        // second conversation's call waits here instead of interleaving its
        // input with this one. The desktop has a single pointer, keyboard focus
        // and committed target, so two chats acting at once would land each
        // other's clicks and each would misread the other's actions as its own.
        lockComputerUseProcess();
        scope (exit) unlockComputerUseProcess();
        if (computerUseObservedGeneration != effectiveComputerGeneration() ||
            computerUseProgressSession != computerUseRoutingSession())
        {
            if (computerUseProgressSession != computerUseRoutingSession())
            {
                // Desktop state belongs to the observing chat. Another chat
                // cannot inherit its committed target or screenshot geometry.
                computerUseFocusTarget = computerUseNestedTarget = virtualTargetHwnd = null;
                computerUseTargetSource = null;
                computerUseFrameOriginX = computerUseFrameOriginY = 0;
                computerUseFrameWidth = computerUseFrameHeight = 0;
                computerUseFrameNativeWidth = computerUseFrameNativeHeight = 0;
                computerUseHasLastFrame = false;
                computerUseLastFrameUnchanged = false;
                computerUseLastCallHadInput = false;
                computerUseLastCallSignature = "";
            }
            desktopClickProgress.reset();
            desktopDragProgress.reset();
            computerUseObservedGeneration = effectiveComputerGeneration();
            computerUseProgressSession = computerUseRoutingSession();
        }
    }
    return experimentalComputerUseExecuteLocked(args, workspace);
}

private ComputerUseResult experimentalComputerUseExecuteLocked(string args,
    string workspace)
{
    // The kill switch is sticky: after the human presses the chord, refuse
    // every computer call until a new user message clears the latch
    // (clearComputerUseAbort). The in-flight call is aborted between its steps;
    // this guard stops the calls that a resumed chat would otherwise issue.
    if (computerUseCancelled()) return failedResult("Stopped by tool cancellation. No desktop action was performed.");
    if (computerUseAbortActive())
        return failedResult("Error: computer use was stopped by the kill switch (" ~
            computerUseKillSwitchChord ~ "). Send a new message to re-enable it.");

    JSONValue value;
    try value = parseJSON(args);
    catch (Exception) value = JSONValue.init;

    string action;
    int screenshotFlag = -1; // -1 absent, 0 false, 1 true
    JSONValue[] steps;
    if (value.type == JSONType.object)
    {
        action = jsonString(value, "action");
        screenshotFlag = jsonBoolFlag(value, "screenshot");
        if (auto field = "steps" in value.object)
            if (field.type == JSONType.array) steps = field.array;
    }
    action = strip(toLower(action));
    if (action.length == 0 && steps.length == 0)
        return failedResult("Error: computer requires an `action` " ~
            "(screen, click, double_click, right_click, mouse_move, drag, " ~
            "key, key_down, key_up, type, scroll, wait, wait_for_change) or a " ~
            "`steps` batch.");

    // Identify whether this call sends input and whether it repeats the
    // previous call verbatim. The "frozen frame" warning belongs only to a
    // repeated input action - never to a `screen` observation, a wait, or a
    // new action whose result has not painted yet.
    bool callHasInput;
    if (steps.length > 0)
        foreach (step; steps)
        {
            const stepAction = strip(toLower(jsonString(step, "action")));
            if (stepAction.length && stepAction != "screen" &&
                stepAction != "wait" && stepAction != "wait_for_change")
                callHasInput = true;
        }
    else
        callHasInput = action.length && action != "screen" &&
            action != "wait" && action != "wait_for_change";
    const callSignature = value.toString();
    computerUseLastFrameUnchanged = false;

    // Recheck settings and the immutable owner policy at execution time, even
    // for hidden/stale tool calls. Pure capture never enters input cleanup.
    const captureOnly = action == "screen" && steps.length == 0;
    if (captureOnly ? !experimentalScreenCaptureEnabled() : !experimentalComputerUseEnabled())
        return failedResult("Error: " ~ (captureOnly ? "Screen capture" : "Desktop input") ~
            " is disabled in Settings. No desktop action was performed.");
    const routeError = desktopCallError(_threadComputerContext.desktop, value,
        _desktopInputWindow, computerUseGhostModeEnabled(),
        hasCommittedInputTarget());
    if (routeError.length) return failedResult(routeError);
    const previousTarget = _desktopInputWindow;
    const previousApp = _desktopInputApp;
    scope (exit)
    {
        _desktopInputWindow = previousTarget;
        _desktopInputApp = previousApp;
    }
    auto target = jsonString(value, "window");
    if (!target.length) target = jsonString(value, "title");
    if (target.length) _desktopInputWindow = target;
    const app = strip(toLower(jsonString(value, "app")));
    if (app.length) _desktopInputApp = app;

    version (Windows)
    {
        if (captureOnly)
        {
            auto capture = runWindowsAction(value, false);
            if (!capture.failed) capture.output ~= " Route: " ~ _threadComputerContext.desktop.reason;
            computerUseLastCallHadInput = false;
            computerUseLastCallSignature = callSignature;
            return capture;
        }
        // Restore the input mode only after releasing any held input.
        // Any key/button still held when the call ends is released here, so a
        // model that forgets `key_up` cannot leave an input stuck down.
        const started = MonoTime.currTime;
        computerUseWorkspace = workspace;
        // The Settings switch is the one mode authority. An explicit input_mode
        // may only confirm it; a call cannot move half the interaction to the
        // other input path. Snapshot the configured mode for the whole call so
        // a checkbox flip mid-call cannot switch it halfway through.
        const inputMode = strip(toLower(jsonString(value, "input_mode")));
        if (inputMode.length && inputMode != "native" && inputMode != "virtual")
            return failedResult("Error: input_mode must be native or virtual.");
        const configuredMode = computerUseGhostModeEnabled()
            ? "virtual" : "native";
        if (inputMode.length && inputMode != configuredMode)
            return failedResult("Error: computer use is in " ~ configuredMode ~
                " mode in Settings; a call cannot switch input modes. Change " ~
                "the Settings mode and retry.");
        const previousMode = virtualPointerActive;
        scope (exit) virtualPointerActive = previousMode;
        virtualPointerActive = computerUseMutexDepth > 1
            ? previousMode : computerUseGhostModeEnabled();
        computerUseInputError = "";
        scope (exit) releaseHeldInputs();
        ComputerUseResult result;
        // A batch screenshots by default: the caller's next move depends on the
        // result, and asking for it in the same call saves a whole model turn.
        if (steps.length > 0)
            result = runWindowsSteps(steps,
                screenshotFlag < 0 ? true : screenshotFlag == 1);
        else
            result = runWindowsAction(value, screenshotFlag == 1 ||
                (screenshotFlag < 0 && action != "screen" &&
                    action != "wait_for_change" && action != "mouse_move" &&
                    action != "subagent"));
        // Failed input is precisely when the next decision needs fresh evidence.
        if (result.failed && !desktopPolicyRefused("computer", result.output) &&
            result.images.length == 0 && screenshotFlag != 0 &&
            computerUseStopReason() is null)
        {
            auto shot = screenshotResult("Screen after the failed action");
            result.output ~= " " ~ shot.output;
            result.images = shot.images;
        }
        if (result.images.length > 0 && computerUseLastFrameUnchanged &&
            callHasInput && computerUseLastCallHadInput &&
            callSignature == computerUseLastCallSignature)
            result.output ~= " The screen is unchanged since the previous " ~
                "observation: repeating the same input action on a frozen " ~
                "frame will not move it; take a different action or report " ~
                "where you are stuck.";
        computerUseLastCallHadInput = callHasInput;
        computerUseLastCallSignature = callSignature;
        if (!result.failed) result.output ~= " Route: " ~ _threadComputerContext.desktop.reason;
        result.output ~= " Input mode: " ~ inputModeText() ~ ".";
        result.output = withElapsed(result.output, started);
        return result;
    }
    else
        return failedResult("Error: computer use is only implemented on " ~
            "Windows in this build.");
}

private ComputerUseResult failedResult(string message)
{
    ComputerUseResult result;
    result.output = message;
    result.failed = true;
    return result;
}

private ComputerUseResult succeededResult(string message)
{
    ComputerUseResult result;
    result.output = message;
    return result;
}

/// Append how long the desktop work took. Latency is dominated by the model
/// turn around the call, so this isolates the part batching/macros shrink.
private string withElapsed(string text, MonoTime started)
{
    const ms = (MonoTime.currTime - started).total!"msecs";
    return text ~ " [" ~ to!string(cast(long) ms) ~ " ms]";
}

// ---------------------------------------------------------------------------
// Platform-neutral argument helpers.
// ---------------------------------------------------------------------------

private string jsonString(in JSONValue value, string key)
{
    if (auto field = key in value.object)
        if (field.type == JSONType.string)
            return field.str;
    return "";
}

private long jsonInt(in JSONValue value, string key, long fallback)
{
    if (auto field = key in value.object)
        if (field.type == JSONType.integer)
            return field.integer;
    return fallback;
}

/// Tri-state boolean read: -1 when absent (the caller applies its own default),
/// 0 for false, 1 for true.
private int jsonBoolFlag(in JSONValue value, string key)
{
    if (auto field = key in value.object)
    {
        if (field.type == JSONType.true_) return 1;
        if (field.type == JSONType.false_) return 0;
    }
    return -1;
}

// ---------------------------------------------------------------------------
// PNG encoding (truecolor, 8-bit) with real deflate compression.
//
// A screenshot must reach the model as PNG/JPEG/WebP/GIF (see the attachment
// magic-byte sniffing), and Aurora has no image encoder, so this module carries
// a small, dependency-free writer: per-row PNG filtering, then LZ77 with
// fixed-Huffman deflate. The earlier stored-block writer was trivial but shipped
// the frame uncompressed - ~1.5 MB for a 960x540 desktop - and the conversation
// resends every image on later requests, so each step got slower than the last.
// Stored blocks remain as a size fallback for incompressible frames.
// ---------------------------------------------------------------------------

/// Encode tightly packed RGB bytes (`w * h * 3`) as a PNG. Public so the tests
/// can validate the container without touching the desktop.
public ubyte[] computerUseEncodePng(int w, int h, in ubyte[] rgb)
{
    assert(cast(size_t) w * h * 3 <= rgb.length, "rgb too small");
    ubyte[] out_;
    out_ ~= [0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A];

    ubyte[] ihdr;
    putBigEndian(ihdr, cast(uint) w);
    putBigEndian(ihdr, cast(uint) h);
    ihdr ~= [8, 2, 0, 0, 0]; // 8-bit, truecolor, deflate, adaptive, no interlace
    appendChunk(out_, "IHDR", ihdr);

    const raw = pngFilteredRows(w, h, rgb);
    appendChunk(out_, "IDAT", zlibCompress(raw));
    appendChunk(out_, "IEND", null);
    return out_;
}

/// PNG scanlines with the per-row filter that minimizes the sum of the absolute
/// (signed) byte values, which is what makes the following deflate shrink a
/// screenshot instead of storing it. Bytes per pixel for truecolor 8-bit.
private enum size_t pngBytesPerPixel = 3;

private ubyte[] pngFilteredRows(int w, int h, in ubyte[] rgb)
{
    const stride = cast(size_t) w * 3;
    auto filtered = new ubyte[](cast(size_t) h * (stride + 1));
    auto previous = new ubyte[](stride); // the raw row above; zeros on row 0
    auto candidate0 = new ubyte[](stride);
    auto candidate1 = new ubyte[](stride);
    auto candidate2 = new ubyte[](stride);
    auto candidate3 = new ubyte[](stride);
    auto candidate4 = new ubyte[](stride);
    const candidates = [candidate0, candidate1, candidate2, candidate3,
        candidate4];
    foreach (row; 0 .. cast(size_t) h)
    {
        const current = rgb[row * stride .. row * stride + stride];
        size_t[5] penalty;
        foreach (index; 0 .. stride)
        {
            const left = index >= pngBytesPerPixel ? current[index -
                pngBytesPerPixel] : 0;
            const above = previous[index];
            const upperLeft = index >= pngBytesPerPixel ? previous[index -
                pngBytesPerPixel] : 0;
            candidate0[index] = current[index];
            candidate1[index] = cast(ubyte) (current[index] - left);
            candidate2[index] = cast(ubyte) (current[index] - above);
            candidate3[index] = cast(ubyte) (current[index] -
                ((cast(int) left + above) >> 1));
            candidate4[index] = cast(ubyte) (current[index] -
                paethPredictor(left, above, upperLeft));
            penalty[0] += filteredPenalty(candidate0[index]);
            penalty[1] += filteredPenalty(candidate1[index]);
            penalty[2] += filteredPenalty(candidate2[index]);
            penalty[3] += filteredPenalty(candidate3[index]);
            penalty[4] += filteredPenalty(candidate4[index]);
        }
        size_t best;
        foreach (index; 1 .. 5)
            if (penalty[index] < penalty[best]) best = index;
        const offset = row * (stride + 1);
        filtered[offset] = cast(ubyte) best;
        filtered[offset + 1 .. offset + 1 + stride] = candidates[best];
        previous[] = current;
    }
    return filtered;
}

/// Cost of one filtered byte: its magnitude read as a signed value.
private size_t filteredPenalty(ubyte value)
{
    const signed = cast(int) cast(byte) value;
    return cast(size_t) (signed < 0 ? -signed : signed);
}

/// The PNG Paeth predictor for bytes to the left, above and above-left.
private ubyte paethPredictor(int left, int above, int upperLeft)
{
    const estimate = left + above - upperLeft;
    const leftDistance = absolute(estimate - left);
    const aboveDistance = absolute(estimate - above);
    const upperLeftDistance = absolute(estimate - upperLeft);
    if (leftDistance <= aboveDistance && leftDistance <= upperLeftDistance)
        return cast(ubyte) left;
    if (aboveDistance <= upperLeftDistance) return cast(ubyte) above;
    return cast(ubyte) upperLeft;
}

private int absolute(int value)
{
    return value < 0 ? -value : value;
}

// ---------------------------------------------------------------------------
// zlib / deflate. Fixed-Huffman blocks with a greedy LZ77 matcher: no dynamic
// Huffman tables (a few percent smaller) but the container stays simple and the
// win over storing the frame is the whole 4-10x.
// ---------------------------------------------------------------------------

/// Deflate `data` into a zlib stream (`78 01` header + adler32 trailer).
private ubyte[] zlibCompress(in ubyte[] data)
{
    auto compressed = deflateFixed(data);
    // An incompressible frame can grow a little under fixed Huffman; storing it
    // is never worse than a few bytes of block headers.
    ubyte[] deflated = compressed.length >= data.length + 5 ?
        deflateStored(data) : compressed;
    ubyte[] out_;
    out_ ~= [0x78, 0x01]; // deflate, 32 KiB window, no dictionary, fastest flag
    out_ ~= deflated;
    putBigEndian(out_, adler32(data));
    return out_;
}

/// A single deflate block holding the bytes verbatim, split at the 65535-byte
/// stored-block limit.
private ubyte[] deflateStored(in ubyte[] data)
{
    ubyte[] out_;
    size_t position;
    do
    {
        const chunk = min(data.length - position, cast(size_t) 65535);
        const last = (position + chunk >= data.length) ? 1 : 0;
        out_ ~= cast(ubyte) last; // BFINAL, BTYPE = 00 (stored)
        out_ ~= cast(ubyte) (chunk & 0xFF);
        out_ ~= cast(ubyte) ((chunk >> 8) & 0xFF);
        out_ ~= cast(ubyte) (~chunk & 0xFF);
        out_ ~= cast(ubyte) ((~chunk >> 8) & 0xFF);
        out_ ~= data[position .. position + chunk];
        position += chunk;
    }
    while (position < data.length);
    return out_;
}

/// LSB-first bit writer. Deflate packs everything this way except Huffman
/// codes, which are written most-significant bit first (see `writeCode`).
private struct BitWriter
{
    private ubyte[] _bytes;
    private uint _accumulator;
    private uint _bitCount;

    private void putBit(uint bit)
    {
        _accumulator |= (bit & 1) << _bitCount;
        if (++_bitCount == 8)
        {
            _bytes ~= cast(ubyte) _accumulator;
            _accumulator = 0;
            _bitCount = 0;
        }
    }

    private void writeBits(uint value, uint count)
    {
        foreach (index; 0 .. count)
            putBit((value >> index) & 1);
    }

    private void writeCode(uint value, uint count)
    {
        foreach_reverse (index; 0 .. count)
            putBit((value >> index) & 1);
    }

    private ubyte[] finish()
    {
        if (_bitCount > 0)
        {
            _bytes ~= cast(ubyte) _accumulator;
            _accumulator = 0;
            _bitCount = 0;
        }
        return _bytes;
    }
}

/// Length codes 257-285: base length plus extra bits (RFC 1951 section 3.2.5).
private immutable int[] lengthBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17,
    19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258];
private immutable int[] lengthExtraBits = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1,
    1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0];

/// Distance codes 0-29: base distance plus extra bits.
private immutable int[] distanceBase = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33,
    49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097,
    6145, 8193, 12289, 16385, 24577];
private immutable int[] distanceExtraBits = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4,
    4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13];

private enum size_t deflateHashSlots = 1 << 15;
private enum size_t deflateMaxMatch = 258;
private enum size_t deflateWindow = 1 << 15;
private enum int deflateMaxChain = 96;

/// Fixed-Huffman literal/length code (RFC 1951 section 3.2.6).
private void writeFixedSymbol(ref BitWriter writer, uint symbol)
{
    if (symbol <= 143) writer.writeCode(0x30 + symbol, 8);
    else if (symbol <= 255) writer.writeCode(0x190 + symbol - 144, 9);
    else if (symbol <= 279) writer.writeCode(symbol - 256, 7);
    else writer.writeCode(0xC0 + symbol - 280, 8);
}

private void writeLengthDistance(ref BitWriter writer, int length,
    int distance)
{
    size_t code;
    while (code + 1 < lengthBase.length && lengthBase[code + 1] <= length)
        ++code;
    writeFixedSymbol(writer, 257 + cast(uint) code);
    writer.writeBits(cast(uint) (length - lengthBase[code]),
        cast(uint) lengthExtraBits[code]);

    size_t distanceCode;
    while (distanceCode + 1 < distanceBase.length &&
        distanceBase[distanceCode + 1] <= distance)
        ++distanceCode;
    writer.writeCode(cast(uint) distanceCode, 5); // fixed 5-bit distance code
    writer.writeBits(cast(uint) (distance - distanceBase[distanceCode]),
        cast(uint) distanceExtraBits[distanceCode]);
}

private uint deflateHash(in ubyte[] data, size_t position)
{
    return ((cast(uint) data[position] << 10) ^
        (cast(uint) data[position + 1] << 5) ^ data[position + 2]) &
        (cast(uint) deflateHashSlots - 1);
}

/// One fixed-Huffman deflate block over `data`, with a greedy hash-chain match
/// search limited to a 32 KiB window.
private ubyte[] deflateFixed(in ubyte[] data)
{
    auto writer = BitWriter();
    writer.writeBits(1, 1); // BFINAL: single block
    writer.writeBits(1, 2); // BTYPE = 01 (fixed Huffman)

    if (data.length < 3)
    {
        foreach (byte_; data) writeFixedSymbol(writer, byte_);
        writeFixedSymbol(writer, 256); // end of block
        return writer.finish();
    }

    auto chain = new int[data.length];
    chain[] = -1;
    auto head = new int[deflateHashSlots];
    head[] = -1;
    foreach (position; 0 .. data.length - 2)
    {
        const hash = deflateHash(data, position);
        chain[position] = head[hash];
        head[hash] = cast(int) position;
    }

    size_t position;
    while (position < data.length)
    {
        size_t bestLength;
        size_t bestDistance;
        const longest = min(deflateMaxMatch, data.length - position);
        if (longest >= 3)
        {
            int steps = deflateMaxChain;
            int candidate = chain[position];
            while (candidate >= 0 && steps-- > 0)
            {
                const distance = position - cast(size_t) candidate;
                if (distance > deflateWindow) break;
                if (bestLength < longest)
                {
                    size_t length;
                    while (length < longest &&
                        data[cast(size_t) candidate + length] ==
                            data[position + length])
                        ++length;
                    if (length > bestLength)
                    {
                        bestLength = length;
                        bestDistance = distance;
                        if (length == longest) break;
                    }
                }
                candidate = chain[cast(size_t) candidate];
            }
        }
        if (bestLength >= 3)
        {
            writeLengthDistance(writer, cast(int) bestLength,
                cast(int) bestDistance);
            position += bestLength;
        }
        else
        {
            writeFixedSymbol(writer, data[position]);
            ++position;
        }
    }
    writeFixedSymbol(writer, 256); // end of block
    return writer.finish();
}

private void putBigEndian(ref ubyte[] buffer, uint value)
{
    buffer ~= cast(ubyte) ((value >> 24) & 0xFF);
    buffer ~= cast(ubyte) ((value >> 16) & 0xFF);
    buffer ~= cast(ubyte) ((value >> 8) & 0xFF);
    buffer ~= cast(ubyte) (value & 0xFF);
}

private void appendChunk(ref ubyte[] buffer, string type, in ubyte[] data)
{
    putBigEndian(buffer, cast(uint) data.length);
    const start = buffer.length;
    foreach (ch; type) buffer ~= cast(ubyte) ch;
    buffer ~= data;
    putBigEndian(buffer, crc32(buffer[start .. $]));
}

private uint adler32(in ubyte[] data)
{
    enum uint modulus = 65521;
    uint a = 1;
    uint b;
    foreach (byte_; data)
    {
        a = (a + byte_) % modulus;
        b = (b + a) % modulus;
    }
    return (b << 16) | a;
}

private uint crc32(in ubyte[] data)
{
    uint crc = 0xFFFFFFFF;
    foreach (byte_; data)
        crc = crcTable[(crc ^ byte_) & 0xFF] ^ (crc >> 8);
    return crc ^ 0xFFFFFFFF;
}

private immutable uint[] crcTable = makeCrcTable();

private uint[] makeCrcTable()
{
    uint[] table;
    table.length = 256;
    foreach (index; 0 .. 256)
    {
        uint value = cast(uint) index;
        foreach (bit; 0 .. 8)
            value = (value & 1) ? (0xEDB88320 ^ (value >> 1)) : (value >> 1);
        table[index] = value;
    }
    return table;
}

// ---------------------------------------------------------------------------
// Windows desktop implementation.
// ---------------------------------------------------------------------------

version (Windows)
{
    private alias DWORD = uint;
    private alias UINT = uint;
    private alias WORD = ushort;
    private alias LONG = int;
    private alias BOOL = int;
    private alias WPARAM = size_t;
    private alias LPARAM = size_t;

    private enum SRCCOPY = 0x00CC0020;
    private enum DIB_RGB_COLORS = 0;
    private enum SM_CXSCREEN = 0;
    private enum SM_CYSCREEN = 1;

    // Kill-switch hotkey: Ctrl+Alt+Shift+K. Detected with a low-level keyboard
    // hook (WH_KEYBOARD_LL) rather than RegisterHotKey: the hook fires even while
    // a fullscreen game owns focus, sees the chord regardless of who else may
    // have registered it, and (unlike RegisterHotKey) also sees injected input.
    private enum int WH_KEYBOARD_LL = 13;
    private enum uint WM_KEYDOWN = 0x0100;
    private enum uint WM_KEYUP = 0x0101;
    private enum uint WM_SYSKEYDOWN = 0x0104;
    private enum uint WM_SYSKEYUP = 0x0105;
    private enum DWORD VK_SHIFT = 0x10;
    private enum DWORD VK_CONTROL = 0x11;
    private enum DWORD VK_MENU = 0x12; // Alt
    private enum DWORD VK_K = 0x4B;
    private enum DWORD VK_LSHIFT = 0xA0;
    private enum DWORD VK_RSHIFT = 0xA1;
    private enum DWORD VK_LCONTROL = 0xA2;
    private enum DWORD VK_RCONTROL = 0xA3;
    private enum DWORD VK_LMENU = 0xA4;
    private enum DWORD VK_RMENU = 0xA5;
    private enum uint WM_QUIT = 0x0012;
    private enum uint PM_NOREMOVE = 0x0000;

    private struct KBDLLHOOKSTRUCT
    {
        DWORD vkCode;
        DWORD scanCode;
        DWORD flags;
        DWORD time;
        size_t dwExtraInfo;
    }

    private struct POINT
    {
        LONG x;
        LONG y;
    }

    private struct MSG
    {
        void* hwnd;
        UINT message;
        WPARAM wParam;
        LPARAM lParam;
        DWORD time;
        POINT pt;
    }

    private enum INPUT_MOUSE = 0;
    private enum INPUT_KEYBOARD = 1;
    private enum MOUSEEVENTF_MOVE = 0x0001;
    private enum MOUSEEVENTF_LEFTDOWN = 0x0002;
    private enum MOUSEEVENTF_LEFTUP = 0x0004;
    private enum MOUSEEVENTF_RIGHTDOWN = 0x0008;
    private enum MOUSEEVENTF_RIGHTUP = 0x0010;
    private enum MOUSEEVENTF_MIDDLEDOWN = 0x0020;
    private enum MOUSEEVENTF_MIDDLEUP = 0x0040;
    private enum MOUSEEVENTF_WHEEL = 0x0800;
    private enum KEYEVENTF_KEYUP = 0x0002;
    private enum KEYEVENTF_EXTENDEDKEY = 0x0001;
    private enum KEYEVENTF_UNICODE = 0x0004;

    /// Navigation and editing keys live in the "extended" part of the keyboard.
    /// Injected without KEYEVENTF_EXTENDEDKEY they arrive as their numpad twins
    /// (Page Down as numpad 3, arrows as numpad digits), so a game that binds
    /// camera zoom to Page Up/Page Down never sees the press at all.
    private bool isExtendedKey(ushort vk)
    {
        switch (vk)
        {
            case 0x21: // page up
            case 0x22: // page down
            case 0x23: // end
            case 0x24: // home
            case 0x25: // left
            case 0x26: // up
            case 0x27: // right
            case 0x28: // down
            case 0x2D: // insert
            case 0x2E: // delete
                return true;
            default:
                return false;
        }
    }

    private struct MOUSEINPUT
    {
        LONG dx;
        LONG dy;
        DWORD mouseData;
        DWORD dwFlags;
        DWORD time;
        size_t dwExtraInfo;
    }

    private struct KEYBDINPUT
    {
        WORD wVk;
        WORD wScan;
        DWORD dwFlags;
        DWORD time;
        size_t dwExtraInfo;
    }

    private struct HARDWAREINPUT
    {
        DWORD uMsg;
        WORD wParamL;
        WORD wParamH;
    }

    private struct INPUT
    {
        DWORD type;
        union
        {
            MOUSEINPUT mi;
            KEYBDINPUT ki;
            HARDWAREINPUT hi;
        }
    }

    private struct BITMAPINFOHEADER
    {
        DWORD biSize;
        LONG biWidth;
        LONG biHeight;
        WORD biPlanes;
        WORD biBitCount;
        DWORD biCompression;
        DWORD biSizeImage;
        LONG biXPelsPerMeter;
        LONG biYPelsPerMeter;
        DWORD biClrUsed;
        DWORD biClrImportant;
    }

    private struct RGBQUAD
    {
        ubyte blue;
        ubyte green;
        ubyte red;
        ubyte reserved;
    }

    private struct BITMAPINFO
    {
        BITMAPINFOHEADER bmiHeader;
        RGBQUAD bmiColors;
    }

    private struct RECT
    {
        LONG left;
        LONG top;
        LONG right;
        LONG bottom;
    }

    private struct PAINTSTRUCT
    {
        void* hdc;
        int fErase;
        RECT rcPaint;
        int fRestore;
        int fIncUpdate;
        ubyte[32] rgbReserved;
    }

    private struct WNDCLASSW
    {
        UINT style;
        void* lpfnWndProc;
        int cbClsExtra;
        int cbWndExtra;
        void* hInstance;
        void* hIcon;
        void* hCursor;
        void* hbrBackground;
        const(wchar)* lpszMenuName;
        const(wchar)* lpszClassName;
    }

    private extern (Windows)
    {
        int SetCursorPos(int x, int y);
        uint SendInput(uint cInputs, INPUT* pInputs, int cbSize);
        int GetSystemMetrics(int index);
        int GetWindowRect(void* hwnd, RECT* rect);
        void* GetDC(void* hwnd);
        int ReleaseDC(void* hwnd, void* hdc);
        void* CreateCompatibleDC(void* hdc);
        void* CreateCompatibleBitmap(void* hdc, int width, int height);
        void* SelectObject(void* hdc, void* object);
        int BitBlt(void* dest, int x, int y, int width, int height,
            void* source, int srcX, int srcY, DWORD rop);
        int PrintWindow(void* hwnd, void* hdc, uint flags);
        void* CreateDIBSection(void* hdc, BITMAPINFO* info, uint usage,
            void** bits, void* section, uint offset);
        int GetDIBits(void* hdc, void* bitmap, UINT start, UINT lines,
            void* bits, BITMAPINFO* info, UINT usage);
        int DeleteObject(void* object);
        int DeleteDC(void* hdc);
        void* GetForegroundWindow();
        int GetWindowTextW(void* hwnd, wchar* buffer, int maxCount);
        int GetClassNameW(void* hwnd, wchar* buffer, int maxCount);
        int IsWindowVisible(void* hwnd);
        int IsIconic(void* hwnd);
        int ShowWindow(void* hwnd, int command);
        int SetForegroundWindow(void* hwnd);
        int SetActiveWindow(void* hwnd);
        void* SetFocus(void* hwnd);
        int AttachThreadInput(uint attach, uint attachTo, int enable);
        uint GetWindowThreadProcessId(void* hwnd, uint* processId);
        void* OpenProcess(uint access, int inherit, uint processId);
        int CloseHandle(void* handle);
        int QueryFullProcessImageNameW(void* process, uint flags,
            wchar* name, uint* size);
        int EnumWindows(void* enumProc, LPARAM lParam);
        int RegisterHotKey(void* hwnd, int id, uint modifiers, uint vk);
        int UnregisterHotKey(void* hwnd, int id);
        void* SetWindowsHookExW(int hookId, void* hookProc, void* hModule,
            uint threadId);
        int UnhookWindowsHookEx(void* hook);
        size_t CallNextHookEx(void* hook, int code, WPARAM wParam,
            LPARAM lParam);
        void* GetModuleHandleW(const wchar* name);
        int GetMessageW(MSG* message, void* hwnd, uint filterMin,
            uint filterMax);
        int PeekMessageW(MSG* message, void* hwnd, uint filterMin,
            uint filterMax, uint remove);
        int TranslateMessage(const MSG* message);
        int DispatchMessageW(const MSG* message);
        int PostThreadMessageW(uint threadId, uint message, WPARAM wParam,
            LPARAM lParam);
        uint GetCurrentThreadId();
        uint GetCurrentProcessId();
        uint GetLastError();
        void* InternetOpenW(const wchar* agent, uint accessType,
            const wchar* proxy, const wchar* proxyBypass, uint flags);
        void* InternetConnectW(void* session, const wchar* host, ushort port,
            const wchar* user, const wchar* pass, uint service, uint flags,
            size_t context);
        void* HttpOpenRequestW(void* connect, const wchar* verb,
            const wchar* object, const wchar* slot, const wchar* referrer,
            const wchar** acceptTypes, uint flags, size_t context);
        int HttpSendRequestW(void* request, const wchar* headers,
            int headersLength, void* optional, uint optionalLength);
        int InternetReadFile(void* handle, void* buffer, uint toRead,
            uint* read);
        int InternetCloseHandle(void* handle);
        int HttpQueryInfoW(void* request, uint infoLevel, void* buffer,
            uint* bufferLength, uint* index);
        // Virtual-pointer overlay + posted (non-intrusive) input.
        ushort RegisterClassW(const WNDCLASSW* wc);
        void* CreateWindowExW(uint exStyle, const wchar* className,
            const wchar* windowName, uint style, int x, int y, int w, int h,
            void* parent, void* menu, void* instance, void* param);
        size_t DefWindowProcW(void* hwnd, uint msg, WPARAM wParam,
            LPARAM lParam);
        int DestroyWindow(void* hwnd);
        int IsWindow(void* hwnd);
        int SetLayeredWindowAttributes(void* hwnd, uint colorKey, ubyte alpha,
            uint flags);
        int SetWindowPos(void* hwnd, void* insertAfter, int x, int y, int cx,
            int cy, uint flags);
        int InvalidateRect(void* hwnd, const RECT* rect, int erase);
        int ValidateRect(void* hwnd, const RECT* rect);
        void* BeginPaint(void* hwnd, PAINTSTRUCT* paint);
        int EndPaint(void* hwnd, const PAINTSTRUCT* paint);
        size_t SetTimer(void* hwnd, size_t id, uint elapse, void* proc);
        int UpdateWindow(void* hwnd);
        void* LoadCursorW(void* instance, const wchar* name);
        int DrawIconEx(void* hdc, int x, int y, void* icon, int cx, int cy,
            uint step, void* flicker, uint flags);
        int PostMessageW(void* hwnd, uint msg, WPARAM wParam, LPARAM lParam);
        long SendMessageTimeoutW(void* hwnd, uint msg, WPARAM wParam,
            LPARAM lParam, uint flags, uint timeout, size_t* result);
        void* WindowFromPoint(POINT point);
        void* GetAncestor(void* hwnd, uint flags);
        int ScreenToClient(void* hwnd, POINT* point);
        void* CreateSolidBrush(uint color);
        int FillRect(void* hdc, const RECT* rect, void* brush);
        void PostQuitMessage(int exitCode);
    }

    // -----------------------------------------------------------------------
    // Kill-switch hotkey. A dedicated message-only thread registers
    // Ctrl+Alt+Shift+K and waits for WM_HOTKEY. It has to own its own thread and
    // queue because WM_HOTKEY is posted to the thread that registered the chord;
    // this way it fires regardless of which window (the game included) has
    // focus, and nothing in the UI toolkit has to change.
    // -----------------------------------------------------------------------

    private __gshared Thread killSwitchThread;
    private __gshared uint killSwitchThreadId;
    private __gshared bool killSwitchStop;
    private __gshared void* killSwitchHook;
    private __gshared bool llCtrlDown;
    private __gshared bool llAltDown;
    private __gshared bool llShiftDown;

    /// Best-effort trace of the kill-switch thread: hook install result and the
    /// moment the chord is seen. Lives in %TEMP% so it never touches the user's
    /// project, and is the only way to tell a failed install from a chord the OS
    /// never routed to us.
    private void killSwitchLog(string message)
    {
        try
        {
            import std.file : append;
            const dir = environment.get("TEMP", ".");
            append(dir ~ "/aurora-computeruse-killswitch.log", message ~ "\n");
        }
        catch (Exception) {}
    }

    private bool indicatesControl(DWORD vk)
    {
        return vk == VK_CONTROL || vk == VK_LCONTROL || vk == VK_RCONTROL;
    }

    private bool indicatesAlt(DWORD vk)
    {
        return vk == VK_MENU || vk == VK_LMENU || vk == VK_RMENU;
    }

    private bool indicatesShift(DWORD vk)
    {
        return vk == VK_SHIFT || vk == VK_LSHIFT || vk == VK_RSHIFT;
    }

    /// Low-level keyboard hook: tracks Ctrl/Alt/Shift and fires the kill switch
    /// when K goes down with all three held. Everything is passed through to the
    /// next hook, so the chord still reaches the focused app.
    private extern (Windows) size_t killSwitchKeyboardProc(int code,
        WPARAM wParam, LPARAM lParam)
    {
        if (code == 0)
        {
            try
            {
                auto info = cast(KBDLLHOOKSTRUCT*) cast(void*) lParam;
                if (info !is null)
                {
                    const vk = info.vkCode;
                    const down = wParam == WM_KEYDOWN ||
                        wParam == WM_SYSKEYDOWN;
                    const up = wParam == WM_KEYUP || wParam == WM_SYSKEYUP;
                    if (indicatesControl(vk))
                    {
                        if (down) llCtrlDown = true;
                        else if (up) llCtrlDown = false;
                    }
                    else if (indicatesAlt(vk))
                    {
                        if (down) llAltDown = true;
                        else if (up) llAltDown = false;
                    }
                    else if (indicatesShift(vk))
                    {
                        if (down) llShiftDown = true;
                        else if (up) llShiftDown = false;
                    }
                    else if (vk == VK_K && down && llCtrlDown && llAltDown &&
                        llShiftDown)
                    {
                        killSwitchLog("chord detected");
                        requestComputerUseAbort();
                    }
                }
            }
            catch (Throwable) {}
        }
        return CallNextHookEx(null, code, wParam, lParam);
    }

    private void runKillSwitchThread()
    {
        demoteBackgroundThread();
        // Force this thread's message queue to exist; a low-level hook needs its
        // installing thread to pump messages.
        MSG message;
        PeekMessageW(&message, null, 0, 0, PM_NOREMOVE);
        killSwitchThreadId = GetCurrentThreadId();
        llCtrlDown = false;
        llAltDown = false;
        llShiftDown = false;
        killSwitchHook = SetWindowsHookExW(WH_KEYBOARD_LL,
            cast(void*) &killSwitchKeyboardProc, GetModuleHandleW(null), 0);
        if (killSwitchHook is null)
        {
            killSwitchLog("hook install failed, GetLastError=" ~
                to!string(GetLastError()));
            return;
        }
        killSwitchLog("hook installed; " ~ computerUseKillSwitchChord);
        scope (exit) UnhookWindowsHookEx(killSwitchHook);
        while (!killSwitchStop)
        {
            const got = GetMessageW(&message, null, 0, 0);
            if (got <= 0) break; // WM_QUIT (0) or error (-1)
            TranslateMessage(&message);
            DispatchMessageW(&message);
        }
        killSwitchLog("thread stopped");
    }

    private void startKillSwitchThread()
    {
        if (killSwitchThread !is null) return;
        killSwitchStop = false;
        killSwitchThreadId = 0;
        killSwitchThread = new Thread(&runKillSwitchThread);
        killSwitchThread.isDaemon = true;
        killSwitchThread.start();
    }

    private void stopKillSwitchThread()
    {
        if (killSwitchThread is null) return;
        killSwitchStop = true;
        // The thread may not have published its id yet; give it a moment so the
        // WM_QUIT lands and GetMessage unblocks.
        foreach (_; 0 .. 100)
        {
            if (killSwitchThreadId != 0) break;
            Thread.sleep(msecs(10));
        }
        if (killSwitchThreadId != 0)
            PostThreadMessageW(killSwitchThreadId, WM_QUIT, 0, 0);
        killSwitchThread.join();
        killSwitchThread = null;
    }

    // -----------------------------------------------------------------------
    // Background input ("don't disturb the user"). Instead of the single system
    // pointer that SendInput drives, the agent delivers input with posted window
    // messages (WM_*BUTTON*/WM_MOUSEWHEEL/WM_CHAR/WM_KEY*). The optional ghost
    // cursor is drawn on a topmost, click-through overlay only while its
    // Settings checkbox is on. The real pointer and the foreground window are
    // never touched, so a person keeps using the machine.
    //
    // Honest limits: user-mode code cannot create a second HID pointer, so the
    // ghost cursor is a drawing, not a second hardware cursor; and apps that
    // read raw input or ignore posted messages (many games, some UWP) will not
    // react to the posted clicks/keys. That is why the mode is experimental and
    // opt-in, and why the tool result reports posted (not injected) input.
    // -----------------------------------------------------------------------

    private __gshared bool virtualPointerActive;
    /// The one input mode in force for this call, reported with every result so
    /// a native keyboard action and a ghost post can never be confused.
    private string inputModeText()
    {
        return virtualPointerActive
            ? "ghost (posted window messages; real pointer untouched)"
            : "native (real mouse and keyboard)";
    }
    private __gshared int virtualX = -1;
    private __gshared int virtualY = -1;
    /// Last `focus` target; also the window posted input is aimed at.
    private __gshared void* virtualTargetHwnd;
    private __gshared string computerUseInputError;
    private __gshared Thread overlayThread;
    private __gshared uint overlayThreadId;
    private __gshared bool overlayStop;
    private __gshared void* overlayHwnd;
    private __gshared bool overlayReady;

    private enum uint WM_PAINT = 0x000F;
    private enum uint WM_ERASEBKGND = 0x0014;
    private enum uint WM_DESTROY = 0x0002;
    private enum uint WM_NCHITTEST = 0x0084;
    private enum int HTCAPTION = 2;
    private enum uint SMTO_ABORTIFHUNG = 0x0002;
    private enum uint WM_CHAR = 0x0102;
    private enum uint WM_MOUSEMOVE = 0x0200;
    private enum uint WM_LBUTTONDOWN = 0x0201;
    private enum uint WM_LBUTTONUP = 0x0202;
    private enum uint WM_RBUTTONDOWN = 0x0204;
    private enum uint WM_RBUTTONUP = 0x0205;
    private enum uint WM_MBUTTONDOWN = 0x0207;
    private enum uint WM_MBUTTONUP = 0x0208;
    private enum uint WM_MOUSEWHEEL = 0x020A;
    private enum uint WM_TIMER = 0x0113;
    private enum uint WM_APP_MOVE_CURSOR = 0x8000 + 1;
    private enum uint WM_APP_HIDE_CURSOR = 0x8000 + 2;
    private enum ushort MK_LBUTTON = 0x0001;
    private enum ushort MK_RBUTTON = 0x0002;
    private enum ushort MK_MBUTTON = 0x0010;
    private enum uint WS_POPUP = 0x80000000;
    private enum uint WS_EX_LAYERED = 0x00080000;
    private enum uint WS_EX_TRANSPARENT = 0x00000020;
    private enum uint WS_EX_TOOLWINDOW = 0x00000080;
    private enum uint WS_EX_TOPMOST = 0x00000008;
    private enum uint WS_EX_NOACTIVATE = 0x08000000;
    private enum uint LWA_COLORKEY = 0x00000001;
    private enum uint SWP_NOSIZE = 0x0001;
    private enum uint SWP_NOACTIVATE = 0x0010;
    private enum uint SWP_SHOWWINDOW = 0x0040;
    private enum int virtualCursorSize = 32;
    private enum string overlayClassName = "AuroraComputerUseCursor";
    private enum uint overlayColorKey = 0x00FF00FF; // COLORREF magenta
    private enum uint overlayTimerId = 1;
    private enum int SW_HIDE = 0;

    /// Idle timeout for the ghost cursor: after this long with no agent pointer
    /// move the overlay hides itself, so the virtual pointer never lingers on
    /// screen forever once the agent stops. Long enough that the person can see
    /// where the agent acted, short enough that it does not stick around. A
    /// fresh move brings it back.
    private __gshared int overlayIdleHideMs = 10000;
    private __gshared MonoTime overlayLastMove;

    private extern (Windows) size_t overlayWndProc(void* hwnd, uint msg,
        WPARAM wParam, LPARAM lParam)
    {
        switch (msg)
        {
            case WM_PAINT:
            {
                // Use BeginPaint/EndPaint so the update region is always
                // validated after the frame. Painting through GetDC +
                // ValidateRect left the update region dirty and made the
                // message loop re-post WM_PAINT continuously (~12,000
                // frames/s), burning a CPU core while nothing was happening.
                // A hidden overlay needs no drawing at all: EndPaint still
                // clears the dirty region.
                PAINTSTRUCT paint;
                auto dc = BeginPaint(hwnd, &paint);
                if (dc !is null && IsWindowVisible(hwnd) != 0)
                    paintOverlay(dc);
                EndPaint(hwnd, &paint);
                return 0;
            }
            case WM_ERASEBKGND:
                return 1;
            case WM_APP_MOVE_CURSOR:
                overlayLastMove = MonoTime.currTime;
                SetWindowPos(hwnd, cast(void*) -1, cast(int) wParam,
                    cast(int) lParam, 0, 0,
                    SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
                return 0;
            case WM_TIMER:
                // Auto-hide on idle so the ghost cursor does not persist.
                if (IsWindowVisible(hwnd) != 0 &&
                    MonoTime.currTime - overlayLastMove >
                        msecs(overlayIdleHideMs))
                    ShowWindow(hwnd, SW_HIDE);
                return 0;
            case WM_APP_HIDE_CURSOR:
                ShowWindow(hwnd, SW_HIDE);
                return 0;
            case WM_DESTROY:
                PostQuitMessage(0);
                return 0;
            default:
                return DefWindowProcW(hwnd, msg, wParam, lParam);
        }
    }

    /// Repaint the ghost cursor: fill with the transparency key colour, then
    /// stamp the standard arrow on top so it reads as a real pointer.
    private void paintOverlay(void* dc)
    {
        if (dc is null) return;
        RECT rect;
        rect.right = virtualCursorSize;
        rect.bottom = virtualCursorSize;
        auto brush = CreateSolidBrush(overlayColorKey);
        FillRect(dc, &rect, brush);
        DeleteObject(brush);
        auto cursor = LoadCursorW(null, cast(const wchar*) 32512); // IDC_ARROW
        DrawIconEx(dc, 0, 0, cursor, virtualCursorSize, virtualCursorSize, 0,
            null, 3); // DI_NORMAL
    }

    private void runOverlayThread()
    {
        demoteBackgroundThread();
        // A window thread needs its own message queue.
        MSG message;
        PeekMessageW(&message, null, 0, 0, PM_NOREMOVE);
        overlayThreadId = GetCurrentThreadId();

        auto classNameZ = overlayClassName.toUTF16z;
        WNDCLASSW wc;
        wc.lpfnWndProc = cast(void*) &overlayWndProc;
        wc.hInstance = GetModuleHandleW(null);
        wc.lpszClassName = classNameZ;
        RegisterClassW(&wc);
        overlayHwnd = CreateWindowExW(
            WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW |
                WS_EX_TOPMOST | WS_EX_NOACTIVATE,
            classNameZ, "Aurora".toUTF16z, WS_POPUP, 0, 0,
            virtualCursorSize, virtualCursorSize, null, null, wc.hInstance,
            null);
        if (overlayHwnd !is null)
        {
            SetLayeredWindowAttributes(overlayHwnd, overlayColorKey, 0,
                LWA_COLORKEY);
            overlayLastMove = MonoTime.currTime;
            SetTimer(overlayHwnd, overlayTimerId, 1000, null);
            overlayReady = true;
        }
        while (!overlayStop)
        {
            const got = GetMessageW(&message, null, 0, 0);
            if (got <= 0) break;
            TranslateMessage(&message);
            DispatchMessageW(&message);
        }
        if (overlayHwnd !is null)
        {
            DestroyWindow(overlayHwnd);
            overlayHwnd = null;
        }
        overlayReady = false;
    }

    private void startVirtualOverlay()
    {
        if (overlayThread !is null) return;
        overlayStop = false;
        overlayReady = false;
        overlayHwnd = null;
        overlayThreadId = 0;
        overlayThread = new Thread(&runOverlayThread);
        overlayThread.isDaemon = true;
        overlayThread.start();
        // Wait briefly for the window so the first move lands on a real handle.
        foreach (_; 0 .. 100)
        {
            if (overlayReady) break;
            Thread.sleep(msecs(10));
        }
    }

    private void stopVirtualOverlay()
    {
        if (overlayThread is null) return;
        overlayStop = true;
        foreach (_; 0 .. 100)
        {
            if (overlayThreadId != 0) break;
            Thread.sleep(msecs(10));
        }
        if (overlayThreadId != 0)
            PostThreadMessageW(overlayThreadId, WM_QUIT, 0, 0);
        overlayThread.join();
        overlayThread = null;
        overlayThreadId = 0;
        overlayHwnd = null;
        overlayReady = false;
        virtualX = -1;
        virtualY = -1;
    }

    /// Move the ghost cursor to a screenshot-space coordinate (same scaling and
    /// clamping as the real `moveCursor`), never touching the system pointer.
    private void virtualMoveTo(int x, int y)
    {
        if (computerUseCancelled()) return;
        if (computerUseVirtualPointerBySetting && overlayThread is null) startVirtualOverlay();
        const point = screenPointFor(x, y);
        virtualX = point[0];
        virtualY = point[1];
        if (overlayHwnd !is null)
            PostMessageW(overlayHwnd, WM_APP_MOVE_CURSOR,
                cast(WPARAM) virtualX, cast(LPARAM) virtualY);
    }

    /// Hide the ghost cursor at once (used when a computer call ends), so the
    /// virtual pointer never sits on screen after the agent stops acting.
    private void virtualHideOverlay()
    {
        if (overlayHwnd !is null)
            PostMessageW(overlayHwnd, WM_APP_HIDE_CURSOR, 0, 0);
    }

    /// The window posted input is aimed at: an explicit `focus` target, else the
    /// window under the ghost cursor, else the foreground window.
    /// True when `hwnd` belongs to this process (Aurora's own window). Posted
    /// input must never be aimed here: it makes the agent act on its own UI - a
    /// mis-aimed `type` was inserting text into the chat input instead of the
    /// target app.
    private bool isOwnProcessWindow(void* hwnd)
    {
        if (hwnd is null) return false;
        uint pid;
        GetWindowThreadProcessId(hwnd, &pid);
        return pid == GetCurrentProcessId();
    }

    /// The window posted input is aimed at: an explicit `focus` target, else the
    /// window under the ghost cursor, else the foreground window. Aurora's own
    /// window is always skipped, so posted input can never land in this app.
    private void* virtualTargetWindow()
    {
        return targetUsable(virtualTargetHwnd) ? virtualTargetHwnd : null;
    }

    /// Posting acknowledges queue delivery only; applications may ignore it.
    private bool virtualPostMouse(uint msg, ushort buttonFlags, void* receiver = null)
    {
        if (computerUseCancelled() && msg != WM_LBUTTONUP && msg != WM_RBUTTONUP && msg != WM_MBUTTONUP)
            return false;
        auto hwnd = receiver is null ? virtualTargetWindow() : receiver;
        if (!targetUsable(hwnd))
        {
            computerUseInputError = "Error: no valid virtual mouse target. Nothing was posted.";
            return false;
        }
        POINT point;
        point.x = virtualX;
        point.y = virtualY;
        if (!ScreenToClient(hwnd, &point))
        {
            computerUseInputError = "Error: virtual mouse coordinates could not be mapped to the target. Nothing was posted.";
            return false;
        }
        const lp = cast(LPARAM) ((point.x & 0xFFFF) | ((point.y & 0xFFFF) << 16));
        if (!PostMessageW(hwnd, msg, buttonFlags, lp))
        {
            computerUseInputError = "Error: Windows refused posted mouse input. The action is unverified.";
            return false;
        }
        return true;
    }

    private ushort buttonFlagFor(DWORD down)
    {
        if (down == MOUSEEVENTF_RIGHTDOWN) return MK_RBUTTON;
        if (down == MOUSEEVENTF_MIDDLEDOWN) return MK_MBUTTON;
        return MK_LBUTTON;
    }

    private uint downMsgFor(DWORD down)
    {
        if (down == MOUSEEVENTF_RIGHTDOWN) return WM_RBUTTONDOWN;
        if (down == MOUSEEVENTF_MIDDLEDOWN) return WM_MBUTTONDOWN;
        return WM_LBUTTONDOWN;
    }

    private uint upMsgFor(DWORD down)
    {
        if (down == MOUSEEVENTF_RIGHTDOWN) return WM_RBUTTONUP;
        if (down == MOUSEEVENTF_MIDDLEDOWN) return WM_MBUTTONUP;
        return WM_LBUTTONUP;
    }

    private bool virtualClickAt(int x, int y, int count, void* namedTarget,
        DWORD down, DWORD up)
    {
        auto target = noteClickTarget(x, y);
        if (target is null && namedTarget !is null)
        {
            // A named target that another window covers (this app in front, a
            // popup over the point) still receives posted input: the message
            // goes to the window the caller named, so occlusion cannot
            // misroute it. The point must still fall inside that window.
            const mapped = screenPointFor(x, y);
            int wx, wy, ww, wh;
            if (windowRectOf(namedTarget, wx, wy, ww, wh) &&
                mapped[0] >= wx && mapped[0] <= wx + ww &&
                mapped[1] >= wy && mapped[1] <= wy + wh)
                target = namedTarget;
        }
        if (target is null) return false;
        virtualMoveTo(x, y);
        POINT point;
        point.x = virtualX;
        point.y = virtualY;
        auto receiver = WindowFromPoint(point);
        // Nothing usable under the point means only the named window itself is
        // left; post there instead of refusing the click the caller scoped.
        if (!targetUsable(receiver)) receiver = target;
        Thread.sleep(msecs(30));
        foreach (i; 0 .. count)
        {
            const pressed = virtualPostMouse(downMsgFor(down), buttonFlagFor(down), receiver);
            const released = virtualPostMouse(upMsgFor(down), 0, receiver);
            if (!pressed || !released) return false;
            if (i + 1 < count) Thread.sleep(msecs(60));
        }
        return true;
    }

    private bool virtualDrag(int x1, int y1, int x2, int y2, int durationMs,
        string button)
    {
        DWORD down = MOUSEEVENTF_LEFTDOWN;
        if (button == "right") down = MOUSEEVENTF_RIGHTDOWN;
        else if (button == "middle" || button == "wheel")
            down = MOUSEEVENTF_MIDDLEDOWN;
        if (noteClickTarget(x1, y1) is null) return false;
        virtualMoveTo(x1, y1);
        Thread.sleep(msecs(40));
        if (!virtualPostMouse(downMsgFor(down), buttonFlagFor(down))) return false;
        Thread.sleep(msecs(40));
        int steps = durationMs / 16;
        if (steps < 2) steps = 2;
        if (steps > 150) steps = 150;
        bool complete = true;
        foreach (i; 1 .. steps + 1)
        {
            if (computerUseStopReason() !is null) { complete = false; break; }
            const t = cast(double) i / steps;
            virtualMoveTo(cast(int) (x1 + (x2 - x1) * t),
                cast(int) (y1 + (y2 - y1) * t));
            if (!virtualPostMouse(WM_MOUSEMOVE, buttonFlagFor(down)))
            {
                complete = false;
                break;
            }
            Thread.sleep(msecs(16));
        }
        const released = virtualPostMouse(upMsgFor(down), 0);
        return complete && released;
    }

    private bool virtualWheel(int amount)
    {
        if (computerUseCancelled()) return false;
        auto hwnd = virtualTargetWindow();
        if (hwnd is null) return false;
        const lp = cast(LPARAM)
            ((virtualX & 0xFFFF) | ((virtualY & 0xFFFF) << 16));
        const wp = cast(WPARAM) ((amount & 0xFFFF) << 16);
        return PostMessageW(hwnd, WM_MOUSEWHEEL, wp, lp) != 0;
    }

    private bool virtualChar(ushort unit)
    {
        if (computerUseCancelled()) return false;
        auto hwnd = virtualTargetWindow();
        const accepted = hwnd !is null && PostMessageW(hwnd, WM_CHAR, cast(WPARAM) unit, 1) != 0;
        if (!accepted) computerUseInputError = "Error: background text was not completely queued. No native fallback was attempted.";
        return accepted;
    }

    private bool virtualKeyEvent(int vk, bool up)
    {
        if (!up && computerUseCancelled()) return false;
        auto hwnd = virtualTargetWindow();
        const lp = up ? cast(LPARAM) 0xC0000001 : cast(LPARAM) 1;
        const accepted = hwnd !is null && PostMessageW(hwnd, up ? WM_KEYUP : WM_KEYDOWN,
            cast(WPARAM) (vk & 0xFF), lp) != 0;
        if (!accepted) computerUseInputError = "Error: background key events were not completely queued. No native fallback was attempted.";
        return accepted;
    }

    private bool virtualTypeText(string text)
    {
        foreach (dchar c; text)
        {
            if (c == '\n')
            {
                if (!virtualKeyEvent(0x0D, false) || !virtualKeyEvent(0x0D, true)) return false;
                continue;
            }
            if (c == '\r') continue;
            if (c == '\t')
            {
                if (!virtualKeyEvent(0x09, false) || !virtualKeyEvent(0x09, true)) return false;
                continue;
            }
            foreach (unit; utf16Units(c)) if (!virtualChar(unit)) return false;
        }
        return true;
    }

    private bool virtualChord(ushort[] modifiers, ushort vk)
    {
        bool accepted = true;
        foreach (modifier; modifiers) if (!virtualKeyEvent(modifier, false)) accepted = false;
        if (accepted && !virtualKeyEvent(vk, false)) accepted = false;
        // Always release successfully queued modifiers, including on failure.
        if (!virtualKeyEvent(vk, true)) accepted = false;
        foreach_reverse (modifier; modifiers) if (!virtualKeyEvent(modifier, true)) accepted = false;
        return accepted;
    }

    /// One downscaled, top-down RGB frame plus its pixel dimensions. `ok` is
    /// false with an explanatory `error` when capture is not possible.
    private struct Capture
    {
        bool ok;
        string error;
        int width;
        int height;
        ubyte[] rgb;
        /// Native pixel dimensions of the captured area before the delivery
        /// downscale; 0 when the frame is delivered at native size.
        int nativeWidth;
        int nativeHeight;
        /// Desktop pixel the image's (0,0) pixel maps to. A window-scoped
        /// frame starts at that window's own origin, so input read off the
        /// image is shifted by this before it reaches the real desktop.
        int originX;
        int originY;
        /// Window the frame shows (null for the whole desktop) and its title,
        /// so the caption can say what the image actually depicts.
        void* window;
        string windowLabel;
    }

    /// Desktop origin of the frame the model is working from. Set whenever a
    /// frame is delivered; input coordinates are image pixels plus this origin.
    private __gshared int computerUseFrameOriginX;
    private __gshared int computerUseFrameOriginY;
    /// Pixel size of that frame. A point outside it is a misread: clamping it
    /// to the screen edge would move the pointer somewhere the model never saw
    /// (the screen origin, i.e. whatever window happens to be there).
    private __gshared int computerUseFrameWidth;
    private __gshared int computerUseFrameHeight;
    /// Native pixel size of that frame before its delivery downscale. Input
    /// coordinates are read in the delivered image's space and scaled back to
    /// native pixels by this ratio.
    private __gshared int computerUseFrameNativeWidth;
    private __gshared int computerUseFrameNativeHeight;

    /// Longest edge of a frame delivered to the model. The attached image is
    /// what the model reads coordinates from, and the vision pipeline resizes
    /// anything above its inline budget (screenshotimage.d `inlineImageMaxEdge`).
    /// Capturing at the desktop's native 1920px+ size let that resize happen in
    /// transit: the model aimed in the resized image's pixel grid while clicks
    /// were interpreted as native pixels, landing on a neighbouring tab (the
    /// missed Legacy-tab clicks). Downscale here to the same budget and map
    /// input through the exact native/delivered ratio instead, so the frame the
    /// model reads is the frame its coordinates are read in.
    private enum int captureMaxEdge = inlineImageMaxEdge;

    /// Translate a point read off the delivered frame into a real desktop
    /// point: the image pixel scaled by the frame's native/delivered ratio plus
    /// the frame's own origin, clamped to the screen. This is the one mapping
    /// every pointer, click and window lookup uses, so the ghost cursor and the
    /// click it stands for can never disagree.
    private int[2] screenPointFor(int x, int y)
    {
        const width = GetSystemMetrics(SM_CXSCREEN);
        const height = GetSystemMetrics(SM_CYSCREEN);
        const frameW = computerUseFrameWidth;
        const frameH = computerUseFrameHeight;
        const nativeW = computerUseFrameNativeWidth > 0
            ? computerUseFrameNativeWidth : frameW;
        const nativeH = computerUseFrameNativeHeight > 0
            ? computerUseFrameNativeHeight : frameH;
        long realX = cast(long) computerUseFrameOriginX;
        long realY = cast(long) computerUseFrameOriginY;
        if (frameW > 0 && nativeW > 0 && nativeW != frameW)
            realX += (cast(long) x * nativeW + frameW / 2) / frameW;
        else
            realX += x;
        if (frameH > 0 && nativeH > 0 && nativeH != frameH)
            realY += (cast(long) y * nativeH + frameH / 2) / frameH;
        else
            realY += y;
        if (realX < 0) realX = 0;
        else if (realX > width - 1) realX = width - 1;
        if (realY < 0) realY = 0;
        else if (realY > height - 1) realY = height - 1;
        return [cast(int) realX, cast(int) realY];
    }

    /// Whether a point names a pixel of the current frame. Before the first
    /// frame the session works directly in desktop pixels, so an unknown frame
    /// size falls back to the screen.
    private bool pointInFrame(int x, int y)
    {
        int width = computerUseFrameWidth;
        int height = computerUseFrameHeight;
        if (width <= 0 || height <= 0)
        {
            width = GetSystemMetrics(SM_CXSCREEN);
            height = GetSystemMetrics(SM_CYSCREEN);
        }
        return x >= 0 && y >= 0 && x < width && y < height;
    }

    private string frameBoundsRefusal(string action, int x, int y)
    {
        int width = computerUseFrameWidth;
        int height = computerUseFrameHeight;
        if (width <= 0 || height <= 0)
        {
            width = GetSystemMetrics(SM_CXSCREEN);
            height = GetSystemMetrics(SM_CYSCREEN);
        }
        return "Error: " ~ action ~ " at " ~ to!string(x) ~ "," ~ to!string(y) ~
            " is outside the " ~ to!string(width) ~ "x" ~ to!string(height) ~
            " frame you were shown. Nothing was sent. Read the latest frame " ~
            "and aim inside it.";
    }

    /// Capture the screen at native pixels. With a positive region (desktop
    /// pixels x,y,w,h) only that sub-rectangle is returned at native resolution,
    /// a magnified detail crop. Main frames are downscaled for delivery by
    /// `fitCaptureForDelivery`.
    private Capture captureScreen(int rx = -1, int ry = -1, int rw = 0,
        int rh = 0)
    {
        Capture capture;
        const width = GetSystemMetrics(SM_CXSCREEN);
        const height = GetSystemMetrics(SM_CYSCREEN);
        if (width <= 0 || height <= 0)
        {
            capture.error = "Error: could not determine the screen size.";
            return capture;
        }

        // Whole-screen native capture through the shared GDI helper
        // (aurora.platform.gdi); the DIB/RGBA plumbing lives there now.
        static ScreenCapture screen;
        if (screen is null || screen.width() != width ||
            screen.height() != height)
        {
            screen = new ScreenCapture(width, height);
            screen.capturePrimaryScreen();
        }
        auto pixels = screen.captureFrame();
        if (pixels is null || pixels.length < cast(size_t) width * height * 4)
        {
            capture.error = "Error: screen capture failed.";
            return capture;
        }

        int srcX = 0;
        int srcY = 0;
        int srcW = width;
        int srcH = height;
        if (rw > 0 && rh > 0)
        {
            srcX = rx;
            srcY = ry;
            srcW = rw;
            srcH = rh;
            if (srcX < 0) srcX = 0;
            if (srcY < 0) srcY = 0;
            if (srcX > width - 1) srcX = width - 1;
            if (srcY > height - 1) srcY = height - 1;
            if (srcX + srcW > width) srcW = width - srcX;
            if (srcY + srcH > height) srcH = height - srcY;
            if (srcW < 1) srcW = 1;
            if (srcH < 1) srcH = 1;
        }

        auto rgb = new ubyte[cast(size_t) srcW * srcH * 3];
        foreach (oy; 0 .. srcH)
        {
            const sy = srcY + oy;
            foreach (ox; 0 .. srcW)
            {
                const sx = srcX + ox;
                const src = (cast(size_t) sy * width + sx) * 4;
                const dst = (cast(size_t) oy * srcW + ox) * 3;
                rgb[dst] = pixels[src];         // R
                rgb[dst + 1] = pixels[src + 1]; // G
                rgb[dst + 2] = pixels[src + 2]; // B
            }
        }
        capture.ok = true;
        capture.width = srcW;
        capture.height = srcH;
        capture.rgb = rgb;
        capture.originX = srcX;
        capture.originY = srcY;
        return capture;
    }

    /// Downscale a captured frame so the attached image fits the model's inline
    /// vision budget, keeping the native size so input coordinates read off the
    /// delivered image map back exactly. `width`/`height` become the delivered
    /// image's pixel space - the space the model reads and names coordinates in.
    private Capture fitCaptureForDelivery(Capture capture)
    {
        capture.nativeWidth = capture.width;
        capture.nativeHeight = capture.height;
        if (!capture.ok || captureMaxEdge <= 0 || capture.width <= 1 ||
            capture.height <= 1)
            return capture;
        const maxEdge = capture.width > capture.height
            ? capture.width : capture.height;
        if (maxEdge <= captureMaxEdge) return capture;
        const scale = cast(double) captureMaxEdge / maxEdge;
        int outW = cast(int) (capture.width * scale + 0.5);
        int outH = cast(int) (capture.height * scale + 0.5);
        if (outW < 1) outW = 1;
        if (outH < 1) outH = 1;
        if (outW > capture.width) outW = capture.width;
        if (outH > capture.height) outH = capture.height;
        auto rgb = new ubyte[cast(size_t) outW * outH * 3];
        // Area-average each native block so dense UI text stays readable.
        foreach (oy; 0 .. outH)
        {
            const sy0 = cast(int) ((cast(long) oy * capture.height) / outH);
            int sy1 = cast(int) ((cast(long) (oy + 1) * capture.height) / outH);
            if (sy1 <= sy0) sy1 = sy0 + 1;
            if (sy1 > capture.height) sy1 = capture.height;
            foreach (ox; 0 .. outW)
            {
                const sx0 = cast(int) ((cast(long) ox * capture.width) / outW);
                int sx1 = cast(int) ((cast(long) (ox + 1) * capture.width) / outW);
                if (sx1 <= sx0) sx1 = sx0 + 1;
                if (sx1 > capture.width) sx1 = capture.width;
                long r, g, b;
                foreach (sy; sy0 .. sy1)
                {
                    const row = cast(size_t) sy * capture.width;
                    foreach (sx; sx0 .. sx1)
                    {
                        const src = (row + sx) * 3;
                        r += capture.rgb[src];
                        g += capture.rgb[src + 1];
                        b += capture.rgb[src + 2];
                    }
                }
                const count = cast(long) (sy1 - sy0) * (sx1 - sx0);
                const dst = (cast(size_t) oy * outW + ox) * 3;
                rgb[dst] = cast(ubyte) (r / count);
                rgb[dst + 1] = cast(ubyte) (g / count);
                rgb[dst + 2] = cast(ubyte) (b / count);
            }
        }
        capture.width = outW;
        capture.height = outH;
        capture.rgb = rgb;
        return capture;
    }

    /// True when every sampled pixel of a BGRA frame is identical, i.e. the
    /// window did not actually render itself. PrintWindow leaves such buffers
    /// uniformly zero on apps that draw through a composition surface.
    private bool uniformWindowFrame(const(ubyte)* bgra, int width, int height)
    {
        const count = cast(size_t) width * height;
        if (count == 0) return true;
        const stride = count / 4096 > 0 ? count / 4096 : 1;
        const blue = bgra[0];
        const green = bgra[1];
        const red = bgra[2];
        for (size_t i = stride; i < count; i += stride)
            if (bgra[i * 4] != blue || bgra[i * 4 + 1] != green ||
                bgra[i * 4 + 2] != red)
                return false;
        return true;
    }

    /// Capture a window's own rendered pixels with PrintWindow, so a window
    /// that another app covers still produces its own picture instead of that
    /// app's. Returns not-ok when the window does not render itself; the caller
    /// then falls back to the window rectangle on screen.
    private Capture captureWindowContent(void* hwnd)
    {
        Capture capture;
        capture.window = hwnd;
        capture.windowLabel = windowTitleOf(hwnd);
        int x, y, w, h;
        if (!windowRectOf(hwnd, x, y, w, h))
        {
            capture.error = "Error: the window \"" ~ capture.windowLabel ~
                "\" has no usable area (it may be minimized). Restore it, or " ~
                "pass full_screen:true.";
            return capture;
        }
        capture.originX = x;
        capture.originY = y;
        auto screenDc = GetDC(null);
        if (screenDc is null)
        {
            capture.error = "Error: cannot access the desktop.";
            return capture;
        }
        scope (exit) ReleaseDC(null, screenDc);
        auto memDc = CreateCompatibleDC(screenDc);
        if (memDc is null)
        {
            capture.error = "Error: cannot allocate a capture buffer.";
            return capture;
        }
        scope (exit) DeleteDC(memDc);
        BITMAPINFO info;
        info.bmiHeader.biSize = BITMAPINFOHEADER.sizeof;
        info.bmiHeader.biWidth = w;
        info.bmiHeader.biHeight = -h; // top-down rows
        info.bmiHeader.biPlanes = 1;
        info.bmiHeader.biBitCount = 32;
        info.bmiHeader.biCompression = 0; // BI_RGB
        void* bits;
        auto bitmap = CreateDIBSection(memDc, &info, 0, &bits, null, 0);
        if (bitmap is null || bits is null)
        {
            capture.error = "Error: cannot allocate a capture buffer.";
            return capture;
        }
        scope (exit) DeleteObject(bitmap);
        auto previous = SelectObject(memDc, bitmap);
        scope (exit)
        {
            if (previous !is null) SelectObject(memDc, previous);
        }
        memset(bits, 0, cast(size_t) w * h * 4);
        // PW_RENDERFULLCONTENT: also render surfaces that the legacy
        // WM_PRINT path leaves blank (DWM/DirectComposition clients).
        if (PrintWindow(hwnd, memDc, 2) == 0)
        {
            capture.error = "Error: the window \"" ~ capture.windowLabel ~
                "\" did not render itself.";
            return capture;
        }
        auto source = cast(const(ubyte)*) bits;
        if (uniformWindowFrame(source, w, h))
        {
            capture.error = "Error: the window \"" ~ capture.windowLabel ~
                "\" returned a blank picture.";
            return capture;
        }
        auto rgb = new ubyte[cast(size_t) w * h * 3];
        foreach (i; 0 .. cast(size_t) w * h)
        {
            rgb[i * 3] = source[i * 4 + 2];
            rgb[i * 3 + 1] = source[i * 4 + 1];
            rgb[i * 3 + 2] = source[i * 4];
        }
        capture.ok = true;
        capture.width = w;
        capture.height = h;
        capture.rgb = rgb;
        return capture;
    }

    /// The window a screenshot shows when the caller names none.
    private __gshared void* defaultCaptureWindowResult;

    private extern (Windows) int defaultCaptureProc(void* hwnd, LPARAM)
    {
        try
        {
            if (!IsWindowVisible(hwnd) || IsIconic(hwnd)) return 1;
            if (isOwnProcessWindow(hwnd)) return 1;
            if (windowTitleOf(hwnd).length == 0) return 1;
            int x, y, w, h;
            if (!windowRectOf(hwnd, x, y, w, h)) return 1;
            defaultCaptureWindowResult = hwnd;
            return 0; // EnumWindows is z-ordered: the first hit is topmost.
        }
        catch (Throwable) {}
        return 1;
    }

    /// Window a screenshot defaults to: the committed input target, else the
    /// foreground window, else the topmost window of another app. Deliberately
    /// never "everything": an unrelated desktop in the frame is what made
    /// captures at an arbitrary moment misleading.
    private void* defaultCaptureWindow()
    {
        if (targetUsable(computerUseFocusTarget) &&
            IsIconic(computerUseFocusTarget) == 0)
            return computerUseFocusTarget;
        auto foreground = GetForegroundWindow();
        if (foreground !is null && !isOwnProcessWindow(foreground) &&
            IsWindow(foreground) != 0 && IsWindowVisible(foreground) != 0 &&
            IsIconic(foreground) == 0)
            return foreground;
        defaultCaptureWindowResult = null;
        EnumWindows(cast(void*) &defaultCaptureProc, 0);
        return defaultCaptureWindowResult;
    }

    /// One top-level window the model can name when it asks for a capture.
    private struct VisibleWindow
    {
        void* hwnd;
        string title;
        string app;
        int width;
        int height;
        bool minimized;
        bool own;
    }

    private __gshared VisibleWindow[] visibleWindows;

    /// Executable name (without .exe) of the window's process, for app-name
    /// filtering. Empty when the process cannot be queried (e.g. elevated).
    private string processNameOf(void* hwnd)
    {
        uint pid;
        GetWindowThreadProcessId(hwnd, &pid);
        if (pid == 0) return "";
        auto process = OpenProcess(0x1000 /*PROCESS_QUERY_LIMITED_INFORMATION*/,
            0, pid);
        if (process is null) return "";
        scope (exit) CloseHandle(process);
        wchar[1024] buffer;
        uint size = cast(uint) buffer.length;
        if (QueryFullProcessImageNameW(process, 0, buffer.ptr, &size) == 0)
            return "";
        return stripExtension(baseName(to!string(buffer[0 .. size])));
    }

    private extern (Windows) int collectVisibleWindowProc(void* hwnd, LPARAM)
    {
        try
        {
            if (!IsWindowVisible(hwnd)) return 1;
            if (visibleWindows.length >= 24) return 0;
            const title = windowTitleOf(hwnd);
            if (title.length == 0) return 1;
            VisibleWindow entry;
            entry.hwnd = hwnd;
            entry.title = title;
            entry.app = processNameOf(hwnd);
            entry.minimized = IsIconic(hwnd) != 0;
            entry.own = isOwnProcessWindow(hwnd);
            RECT rect;
            if (GetWindowRect(hwnd, &rect) != 0)
            {
                entry.width = cast(int) (rect.right - rect.left);
                entry.height = cast(int) (rect.bottom - rect.top);
            }
            visibleWindows ~= entry;
        }
        catch (Throwable) {}
        return 1;
    }

    /// The visible top-level windows, topmost first, so the agent chooses the
    /// capture target from the actual candidates instead of a hidden pick.
    private string windowListText(void* suggested = null, string appFilter = "",
        string titleFilter = "")
    {
        visibleWindows.length = 0;
        EnumWindows(cast(void*) &collectVisibleWindowProc, 0);
        const appNeedle = windowMatchKey(appFilter);
        const titleNeedle = windowMatchKey(titleFilter);
        VisibleWindow[] matches;
        foreach (entry; visibleWindows)
        {
            if (appNeedle.length &&
                indexOf(windowMatchKey(entry.app), appNeedle) < 0) continue;
            if (titleNeedle.length &&
                indexOf(windowMatchKey(entry.title), titleNeedle) < 0) continue;
            matches ~= entry;
        }
        if (matches.length == 0)
        {
            auto filterText = appender!string();
            if (appNeedle.length) filterText.put("app \"" ~ appFilter ~ "\"");
            if (titleNeedle.length)
            {
                if (filterText.data.length) filterText.put(" and ");
                filterText.put("title \"" ~ titleFilter ~ "\"");
            }
            if (filterText.data.length)
                return "No visible window matches " ~ filterText.data ~
                    " among " ~ to!string(visibleWindows.length) ~
                    " visible windows; try a broader window/title or app filter.";
            return "No visible titled windows; capture everything with " ~
                "`full_screen:true`.";
        }
        auto text = appender!string();
        text.put("Visible windows (topmost first): ");
        foreach (index, entry; matches)
        {
            if (index > 0) text.put("; ");
            text.put(to!string(index + 1) ~ ". \"" ~ entry.title ~ "\"");
            if (entry.app.length) text.put(" [" ~ entry.app ~ "]");
            if (entry.minimized) text.put(" (minimized)");
            else if (entry.width > 0 && entry.height > 0)
                text.put(" " ~ to!string(entry.width) ~ "x" ~
                    to!string(entry.height));
            if (entry.hwnd is suggested) text.put(" (suggested)");
            else if (entry.own) text.put(" (this app)");
        }
        if (matches.length < visibleWindows.length)
            text.put(" (filtered from " ~ to!string(visibleWindows.length) ~
                " visible windows)");
        text.put(". Name one by its title in `window`/`title`, or by its " ~
            "[app] name in `app`; capture everything with `full_screen:true`.");
        return text.data;
    }

    /// Topmost visible window whose process name contains `app`
    /// (case-insensitive). Used by app-filtered capture and by input actions that
    /// target an app instead of a title that changes on navigation.
    private void* findTopWindowByApp(string app)
    {
        const needle = windowMatchKey(app);
        if (needle.length == 0) return null;
        visibleWindows.length = 0;
        EnumWindows(cast(void*) &collectVisibleWindowProc, 0);
        foreach (entry; visibleWindows)
            if (indexOf(windowMatchKey(entry.app), needle) >= 0)
                return entry.hwnd;
        return null;
    }

    /// What a delivered frame depicts. `window` null means the whole desktop.
    private struct FrameView
    {
        void* window;
        string windowLabel;
        int originX;
        int originY;
        bool restored;
    }

    /// A minimized window is not composed, so it has no pixels to capture, and a
    /// window-scoped route cannot click its taskbar button. Restore it here
    /// without activating it: `screen` promises never to change focus.
    /// Returns true when the window was minimized and is now shown.
    private bool showMinimizedForCapture(void* hwnd)
    {
        if (hwnd is null || IsIconic(hwnd) == 0) return false;
        ShowWindow(hwnd, SW_SHOWNOACTIVATE);
        if (IsIconic(hwnd) != 0) ShowWindow(hwnd, SW_RESTORE);
        if (IsIconic(hwnd) != 0) return false;
        // Return as soon as the restored window is actually visible instead of
        // sleeping a fixed interval before every minimized-window capture.
        const deadline = MonoTime.currTime + msecs(80);
        while (!IsWindowVisible(hwnd) && MonoTime.currTime < deadline)
            Thread.sleep(msecs(2));
        return true;
    }

    /// Resolve the window a `screen` call shows. Returns false with `problem`
    /// only when the caller explicitly named a window that cannot be captured;
    /// without a name the desktop is a legitimate fallback.
    private string observationFallbackHint()
    {
        return "Pass full_screen:true for the whole desktop, or name another window.";
    }

    /// Resolve a caller-named window: a title substring first, then the `[app]`
    /// identifier the window list prints in brackets. A value copied from
    /// `list_windows` therefore names a window whether the caller passed the
    /// quoted title or the bracketed app token, instead of dead-ending on its
    /// own candidate list.
    private void* findNamedWindow(string name)
    {
        const needle = strip(toLower(name));
        if (!needle.length) return null;
        auto hwnd = findTopWindow(needle);
        if (hwnd is null) hwnd = findTopWindowByApp(needle);
        return hwnd;
    }

    private bool resolveFrameWindow(string explicitTitle, string appFilter,
        out FrameView view, out string problem)
    {
        view = FrameView.init;
        problem = null;
        void* hwnd;
        if (explicitTitle.length)
        {
            hwnd = findNamedWindow(explicitTitle);
            if (hwnd is null)
            {
                // Never dead-end on a guessed title: the candidates are the
                // answer the caller needed, so return them with the failure.
                problem = "Error: no visible window matches \"" ~ explicitTitle ~
                    "\" as a title or app. " ~ windowListText();
                return false;
            }
            if (IsIconic(hwnd) != 0)
            {
                view.restored = showMinimizedForCapture(hwnd);
                if (!view.restored)
                {
                    problem = "Error: window \"" ~ windowTitleOf(hwnd) ~
                        "\" is minimized and Windows refused to restore it, so " ~
                        "it has no picture to capture. " ~
                        observationFallbackHint();
                    return false;
                }
            }
        }
        else if (appFilter.length)
        {
            hwnd = findTopWindowByApp(appFilter);
            if (hwnd is null)
            {
                problem = "Error: no visible window belongs to app \"" ~
                    appFilter ~ "\". " ~ windowListText();
                return false;
            }
            if (IsIconic(hwnd) != 0)
            {
                view.restored = showMinimizedForCapture(hwnd);
                if (!view.restored)
                {
                    problem = "Error: the window of app \"" ~ appFilter ~
                        "\" is minimized and Windows refused to restore it, so " ~
                        "it has no picture to capture. " ~
                        observationFallbackHint();
                    return false;
                }
            }
        }
        else hwnd = defaultCaptureWindow();
        if (hwnd is null) return true;
        if (IsIconic(hwnd) != 0) return true;
        int x, y, w, h;
        if (!windowRectOf(hwnd, x, y, w, h)) return true;
        view.window = hwnd;
        view.windowLabel = windowTitleOf(hwnd);
        view.originX = x;
        view.originY = y;
        return true;
    }

    /// The model-facing capture: the target window's own pixels by default, a
    /// native-resolution desktop region when one is requested, and the whole
    /// desktop only when the caller explicitly asked for it.
    private Capture captureFrameView(FrameView view, bool fullScreen,
        int rx = -1, int ry = -1, int rw = 0, int rh = 0)
    {
        // A region is given in the current frame's pixel space - the image the
        // model just read - and is sampled from native pixels at 1:1. The crop
        // becomes the current frame (screenshotResult records it), so a point
        // read in the magnified crop can be clicked directly.
        if (rw > 0 && rh > 0)
        {
            int dx = rx, dy = ry, dw = rw, dh = rh;
            if (computerUseFrameWidth > 0 && computerUseFrameNativeWidth > 0 &&
                computerUseFrameHeight > 0 && computerUseFrameNativeHeight > 0)
            {
                const fw = computerUseFrameWidth;
                const fh = computerUseFrameHeight;
                const nw = computerUseFrameNativeWidth;
                const nh = computerUseFrameNativeHeight;
                dx = computerUseFrameOriginX +
                    cast(int) ((cast(long) rx * nw + fw / 2) / fw);
                dy = computerUseFrameOriginY +
                    cast(int) ((cast(long) ry * nh + fh / 2) / fh);
                dw = cast(int) ((cast(long) rw * nw + fw / 2) / fw);
                dh = cast(int) ((cast(long) rh * nh + fh / 2) / fh);
                if (dw < 1) dw = 1;
                if (dh < 1) dh = 1;
            }
            return captureScreen(dx, dy, dw, dh);
        }
        if (!fullScreen && view.window !is null)
        {
            auto window = captureWindowContent(view.window);
            if (window.ok) return window;
            // Some GPU-rendered windows refuse to render themselves; grabbing
            // their rectangle off the screen is still window-scoped, unlike the
            // whole desktop.
            int x, y, w, h;
            if (windowRectOf(view.window, x, y, w, h))
            {
                auto area = captureScreen(x, y, w, h);
                if (area.ok)
                {
                    area.window = view.window;
                    area.windowLabel = view.windowLabel;
                    return area;
                }
            }
            return window;
        }
        return captureScreen();
    }

    /// Whole-frame fingerprint used to detect that "something changed". Every
    /// byte participates: sampling ~4096 points missed small but real changes
    /// (a spinner, a loading label) and reported a changed screen as unchanged.
    private ulong frameSignature(in ubyte[] rgb)
    {
        ulong hash = 1469598103934665603UL;
        foreach (b; rgb)
        {
            hash ^= b;
            hash *= 1099511628211UL;
        }
        return hash;
    }

    /// Pixels that differ noticeably (sum |dRGB| > 24) between two same-size
    /// frames. Denser than `frameSignature`, which samples ~4096 points: a small
    /// UI change (a loading label becoming "PRESS ANY KEY") moves only a few
    /// hundred pixels and slipped between that hash's samples, so
    /// `wait_for_change` timed out on a screen that HAD changed.
    private size_t frameChangeCount(int width, int height, in ubyte[] a,
        in ubyte[] b)
    {
        if (a.length != b.length || a.length < 3) return size_t.max;
        size_t changed;
        const pixels = width * height;
        foreach (i; 0 .. pixels)
        {
            const p = i * 3;
            const delta = absolute(cast(int) a[p] - b[p]) +
                absolute(cast(int) a[p + 1] - b[p + 1]) +
                absolute(cast(int) a[p + 2] - b[p + 2]);
            if (delta > 24) ++changed;
        }
        return changed;
    }

    /// A frame counts as changed once this many pixels differ. Low enough to
    /// catch a small label, high enough to ignore a stray artifact.
    private enum size_t frameChangeThreshold = 16;

    /// Post-action evidence: the window the action went to, never the whole
    /// desktop unless no window can be resolved.
    private ComputerUseResult screenshotResult(string prefix)
    {
        // A batch's screenshot must show the window the batch was scoped to,
        // even if its title changed during the steps.
        if (computerUseBatchTarget !is null)
        {
            if (!targetUsable(computerUseBatchTarget))
                return failedResult("Error: the batch target window closed before the screenshot.");
            FrameView view;
            view.window = computerUseBatchTarget;
            view.windowLabel = windowTitleOf(computerUseBatchTarget);
            return screenshotResult(prefix, view, false);
        }
        FrameView view;
        string problem;
        if (!resolveFrameWindow(_desktopInputWindow, "", view, problem)) return failedResult(problem);
        return screenshotResult(prefix, view, false);
    }

    private ComputerUseResult screenshotResult(string prefix, FrameView view,
        bool fullScreen, int rx = -1, int ry = -1, int rw = 0, int rh = 0)
    {
        if (!experimentalScreenCaptureEnabled() || computerUseAbortActive() || computerUseCancelled())
            return failedResult("Error: screen capture was disabled or stopped before capture.");
        if ((fullScreen || view.window is null) && !_threadComputerContext.desktop.fullDesktop &&
            !_threadComputerContext.desktop.capture)
            return failedResult(desktopPolicyRefusalPrefix ~ "No scoped window is available; do not fall back to the whole desktop.");
        auto capture = captureFrameView(view, fullScreen, rx, ry, rw, rh);
        if (!capture.ok) return failedResult(capture.error);
        if (!experimentalScreenCaptureEnabled() || computerUseAbortActive() || computerUseCancelled())
            return failedResult("Error: screen capture was disabled or stopped during capture.");
        const region = rw > 0 && rh > 0;
        if (region && capture.width >= 32 && capture.height >= 32)
        {
            desktopClickProgress.reset();
            desktopDragProgress.reset();
        }
        // Every delivered frame defines the pixel space the next input is read
        // in: the point the model names is a pixel of the attached image. Main
        // frames are delivered at the vision budget and mapped back through
        // their native/delivered ratio. A region crop is native resolution and
        // becomes the frame itself, so points read in the magnified crop are
        // already 1:1 desktop pixels.
        if (region)
        {
            computerUseFrameOriginX = capture.originX;
            computerUseFrameOriginY = capture.originY;
            computerUseFrameWidth = capture.width;
            computerUseFrameHeight = capture.height;
            computerUseFrameNativeWidth = capture.width;
            computerUseFrameNativeHeight = capture.height;
        }
        else
        {
            capture = fitCaptureForDelivery(capture);
            computerUseFrameOriginX = capture.originX;
            computerUseFrameOriginY = capture.originY;
            computerUseFrameWidth = capture.width;
            computerUseFrameHeight = capture.height;
            computerUseFrameNativeWidth = capture.nativeWidth;
            computerUseFrameNativeHeight = capture.nativeHeight;
        }
        return screenshotCaptureResult(prefix, capture, rx, ry, rw, rh);
    }

    private ComputerUseResult screenshotCaptureResult(string prefix,
        in Capture capture, int rx = -1, int ry = -1, int rw = 0, int rh = 0)
    {
        auto jpeg = encodeScreenshotJpeg(capture.width, capture.height,
            capture.rgb);
        const screenW = GetSystemMetrics(SM_CXSCREEN);
        const screenH = GetSystemMetrics(SM_CYSCREEN);
        const nativeW = capture.nativeWidth > 0 ? capture.nativeWidth : capture.width;
        const nativeH = capture.nativeHeight > 0 ? capture.nativeHeight : capture.height;
        string note;
        const scopeText = capture.window is null
            ? "the " ~ to!string(screenW) ~ "x" ~ to!string(screenH) ~ " desktop"
            : "window \"" ~ capture.windowLabel ~ "\"";
        if (rw > 0 && rh > 0)
            note = "a " ~ to!string(capture.width) ~ "x" ~
                to!string(capture.height) ~ " native-detail region at desktop " ~
                to!string(capture.originX) ~ "," ~ to!string(capture.originY) ~
                " (now the current frame; it is a magnified crop of the previous frame)";
        else
            note = scopeText ~ " at desktop " ~ to!string(capture.originX) ~ "," ~
                to!string(capture.originY) ~
                (nativeW != capture.width || nativeH != capture.height
                    ? ", downscaled from " ~ to!string(nativeW) ~ "x" ~
                        to!string(nativeH) ~ " to this frame's pixel space; " ~
                        "for small dense controls take a `screen` region crop " ~
                        "around them - the crop becomes the frame and its pixels " ~
                        "click directly"
                    : "");
        const active = foregroundWindowTitle();
        const coordinateText =
            "click in these image pixels, they are translated to the desktop";
        ComputerUseResult result;
        result.output = prefix ~ " (" ~ to!string(capture.width) ~ "x" ~
            to!string(capture.height) ~ ", " ~ to!string(jpeg.length) ~
            " bytes" ~ (note.length ? ", " ~ note : "") ~
            "; " ~ coordinateText ~
            (active.length ? ", active window \"" ~ active ~ "\"" : "") ~
            ").";
        // This frame is now the one the model has seen.
        result.images = [attachmentImageForData("image/jpeg", "screen.jpg",
            jpeg)];
        // Record only whether this delivery repeats the previous frame. Advice
        // is appended by the caller after it knows the call repeated the same
        // input action: a `screen` observation or a wait legitimately returns an
        // unchanged frame, and telling the model "do not repeat the last action"
        // there pushed it into unrelated clicks.
        const signature = frameSignature(capture.rgb);
        computerUseLastFrameUnchanged = computerUseHasLastFrame &&
            capture.width == computerUseLastFrameWidth &&
            capture.height == computerUseLastFrameHeight &&
            signature == computerUseLastFrameSignature;
        computerUseLastFrameSignature = signature;
        computerUseLastFrameWidth = capture.width;
        computerUseLastFrameHeight = capture.height;
        computerUseHasLastFrame = true;
        return result;
    }

    /// Every SendInput call passes this boundary, including old helpers.
    private uint sendNativeInput(uint count, INPUT* inputs, int size)
    {
        // The kill-switch thread has no conversation context. It must still
        // release input already held by the agent, even after cancellation.
        // This exception is private to releaseHeldInputs, never a new gesture.
        if (!_releasingHeldInputs && (computerUseCancelled() ||
            !desktopNativeInputAllowed(_threadComputerContext.desktop, virtualPointerActive)))
        {
            computerUseInputError = desktopPolicyRefusalPrefix ~ "Native input is blocked while ghost mouse mode is on or this route has no input authorization.";
            return 0;
        }
        return SendInput(count, inputs, size);
    }

    private bool sendMouse(DWORD flags, int data = 0)
    {
        INPUT[1] inputs;
        inputs[0].type = INPUT_MOUSE;
        inputs[0].mi.dwFlags = flags;
        // MOUSEEVENTF_WHEEL carries a SIGNED delta in the HIGH word of
        // mouseData. Writing it low (the obvious cast) makes the system read 0,
        // so the wheel never turned - which is why a game would not zoom out.
        inputs[0].mi.mouseData = flags == MOUSEEVENTF_WHEEL
            ? cast(DWORD) (cast(ushort) (cast(short) data)) << 16
            : cast(DWORD) data;
        const accepted = sendNativeInput(1, inputs.ptr, INPUT.sizeof) == 1;
        if (!accepted) computerUseInputError = "Error: Windows refused native mouse input. The action is unverified.";
        return accepted;
    }

    // -----------------------------------------------------------------------
    // Input targeting.
    //
    // The old design had a single failure mode with several faces: input was
    // injected at whatever window happened to be foreground unless the model
    // first called `focus`. A `type` with no `focus` landed in Aurora's own
    // chat box; a stale click hit the window that had taken the foreground.
    //
    // The redesign makes the window an explicit, checked part of every input:
    //   * `computerUseFocusTarget` is the *committed* input target. It is set
    //     by `focus`, by a click on a real window, and by an explicit `window`
    //     argument on type/key.
    //   * Before ANY input we re-resolve the target and refuse the action when
    //     it would land in this app's own window (see `resolveInputTarget`),
    //     instead of silently typing into the wrong place.
    //   * A click records the window under the pointer as the new target, and
    //     the action's reply names that window, so the model sees where a click
    //     actually went rather than assuming.
    // -----------------------------------------------------------------------

    /// The committed input target: the window input is meant to reach. Set by
    /// `focus`, by a click on a real window, and by an explicit `window`/`title`
    /// argument. Null until the model has established one.
    private __gshared void* computerUseFocusTarget;
    private __gshared void* computerUseNestedTarget;

    /// Human-readable description of how the current target was chosen, surfaced
    /// in replies so the model can tell "I aimed this" from "I inherited this".
    private __gshared string computerUseTargetSource;

    /// Whether the target is a real, still-existing window we are willing to
    /// inject into: non-null, alive, and not this app's own window.
    private bool targetUsable(void* hwnd)
    {
        if (hwnd is null) return false;
        if (IsWindow(hwnd) == 0) return false;
        if (isOwnProcessWindow(hwnd)) return false;
        return true;
    }

    /// Commit `hwnd` as the input target, recording where it came from. Refuses
    /// (returns false) when the window is this app's own, so a failed
    /// resolution cannot leave a poisoned target behind.
    private bool commitInputTarget(void* hwnd, string source)
    {
        if (!targetUsable(hwnd)) return false;
        computerUseFocusTarget = hwnd;
        virtualTargetHwnd = hwnd;
        computerUseTargetSource = source;
        return true;
    }

    /// Resolve the window an input action should reach, in priority order:
    ///   1. an explicit `window`/`title` argument, or `app` name, focused now;
    ///   2. the committed target (from `focus`, a prior click, or `window`);
    ///   3. the current foreground window, if it is not this app's.
    /// A title is a moving identity in a browser; when it stops matching, the
    /// named app is still the same target.
    /// Returns null when nothing safe can be resolved, which callers turn into a
    /// refusal rather than injecting input blindly. `why` explains the choice.
    private void* resolveInputTarget(string explicitTitle, out string why,
        string explicitApp = "")
    {
        const app = strip(toLower(explicitApp));
        if (explicitTitle.length > 0 || app.length > 0)
        {
            void* hwnd;
            if (explicitTitle.length > 0) hwnd = findNamedWindow(explicitTitle);
            if (hwnd is null && app.length > 0) hwnd = findTopWindowByApp(app);
            if (hwnd is null)
            {
                why = explicitTitle.length && app.length
                    ? "no visible window matches \"" ~ explicitTitle ~
                        "\" or belongs to app \"" ~ explicitApp ~ "\""
                    : explicitTitle.length
                        ? "no visible window matches \"" ~ explicitTitle ~ "\""
                        : "no visible window belongs to app \"" ~ explicitApp ~ "\"";
                return null;
            }
            if (!targetUsable(hwnd))
            {
                why = "the window matching \"" ~
                    (explicitTitle.length ? explicitTitle : explicitApp) ~
                    "\" is this app's own window";
                return null;
            }
            commitInputTarget(hwnd, explicitTitle.length
                ? "explicit window \"" ~ explicitTitle ~ "\""
                : "explicit app \"" ~ explicitApp ~ "\"");
            why = null;
            return hwnd;
        }
        if (computerUseBatchTarget !is null)
        {
            if (!targetUsable(computerUseBatchTarget))
            {
                why = "the batch target window closed";
                return null;
            }
            if (computerUseFocusTarget !is computerUseBatchTarget)
            {
                computerUseFocusTarget = computerUseBatchTarget;
                computerUseTargetSource = "the batch target";
            }
            why = null;
            return computerUseBatchTarget;
        }
        if (targetUsable(computerUseFocusTarget))
        {
            why = null;
            return computerUseFocusTarget;
        }
        // A dead or poisoned committed target: drop it so the fallback is honest.
        computerUseFocusTarget = null;
        computerUseTargetSource = null;
        auto fg = GetForegroundWindow();
        if (targetUsable(fg))
        {
            commitInputTarget(fg, "current foreground window");
            why = null;
            return fg;
        }
        why = isOwnProcessWindow(fg)
            ? "the only candidate is this app's own window"
            : "no target window could be resolved";
        return null;
    }

    /// Bring `hwnd` to the foreground robustly. `SetForegroundWindow` alone is
    /// denied to a background process (the Windows foreground lock), which is
    /// why a `focus` sometimes silently failed and input went elsewhere.
    /// AttachThreadInput to the foreground thread lifts the lock; a bare ALT tap
    /// (which grants the right to set the foreground) is the fallback.
    private void forceForeground(void* hwnd)
    {
        if (hwnd is null) return;
        if (computerUseCancelled() || !desktopNativeInputAllowed(_threadComputerContext.desktop, virtualPointerActive))
        {
            computerUseInputError = desktopPolicyRefusalPrefix ~ "Foreground activation is not authorized for this route/mode.";
            return;
        }
        if (IsIconic(hwnd)) ShowWindow(hwnd, SW_RESTORE);
        if (GetForegroundWindow() is hwnd) return;
        auto fg = GetForegroundWindow();
        const fgThread = fg is null ? 0 : GetWindowThreadProcessId(fg, null);
        const thisThread = GetCurrentThreadId();
        bool attached;
        if (fgThread != 0 && fgThread != thisThread)
            attached = AttachThreadInput(fgThread, thisThread, 1) != 0;
        bool ok = SetForegroundWindow(hwnd) != 0;
        if (!ok)
        {
            injectKeyEvent(0x12, false); // VK_MENU (ALT) tap
            injectKeyEvent(0x12, true);
            ok = SetForegroundWindow(hwnd) != 0;
        }
        SetActiveWindow(hwnd);
        SetFocus(hwnd);
        if (attached) AttachThreadInput(fgThread, thisThread, 0);
    }

    /// Wait until `hwnd` (or a top-level ancestor) owns the foreground, returning
    /// the moment it does instead of sleeping a fixed interval. Bounded, so a
    /// foreground refusal still reports promptly.
    private bool waitForForeground(void* hwnd, long timeoutMs = 250)
    {
        if (hwnd is null) return false;
        const deadline = MonoTime.currTime + msecs(timeoutMs);
        while (true)
        {
            auto foreground = GetForegroundWindow();
            if (foreground is hwnd ||
                (foreground !is null && GetAncestor(foreground, 2) is hwnd))
                return true;
            if (MonoTime.currTime >= deadline) return false;
            Thread.sleep(msecs(5));
        }
    }

    /// Top-level window under a desktop point.
    private void* rootWindowAt(int x, int y)
    {
        POINT point;
        point.x = x;
        point.y = y;
        auto hwnd = WindowFromPoint(point);
        if (hwnd is null) return null;
        auto root = GetAncestor(hwnd, 2 /*GA_ROOT*/);
        return root is null ? hwnd : root;
    }

    /// Native mode must not look like background window messaging. When native
    /// input takes the foreground for a keyboard action, put the real pointer on
    /// the target's caption as well, so the whole interaction is visibly driven
    /// by the real mouse and keyboard. A caption hit-test keeps the pointer off
    /// tabs/buttons (no click is sent, so it cannot activate anything). Ghost
    /// mode returns before this and never moves the user's cursor.
    private bool showPointerOnWindow(void* hwnd)
    {
        if (virtualPointerActive || hwnd is null) return false;
        if (!desktopNativeInputAllowed(_threadComputerContext.desktop,
            virtualPointerActive)) return false;
        int wx, wy, ww, wh;
        if (!windowRectOf(hwnd, wx, wy, ww, wh)) return false;
        if (ww < 32 || wh < 16) return false;
        int strip = wh / 8;
        if (strip < 10) strip = 10;
        if (strip > 60) strip = 60;
        const top = wy + 2;
        const bottom = wy + strip;
        const left = wx + 8;
        const right = wx + ww - 8;
        for (int yy = top; yy <= bottom; yy += 12)
        {
            for (int xx = left; xx <= right; xx += 16)
            {
                if (rootWindowAt(xx, yy) !is hwnd) continue;
                size_t hit;
                const lp = cast(LPARAM) (((yy & 0xFFFF) << 16) |
                    (xx & 0xFFFF));
                if (SendMessageTimeoutW(hwnd, WM_NCHITTEST, 0, lp,
                    SMTO_ABORTIFHUNG, 100, &hit) == 0) continue;
                if (cast(int) hit != HTCAPTION) continue;
                if (SetCursorPos(xx, yy) != 0) return true;
            }
        }
        return false;
    }

    /// Re-assert the resolved input target before injecting input, so a click or
    /// key lands in the intended window even after the foreground drifted.
    /// Returns the target, or null when none can be resolved safely - callers
    /// then refuse the action instead of typing into an arbitrary window.
    private void* ensureInputTarget(string explicitTitle = "",
        bool showPointer = true, string explicitApp = "")
    {
        // Background keyboard input must never activate a foreground window.
        // Resolve the explicit target, then keep its posted-message route.
        string why;
        auto hwnd = resolveInputTarget(explicitTitle, why, explicitApp);
        if (hwnd is null)
        {
            // Keep the reason: the generic refusal otherwise hides whether a
            // title went stale, the app was missing, or the window was our own.
            if (why.length && computerUseInputError.length == 0)
                computerUseInputError = "Error: " ~ why;
            return null;
        }
        if (virtualPointerActive) return hwnd;
        bool activated;
        if (GetForegroundWindow() !is hwnd)
        {
            forceForeground(hwnd);
            activated = true;
            waitForForeground(hwnd);
        }
        auto foreground = GetForegroundWindow();
        if (foreground !is hwnd && GetAncestor(foreground, 2) !is hwnd)
        {
            computerUseInputError = "Error: the input target could not be activated. No keyboard input was sent.";
            return null;
        }
        if (activated && showPointer) showPointerOnWindow(hwnd);
        return hwnd;
    }

    /// Remember the top-level window under a screenshot-space point as the input
    /// target, so keys after a click go to the app that was clicked rather than
    /// to whatever window is actually focused. Returns the resolved window (or
    /// null when the point is over this app's own window, which must never
    /// become a target).
    private void* noteClickTarget(int x, int y)
    {
        const mapped = screenPointFor(x, y);
        POINT point;
        point.x = mapped[0];
        point.y = mapped[1];
        auto hwnd = WindowFromPoint(point);
        if (hwnd !is null)
        {
            auto root = GetAncestor(hwnd, 2 /*GA_ROOT*/);
            if (root !is null) hwnd = root;
        }
        if (hwnd is null || !targetUsable(hwnd))
        {
            // The desktop point is over this app's own window or empty: a
            // window the model already committed with `focus` (or an earlier
            // click) still receives input when the point belongs to its own
            // rectangle. Posted input reaches covered windows; native input
            // raises that target first. Without this, a capture of a window
            // that happens to be occluded produced a refusal telling the model
            // to "take a fresh screen" forever.
            if (targetUsable(computerUseFocusTarget))
            {
                int wx, wy, ww, wh;
                if (windowRectOf(computerUseFocusTarget, wx, wy, ww, wh) &&
                    mapped[0] >= wx && mapped[0] <= wx + ww &&
                    mapped[1] >= wy && mapped[1] <= wy + wh)
                {
                    commitInputTarget(computerUseFocusTarget,
                        "the committed target at " ~ to!string(x) ~ "," ~
                        to!string(y));
                    return computerUseFocusTarget;
                }
            }
            return null;
        }
        commitInputTarget(hwnd, "the window clicked at " ~ to!string(x) ~ "," ~
            to!string(y));
        return hwnd;
    }

    /// Move the pointer to a screenshot-space coordinate, clamped to the real
    /// screen so an out-of-range model guess cannot move it off the desktop.
    /// Moving the pointer is inert: it neither resolves nor changes the input
    /// target, so hovering can never silently re-aim later input.
    private bool moveCursor(int x, int y)
    {
        if (computerUseCancelled()) return false;
        if (virtualPointerActive)
        {
            virtualMoveTo(x, y);
            return true;
        }
        const mapped = screenPointFor(x, y);
        const moved = SetCursorPos(mapped[0], mapped[1]) != 0;
        if (!moved) computerUseInputError = "Error: Windows refused to move the pointer. No click was sent.";
        else injectRelativeMove(mapped[0], mapped[1]);
        return moved;
    }

    /// SetCursorPos repositions the Windows cursor but emits no motion packet, so
    /// a game that reads the mouse through DirectInput keeps its own cursor and
    /// never sees the move: hover highlights and edge-pan stay dead even though
    /// clicks (which arrive as button messages) work. Drive that cursor with real
    /// relative motion: sweep it into its top-left clamp with one large negative
    /// delta, then move it by exactly the target offset, which lands it on the
    /// requested pixel whatever it was doing before. The hardware cursor is
    /// restored to the same pixel so the reported coordinate stays authoritative.
    private void injectRelativeMove(int x, int y)
    {
        if (computerUseCancelled() || !desktopNativeInputAllowed(_threadComputerContext.desktop, virtualPointerActive)) return;
        INPUT[2] inputs;
        inputs[0].type = INPUT_MOUSE;
        inputs[0].mi.dx = -4000;
        inputs[0].mi.dy = -4000;
        inputs[0].mi.dwFlags = MOUSEEVENTF_MOVE;
        inputs[1].type = INPUT_MOUSE;
        inputs[1].mi.dx = x;
        inputs[1].mi.dy = y;
        inputs[1].mi.dwFlags = MOUSEEVENTF_MOVE;
        sendNativeInput(2, inputs.ptr, INPUT.sizeof);
        SetCursorPos(x, y);
    }

    /// Click at a screenshot-space point. The window under the point becomes the
    /// committed input target and is raised first, so the click lands in the app
    /// the model aimed at instead of in whatever had the foreground. Returns the
    /// clicked window's title ("" when the point is over this app's own window,
    /// which is reported by the caller as a refusal).
    private string clickAt(int x, int y, int count, void* namedTarget,
        DWORD down = MOUSEEVENTF_LEFTDOWN, DWORD up = MOUSEEVENTF_LEFTUP)
    {
        if (virtualPointerActive)
        {
            if (!virtualClickAt(x, y, count, namedTarget, down, up)) return null;
            return windowLabelOf(virtualTargetHwnd);
        }
        // Coordinates arrive in the (possibly downscaled) screenshot's pixel
        // space; mapToReal maps them onto real screen pixels before the press.
        auto target = noteClickTarget(x, y);
        if (target is null) return null; // caller refuses: no safe target
        if (GetForegroundWindow() !is target)
        {
            forceForeground(target);
            waitForForeground(target);
        }
        if (!moveCursor(x, y)) return null;
        Thread.sleep(msecs(30)); // let the pointer settle before the press
        foreach (i; 0 .. count)
        {
            const pressed = sendMouse(down);
            const released = sendMouse(up);
            if (!pressed || !released) return null;
            if (i + 1 < count) Thread.sleep(msecs(60));
        }
        return windowLabelOf(target);
    }

    // -----------------------------------------------------------------------
    // Held inputs. `key_down`/`key_up` and `drag` leave inputs pressed across
    // steps, so we remember what is down (plain flags - cheap, and the kill
    // switch thread reads them) and can always release everything again.
    // -----------------------------------------------------------------------

    private __gshared bool[256] heldKeys;
    private __gshared bool heldLeftButton;
    private __gshared bool heldRightButton;
    private __gshared bool heldMiddleButton;

    /// Raw injected key event. Kept separate from `sendKeyEvent` so the focus
    /// helper can synthesize its ALT tap without re-entering the virtual-mode
    /// target resolution.
    private bool injectKeyEvent(ushort vk, bool up)
    {
        INPUT[1] inputs;
        inputs[0].type = INPUT_KEYBOARD;
        inputs[0].ki.wVk = vk;
        inputs[0].ki.dwFlags = (up ? KEYEVENTF_KEYUP : 0) |
            (isExtendedKey(vk) ? KEYEVENTF_EXTENDEDKEY : 0);
        const accepted = sendNativeInput(1, inputs.ptr, INPUT.sizeof) == 1;
        if (!accepted) computerUseInputError = "Error: Windows refused native keyboard input.";
        return accepted;
    }

    /// Virtual input stays posted; unsupported applications never silently
    /// promote a background key to real keyboard input.
    private bool sendKeyEvent(ushort vk, bool up)
    {
        return virtualPointerActive ? virtualKeyEvent(vk, up)
            : injectKeyEvent(vk, up);
    }

    /// Release every key and mouse button the agent is holding. Called by the
    /// kill switch immediately, and when a computer call ends, so nothing is
    /// ever left stuck down.
    private void releaseHeldInputs()
    {
        const previous = _releasingHeldInputs;
        _releasingHeldInputs = true;
        scope(exit) _releasingHeldInputs = previous;
        foreach (vk; 0 .. 256)
            if (heldKeys[vk])
            {
                sendKeyEvent(cast(ushort) vk, true);
                heldKeys[vk] = false;
            }
        if (heldLeftButton) { sendMouse(MOUSEEVENTF_LEFTUP); heldLeftButton = false; }
        if (heldRightButton) { sendMouse(MOUSEEVENTF_RIGHTUP); heldRightButton = false; }
        if (heldMiddleButton) { sendMouse(MOUSEEVENTF_MIDDLEUP); heldMiddleButton = false; }
    }

    /// Virtual key for a one-character token. A letter's virtual key is its
    /// *uppercase* code (VK 'A' = 0x41, not the ASCII 'a' = 0x61, which is the
    /// numeric keypad); digits and punctuation already match. Without this,
    /// `key: "k"` presses keypad '+', not the K key.
    private ushort vkForToken(string token)
    {
        if (token.length != 1) return 0;
        const ch = token[0];
        if (ch >= 'a' && ch <= 'z') return cast(ushort) (ch - 'a' + 'A');
        return cast(ushort) ch;
    }

    /// Resolve a name for `key_down`/`key_up`: a normal virtual key, a modifier
    /// (shift/ctrl/alt/win), or a single character.
    private ushort resolveHoldKey(string token)
    {
        const t = strip(toLower(token));
        if (t.length == 0) return 0;
        ushort vk = virtualKeyFor(t);
        if (vk == 0) vk = modifierKeyFor(t);
        if (vk == 0) vk = vkForToken(t);
        return vk;
    }

    private ComputerUseResult runHoldKey(string keyName, bool up, string window = "",
        string app = "")
    {
        const vk = resolveHoldKey(keyName);
        if (vk == 0)
            return failedResult("Error: unknown key '" ~ keyName ~ "'.");
        if (ensureInputTarget(window, true, app) is null)
            return failedResult(inputTargetRefusal());
        if (!sendKeyEvent(vk, up)) return failedResult(inputTargetRefusal());
        heldKeys[vk & 0xFF] = !up;
        return succeededResult((up ? "Released key \"" : "Held key \"") ~
            keyName ~ "\".");
    }

    /// The refusal text for an input action with no safe target. Deliberately
    /// explicit: it tells the model nothing was typed, and how to fix it.
    private string inputTargetRefusal()
    {
        if (computerUseInputError.length) return computerUseInputError;
        return "Error: no safe input target. Nothing was sent. Name the target " ~
            "with `focus` (or a `window` argument), or click inside the target " ~
            "window first, then retry.";
    }

    /// Press a mouse button, move through interpolated points, release. Used
    /// for box-select (left), order drags (right) and camera drags (middle).
    /// `durationMs` controls how long the move takes.
    private void dragMouse(int x1, int y1, int x2, int y2, int durationMs,
        string button)
    {
        if (virtualPointerActive)
        {
            if (!virtualDrag(x1, y1, x2, y2, durationMs, button))
                computerUseInputError = "Error: virtual drag input was not completely posted; inspect the latest screen.";
            return;
        }
        DWORD down = MOUSEEVENTF_LEFTDOWN;
        DWORD up = MOUSEEVENTF_LEFTUP;
        if (button == "right")
        {
            down = MOUSEEVENTF_RIGHTDOWN;
            up = MOUSEEVENTF_RIGHTUP;
        }
        else if (button == "middle" || button == "wheel")
        {
            down = MOUSEEVENTF_MIDDLEDOWN;
            up = MOUSEEVENTF_MIDDLEUP;
        }

        if (!moveCursor(x1, y1)) return;
        Thread.sleep(msecs(40));
        sendMouse(down);
        if (down == MOUSEEVENTF_LEFTDOWN) heldLeftButton = true;
        else if (down == MOUSEEVENTF_RIGHTDOWN) heldRightButton = true;
        else heldMiddleButton = true;
        Thread.sleep(msecs(40));

        int steps = durationMs / 16;
        if (steps < 2) steps = 2;
        if (steps > 150) steps = 150;
        foreach (i; 1 .. steps + 1)
        {
            if (computerUseStopReason() !is null) break;
            const t = cast(double) i / steps;
            moveCursor(cast(int) (x1 + (x2 - x1) * t),
                cast(int) (y1 + (y2 - y1) * t));
            Thread.sleep(msecs(16));
        }
        sendMouse(up);
        if (down == MOUSEEVENTF_LEFTDOWN) heldLeftButton = false;
        else if (down == MOUSEEVENTF_RIGHTDOWN) heldRightButton = false;
        else heldMiddleButton = false;
    }

    // -----------------------------------------------------------------------
    // Window awareness. Input (type/key/click) goes to whatever window holds
    // focus, and a wrong guess is otherwise invisible - so every action reports
    // the active window, and `focus` brings a window forward by title. This is
    // what makes "typed, but nothing appeared" diagnosable instead of silent.
    // -----------------------------------------------------------------------

    private enum int SW_RESTORE = 9;
    private enum int SW_SHOWNOACTIVATE = 4;
    private enum uint INTERNET_OPEN_TYPE_PRECONFIG = 0;
    private enum uint INTERNET_SERVICE_HTTP = 3;
    private enum ushort INTERNET_DEFAULT_HTTPS_PORT = 443;
    private enum uint INTERNET_FLAG_RELOAD = 0x80000000;
    private enum uint INTERNET_FLAG_SECURE = 0x00800000;
    private enum uint INTERNET_FLAG_NO_CACHE_WRITE = 0x04000000;
    private enum uint HTTP_QUERY_STATUS_CODE = 19;
    private enum uint HTTP_QUERY_FLAG_NUMBER = 0x20000000;
    private __gshared string findNeedle;
    private __gshared void* findResult;
    private __gshared bool findExact;
    private __gshared size_t findTitleLength;

    private string windowTitleOf(void* hwnd)
    {
        if (hwnd is null) return "";
        wchar[256] buffer;
        const length = GetWindowTextW(hwnd, buffer.ptr,
            cast(int) buffer.length);
        if (length <= 0) return "";
        return to!string(buffer[0 .. length]);
    }

    private string foregroundWindowTitle()
    {
        return windowTitleOf(GetForegroundWindow());
    }

    /// Canonical form used to compare window titles. Chromium adds a zero-width
    /// space to its Windows title ("Microsoft\u200B Edge") and other apps use
    /// related format characters, so a literal substring match on the visible
    /// text fails. Ignore invisible format characters and collapse whitespace
    /// runs before comparing; the model names what it can actually see.
    private string windowMatchKey(string text)
    {
        import std.uni : isWhite;
        import std.utf : toUTF8;
        auto codepoints = appender!(dchar[])();
        bool pendingSpace;
        foreach (dchar c; toLower(text))
        {
            if (c == '\u200B' || c == '\u200C' || c == '\u200D' ||
                c == '\uFEFF')
                continue;
            if (c == '\u00A0' || isWhite(c))
            {
                pendingSpace = codepoints.data.length > 0;
                continue;
            }
            if (pendingSpace)
            {
                codepoints.put(' ');
                pendingSpace = false;
            }
            codepoints.put(c);
        }
        return toUTF8(codepoints.data);
    }

    private extern (Windows) int enumWindowsProc(void* hwnd, LPARAM)
    {
        try
        {
            if (IsWindowVisible(hwnd))
            {
                const title = windowMatchKey(windowTitleOf(hwnd));
                if (title.length > 0 && findNeedle.length > 0 &&
                    indexOf(title, findNeedle) >= 0)
                {
                    // Prefer an exact title, then the shortest match: a browser
                    // window ("<tab> and 43 more pages - Edge") can contain the
                    // needle in a tab title, while the real target is short.
                    const exact = title == findNeedle;
                    if (findResult is null ||
                        (exact && !findExact) ||
                        (exact == findExact && title.length < findTitleLength))
                    {
                        findResult = hwnd;
                        findExact = exact;
                        findTitleLength = title.length;
                    }
                }
            }
        }
        catch (Throwable) {}
        return 1;
    }

    /// First visible top-level window whose title contains `needle`
    /// (case-insensitive; invisible format characters and whitespace runs are
    /// ignored). null when nothing matches.
    private void* findTopWindow(string needle)
    {
        findNeedle = windowMatchKey(needle);
        findResult = null;
        findExact = false;
        findTitleLength = size_t.max;
        if (findNeedle.length == 0) return null;
        EnumWindows(cast(void*) &enumWindowsProc, 0);
        auto result = findResult;
        findNeedle = null;
        findResult = null;
        return result;
    }

    private string windowLabelOf(void* hwnd)
    {
        import std.utf : toUTF8;
        if (!targetUsable(hwnd)) return "unresolved target";
        const title = windowTitleOf(hwnd);
        if (title.length) return title;
        wchar[256] name;
        const n = GetClassNameW(hwnd, name.ptr, cast(int) name.length);
        uint pid;
        GetWindowThreadProcessId(hwnd, &pid);
        return "untitled " ~ (n > 0 ? toUTF8(name[0 .. n]) : "window") ~
            " (pid " ~ to!string(pid) ~ ")";
    }

    /// Append the window input actually went to, so the model can tell where it
    /// landed (or that it landed somewhere unexpected). Reports the committed
    /// input target when there is one, since that is where input was aimed; the
    /// raw foreground can differ momentarily.
    private string withActiveWindow(string text)
    {
        const title = (targetUsable(computerUseFocusTarget)
            ? windowLabelOf(computerUseFocusTarget)
            : foregroundWindowTitle());
        if (title.length == 0) return text;
        const how = computerUseTargetSource.length
            ? ", target: " ~ computerUseTargetSource
            : "";
        return text ~ " (window: \"" ~ title ~ "\"" ~ how ~ ")";
    }

    private ushort[] utf16Units(dchar c)
    {
        if (c <= 0xFFFF) return [cast(ushort) c];
        const value = cast(uint) c - 0x10000;
        return [cast(ushort) (0xD800 + (value >> 10)),
            cast(ushort) (0xDC00 + (value & 0x3FF))];
    }

    /// Type `text` into the resolved input target. Returns false (and injects
    /// nothing) when no safe target can be resolved, so text can never land in
    /// this app's own window or an unknown one.
    private bool typeText(string text, string explicitWindow = "",
        string explicitApp = "")
    {
        if (ensureInputTarget(explicitWindow, true, explicitApp) is null)
            return false;
        if (virtualPointerActive) return virtualTypeText(text);
        foreach (dchar c; text)
        {
            // Control characters go through virtual keys: a lone Unicode
            // newline/tab is ignored by many controls, so press Enter/Tab.
            if (c == '\n') { if (!injectChord(null, 0x0D)) return false; continue; }
            if (c == '\r') continue; // already handled by the \n of a CRLF pair
            if (c == '\t') { if (!injectChord(null, 0x09)) return false; continue; }
            foreach (unit; utf16Units(c))
            {
                INPUT[2] inputs;
                inputs[0].type = INPUT_KEYBOARD;
                inputs[0].ki.wScan = unit;
                inputs[0].ki.dwFlags = KEYEVENTF_UNICODE;
                inputs[1].type = INPUT_KEYBOARD;
                inputs[1].ki.wScan = unit;
                inputs[1].ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
                if (sendNativeInput(2, inputs.ptr, INPUT.sizeof) != 2)
                {
                    computerUseInputError = "Error: Windows refused keyboard events; text may be partially sent. Inspect the latest screen.";
                    return false;
                }
            }
        }
        return true;
    }

    /// Injected key chord, no target resolution (callers resolve once). Used by
    /// `typeText` for embedded newlines/tabs.
    private bool injectChord(ushort[] modifiers, ushort vk)
    {
        if (virtualPointerActive) return virtualChord(modifiers, vk);
        auto builder = appender!(INPUT[])();
        void put(ushort key, DWORD flags)
        {
            INPUT input;
            input.type = INPUT_KEYBOARD;
            input.ki.wVk = key;
            input.ki.dwFlags = flags;
            builder.put(input);
        }
        foreach (modifier; modifiers) put(modifier, 0);
        put(vk, 0);
        put(vk, KEYEVENTF_KEYUP);
        foreach_reverse (modifier; modifiers) put(modifier, KEYEVENTF_KEYUP);
        auto inputs = builder.data;
        const accepted = sendNativeInput(cast(UINT) inputs.length, inputs.ptr, INPUT.sizeof) == inputs.length;
        if (!accepted) computerUseInputError = "Error: Windows did not accept the complete keyboard chord; inspect the latest screen.";
        return accepted;
    }

    /// Press a key chord in the resolved input target. Returns false (injecting
    /// nothing) when no safe target can be resolved.
    private bool pressChord(ushort[] modifiers, ushort vk,
        string explicitWindow = "", string explicitApp = "")
    {
        if (ensureInputTarget(explicitWindow, true, explicitApp) is null)
            return false;
        return injectChord(modifiers, vk);
    }

    private ushort virtualKeyFor(string token)
    {
        switch (token)
        {
            case "enter": case "return": return 0x0D;
            case "tab": return 0x09;
            case "esc": case "escape": return 0x1B;
            case "space": return 0x20;
            case "backspace": case "back": return 0x08;
            case "delete": case "del": return 0x2E;
            case "insert": case "ins": return 0x2D;
            case "up": return 0x26;
            case "down": return 0x28;
            case "left": return 0x25;
            case "right": return 0x27;
            case "home": return 0x24;
            case "end": return 0x23;
            case "pageup": case "pgup": return 0x21;
            case "pagedown": case "pgdn": return 0x22;
            case "f1": return 0x70;
            case "f2": return 0x71;
            case "f3": return 0x72;
            case "f4": return 0x73;
            case "f5": return 0x74;
            case "f6": return 0x75;
            case "f7": return 0x76;
            case "f8": return 0x77;
            case "f9": return 0x78;
            case "f10": return 0x79;
            case "f11": return 0x7A;
            case "f12": return 0x7B;
            case "win": case "meta": case "super": case "lwin": return 0x5B;
            case "rwin": return 0x5C;
            default: return 0;
        }
    }

    private ushort modifierKeyFor(string token)
    {
        switch (token)
        {
            case "ctrl": case "control": return 0x11; // VK_CONTROL
            case "alt": return 0x12;                  // VK_MENU
            case "shift": return 0x10;                // VK_SHIFT
            case "win": case "meta": case "super": return 0x5B; // VK_LWIN
            default: return 0;
        }
    }

    private ComputerUseResult runKey(string keyName, string window = "",
        string app = "")
    {
        auto parts = keyName.toLower.split("+");
        if (parts.length == 0 || strip(parts[$ - 1]).length == 0)
            return failedResult("Error: key requires a `name`, e.g. " ~
                "\"enter\" or \"ctrl+s\".");
        ushort[] modifiers;
        foreach (token; parts[0 .. $ - 1])
        {
            const modifier = modifierKeyFor(strip(token));
            if (modifier == 0)
                return failedResult("Error: unknown modifier '" ~
                    strip(token) ~ "' in key chord.");
            modifiers ~= modifier;
        }
        const last = strip(parts[$ - 1]);
        ushort vk = virtualKeyFor(last);
        if (vk == 0) vk = vkForToken(last);
        if (vk == 0)
            return failedResult("Error: unknown key '" ~ last ~ "'.");
        if (!pressChord(modifiers, vk, window, app))
            return failedResult(inputTargetRefusal());
        return succeededResult("Sent key \"" ~ keyName ~ "\"; application response is unverified.");
    }

    /// One computer action, driven by the JSON object (top-level call or one
    /// entry of a `steps` batch). Reads every field it needs from `value` so
    /// the two call paths share one implementation.
    private string validateNestedAction(JSONValue value)
    {
        if (computerUseNestedTarget is null) return "";
        const action = strip(toLower(jsonString(value, "action")));
        if (action == "screen" || action == "wait" || action == "wait_for_change" ||
            action == "macro" || action == "loop") return "";
        if (action == "subagent") return "Error: recursive nested loops are not permitted.";
        if (!targetUsable(computerUseNestedTarget))
            return "Error: the nested loop's target window closed. Stop and report the blocker.";
        auto title = jsonString(value, "window");
        if (!title.length) title = jsonString(value, "title");
        const app = strip(toLower(jsonString(value, "app")));
        if (title.length && findNamedWindow(title) !is computerUseNestedTarget)
            return "Error: input cannot leave the nested loop's target window.";
        if (!title.length && app.length &&
            findTopWindowByApp(app) !is computerUseNestedTarget)
            return "Error: input cannot leave the nested loop's target window.";
        const key = strip(toLower(jsonString(value, "name")));
        if (action == "key" || action == "key_down")
        {
            auto tokens = key.split("+");
            foreach (ref token; tokens) token = token.strip();
            if (tokens.canFind("win") || tokens.canFind("meta") || tokens.canFind("super") ||
                (tokens.canFind("alt") && (tokens.canFind("tab") || tokens.canFind("esc") || tokens.canFind("escape"))) ||
                (tokens.canFind("ctrl") && (tokens.canFind("esc") || tokens.canFind("escape"))) ||
                (action == "key_down" && key == "alt") ||
                (heldKeys[0x12] && (key == "tab" || key == "esc" || key == "escape")) ||
                (heldKeys[0x11] && (key == "esc" || key == "escape")))
                return "Error: desktop-switching shortcuts cannot leave the nested loop's target window.";
        }
        if (!virtualPointerActive && ensureInputTarget(windowTitleOf(computerUseNestedTarget), false) is null)
            return "Error: the nested loop's target could not be activated. No input was sent.";
        if (action == "click" || action == "double_click" || action == "right_click" ||
            action == "drag" || action == "mouse_move" || action == "scroll")
        {
            const x = cast(int) jsonInt(value, "x", 0), y = cast(int) jsonInt(value, "y", 0);
            if (GetAncestor(WindowFromPoint2(x, y), 2) !is computerUseNestedTarget)
                return "Error: coordinates are outside the nested loop's target window. Nothing was sent.";
            if (action == "drag" && GetAncestor(WindowFromPoint2(
                cast(int) jsonInt(value, "x2", 0), cast(int) jsonInt(value, "y2", 0)), 2) !is computerUseNestedTarget)
                return "Error: drag endpoint would leave the nested loop's target window. Nothing was dragged.";
        }
        return "";
    }

    private ComputerUseResult waitForDuration(long durationMs, bool screenshot)
    {
        if (durationMs < 1 || durationMs > 10000)
            return failedResult("Error: wait duration_ms must be between 1 and 10000.");
        const deadline = MonoTime.currTime + msecs(durationMs);
        while (MonoTime.currTime < deadline)
        {
            if (auto why = computerUseStopReason())
                return failedResult("Stopped by " ~ why ~ " during timed wait.");
            const remaining = (deadline - MonoTime.currTime).total!"msecs";
            if (remaining > 0) Thread.sleep(msecs(min(50L, remaining)));
        }
        return withOptionalScreenshot("Waited " ~ to!string(durationMs) ~
            " ms without ending early on animation; application response is unverified.", screenshot);
    }

    private ComputerUseResult runWindowsAction(JSONValue value, bool screenshot)
    {
        if (computerUseCancelled() || computerUseAbortActive()) return failedResult("Stopped before the desktop action.");
        // Loaded macros and nested model calls pass this guard too. Supply the
        // batch target explicitly so primitives never drift to ambient focus.
        // An app-scoped batch keeps its process identity; a title would go
        // stale the moment the target navigates.
        if (!jsonString(value, "window").length && !jsonString(value, "title").length &&
            !jsonString(value, "app").length)
        {
            // A pinned batch target is the stable identity for this step; do
            // not replace it with a title that may already have changed.
            if (computerUseBatchTarget is null)
            {
                if (_desktopInputWindow.length) value["window"] = _desktopInputWindow;
                else if (_desktopInputApp.length) value["app"] = _desktopInputApp;
            }
        }
        const routeError = desktopCallError(_threadComputerContext.desktop, value,
            _desktopInputWindow, virtualPointerActive,
            targetUsable(computerUseFocusTarget));
        if (routeError.length) return failedResult(routeError);
        const action = strip(toLower(jsonString(value, "action")));
        const x = cast(int) jsonInt(value, "x", 0);
        const y = cast(int) jsonInt(value, "y", 0);
        const x2 = cast(int) jsonInt(value, "x2", 0);
        const y2 = cast(int) jsonInt(value, "y2", 0);
        const text = jsonString(value, "text");
        const keyName = jsonString(value, "name");
        const amount = cast(int) jsonInt(value, "amount", -120);
        const timeoutMs = jsonInt(value, "timeout_ms", 5000);
        const intervalMs = jsonInt(value, "interval_ms", 250);
        const durationMs = cast(int) jsonInt(value, "duration_ms", action == "wait" ? 1000 : 400);
        const button = strip(toLower(jsonString(value, "button")));
        // An explicit target window. `window` is the general name; `title` is
        // accepted too (it is the `focus` field name) so a model can carry the
        // same value across actions.
        string targetWindow = jsonString(value, "window");
        if (targetWindow.length == 0) targetWindow = jsonString(value, "title");
        // Process/app name: a stable identity across in-app navigation, where a
        // title substring would stop matching mid-task.
        const targetApp = strip(toLower(jsonString(value, "app")));

        if ((_threadComputerContext.present ? _threadComputerContext.explanationOnly : computerUseExplanationOnly) && action != "screen")
            return failedResult("Error: the latest user request asks for an explanation or diagnosis. " ~
                "Desktop input is paused; investigate the cause without resuming the old desktop task.");
        const lockedError = validateNestedAction(value);
        if (lockedError.length) return failedResult(lockedError);
        if (action == "drag") desktopClickProgress.reset();
        else if (action == "click" || action == "double_click" || action == "right_click")
            desktopDragProgress.reset();
        else if (action != "screen" && action != "wait" && action != "wait_for_change" &&
            action != "mouse_move" && action != "macro" && action != "loop" && action != "subagent")
        {
            desktopClickProgress.reset();
            desktopDragProgress.reset();
        }

        switch (action)
        {
            case "screen":
            {
                const fullScreen = jsonBoolFlag(value, "full_screen") == 1;
                auto windowTitle = jsonString(value, "window");
                if (!windowTitle.length) windowTitle = jsonString(value, "title");
                const appName = jsonString(value, "app");
                if (jsonBoolFlag(value, "list_windows") == 1)
                    return succeededResult(windowListText(null, appName,
                        windowTitle));
                FrameView view;
                string problem;
                if (!fullScreen &&
                    !resolveFrameWindow(windowTitle, appName, view, problem))
                    return failedResult(problem);
                int rx, ry, rw, rh;
                if (auto region = "region" in value.object)
                    if (region.type == JSONType.object)
                    {
                        rx = cast(int) jsonInt(*region, "x", 0);
                        ry = cast(int) jsonInt(*region, "y", 0);
                        rw = cast(int) jsonInt(*region, "w", 0);
                        rh = cast(int) jsonInt(*region, "h", 0);
                    }
                const prefix = rw > 0 && rh > 0
                    ? "Captured screen region"
                    : fullScreen || view.window is null
                        ? "Captured the desktop"
                        : "Captured window \"" ~ view.windowLabel ~ "\"" ~
                            (view.restored ? " (restored from minimized)" : "");
                auto result = screenshotResult(prefix, view, fullScreen, rx,
                    ry, rw, rh);
                // The default is a suggestion, not a constraint: show every
                // candidate once here, where the model decides what to look at.
                if (!fullScreen && !windowTitle.length && !appName.length &&
                    rw == 0 && rh == 0 && (_threadComputerContext.desktop.fullDesktop ||
                        _threadComputerContext.desktop.capture))
                    result.output ~= " " ~ windowListText(view.window);
                return result;
            }
            case "macro":
                return withFinalScreenshot(runMacro(value, computerUseWorkspace),
                    screenshot);
            case "loop":
                return withFinalScreenshot(runLoop(value, computerUseWorkspace),
                    screenshot);
            case "subagent":
                return runSubAgent(value, computerUseWorkspace);
            case "focus":
            {
                // `window` is the field the other actions use; `title` stays
                // accepted so a value can be carried across actions. Naming
                // only the window used to be rejected here while every other
                // action understood it.
                string title = jsonString(value, "window");
                if (title.length == 0) title = jsonString(value, "title");
                const app = strip(toLower(jsonString(value, "app")));
                if (title.length == 0 && app.length == 0)
                    return failedResult("Error: focus requires `window`, `title` or `app`.");
                auto hwnd = title.length ? findNamedWindow(title) : null;
                if (hwnd is null && app.length) hwnd = findTopWindowByApp(app);
                if (hwnd is null)
                    return failedResult("Error: no visible window matches " ~
                        (title.length ? "\"" ~ title ~ "\"" : "app \"" ~ app ~ "\"") ~ ".");
                if (virtualPointerActive && isOwnProcessWindow(hwnd))
                    return failedResult("Error: refusing to target this " ~
                        "app's own window.");
                // A minimized window has no pixels for the screenshot that
                // follows this action, so show it even in background mode.
                const restored = showMinimizedForCapture(hwnd);
                if (virtualPointerActive)
                {
                    // Aim posted input at the window; leave the real foreground
                    // (and the person using it) alone.
                    commitInputTarget(hwnd, "explicit focus target");
                    return withOptionalScreenshot("Targeted window \"" ~
                        windowTitleOf(hwnd) ~ "\" for posted input (focus " ~
                        "unchanged" ~ (restored ? ", restored from minimized" :
                            "") ~ ").", screenshot);
                }
                forceForeground(hwnd);
                const pointerShown = showPointerOnWindow(hwnd);
                commitInputTarget(hwnd, "focus \"" ~
                    (title.length ? title : app) ~ "\"");
                waitForForeground(hwnd, 400);
                auto foreground = GetForegroundWindow();
                if (foreground !is hwnd && GetAncestor(foreground, 2) !is hwnd)
                    return failedResult("Error: the requested window could not be focused. Inspect the current screen before retrying.");
                return withOptionalScreenshot("Focused window \"" ~
                    foregroundWindowTitle() ~ "\" with native input" ~
                    (pointerShown ? " (real pointer moved to its title bar)" : "") ~
                    (restored ? " (restored from minimized)" : "") ~ ".", screenshot);
            }
            case "click":
            case "double_click":
            case "right_click":
            {
                if (auto field = "button" in value.object)
                    if (field.type != JSONType.string)
                        return failedResult("Error: button must be left, right or middle. Nothing was clicked.");
                if (button.length && !["left", "right", "middle"].canFind(button))
                    return failedResult("Error: button must be left, right or middle. Nothing was clicked.");
                if (action == "right_click" && button.length && button != "right")
                    return failedResult("Error: right_click conflicts with button=" ~ button ~ ". Nothing was clicked.");
                const chosen = action == "right_click" ? "right" : button;
                DWORD down = MOUSEEVENTF_LEFTDOWN, up = MOUSEEVENTF_LEFTUP;
                if (chosen == "right") { down = MOUSEEVENTF_RIGHTDOWN; up = MOUSEEVENTF_RIGHTUP; }
                else if (chosen == "middle") { down = MOUSEEVENTF_MIDDLEDOWN; up = MOUSEEVENTF_MIDDLEUP; }
                return clickActionResult(x, y, action == "double_click" ? 2 : 1,
                    targetWindow, screenshot, down, up, targetApp);
            }
            case "mouse_move":
                if (!moveCursor(x, y)) return failedResult(inputTargetRefusal());
                return withOptionalScreenshot((virtualPointerActive
                    ? "Moved the ghost cursor to " : "Moved the pointer to ") ~
                    to!string(x) ~ "," ~ to!string(y) ~ ".", screenshot);
            case "drag":
                return dragActionResult(x, y, x2, y2, durationMs, button,
                    targetWindow, screenshot, targetApp);
            case "type":
                if (text.length == 0)
                    return failedResult("Error: type requires `text`.");
                if (!typeText(text, targetWindow, targetApp))
                    return failedResult(inputTargetRefusal());
                return withOptionalScreenshot(withActiveWindow("Sent " ~
                    to!string(text.length) ~ " characters to the keyboard target; application response is unverified"), screenshot);
            case "key":
                return keyResultAction(runKey(keyName, targetWindow, targetApp), screenshot);
            case "key_down":
                return keyResultAction(runHoldKey(keyName, false, targetWindow,
                    targetApp), screenshot);
            case "key_up":
                return keyResultAction(runHoldKey(keyName, true, targetWindow,
                    targetApp), screenshot);
            case "scroll":
                if (virtualPointerActive)
                {
                    if (targetWindow.length || targetApp.length)
                    {
                        string why;
                        if (resolveInputTarget(targetWindow, why, targetApp) is null)
                            return failedResult("Error: " ~ why);
                    }
                    else if (x != 0 || y != 0)
                    {
                        if (noteClickTarget(x, y) is null) return failedResult(inputTargetRefusal());
                    }
                    if (x != 0 || y != 0) virtualMoveTo(x, y);
                    if (!virtualWheel(amount)) return failedResult("Error: no valid virtual scroll target or Windows refused the post.");
                    return withOptionalScreenshot("Posted a scroll of " ~
                        to!string(amount) ~ " to the window under the " ~
                        "virtual pointer; application response is unverified.", screenshot);
                }
                // Optional x,y put the wheel over the pane to scroll instead
                // of wherever the pointer happened to be left.
                if (x != 0 || y != 0)
                {
                    auto target = noteClickTarget(x, y);
                    if (target is null) return failedResult(inputTargetRefusal());
                    if (!moveCursor(x, y)) return failedResult(inputTargetRefusal());
                }
                if (ensureInputTarget(targetWindow, true, targetApp) is null)
                    return failedResult(inputTargetRefusal());
                if (!sendMouse(MOUSEEVENTF_WHEEL, amount))
                    return failedResult(inputTargetRefusal());
                return withOptionalScreenshot(withActiveWindow("Sent native scroll of " ~
                    to!string(amount) ~ "; application response is unverified"), screenshot);
            case "wait":
                return waitForDuration(durationMs, screenshot);
            case "wait_for_change":
                return waitForChange(timeoutMs, intervalMs);
            default:
                return failedResult("Error: unknown computer action '" ~
                    action ~ "'.");
        }
    }

    /// Perform a click and report, in the reply, which window it landed in. When
    /// the point is over this app's own window the click is refused outright:
    /// the old code clicked into Aurora and the model had no way to notice.
    private ComputerUseResult clickActionResult(int x, int y, int count,
        string targetWindow, bool screenshot,
        DWORD down = MOUSEEVENTF_LEFTDOWN, DWORD up = MOUSEEVENTF_LEFTUP,
        string targetApp = "")
    {
        if (!pointInFrame(x, y))
            return failedResult(frameBoundsRefusal("click", x, y));
        void* namedTarget;
        if (targetWindow.length > 0 || targetApp.length > 0)
        {
            // An explicit window/app overrides "whatever is under the point".
            string why;
            auto hwnd = resolveInputTarget(targetWindow, why, targetApp);
            if (hwnd is null)
                return failedResult("Error: " ~ why ~
                    ". Nothing was clicked.");
            if (!virtualPointerActive)
            {
                forceForeground(hwnd);
                waitForForeground(hwnd);
            }
            namedTarget = hwnd;
            auto root = GetAncestor(WindowFromPoint2(x, y), 2);
            if (root !is null && root !is hwnd && !isOwnProcessWindow(root))
                return failedResult("Error: the point " ~ to!string(x) ~ "," ~
                    to!string(y) ~ " is in window \"" ~ windowTitleOf(root) ~
                    "\", not the requested \"" ~
                    (targetWindow.length ? targetWindow : targetApp) ~
                    "\". Nothing was clicked; take a fresh `screen` and retry.");
        }
        const target = WindowFromPoint2(x, y);
        // Progress tracking and refusal crops live in native desktop pixels;
        // x,y are pixels of the current frame, so map them once.
        const mapped = screenPointFor(x, y);
        auto before = captureScreen();
        const observation = observeDesktop(before.width, before.height, before.rgb);
        if (target !is null && desktopClickProgress.refuses(cast(size_t) target,
            virtualPointerActive, mapped[0], mapped[1], observation, down))
        {
            return focusedRecoveryResult(before, mapped[0], mapped[1],
                "Error: repeated nearby clicks produced little visible change. Nothing was clicked. " ~
                "Inspect the focused evidence, current instructions/buttons and mouse button. " ~
                "Changing coordinates slightly is not a new approach.", "nearby clicks",
                before.ok && desktopClickProgress.offerFocusedRecovery());
        }
        auto title = clickAt(x, y, count, namedTarget, down, up);
        if (title is null && computerUseInputError.length)
            return failedResult(computerUseInputError);
        if (title is null)
            return failedResult("Error: the point " ~ to!string(x) ~ "," ~
                to!string(y) ~ " is over this app's own window (or no window). " ~
                "Nothing was clicked. Name the target with `window` or `app` " ~
                "(or `focus` it first), or take a fresh `screen` and aim at " ~
                "the target application.");
        const buttonLabel = down == MOUSEEVENTF_RIGHTDOWN ? "right" :
            down == MOUSEEVENTF_MIDDLEDOWN ? "middle" : "";
        const gesture = count > 1 ? (buttonLabel.length ? buttonLabel ~ " " : "") ~ "double-click" :
            buttonLabel.length ? buttonLabel ~ "-click" : "click";
        const delivery = (virtualPointerActive ? "Queued virtual " : "Sent native ") ~ gesture;
        const output = withActiveWindow(delivery ~ " at " ~
            to!string(x) ~ "," ~ to!string(y) ~ " in window \"" ~ title ~ "\"; application response is unverified");
        // Track clicks inside batches and screenshot:false calls as well. The
        // comparison is bounded and the post-action capture is reused for JPEG.
        Thread.sleep(msecs(100));
        auto current = captureScreen();
        desktopClickProgress.record(cast(size_t) target, virtualPointerActive, mapped[0], mapped[1],
            observation, observeDesktop(current.width, current.height, current.rgb), down);
        if (!screenshot) return succeededResult(output);
        if (!current.ok) return failedResult(current.error);
        return screenshotResult(output ~ " Screen after the action");
    }

    /// Resolve a window under a screenshot point without side effects (used only
    /// to check that an explicit-window click lands where it was asked to).
    private void* WindowFromPoint2(int x, int y)
    {
        const mapped = screenPointFor(x, y);
        POINT point;
        point.x = mapped[0];
        point.y = mapped[1];
        auto hwnd = WindowFromPoint(point);
        if (hwnd is null) return null;
        auto root = GetAncestor(hwnd, 2 /*GA_ROOT*/);
        return root !is null ? root : hwnd;
    }

    /// Return focused evidence without delivering the refused input.
    private ComputerUseResult focusedRecoveryResult(in Capture before, int x, int y,
        string reason, string actionLabel, bool retry)
    {
        auto refusal = failedResult(reason);
        if (before.ok)
        {
            const w = min(640, before.width), h = min(480, before.height);
            const rx = x < w / 2 ? 0 : min(x - w / 2, before.width - w);
            const ry = y < h / 2 ? 0 : min(y - h / 2, before.height - h);
            auto crop = cropDesktop(before.width, before.height, before.rgb, rx, ry, w, h);
            auto instructions = cropDesktop(before.width, before.height, before.rgb,
                0, 0, before.width, min(160, before.height));
            refusal.images = [
                attachmentImageForData("image/jpeg", "screen-target.jpg",
                    encodeScreenshotJpeg(crop.width, crop.height, crop.rgb)),
                attachmentImageForData("image/jpeg", "screen-instructions.jpg",
                    encodeScreenshotJpeg(instructions.width, instructions.height, instructions.rgb))];
            refusal.output ~= " Attached target crop: " ~ to!string(crop.width) ~ "x" ~
                to!string(crop.height) ~ " at desktop origin (" ~ to!string(crop.x) ~ "," ~
                to!string(crop.y) ~ "). Desktop x/y = crop x/y + that origin. " ~
                "Attached instruction strip: " ~ to!string(instructions.width) ~ "x" ~
                to!string(instructions.height) ~ " at origin (0,0). Both are native pixels " ~
                "from the same current frame. ";
            // These crops are described in desktop pixels, so the frame space
            // becomes the desktop itself: a crop pixel plus its origin is the
            // coordinate the next call must pass.
            computerUseFrameOriginX = 0;
            computerUseFrameOriginY = 0;
            computerUseFrameWidth = before.width;
            computerUseFrameHeight = before.height;
            computerUseFrameNativeWidth = before.width;
            computerUseFrameNativeHeight = before.height;
            refusal.output ~= retry
                ? "One retry grounded in these crops is permitted; first verify the control, button and coordinates."
                : "The focused retry did not establish progress. Further " ~ actionLabel ~ " are withheld; choose a different action or report the blocker.";
        }
        return refusal;
    }

    private ComputerUseResult dragActionResult(int x, int y, int x2, int y2,
        int durationMs, string button, string targetWindow, bool screenshot,
        string targetApp = "")
    {
        if (button.length && !["left", "right", "middle"].canFind(button))
            return failedResult("Error: drag button must be left, right or middle. Nothing was dragged.");
        if (!pointInFrame(x, y) || !pointInFrame(x2, y2))
            return failedResult(frameBoundsRefusal("drag",
                pointInFrame(x, y) ? x2 : x, pointInFrame(x, y) ? y2 : y));
        string why;
        auto target = (targetWindow.length || targetApp.length)
            ? resolveInputTarget(targetWindow, why, targetApp)
            : noteClickTarget(x, y);
        if (target is null)
            return failedResult("Error: no safe target for the drag. Nothing was dragged. " ~ why);
        if (!virtualPointerActive && GetForegroundWindow() !is target)
        {
            forceForeground(target);
            waitForForeground(target);
        }
        if (GetAncestor(WindowFromPoint2(x, y), 2) !is target)
            return failedResult("Error: drag start does not match the target window. Nothing was dragged.");
        const mouseButton = button == "right" ? MOUSEEVENTF_RIGHTDOWN :
            button == "middle" ? MOUSEEVENTF_MIDDLEDOWN : MOUSEEVENTF_LEFTDOWN;
        const mappedStart = screenPointFor(x, y);
        const mappedEnd = screenPointFor(x2, y2);
        if (desktopDragProgress.refuses(cast(size_t) target, virtualPointerActive,
            mappedStart[0], mappedStart[1], mappedEnd[0], mappedEnd[1], mouseButton))
        {
            auto before = captureScreen();
            return focusedRecoveryResult(before, mappedStart[0], mappedStart[1],
                "Error: three same-direction drags require progress verification. Nothing was dragged. " ~
                "Scene motion does not prove the objective advanced; dragging the map can move the " ~
                "camera in the opposite direction. Inspect the instruction and calibrate the direction.",
                "same-direction drags", before.ok && desktopDragProgress.offerFocusedRecovery());
        }
        dragMouse(x, y, x2, y2, durationMs, button);
        if (computerUseInputError.length) return failedResult(computerUseInputError);
        desktopDragProgress.record(cast(size_t) target, virtualPointerActive,
            mappedStart[0], mappedStart[1], mappedEnd[0], mappedEnd[1], mouseButton);
        return withOptionalScreenshot(withActiveWindow(
            (virtualPointerActive ? "Queued virtual drag " : "Sent native drag ") ~
            (button.length ? button : "left") ~ " from " ~ to!string(x) ~ "," ~ to!string(y) ~
            " to " ~ to!string(x2) ~ "," ~ to!string(y2) ~ " in window \"" ~
            windowLabelOf(target) ~ "\"; application response is unverified"), screenshot);
    }

    /// The action's text, plus a fresh screenshot when the caller asked for one.
    private ComputerUseResult withOptionalScreenshot(string text,
        bool screenshot)
    {
        if (!screenshot) return succeededResult(text);
        Thread.sleep(msecs(100)); // allow the target to process queued input
        auto shot = screenshotResult(text ~ " Screen after the action");
        if (shot.failed) return shot;
        return shot;
    }

    /// Shared by key/key_down/key_up: keep a failure as-is, otherwise report the
    /// key plus the active window, so a mis-focused keypress is visible.
    private ComputerUseResult keyResultAction(ComputerUseResult result,
        bool screenshot)
    {
        if (result.failed) return result;
        return withOptionalScreenshot(withActiveWindow(result.output),
            screenshot);
    }

    /// Attach one screenshot after a macro/loop, so the next decision sees the
    /// result of the burst instead of acting blind.
    private ComputerUseResult withFinalScreenshot(ComputerUseResult result,
        bool screenshot)
    {
        if (result.failed && (result.images.length > 0 || desktopPolicyRefused("computer", result.output))) return result;
        if (!screenshot) return result;
        auto shot = screenshotResult("Screen after the action");
        if (shot.failed)
        {
            result.output ~= " " ~ shot.output;
            result.failed = true;
            return result;
        }
        result.output ~= " " ~ shot.output;
        result.images = shot.images;
        return result;
    }

    /// Load a macro's step array from `<workspace>/computer-macros.json`.
    /// Returns null and sets `error` when it cannot be read or found.
    private JSONValue[] macroSteps(string name, string workspace,
        out string error)
    {
        error = null;
        const path = (workspace.length ? workspace ~ "/" : "") ~
            "computer-macros.json";
        string body;
        try body = readText(path);
        catch (Exception)
        {
            error = "Error: cannot read " ~ path ~
                " (define macros as a JSON object of name -> [steps]).";
            return null;
        }
        JSONValue root;
        try root = parseJSON(body);
        catch (Exception)
        {
            error = "Error: " ~ path ~ " is not valid JSON.";
            return null;
        }
        if (root.type != JSONType.object)
        {
            error = "Error: " ~ path ~
                " must be a JSON object of name -> [steps].";
            return null;
        }
        auto entry = name in root.object;
        if (entry is null)
        {
            string names;
            foreach (key, _; root.object)
                names ~= (names.length ? ", " : "") ~ key;
            error = "Error: unknown macro \"" ~ name ~ "\". Defined: " ~
                (names.length ? names : "(none)");
            return null;
        }
        if (entry.type != JSONType.array)
        {
            error = "Error: macro \"" ~ name ~
                "\" must be an array of steps.";
            return null;
        }
        return entry.array;
    }

    /// Run a named sequence of steps from `<workspace>/computer-macros.json`.
    /// A macro is one model turn that performs many actions - the fast path for a
    /// learned sequence (a build order, a select+move, a hotkey pattern), so
    /// routine play costs no reasoning per action.
    /// `repeat` runs the whole sequence that many times and `delay_ms` pauses
    /// between runs, so a learned routine can play as a loop without any model.
    private ComputerUseResult runMacro(JSONValue value, string workspace)
    {
        const name = strip(jsonString(value, "name"));
        if (name.length == 0)
            return failedResult("Error: macro requires `name`.");
        int repeat = cast(int) jsonInt(value, "repeat", 1);
        if (repeat < 1) repeat = 1;
        if (repeat > 64) repeat = 64;
        const delayMs = jsonInt(value, "delay_ms", 0);
        string error;
        auto steps = macroSteps(name, workspace, error);
        if (error !is null) return failedResult(error);
        auto builder = appender!string();
        foreach (iteration; 0 .. repeat)
        {
            if (auto why = computerUseStopReason())
            {
                builder.put("stopped by " ~ why ~ "\n");
                return failedResult(builder.data);
            }
            auto result = runWindowsSteps(steps, false);
            builder.put("Macro \"" ~ name ~ "\" run " ~
                to!string(iteration + 1) ~ ": " ~ result.output);
            if (builder.data.length > 0 && builder.data[$ - 1] != '\n')
                builder.put("\n");
            if (result.failed)
            {
                ComputerUseResult failure;
                failure.output = builder.data;
                failure.failed = true;
                failure.images = result.images;
                return failure;
            }
            if (iteration + 1 < repeat && delayMs > 0)
                Thread.sleep(msecs(delayMs));
        }
        ComputerUseResult done;
        done.output = builder.data;
        return done;
    }

    /// Loop executor: repeat a macro for a bounded time at a fixed cadence,
    /// with no model turns - the fast layer. Stops early on the kill switch.
    private ComputerUseResult runLoop(JSONValue value, string workspace)
    {
        const name = strip(jsonString(value, "name"));
        if (name.length == 0)
            return failedResult("Error: loop requires `name` (a macro).");
        long seconds = jsonInt(value, "seconds", 10);
        if (seconds < 1) seconds = 1;
        if (seconds > 300) seconds = 300;
        long intervalMs = jsonInt(value, "interval_ms", 500);
        if (intervalMs < 100) intervalMs = 100;
        if (intervalMs > 60000) intervalMs = 60000;
        string error;
        auto steps = macroSteps(name, workspace, error);
        if (error !is null) return failedResult(error);
        const started = MonoTime.currTime;
        const deadline = started + msecs(seconds * 1000);
        size_t runs;
        while (MonoTime.currTime < deadline)
        {
            if (auto why = computerUseStopReason())
                return failedResult("Loop \"" ~ name ~ "\" stopped by " ~ why ~
                    " after " ~ to!string(runs) ~ " run(s).");
            auto result = runWindowsSteps(steps, false);
            ++runs;
            if (result.failed)
            {
                ComputerUseResult failure;
                failure.output = "Loop \"" ~ name ~ "\" stopped after " ~
                    to!string(runs) ~ " run(s): " ~ result.output;
                failure.failed = true;
                failure.images = result.images;
                return failure;
            }
            if (MonoTime.currTime >= deadline) break;
            Thread.sleep(msecs(intervalMs));
        }
        const elapsed = (MonoTime.currTime - started).total!"msecs";
        ComputerUseResult done;
        done.output = "Loop \"" ~ name ~ "\": " ~ to!string(runs) ~
            " run(s) in " ~ to!string(cast(long) elapsed) ~ " ms.";
        return done;
    }

    // -----------------------------------------------------------------------
    // Subagent: a nested model loop. The main agent hands it a short task; it
    // requests the loop model (with the `computer` tool and one screenshot),
    // executes the tool calls it returns, feeds the results back, and repeats
    // until the model answers without a tool call or the budget runs out.
    // -----------------------------------------------------------------------

    private struct UrlParts
    {
        bool secure;
        ushort port;
        string host;
        string path;
    }

    private UrlParts parseUrl(string url)
    {
        UrlParts parts;
        string rest = url;
        if (rest.startsWith("https://"))
        {
            parts.secure = true;
            parts.port = INTERNET_DEFAULT_HTTPS_PORT;
            rest = rest[8 .. $];
        }
        else if (rest.startsWith("http://"))
        {
            parts.port = 80;
            rest = rest[7 .. $];
        }
        const slash = indexOf(rest, "/");
        if (slash < 0)
        {
            parts.host = rest;
            parts.path = "/";
        }
        else
        {
            parts.host = rest[0 .. slash];
            parts.path = rest[slash .. $];
        }
        auto authority = parts.host;
        string portText;
        if (authority.startsWith("["))
        {
            const close = indexOf(authority, "]");
            if (close < 0) { parts.host = ""; return parts; }
            parts.host = authority[1 .. close];
            if (close + 1 < authority.length)
            {
                if (authority[close + 1] != ':') { parts.host = ""; return parts; }
                portText = authority[close + 2 .. $];
            }
        }
        else
        {
            const colon = lastIndexOf(authority, ":");
            if (colon >= 0)
            {
                parts.host = authority[0 .. colon];
                portText = authority[colon + 1 .. $];
            }
        }
        if (portText.length)
        {
            try parts.port = to!ushort(portText);
            catch (Exception) parts.port = 0;
        }
        return parts;
    }

    /// Quote a string as a JSON string literal.
    private string jsonQuote(string text)
    {
        auto builder = appender!string();
        builder.put('"');
        foreach (dchar c; text)
        {
            if (c == '"') builder.put("\\\"");
            else if (c == '\\') builder.put("\\\\");
            else if (c == '\n') builder.put("\\n");
            else if (c == '\r') builder.put("\\r");
            else if (c == '\t') builder.put("\\t");
            else if (cast(uint) c < 0x20)
            {
                enum hex = "0123456789abcdef";
                builder.put("\\u00");
                builder.put(hex[(cast(uint) c >> 4) & 0xF]);
                builder.put(hex[cast(uint) c & 0xF]);
            }
            else builder.put(c);
        }
        builder.put('"');
        return builder.data;
    }

    /// A kept-alive WinINet connection for the loop's rounds. Reused on purpose:
    /// opening a session + TLS handshake costs ~0.3-0.6 s, which would otherwise
    /// be paid on every round.
    private struct HttpConn
    {
        void* session;
        void* connect;
    }

    private HttpConn openHttp(string url, out string error)
    {
        HttpConn conn;
        error = null;
        const parts = parseUrl(url);
        if (!parts.host.length || parts.port == 0)
        {
            error = "invalid provider URL hostname or port.";
            return conn;
        }
        conn.session = InternetOpenW(toUTF16z("Aurora OpenCode"),
            INTERNET_OPEN_TYPE_PRECONFIG, null, null, 0);
        if (conn.session is null)
        {
            error = "could not open an HTTP session.";
            return conn;
        }
        conn.connect = InternetConnectW(conn.session, toUTF16z(parts.host),
            parts.port, null, null, INTERNET_SERVICE_HTTP, 0, 0);
        if (conn.connect is null)
        {
            error = "could not connect to " ~ parts.host ~ ".";
            InternetCloseHandle(conn.session);
            conn.session = null;
        }
        return conn;
    }

    private void closeHttp(ref HttpConn conn)
    {
        if (conn.connect !is null) InternetCloseHandle(conn.connect);
        if (conn.session !is null) InternetCloseHandle(conn.session);
        conn.connect = null;
        conn.session = null;
    }

    /// POST a JSON body and hand each response chunk to `onChunk` as it
    /// arrives, so the loop can decode sentences while the model is still
    /// writing them. Returns the whole body (the caller needs it only when the
    /// gateway ignored `stream:true` and answered with one JSON object).
    private string httpStreamPost(HttpConn conn, string url, string apiKey,
        string body, void delegate(string chunk) onChunk, out string error)
    {
        error = null;
        const parts = parseUrl(url);
        if (conn.connect is null)
        {
            error = "HTTP connection is not open.";
            return null;
        }
        uint flags = INTERNET_FLAG_RELOAD | INTERNET_FLAG_NO_CACHE_WRITE;
        if (parts.secure) flags |= INTERNET_FLAG_SECURE;
        auto request = HttpOpenRequestW(conn.connect, toUTF16z("POST"),
            toUTF16z(parts.path), null, null, null, flags, 0);
        if (request is null)
        {
            error = "could not open the request.";
            return null;
        }
        scope (exit) InternetCloseHandle(request);
        const headers = "Content-Type: application/json\r\n" ~
            "Accept: text/event-stream\r\n" ~
            "Authorization: Bearer " ~ apiKey ~ "\r\n" ~
            providerSessionHeader(effectiveComputerBaseUrl(),
                computerUseRoutingSession());
        if (!HttpSendRequestW(request, toUTF16z(headers), -1,
            cast(void*) body.ptr, cast(uint) body.length))
        {
            error = "send failed (" ~ to!string(GetLastError()) ~ ").";
            return null;
        }
        uint status;
        uint statusLength = uint.sizeof;
        uint statusIndex;
        if (!HttpQueryInfoW(request, HTTP_QUERY_STATUS_CODE |
            HTTP_QUERY_FLAG_NUMBER, &status, &statusLength, &statusIndex))
            status = 0;
        if (status != 200)
        {
            try
            {
                import std.file : write;
                const dir = environment.get("TEMP", ".");
                write(dir ~ "/aurora-subagent-request.json", body);
            }
            catch (Exception) {}
            error = "HTTP " ~ to!string(status) ~ " (body " ~
                to!string(body.length) ~ " bytes).";
            return null;
        }
        auto builder = appender!string();
        ubyte[8192] buffer;
        while (true)
        {
            uint read;
            if (!InternetReadFile(request, buffer.ptr,
                cast(uint) buffer.length, &read))
            {
                error = "read failed.";
                return null;
            }
            if (read == 0) break;
            auto chunk = appender!string();
            foreach (i; 0 .. read) chunk.put(cast(char) buffer[i]);
            builder.put(chunk.data);
            if (onChunk !is null) onChunk(chunk.data);
        }
        return builder.data;
    }

    /// Nearest-neighbour half-size copy of an RGB frame. The subagent sends one
    /// fresh frame per step; halving it keeps the image small (fewer image
    /// tokens, faster prefill) while staying readable.
    private ubyte[] halfRgb(int width, int height, in ubyte[] rgb,
        out int outWidth, out int outHeight)
    {
        outWidth = (width + 1) / 2;
        outHeight = (height + 1) / 2;
        auto out_ = new ubyte[cast(size_t) outWidth * outHeight * 3];
        foreach (y; 0 .. outHeight)
        {
            const sy = min(y * 2, height - 1);
            foreach (x; 0 .. outWidth)
            {
                const sx = min(x * 2, width - 1);
                const src = (cast(size_t) sy * width + sx) * 3;
                const dst = (cast(size_t) y * outWidth + x) * 3;
                out_[dst] = rgb[src];
                out_[dst + 1] = rgb[src + 1];
                out_[dst + 2] = rgb[src + 2];
            }
        }
        return out_;
    }

    /// One user message holding a caption and its image.
    private string imagePart(string caption, ubyte[] jpeg)
    {
        return multiImagePart([caption], [jpeg]);
    }

    /// One user message holding several caption/image pairs (the diff mode sends
    /// only the tiles that changed, each at native scale).
    private string multiImagePart(string[] captions, ubyte[][] jpegs)
    {
        auto parts = appender!string();
        parts.put(`,{"role":"user","content":[`);
        foreach (i; 0 .. captions.length)
        {
            if (i > 0) parts.put(",");
            parts.put(`{"type":"text","text":` ~ jsonQuote(captions[i]) ~ `},`);
            parts.put(`{"type":"image_url","image_url":{"url":` ~
                jsonQuote("data:image/jpeg;base64," ~
                Base64.encode(jpegs[i]).idup) ~ `}}`);
        }
        parts.put(`]}`);
        return parts.data;
    }

    private string textPart(string text)
    {
        return `,{"role":"user","content":` ~ jsonQuote(text) ~ `}`;
    }

    /// A user message carrying one image a nested tool call produced (screenshots
    /// must reach the model as image parts; tool messages are text only).
    private string attachmentPart(string caption, ChatImageAttachment image)
    {
        return `,{"role":"user","content":[{"type":"text","text":` ~
            jsonQuote(caption) ~ `},{"type":"image_url","image_url":{"url":` ~
            jsonQuote("data:" ~ image.mimeType ~ ";base64," ~ image.base64Data) ~
            `}}]}`;
    }

    /// Extract a sub-rectangle of an RGB frame.
    private ubyte[] cropRgb(int width, in ubyte[] rgb, int x, int y, int w,
        int h)
    {
        auto out_ = new ubyte[cast(size_t) w * h * 3];
        foreach (row; 0 .. h)
            foreach (col; 0 .. w)
            {
                const src = (cast(size_t) (y + row) * width + (x + col)) * 3;
                const dst = (cast(size_t) row * w + col) * 3;
                out_[dst] = rgb[src];
                out_[dst + 1] = rgb[src + 1];
                out_[dst + 2] = rgb[src + 2];
            }
        return out_;
    }

    /// How many pixels in one tile differ noticeably between two frames.
    private size_t tileChangeCount(int width, int tileX, int tileY, int tileW,
        int tileH, in ubyte[] a, in ubyte[] b)
    {
        size_t changed;
        foreach (row; 0 .. tileH)
            foreach (col; 0 .. tileW)
            {
                const p = (cast(size_t) (tileY + row) * width +
                    (tileX + col)) * 3;
                const delta = absolute(cast(int) a[p] - b[p]) +
                    absolute(cast(int) a[p + 1] - b[p + 1]) +
                    absolute(cast(int) a[p + 2] - b[p + 2]);
                if (delta > 24) ++changed;
            }
        return changed;
    }

    /// Scale a nested `computer` call's coordinates up from the per-step frame's
    /// True when a nested computer call asks for a `region` crop (native-res
    /// detail, unlike the cheap per-step frame - those must still run).
    private bool computerArgsHaveRegion(string argsJson)
    {
        JSONValue parsed;
        try parsed = parseJSON(argsJson);
        catch (Exception) return false;
        if (parsed.type != JSONType.object) return false;
        if (auto region = "region" in parsed.object)
            if (region.type == JSONType.object) return true;
        if (auto batch = "steps" in parsed.object)
            if (batch.type == JSONType.array)
                foreach (step; batch.array)
                    if (computerArgsHaveRegion(step.toString())) return true;
        return false;
    }

    /// The `action` of a nested computer call, for decisions the loop makes about
    /// it (notably: refuse a redundant `screen` capture).
    private string computerActionOf(string argsJson)
    {
        JSONValue parsed;
        try parsed = parseJSON(argsJson);
        catch (Exception) return "";
        if (parsed.type != JSONType.object) return "";
        if (auto field = "action" in parsed.object)
            if (field.type == JSONType.string) return strip(toLower(field.str));
        return "";
    }

    /// Scale a nested `computer` call's coordinates up from the per-step frame's
    /// pixel space to the tool's screenshot space. When the model reads a half or
    /// quarter frame, its x/y are in that image; without this the click lands in
    /// the wrong place.
    private string scaleComputerArgs(string argsJson, int factor)
    {
        if (factor <= 1 || argsJson.length == 0) return argsJson;
        JSONValue parsed;
        try parsed = parseJSON(argsJson);
        catch (Exception) return argsJson;
        if (parsed.type != JSONType.object) return argsJson;
        void scaleOne(ref JSONValue node)
        {
            if (node.type != JSONType.object) return;
            foreach (key; ["x", "y", "x2", "y2"])
                if (auto field = key in node.object)
                    if (field.type == JSONType.integer)
                        (*field).integer = (*field).integer * factor;
            if (auto region = "region" in node.object)
                if (region.type == JSONType.object)
                    foreach (key; ["x", "y", "w", "h"])
                        if (auto field = key in region.object)
                            if (field.type == JSONType.integer) field.integer = field.integer * factor;
            if (auto batch = "steps" in node.object)
                if (batch.type == JSONType.array)
                    foreach (ref step; batch.array) scaleOne(step);
        }
        scaleOne(parsed);
        try return toJSON(parsed);
        catch (Exception) return argsJson;
    }

    /// Test hook: scale a nested call's coordinates exactly as the subagent
    /// loop does before executing it (see scaleComputerArgs).
    public string computerUseScaledArgsForTesting(string argsJson, int factor)
    {
        return scaleComputerArgs(argsJson, factor);
    }

    /// Test hook: whether two frames differ, using the same signature the
    /// subagent loop uses to notice a missed action.
    public bool computerUseFramesDifferForTesting(in ubyte[] a, in ubyte[] b)
    {
        if (a.length != b.length || a.length < 3) return true;
        return frameChangeCount(cast(int) (a.length / 3), 1, a, b) >= 1;
    }

    /// Test hook: whether every coordinate in a nested call lies inside a
    /// `w` x `h` frame (see computerArgsWithinFrame).
    public bool computerUseArgsWithinFrameForTesting(string argsJson, int w, int h)
    {
        return computerArgsWithinFrame(argsJson, w, h);
    }

    /// Test hook: the refusal text an input action returns when no safe target
    /// window can be resolved. Pins the contract that a mis-aimed input is a
    /// loud, explicit failure rather than a silent injection into the wrong
    /// window (the bug this guard exists to prevent).
    public string computerUseInputTargetRefusalForTesting()
    {
        return inputTargetRefusal();
    }

    /// Test hook: the real-screen pixel a screenshot-space coordinate maps to,
    /// clamped to the screen - the same mapping the real and virtual pointers
    /// use, so the ghost cursor and the click it stands for never disagree.
    public int[2] computerUseVirtualPointForTesting(int x, int y, int step,
        int width, int height)
    {
        return clampScreenPoint(x, y, step, width, height);
    }

    private int[2] clampScreenPoint(int x, int y, int step, int width,
        int height)
    {
        if (step < 1) step = 1;
        long realX = cast(long) x * step;
        long realY = cast(long) y * step;
        if (realX < 0) realX = 0;
        else if (realX > width - 1) realX = width - 1;
        if (realY < 0) realY = 0;
        else if (realY > height - 1) realY = height - 1;
        return [cast(int) realX, cast(int) realY];
    }

    /// Test hook: strip redundant full-screen `screen` steps from a `steps`
    /// batch (see stripNestedScreens). `removed` reports how many were dropped.
    public string computerUseStripNestedScreensForTesting(string argsJson,
        out int removed)
    {
        return stripNestedScreens(argsJson, removed);
    }

    /// True when every x/y/x2/y2 in a nested `computer` call (including one
    /// nested inside `steps`) lies inside a `w` x `h` frame. The loop uses this
    /// to reject a call whose coordinates are outside the frame the model was
    /// looking at - a misread would otherwise become an off-screen click.
    private bool computerArgsWithinFrame(string argsJson, int w, int h)
    {
        if (w <= 0 || h <= 0) return true;
        JSONValue parsed;
        try parsed = parseJSON(argsJson);
        catch (Exception) return true;
        if (parsed.type != JSONType.object) return true;
        bool within = true;
        void check(ref JSONValue node)
        {
            if (node.type != JSONType.object) return;
            foreach (key; ["x", "y", "x2", "y2"])
                if (auto field = key in node.object)
                    if (field.type == JSONType.integer)
                    {
                        const isX = key == "x" || key == "x2";
                        const max = isX ? w : h;
                        if (field.integer < 0 || field.integer >= max)
                            within = false;
                    }
            if (auto batch = "steps" in node.object)
                if (batch.type == JSONType.array)
                    foreach (ref step; batch.array) check(step);
        }
        check(parsed);
        return within;
    }

    /// Normalize a `frame` argument to one of full/half/quarter/diff. Unknown or
    /// missing values fall back to the advertised `half`. NOTE: `half` must be in the
    /// allowed set - it used to be coerced to `quarter`, so a caller asking for
    /// `half` silently got the tiny 240x135 frame (a real accuracy loss).
    private string normalizeFrameScale(string frame)
    {
        auto s = strip(toLower(frame));
        if (s != "full" && s != "half" && s != "quarter" && s != "tiny" &&
            s != "diff")
            s = "half";
        return s;
    }

    /// How much a frame is downscaled from the 1:1 click space.
    private int frameFactorOf(string frameScale)
    {
        if (frameScale == "tiny") return 8;
        if (frameScale == "quarter") return 4;
        if (frameScale == "half") return 2;
        return 1;
    }

    /// Test hook: the downscale factor the loop uses for a `frame` argument.
    public int computerUseFrameFactorForTesting(string frame)
    {
        return frameFactorOf(normalizeFrameScale(frame));
    }

    /// Remove any full-screen `screen` step nested inside a `steps` batch. A
    /// fresh frame is attached to every subagent message, so those captures are
    /// redundant and only add latency and image bytes. Region crops are kept
    /// (they return native-resolution detail the loop sometimes needs). Returns
    /// the filtered JSON and sets `removed` to how many steps were dropped.
    private string stripNestedScreens(string argsJson, out int removed)
    {
        removed = 0;
        JSONValue parsed;
        try parsed = parseJSON(argsJson);
        catch (Exception) return argsJson;
        if (parsed.type != JSONType.object) return argsJson;
        auto batch = "steps" in parsed.object;
        if (batch is null || batch.type != JSONType.array) return argsJson;
        JSONValue[] kept;
        foreach (step; batch.array)
        {
            bool isScreen;
            bool hasRegion;
            if (step.type == JSONType.object)
            {
                if (auto a = "action" in step.object)
                    if (a.type == JSONType.string &&
                        strip(toLower(a.str)) == "screen") isScreen = true;
                if (auto r = "region" in step.object)
                    if (r.type == JSONType.object) hasRegion = true;
            }
            if (isScreen && !hasRegion) { ++removed; continue; }
            kept ~= step;
        }
        if (removed == 0) return argsJson;
        JSONValue stepsValue;
        stepsValue.array = kept;
        parsed.object["steps"] = stepsValue;
        try return toJSON(parsed);
        catch (Exception) return argsJson;
    }

    private string nestedCallArgs(string argsJson, string mode)
    {
        JSONValue parsed;
        try parsed = parseJSON(argsJson);
        catch (Exception) return argsJson;
        if (parsed.type != JSONType.object) return argsJson;
        parsed["input_mode"] = mode;
        parsed["screenshot"] = false;
        return parsed.toString();
    }

    private bool computerArgsHaveInput(string argsJson)
    {
        JSONValue parsed;
        try parsed = parseJSON(argsJson);
        catch (Exception) return false;
        if (parsed.type != JSONType.object) return false;
        if (auto batch = "steps" in parsed.object)
            if (batch.type == JSONType.array)
            {
                foreach (step; batch.array)
                    if (computerArgsHaveInput(step.toString())) return true;
                return false;
            }
        const action = jsonString(parsed, "action");
        return ["click", "double_click", "right_click", "drag", "type", "key", "key_down",
            "key_up", "focus", "mouse_move", "scroll", "macro", "loop"].canFind(action);
    }

    /// JPEG quality for the loop's per-round frame. The loop answers "what does
    /// this frame show", which survives q72 as well as q85, and the body halves -
    /// and body size, not model speed, is what makes an upload stall on a
    /// mid-band uplink. Override per call with `frame`; this is only the encode
    /// quality, so click coordinates and the pixel space are unchanged.
    private enum int loopJpegQuality = 72;

    /// First click-like point in a nested call's arguments, already in screen
    /// pixels (the caller passes scaled args). Returns false for calls that
    /// carry no click - keys, waits, scrolls - which must not be judged as if
    /// they aimed at a target.
    private bool firstClickPoint(string argsJson, out int x, out int y)
    {
        x = -1;
        y = -1;
        JSONValue parsed;
        try parsed = parseJSON(argsJson);
        catch (Exception) return false;
        if (parsed.type != JSONType.object) return false;
        if (auto batch = "steps" in parsed.object)
            if (batch.type == JSONType.array)
                foreach (stepVal; batch.array)
                    if (firstClickPoint(stepVal.toString(), x, y)) return true;
        const action = jsonString(parsed, "action");
        if (action != "click" && action != "right_click" &&
            action != "double_click" && action != "drag") return false;
        x = cast(int) jsonInt(parsed, "x", -1);
        y = cast(int) jsonInt(parsed, "y", -1);
        return x >= 0 && y >= 0;
    }

    /// Whether two points sit inside the same small box. Used to treat a click on
    /// a dead point's neighbourhood as the same dead click, so nudging a few
    /// pixels is not a new attempt.
    private bool withinBox(int ax, int ay, int bx, int by, int radius)
    {
        const dx = ax > bx ? ax - bx : bx - ax;
        const dy = ay > by ? ay - by : by - ay;
        return dx <= radius && dy <= radius;
    }

    /// The bound window's own rectangle in screen pixels. The loop captures this
    /// instead of the whole desktop, so the frame cannot show a different app
    /// than the one the actions target - the defect that made the loop describe a
    /// browser while its clicks went to the game.
    private bool windowRectOf(void* hwnd, out int x, out int y, out int w,
        out int h)
    {
        x = 0;
        y = 0;
        w = 0;
        h = 0;
        if (hwnd is null) return false;
        RECT rect;
        if (GetWindowRect(hwnd, &rect) == 0) return false;
        x = cast(int) rect.left;
        y = cast(int) rect.top;
        w = cast(int) (rect.right - rect.left);
        h = cast(int) (rect.bottom - rect.top);
        // A minimised or degenerate window is not a usable frame.
        return w >= 64 && h >= 64;
    }

    /// Add a window origin to a nested call's coordinates: the model reads a
    /// frame-relative point, but the pointer has to reach the screen point.
    private string offsetComputerArgs(string argsJson, int dx, int dy)
    {
        if ((dx == 0 && dy == 0) || argsJson.length == 0) return argsJson;
        JSONValue parsed;
        try parsed = parseJSON(argsJson);
        catch (Exception) return argsJson;
        if (parsed.type != JSONType.object) return argsJson;
        void shiftOne(ref JSONValue node)
        {
            if (node.type != JSONType.object) return;
            foreach (key; ["x", "x2"])
                if (auto field = key in node.object)
                    if (field.type == JSONType.integer)
                        (*field).integer = (*field).integer + dx;
            foreach (key; ["y", "y2"])
                if (auto field = key in node.object)
                    if (field.type == JSONType.integer)
                        (*field).integer = (*field).integer + dy;
            if (auto region = "region" in node.object)
                if (region.type == JSONType.object)
                {
                    if (auto fx = "x" in region.object)
                        if (fx.type == JSONType.integer)
                            fx.integer = fx.integer + dx;
                    if (auto fy = "y" in region.object)
                        if (fy.type == JSONType.integer)
                            fy.integer = fy.integer + dy;
                }
            if (auto batch = "steps" in node.object)
                if (batch.type == JSONType.array)
                    foreach (ref stepVal; batch.array) shiftOne(stepVal);
        }
        shiftOne(parsed);
        try return toJSON(parsed);
        catch (Exception) return argsJson;
    }

    private ComputerUseResult runSubAgent(JSONValue value, string workspace)
    {
        const task = jsonString(value, "task");
        if (task.length == 0)
            return failedResult("Error: subagent requires `task`.");
        // The streaming loop is the experimental prototype: it runs only while
        // its Settings switch is on, so an install that merely enables computer
        // use keeps the plain, one-action-per-call tool.
        if (!experimentalSentenceLoopEnabled())
            return failedResult("Error: the streaming computer use loop is an " ~
                "experimental prototype and its switch is off. Enable " ~
                "Settings > \"Streaming computer use loop (experimental)\" (or " ~
                "set AURORA_STREAMING_LOOP=1), or drive " ~
                "the desktop one action at a time with the plain actions.");
        if (effectiveComputerApiKey().length == 0 ||
            effectiveComputerBaseUrl().length == 0 ||
            effectiveComputerModel().length == 0)
            return failedResult("Error: subagent has no provider configured.");
        int maxSteps = cast(int) jsonInt(value, "max_steps", 4);
        if (maxSteps < 1) maxSteps = 1;
        // A run is the only stretch in which the desktop is driven without
        // yielding the foreground, so its step budget is what bounds sustained
        // competence: at ~1.5 s per round a cap of 16 ended every burst after
        // roughly 24 s. 48 rounds keeps a single run productive for over a
        // minute without letting a stuck loop spin indefinitely.
        if (maxSteps > 48) maxSteps = 48;
        // `frame` trades image detail for latency: full / half / quarter. A
        // downscaled frame is not 1:1 with click coordinates, so the model's
        // pixel readings are scaled back up before we execute (see frameFactor).
        string frameScale = normalizeFrameScale(jsonString(value, "frame"));
        int frameFactor = frameFactorOf(frameScale);
        // A frame wider than this is downscaled again before the model reads it,
        // which silently breaks the 1:1 click contract: the same button measured
        // at native y=789 in one delivered frame read back as y=717 in another,
        // so every aim landed near-but-off its control. Cap the declared frame
        // instead, so the image the model reads is always the exact coordinate
        // space the caption describes.
        if (frameFactor < 2 && computerUseNestedTarget !is null)
        {
            int probeX, probeY, probeW, probeH;
            if (windowRectOf(computerUseNestedTarget, probeX, probeY, probeW,
                probeH) && probeW > 1280)
                frameFactor = 2;
        }
        string loopModel = jsonString(value, "model");
        if (loopModel.length == 0) loopModel = effectiveComputerModel();
        auto previousTarget = computerUseNestedTarget;
        scope (exit) computerUseNestedTarget = previousTarget;
        string targetWhy;
        auto requestedTarget = jsonString(value, "window");
        if (!requestedTarget.length) requestedTarget = jsonString(value, "title");
        const requestedApp = strip(toLower(jsonString(value, "app")));
        if (requestedTarget.length || requestedApp.length)
        {
            computerUseNestedTarget = resolveInputTarget(requestedTarget, targetWhy,
                requestedApp);
            if (computerUseNestedTarget is null) return failedResult("Error: " ~ targetWhy);
        }
        else if (targetUsable(computerUseFocusTarget)) computerUseNestedTarget = computerUseFocusTarget;
        if (computerUseNestedTarget !is null && !virtualPointerActive &&
            ensureInputTarget(windowTitleOf(computerUseNestedTarget), false) is null)
            return failedResult("Error: nested loop could not focus its target window.");
        const loopMode = virtualPointerActive ? "virtual" : "native";
        // `reasoning`: "default" (thought on) is slower but better at spatial
        // judgements; "none" omits hidden thinking for the fastest reactions.
        // Default is "none" for the ~6 s-per-reaction playtest target; pass
        // "reasoning":"default" to trade speed back for spatial care.
        string reasoningArg = strip(toLower(jsonString(value, "reasoning")));
        // An explicit call value wins; otherwise the operator's computer-use
        // Thinking level from Settings applies to every round of the run.
        if (reasoningArg.length == 0) reasoningArg = computerUseThinkingMode;
        if (reasoningArg.length == 0) reasoningArg = "none";
        long seconds = jsonInt(value, "seconds", 60);
        if (seconds < 5) seconds = 5;
        if (seconds > 300) seconds = 300;
        const deadline = MonoTime.currTime + msecs(seconds * 1000);
        const endpoint = effectiveComputerBaseUrl() ~ "/chat/completions";
        // One connection for the whole run: a fresh session + TLS handshake per
        // round would add ~0.3-0.6 s to every step.
        string httpError;
        auto http = openHttp(endpoint, httpError);
        if (httpError !is null)
            return failedResult("Error: subagent " ~ httpError);
        scope (exit) closeHttp(http);
        auto toolDefs = experimentalComputerUseTools();
        if (toolDefs.length == 0)
            return failedResult("Error: subagent needs computer use.");
        const toolJson = `{"type":"function","function":{"name":` ~
            jsonQuote(toolDefs[0].name) ~ `,"description":` ~
            jsonQuote(toolDefs[0].description) ~ `,"parameters":` ~
            toolDefs[0].parametersJson ~ `}}`;
        string system = "You operate the desktop using computer use (the `computer` tool). Each frame shows the " ~
            "bound window, not the whole desktop. Inspect the current screenshot before each " ~
            "decision. Read coordinates in the main image's pixel space; the tool scales them. " ~
            "Native detail crops report desktop origins: add their origin, " ~
            "then divide by the main frame scale for subsequent actions. You may inspect a crop " ~
            "without sending input. A text label or tooltip is not a control: hover an " ~
            "unfamiliar control with mouse_move first and confirm the frame changes before " ~
            "clicking it. Batch only actions whose controls and targets are already " ~
            "established; when the next two to four actions are already determined, send " ~
            "them as one `steps` batch, because every round costs a full model call. Verify " ~
            "the visible instruction or control actually advanced before " ~
            "claiming progress; motion, queued input and pixel changes are not goal verification. " ~
            "After two ineffective attempts, inspect a crop or change approach; report a blocker " ~
            "rather than repeat guessed actions. Camera dragging may move the view opposite to " ~
            "the drag: calibrate with one small action and a stationary landmark. For edge panning " ~
            "use mouse_move followed by wait with duration_ms; wait_for_change can end on animation. " ~
            "Stop and report the exact visible state when the goal is achieved or you are stuck.";
        // The sentence discipline is the loop's contract: frame first, then one
        // sentence about it, then exactly one action.
        system ~= " " ~ sentenceLoopPrompt();
        if (computerUseNestedTarget !is null)
            system ~= " This loop is bound to window \"" ~ windowTitleOf(computerUseNestedTarget) ~
                "\". Remain inside it; desktop-switching shortcuts and other windows are refused.";
        system ~= " Input mode is " ~ loopMode ~ "; nested calls inherit this mode.";
        // The loop has no memory of its own: carry operator-provided context into
        // the prompt. One generic file, <workspace>/computer-use-notes.md, holds
        // whatever the operator wants remembered (coordinates, hotkeys, screen
        // layouts) - no app- or game-specific format. Bounded; the live screen
        // wins any conflict.
        try
        {
            const notesPath = (workspace.length ? workspace ~ "/" : "") ~
                "computer-use-notes.md";
            const context = readText(notesPath);
            if (context.length > 0)
                system ~= "\n\nOperator notes (may be stale; the live screen " ~
                    "wins any conflict):\n" ~
                    context[0 .. (context.length > 3000 ? 3000 : context.length)];
        }
        catch (Exception) {}
        // `notes`: operator observations folded into the loop's system prompt.
        {
            const notes = jsonString(value, "notes");
            if (notes.length > 0)
                system ~= "\n\nOperator observations (rely on these):\n" ~
                    notes[0 .. (notes.length > 800 ? 800 : notes.length)];
        }
        auto messages = appender!string();
        messages.put(`[{"role":"system","content":` ~ jsonQuote(system) ~ `}`);
        messages.put(`,{"role":"user","content":` ~ jsonQuote(task) ~ `}`);
        // The loop trims its OWN context: it keeps a stable prefix (system +
        // task) and only the newest exchanges, so a long session stays small and
        // fast instead of re-prefilling a growing history every round.
        const prefixText = messages.data;
        // Longer runs need a longer memory: with 48 rounds available, keeping
        // only six exchanges meant the loop re-derived the situation from
        // scratch every few steps and drifted off the mission. Twelve exchanges
        // is still a small prefix but enough to carry the plan across a run.
        enum size_t trimCap = 32000;
        string[] recentSegments;
        auto log_ = appender!string();
        string answer;
        size_t steps;
        // A capture order needs the squad to stand still for roughly 20 seconds,
        // but this loop acts about every 1.7 s. Without a cooldown every new
        // right-click cancelled the order before it, so squads walked in circles
        // and no point was ever captured ("only walking around"). After a ground
        // order, refuse further orders for a few rounds and make it wait instead.
        int holdRoundsRemaining;
        // `diff` mode needs the previous frame to compute what changed.
        ubyte[] previousFrame;
        int previousWidth;
        bool havePreviousFrame;
        bool previousRoundHadAction;
        // Where the last click landed, in screen pixels, and what it was. The
        // round judges THAT spot: a whole-frame "something moved" is satisfied
        // by any animation (walking soldiers, a blinking HUD), which is how four
        // near-identical right-clicks in a row counted as progress.
        int lastActionX = -1;
        int lastActionY = -1;
        string lastActionWhat;
        // Points that produced no visible change, remembered for the whole run.
        // Re-clicking a dead point - or its neighbour - is the observed failure:
        // two identical clicks on the "Tactical Map" helptext label.
        int[] deadX;
        int[] deadY;
        // Consecutive clicks that changed nothing in their own area. Scattered
        // blind clicking walks straight past a point-distance rule (observed:
        // three dead clicks at 1540,440 / 1600,800 / 1580,580), so the streak,
        // not the location, is what has to stop the run.
        int deadClickStreak;
        bool lastRoundFailed;
        string pendingEvidence;
        // Latency accounting for the "how many seconds per reaction" goal.
        // Awareness = settle + capture + model round; response = running the
        // actions the model returned. Measured, never guessed.
        long captureTotalMs;
        long modelTotalMs;
        long actionTotalMs;
        long roundTotalMs;
        // Sentence pace: the cycle the operator feels is sentence to sentence,
        // and the first sentence of a round is what the provider's latency
        // actually costs. Both are measured here, never estimated.
        SentencePace pace;
        MonoTime firstSentenceAt;
        bool hasFirstSentenceAt;
        foreach (step; 0 .. maxSteps)
        {
            if (auto why = computerUseStopReason())
            {
                log_.put("stopped by " ~ why ~ "\n");
                break;
            }
            if (MonoTime.currTime >= deadline)
            {
                log_.put("time budget reached\n");
                break;
            }
            const roundStarted = MonoTime.currTime;
            ++pace.rounds;
            if (holdRoundsRemaining > 0) --holdRoundsRemaining;
            string screenPart;
            if (computerUseNestedTarget !is null && !virtualPointerActive &&
                ensureInputTarget(windowTitleOf(computerUseNestedTarget), false) is null)
                return failedResult("Error: nested loop lost its target window. No further input was sent.");
            // Let the UI settle so this frame reflects the previous action
            // rather than the state before it.
            Thread.sleep(msecs(300));
            // The frame and the actions must describe the same window. The
            // capture below is the whole desktop, so if another app still holds
            // the foreground after the raise, the sentence would reason about
            // that app while the clicks land in ours. Re-assert once more and
            // otherwise refuse with the reason instead of driving blind.
            if (computerUseNestedTarget !is null && !virtualPointerActive)
            {
                auto fg = GetForegroundWindow();
                if (fg !is computerUseNestedTarget &&
                    GetAncestor(fg, 2) !is computerUseNestedTarget)
                {
                    forceForeground(computerUseNestedTarget);
                    Thread.sleep(msecs(200));
                    fg = GetForegroundWindow();
                    if (fg !is computerUseNestedTarget &&
                        GetAncestor(fg, 2) !is computerUseNestedTarget)
                        return failedResult("Error: the nested loop's target window \"" ~
                            windowTitleOf(computerUseNestedTarget) ~ "\" is not in " ~
                            "front, so the captured frame would show a different " ~
                            "window than the one its actions target. Raise that " ~
                            "window and retry.");
                }
            }
            // Frame from the bound window's own rectangle rather than the whole
            // desktop: a desktop frame can show another app whenever z-order
            // shifts, which is what produced sentences about a browser while the
            // actions went to the game. The origin is added back to every nested
            // click so frame-relative points still land correctly on screen.
            int frameOffX;
            int frameOffY;
            int frameOffW;
            int frameOffH;
            bool haveWindowFrame;
            if (computerUseNestedTarget !is null && !virtualPointerActive)
                haveWindowFrame = windowRectOf(computerUseNestedTarget,
                    frameOffX, frameOffY, frameOffW, frameOffH);
            const captureStarted = MonoTime.currTime;
            auto shot = haveWindowFrame
                ? captureScreen(frameOffX, frameOffY, frameOffW, frameOffH)
                : captureScreen();
            const captureMs = (MonoTime.currTime - captureStarted).total!"msecs";
            captureTotalMs += captureMs;
            if (!shot.ok) return failedResult("Error: nested loop has no current screen. " ~ shot.error);
            // Visual first: the row shows the frame the next sentence must be
            // about, so the operator sees the same order the model does.
            computerUseProgressLine("frame " ~ to!string(shot.width) ~ "x" ~
                to!string(shot.height) ~ " · " ~ millisecondsText(captureMs) ~
                " · round " ~ to!string(pace.rounds));
            // Keep the bound window in front for the whole round. A game that
            // pauses itself on focus loss would otherwise freeze during the
            // model call - Aurora's own progress update can take the foreground -
            // and every action would land on that pause overlay instead of the
            // battlefield.
            // Only step in when the target actually lost the foreground:
            // forcing a foreground switch every round is itself a focus change,
            // and an app that pauses on focus loss reacts to it, so the round's
            // action lands on the pause overlay. Nothing to fix when it is
            // already in front.
            if (computerUseNestedTarget !is null && !virtualPointerActive)
            {
                auto nowForeground = GetForegroundWindow();
                if (nowForeground !is computerUseNestedTarget &&
                    GetAncestor(nowForeground, 2) !is computerUseNestedTarget)
                    forceForeground(computerUseNestedTarget);
            }
            // Did the previous round's action change anything? A game UI that
            // swallows a click leaves the frame byte-identical; tell the model,
            // which otherwise re-clicks the same dead spot forever.
            string correctionPart;
            if (shot.ok)
            {
                const unchanged = havePreviousFrame &&
                    previousWidth == shot.width &&
                    previousFrame.length == shot.rgb.length &&
                    frameChangeCount(shot.width, shot.height, shot.rgb,
                        previousFrame) < frameChangeThreshold;
                // Local judgement: did the box around the click respond?
                size_t localChanged = size_t.max;
                if (previousRoundHadAction && lastActionX >= 0 &&
                    havePreviousFrame && previousWidth == shot.width &&
                    previousFrame.length == shot.rgb.length)
                {
                    enum int boxHalf = 110;
                    int bx = lastActionX - frameOffX - boxHalf;
                    int by = lastActionY - frameOffY - boxHalf;
                    if (bx < 0) bx = 0;
                    if (by < 0) by = 0;
                    const bw = min(220, shot.width - bx);
                    const bh = min(220, shot.height - by);
                    if (bw > 0 && bh > 0)
                        localChanged = tileChangeCount(shot.width, bx, by,
                            bw, bh, shot.rgb, previousFrame);
                }
                if (unchanged && previousRoundHadAction)
                {
                    correctionPart = textPart("Note: the screen did NOT change " ~
                        "after your last action - it probably missed or the " ~
                        "target was elsewhere. Re-locate the control in THIS " ~
                        "frame and click a different point; do not repeat the " ~
                        "same click.");
                    log_.put("note: injected identical-frame correction\n");
                }
                else if (localChanged != size_t.max && localChanged < 300)
                {
                    deadX ~= lastActionX;
                    deadY ~= lastActionY;
                    correctionPart = textPart("Note: your last " ~
                        lastActionWhat ~ " at screen (" ~
                        to!string(lastActionX) ~ "," ~ to!string(lastActionY) ~
                        ") changed nothing in that area. That spot did not " ~
                        "respond: do NOT click it, or a point next to it, a " ~
                        "second time. Read THIS frame and choose a visibly " ~
                        "different target, or report the blocker.");
                    log_.put("note: dead-click correction at " ~
                        to!string(lastActionX) ~ "," ~ to!string(lastActionY) ~
                        " (" ~ to!string(localChanged) ~ " px changed)\n");
                }
                if (localChanged != size_t.max)
                {
                    if (localChanged < 300) ++deadClickStreak;
                    else deadClickStreak = 0;
                }
                lastActionX = -1;
                lastActionY = -1;
                lastActionWhat = "";
                havePreviousFrame = true;
            }
            if (shot.ok)
            {
                if (frameScale == "diff")
                {
                    if (previousFrame.length != shot.rgb.length)
                    screenPart = imagePart("Full screen (first look; " ~
                        "coordinates are in this image's pixels):",
                        encodeScreenshotJpeg(shot.width, shot.height,
                            shot.rgb, loopJpegQuality));
                    else
                    {
                        enum int tileW = 240;
                        enum int tileH = 180;
                        enum size_t tileMinChanged = 400;
                        const cols = (shot.width + tileW - 1) / tileW;
                        const rows = (shot.height + tileH - 1) / tileH;
                        int[] tiles;
                        size_t[] counts;
                        foreach (ty; 0 .. rows)
                            foreach (tx; 0 .. cols)
                            {
                                const x = tx * tileW;
                                const y = ty * tileH;
                                const w = min(tileW, shot.width - x);
                                const h = min(tileH, shot.height - y);
                                tiles ~= cast(int) (ty * cols + tx);
                                counts ~= tileChangeCount(shot.width, x, y, w,
                                    h, shot.rgb, previousFrame);
                            }
                        string[] captions;
                        ubyte[][] jpegs;
                        foreach (_; 0 .. 6)
                        {
                            int best = -1;
                            size_t bestCount;
                            foreach (slot, index; tiles)
                                if (counts[slot] >= tileMinChanged &&
                                    (best < 0 || counts[slot] > bestCount))
                                {
                                    best = cast(int) slot;
                                    bestCount = counts[slot];
                                }
                            if (best < 0) break;
                            counts[best] = 0;
                            const tx = tiles[best] % cols;
                            const ty = tiles[best] / cols;
                            const x = tx * tileW;
                            const y = ty * tileH;
                            const w = min(tileW, shot.width - x);
                            const h = min(tileH, shot.height - y);
                            captions ~= "Changed area: origin " ~ to!string(x) ~
                                "," ~ to!string(y) ~ ", size " ~ to!string(w) ~
                                "x" ~ to!string(h) ~ " (coordinates are in the " ~
                                "current frame's pixels; add this origin to a " ~
                                "point read inside the tile):";
                            jpegs ~= encodeScreenshotJpeg(w, h,
                                cropRgb(shot.width, shot.rgb, x, y, w, h));
                        }
                        screenPart = jpegs.length > 0
                            ? multiImagePart(captions, jpegs)
                            : textPart("No significant screen change since the " ~
                              "last step. Continue if there is a next action.");
                    }
                }
                else
                {
                int frameWidth = shot.width;
                int frameHeight = shot.height;
                auto frame = shot.rgb;
                for (int f = frameFactor; f > 1; f /= 2)
                    frame = halfRgb(frameWidth, frameHeight, frame,
                        frameWidth, frameHeight);
                auto jpeg = encodeScreenshotJpeg(frameWidth, frameHeight,
                    frame, loopJpegQuality);
                // Surface the body size the link actually has to carry: with the
                // frame this small the upload stops being the visible cost, and
                // an operator can see that instead of inferring it from stalls.
                computerUseProgressLine("image " ~
                    to!string(jpeg.length / 1024) ~ " KB · " ~
                    to!string(frameWidth) ~ "x" ~ to!string(frameHeight) ~
                    " · q" ~ to!string(loopJpegQuality));
                const caption = frameFactor == 1
                    ? "Current screen (same pixel space as click coordinates):"
                    : "Current screen: this image is " ~
                      to!string(frameWidth) ~ "x" ~ to!string(frameHeight) ~
                      " pixels (a 1/" ~ to!string(frameFactor) ~ " downscale of " ~
                      to!string(shot.width) ~ "x" ~ to!string(shot.height) ~
                      " native desktop). Give click x,y in THIS image's " ~
                      "pixels; the tool multiplies them by " ~
                      to!string(frameFactor) ~ " for you:";
                screenPart = `,{"role":"user","content":[{"type":"text","text":` ~
                    jsonQuote(caption) ~
                    `},{"type":"image_url","image_url":{"url":` ~
                    jsonQuote("data:image/jpeg;base64," ~
                    Base64.encode(jpeg).idup) ~ `}}]}`;
                }
                previousFrame = shot.rgb;
                previousWidth = shot.width;
            }
            const body = `{"model":` ~ jsonQuote(loopModel) ~
                `,"messages":` ~ messages.data ~ correctionPart ~ screenPart ~ pendingEvidence ~
                `],"tools":[` ~
                toolJson ~ `],"tool_choice":"auto",` ~
                // This loop builds its own payload, so it must not invent
                // fields the chat path refuses to send. Only a standard effort
                // chosen for this round (or the operator's computer-use level)
                // is forwarded; `off`/`none`/unset omit the field and let the
                // route use its own default.
                computerUseReasoningField(reasoningArg) ~
                `"stream":true}`;
            pendingEvidence = "";
            const modelStarted = MonoTime.currTime;
            // Streaming round: every complete sentence is shown the moment it
            // decodes, so the loop reads as `frame, sentence, action` live
            // instead of one silent request per step. The action runs as soon
            // as the provider closes the message, before the connection is
            // released and the next frame is captured.
            bool paceMessages;
            void showSentence(string sentence)
            {
                if (!paceMessages)
                {
                    paceMessages = true;
                    const now = MonoTime.currTime;
                    pace.firstSentenceMs = (now - modelStarted).total!"msecs";
                    if (hasFirstSentenceAt)
                        pace.lastCycleMs = (now - firstSentenceAt).total!"msecs";
                    firstSentenceAt = now;
                    hasFirstSentenceAt = true;
                }
                ++pace.sentences;
                // The sentence is the round's visible output: keep it in the
                // loop's own log so the result reads sentence -> action, and
                // show it live in the tool row while the round is still open.
                log_.put("sentence " ~ to!string(pace.rounds) ~ "." ~
                    to!string(pace.sentences) ~ ": " ~ sentence ~ "\n");
                computerUseProgressLine("sentence " ~ to!string(pace.rounds) ~
                    "." ~ to!string(pace.sentences) ~ " · " ~
                    millisecondsText((MonoTime.currTime - modelStarted).total!"msecs") ~
                    ": " ~ sentence);
                // Showing the sentence can take the foreground, and this game
                // pauses itself the instant it loses focus - which left the round's
                // action landing on a pause overlay instead of the battlefield.
                // Put the bound window back in front before the action runs.
                if (computerUseNestedTarget !is null && !virtualPointerActive)
                {
                    auto actionForeground = GetForegroundWindow();
                    if (actionForeground !is computerUseNestedTarget &&
                        GetAncestor(actionForeground, 2) !is computerUseNestedTarget)
                        forceForeground(computerUseNestedTarget);
                }
            }
            auto decoder = new ProviderStreamDecoder;
            string pendingText;
            bool messageFinished;
            bool sse;
            string sseTail;
            decoder.emit = delegate(OpenCodeEvent event)
            {
                if (event.kind == OpenCodeEventKind.delta && !event.reasoning)
                {
                    pendingText ~= event.text;
                    foreach (sentence; takeSentences(pendingText))
                        showSentence(sentence);
                }
                else if (event.kind == OpenCodeEventKind.done ||
                    event.kind == OpenCodeEventKind.toolCalls)
                    messageFinished = true;
            };
            string error;
            const read = httpStreamPost(http, endpoint,
                effectiveComputerApiKey(), body, (string chunk)
                {
                    if (!sse)
                    {
                        const probe = strip(chunk);
                        if (probe.length >= 5 && probe[0 .. 5] == "data:")
                            sse = true;
                        else
                        {
                            // A gateway that ignored `stream:true` sends one
                            // JSON object; keep it whole and parse it below.
                            return;
                        }
                    }
                    sseTail = decoder.feed(sseTail ~ chunk);
                }, error);
            if (read is null)
                return failedResult("Error: subagent " ~ error);
            string content;
            OpenCodeToolCall[] streamed;
            if (sse)
            {
                foreach (sentence; takeSentences(pendingText, true))
                    showSentence(sentence);
                decoder.finish();
                if (decoder._streamError.length)
                    return failedResult("Error: subagent " ~ decoder._streamError);
                content = decoder._streamContent;
                streamed = decoder._streamToolCalls.dup;
            }
            else
            {
                JSONValue parsed;
                try parsed = parseJSON(read);
                catch (Exception)
                    return failedResult("Error: subagent got invalid JSON back: " ~
                        read[0 .. (read.length > 300 ? 300 : read.length)]);
                if (parsed.type != JSONType.object)
                    return failedResult("Error: subagent response was not an " ~
                        "object (len=" ~ to!string(read.length) ~ ", err=" ~
                        to!string(GetLastError()) ~ "): " ~
                        read[0 .. (read.length > 300 ? 300 : read.length)]);
                auto choices = "choices" in parsed.object;
                if (choices is null || choices.type != JSONType.array ||
                    choices.array.length == 0)
                    return failedResult("Error: subagent response had no choices.");
                auto message = "message" in choices.array[0].object;
                if (message is null || message.type != JSONType.object)
                    return failedResult("Error: subagent response had no message.");
                if (auto c = "content" in message.object)
                    if (c.type == JSONType.string) content = c.str;
                if (content.length)
                    showSentence(content);
                if (auto list = "tool_calls" in message.object)
                    if (list.type == JSONType.array)
                        foreach (entry; list.array)
                        {
                            OpenCodeToolCall single;
                            if (auto id = "id" in entry.object)
                                if (id.type == JSONType.string) single.id = id.str;
                            if (auto fn = "function" in entry.object)
                            {
                                if (auto nm = "name" in fn.object)
                                    if (nm.type == JSONType.string)
                                        single.name = nm.str;
                                if (auto ar = "arguments" in fn.object)
                                    if (ar.type == JSONType.string)
                                        single.arguments = ar.str;
                            }
                            streamed ~= single;
                        }
            }
            // Appending to `.array` needs an array-typed value, not the default
            // `null` JSONValue.
            JSONValue calls = JSONValue.emptyArray;
            foreach (streamedCall; streamed)
            {
                JSONValue entry;
                entry["id"] = streamedCall.id;
                entry["type"] = "function";
                JSONValue fn;
                fn["name"] = streamedCall.name;
                fn["arguments"] = streamedCall.arguments;
                entry["function"] = fn;
                calls.array ~= entry;
            }
            const hasCalls = calls.array.length > 0;
            // A streamed call may be cut off by a dropped connection; only a
            // complete argument object from a closed message may run.
            const messageClosed = !sse || messageFinished;
            ++steps;
            modelTotalMs += (MonoTime.currTime - modelStarted).total!"msecs";
            if (!hasCalls)
            {
                answer = content;
                roundTotalMs += (MonoTime.currTime - roundStarted).total!"msecs";
                break;
            }
            const actionStarted = MonoTime.currTime;
            bool roundHadAction;
            lastRoundFailed = false;
            auto toolCallsJson = appender!string();
            auto toolResultsJson = appender!string();
            ChatImageAttachment[] resultShots;
            foreach (call; calls.array)
            {
                string id;
                if (auto idField = "id" in call.object)
                    if (idField.type == JSONType.string) id = idField.str;
                string name;
                string argsJson = "{}";
                if (auto fn = "function" in call.object)
                {
                    if (fn.type == JSONType.object)
                    {
                        if (auto nm = "name" in fn.object)
                            if (nm.type == JSONType.string) name = nm.str;
                        if (auto ar = "arguments" in fn.object)
                            if (ar.type == JSONType.string) argsJson = ar.str;
                    }
                }
                if (toolCallsJson.data.length > 0) toolCallsJson.put(",");
                toolCallsJson.put(`{"id":` ~ jsonQuote(id) ~
                    `,"type":"function","function":{"name":` ~
                    jsonQuote(name) ~ `,"arguments":` ~ jsonQuote(argsJson) ~
                    `}}`);
                ComputerUseResult result;
                if (!actionArgumentsReady(argsJson, messageClosed))
                    // Streamed arguments that never completed are not a call:
                    // running the fragment would click whatever the truncated
                    // JSON happened to contain.
                    result = failedResult("Rejected: this call's streamed " ~
                        "arguments never completed, so nothing was executed. " ~
                        "Re-issue the action.");
                else if (name == "computer")
                {
                    // A `screen` call is redundant (a fresh frame is attached to
                    // every message) and its full-frame result would flood the
                    // request with a huge image on every step.
                    if (computerActionOf(argsJson) == "screen")
                    {
                        // A full-screen capture is redundant (a frame is attached
                        // to every message), but a `region` crop is the way to get
                        // native-resolution detail, so let those through.
                        if (computerArgsHaveRegion(argsJson))
                            result = experimentalComputerUseExecute(
                                nestedCallArgs(scaleComputerArgs(argsJson, frameFactor), loopMode), workspace);
                        else
                            result = succeededResult("Skipped: a current " ~
                                "screenshot is already attached to this " ~
                                "conversation - read positions from it. Use " ~
                                "`screen` with a small `region` if you need " ~
                                "native-resolution detail.");
                    }
                    else
                    {
                        // The frame the model just read is `frameFactor` times
                        // smaller than the click space. A coordinate outside that
                        // frame is a misread; executing it would be an off-screen
                        // click that silently does nothing (the observed drag to
                        // 1040,960 in a 480x270 frame). Reject and tell it.
                        const coordW = shot.ok ? shot.width / frameFactor : 0;
                        const coordH = shot.ok ? shot.height / frameFactor : 0;
                        if (!computerArgsWithinFrame(argsJson, coordW, coordH))
                        {
                            result = failedResult("Rejected: this call's " ~
                                "coordinates fall outside the " ~
                                to!string(coordW) ~ "x" ~ to!string(coordH) ~
                                " frame you were shown. Re-read the attached " ~
                                "frame and give x in 0.." ~
                                to!string(coordW - 1) ~ " and y in 0.." ~
                                to!string(coordH - 1) ~ ".");
                            log_.put("note: rejected an out-of-frame call\n");
                        }
                        else
                        {
                            int stripped;
                            const filtered = stripNestedScreens(argsJson,
                                stripped);
                            const scaledArgs = nestedCallArgs(
                                offsetComputerArgs(
                                    scaleComputerArgs(filtered, frameFactor),
                                    frameOffX, frameOffY),
                                loopMode);
                            int clickedX;
                            int clickedY;
                            const aims = firstClickPoint(scaledArgs, clickedX,
                                clickedY);
                            bool deadRepeat;
                            if (aims)
                                foreach (i; 0 .. deadX.length)
                                    if (withinBox(clickedX, clickedY, deadX[i],
                                        deadY[i], 60))
                                    {
                                        deadRepeat = true;
                                        break;
                                    }
                            // After two dead clicks, stop the FAILING AREA, not the
                            // whole run: the model must still be able to reach a
                            // genuinely different control (it was blocked from
                            // clicking RESUME after missing the Continue button).
                            bool nearDeadArea;
                            if (aims)
                                foreach (i; 0 .. deadX.length)
                                    if (withinBox(clickedX, clickedY, deadX[i],
                                        deadY[i], 400))
                                    {
                                        nearDeadArea = true;
                                        break;
                                    }
                            if (aims && deadClickStreak >= 2 && nearDeadArea)
                            {
                                result = failedResult("Refused: clicking near " ~
                                    "this area has changed nothing, so it is not " ~
                                    "working. Choose a control well away from it " ~
                                    "(a different button or panel), take a " ~
                                    "non-click action, or report where you are " ~
                                    "stuck.");
                                log_.put("note: refused a click near a dead area\n");
                            }
                            else if (deadRepeat)
                            {
                                result = failedResult("Refused: that area did " ~
                                    "not respond to your earlier click, so it is " ~
                                    "not a control. Do not click it again - choose " ~
                                    "a different target or report the blocker.");
                                log_.put("note: refused a repeat click at " ~
                                    to!string(clickedX) ~ "," ~
                                    to!string(clickedY) ~ "\n");
                            }
                            else
                            {
                                const actionKind = computerActionOf(scaledArgs);
                                if (actionKind == "right_click" && holdRoundsRemaining > 0)
                                {
                                    result = failedResult("Refused: you gave a " ~
                                        "move or capture order a moment ago. A " ~
                                        "capture needs the squad to stand still " ~
                                        "for about 20 seconds, and a new " ~
                                        "right-click cancels the order that was " ~
                                        "already running. Wait instead - do not " ~
                                        "right-click the ground until the capture " ~
                                        "completes.");
                                    log_.put("note: refused a move order during " ~
                                        "capture hold\n");
                                }
                                else
                                {
                                    // Nested arguments are already in desktop
                                    // pixels (scaleComputerArgs +
                                    // offsetComputerArgs), so the tool must not
                                    // add the loop frame's origin a second time.
                                    const savedOriginX = computerUseFrameOriginX;
                                    const savedOriginY = computerUseFrameOriginY;
                                    const savedWidth = computerUseFrameWidth;
                                    const savedHeight = computerUseFrameHeight;
                                    const savedNativeWidth = computerUseFrameNativeWidth;
                                    const savedNativeHeight = computerUseFrameNativeHeight;
                                    computerUseFrameOriginX = 0;
                                    computerUseFrameOriginY = 0;
                                    // Zero means "the desktop" for the bounds
                                    // check, which is the space these args use.
                                    computerUseFrameWidth = 0;
                                    computerUseFrameHeight = 0;
                                    computerUseFrameNativeWidth = 0;
                                    computerUseFrameNativeHeight = 0;
                                    result = experimentalComputerUseExecute(
                                        scaledArgs, workspace);
                                    computerUseFrameOriginX = savedOriginX;
                                    computerUseFrameOriginY = savedOriginY;
                                    computerUseFrameWidth = savedWidth;
                                    computerUseFrameHeight = savedHeight;
                                    computerUseFrameNativeWidth = savedNativeWidth;
                                    computerUseFrameNativeHeight = savedNativeHeight;
                                    if (!result.failed && aims)
                                    {
                                        lastActionX = clickedX;
                                        lastActionY = clickedY;
                                        lastActionWhat = actionKind;
                                        previousRoundHadAction = true;
                                        // Give the order time to pay off: about
                                        // ten seconds of standing still, which
                                        // is what a capture actually needs.
                                        if (actionKind == "right_click")
                                            holdRoundsRemaining = 6;
                                    }
                                }
                            }
                            if (stripped > 0)
                                result.output = "Skipped " ~
                                    to!string(stripped) ~ " redundant " ~
                                    "full-screen capture(s) in the batch. " ~
                                    result.output;
                            roundHadAction |= !result.failed && computerArgsHaveInput(filtered);
                        }
                    }
                }
                else
                    result = failedResult("Error: unknown tool '" ~ name ~
                        "'.");
                log_.put("step " ~ to!string(step + 1) ~ " " ~ name ~ ": " ~
                    result.output ~ " [round " ~
                    to!string((MonoTime.currTime - roundStarted).total!"msecs") ~
                    " ms]\n");
                lastRoundFailed |= result.failed;
                foreach (image; result.images)
                    if (computerArgsHaveRegion(argsJson) || image.name == "screen-target.jpg" ||
                        image.name == "screen-instructions.jpg") resultShots ~= image;
                if (toolResultsJson.data.length > 0) toolResultsJson.put(",");
                toolResultsJson.put(`{"role":"tool","tool_call_id":` ~
                    jsonQuote(id) ~ `,"content":` ~ jsonQuote(result.output) ~
                    `}`);
            }
            const segStart = messages.data.length;
            messages.put(`,{"role":"assistant","content":null,"tool_calls":[` ~
                toolCallsJson.data ~ `]}`);
            messages.put(`,` ~ toolResultsJson.data);
            recentSegments ~= messages.data[segStart .. $];
            if (messages.data.length > trimCap)
            {
                const keep = recentSegments.length > 12 ?
                    recentSegments[$ - 12 .. $] : recentSegments;
                auto rebuilt = appender!string();
                rebuilt.put(prefixText);
                foreach (s; keep) rebuilt.put(s);
                messages = rebuilt;
                recentSegments = keep.dup;
            }
            // Detail evidence is ephemeral: only the next request receives it.
            // Routine full frames are already supplied by the next live capture.
            const firstEvidence = resultShots.length > 2 ? resultShots.length - 2 : 0;
            foreach (image; resultShots[firstEvidence .. $])
                pendingEvidence ~= attachmentPart("Requested detail/recovery evidence from the preceding " ~
                    "tool result. Use its reported desktop origin; subsequent actions still use the " ~
                    "main frame's pixels (native coordinates divided by " ~ to!string(frameFactor) ~ ").", image);
            previousRoundHadAction = roundHadAction;
            actionTotalMs += (MonoTime.currTime - actionStarted).total!"msecs";
            roundTotalMs += (MonoTime.currTime - roundStarted).total!"msecs";
        }
        const rounds = steps > 0 ? cast(long) steps : 0;
        const avgCapture = rounds > 0 ? captureTotalMs / rounds : 0;
        const avgAwareness = rounds > 0 ?
            (captureTotalMs + modelTotalMs) / rounds : 0;
        const avgModel = rounds > 0 ? modelTotalMs / rounds : 0;
        const avgAction = rounds > 0 ? actionTotalMs / rounds : 0;
        const avgRound = rounds > 0 ? roundTotalMs / rounds : 0;
        ComputerUseResult out_;
        out_.failed = answer.length == 0 || lastRoundFailed ||
            computerUseStopReason() !is null;
        auto finalShot = screenshotResult("Current screen after nested loop");
        if (finalShot.failed) out_.failed = true;
        out_.images = finalShot.images;
        out_.output = "Streaming loop model=" ~ loopModel ~ ", input_mode=" ~ loopMode ~
            ", target=" ~ (computerUseNestedTarget !is null ? windowTitleOf(computerUseNestedTarget) : "desktop") ~
            " (" ~ to!string(steps) ~ " step(s), avg " ~
            to!string(avgRound) ~ " ms/round = awareness " ~
            to!string(avgAwareness) ~ " ms (capture " ~ to!string(avgCapture) ~
            " + model " ~ to!string(avgModel) ~ ") + response " ~
            to!string(avgAction) ~ " ms; " ~
            (pace.sentences > 0 ? sentencePaceText(pace) : "no sentences streamed") ~
            "): " ~
            (answer.length ? answer : "Stopped at loop limit without verified completion.") ~ "\n" ~ log_.data;
        out_.output ~= finalShot.output;
        return out_;
    }

    /// A batch of actions in one call, followed by a single screenshot: the
    /// point is that one model turn can do a short sequence of work instead of
    /// paying a round trip (and a screenshot) per keystroke.
    private ComputerUseResult runWindowsSteps(JSONValue[] steps,
        bool screenshot)
    {
        enum size_t maxSteps = 32;
        if (steps.length > maxSteps)
            return failedResult("Error: too many computer steps (limit " ~
                to!string(maxSteps) ~ ").");

        auto previousBatchTarget = computerUseBatchTarget;
        scope (exit) computerUseBatchTarget = previousBatchTarget;
        computerUseBatchTarget = null;
        // Resolve the batch's named target once. Its title may change while the
        // steps run (a browser navigates), but the window itself is the same.
        if (_desktopInputWindow.length || _desktopInputApp.length)
        {
            string why;
            auto pinned = resolveInputTarget(_desktopInputWindow, why,
                _desktopInputApp);
            if (pinned !is null) computerUseBatchTarget = pinned;
        }

        auto builder = appender!string();
        ComputerUseResult lastStep;
        ChatImageAttachment[] detailShots;
        bool failed;
        foreach (index, step; steps)
        {
            const label = "step " ~ to!string(index + 1);
            if (step.type != JSONType.object)
            {
                builder.put(label ~ ": Error: each step must be an object.\n");
                lastStep = ComputerUseResult.init;
                failed = true;
                break;
            }
            const action = strip(toLower(jsonString(step, "action")));
            if (auto why = computerUseStopReason())
            {
                builder.put(label ~ ": stopped by " ~ why ~ ".\n");
                lastStep = ComputerUseResult.init;
                failed = true;
                break;
            }
            ComputerUseResult one;
            // A composite step runs its own target and screenshots; the outer
            // batch pin must not capture its frames.
            if (action == "macro" || action == "loop" || action == "subagent")
            {
                auto savedPin = computerUseBatchTarget;
                computerUseBatchTarget = null;
                one = runWindowsAction(step, false);
                computerUseBatchTarget = savedPin;
            }
            else
                one = runWindowsAction(step, false);
            builder.put(label ~ " (" ~ (action.length > 0 ? action : "?") ~
                "): " ~ one.output);
            if (builder.data.length > 0 && builder.data[$ - 1] != '\n')
                builder.put("\n");
            if (one.images.length > 0) lastStep = one;
            if (action == "screen" && computerArgsHaveRegion(step.toString()))
            {
                detailShots ~= one.images;
                if (detailShots.length > 2) detailShots = detailShots[$ - 2 .. $];
            }
            if (one.failed)
            {
                lastStep = one;
                failed = true;
                break;
            }
            if (index + 1 < steps.length) Thread.sleep(msecs(60));
        }

        ComputerUseResult result;
        result.output = builder.data;
        result.failed = failed;
        if (failed && lastStep.images.length > 0)
        {
            result.images = lastStep.images;
            return result;
        }
        if (screenshot && computerUseStopReason() is null)
        {
            auto shot = screenshotResult("Screen after the batch");
            if (shot.failed)
            {
                result.output ~= shot.output;
                result.failed = true;
                return result;
            }
            result.output ~= shot.output;
            result.images = shot.images;
        }
        else
            result.images = !failed && detailShots.length ? detailShots : lastStep.images;
        return result;
    }

    private ComputerUseResult waitForChange(long timeoutMs, long intervalMs)
    {
        if (timeoutMs < 0) timeoutMs = 0;
        if (intervalMs < 50) intervalMs = 50;
        auto before = captureScreen();
        if (!before.ok) return failedResult(before.error);
        const deadline = MonoTime.currTime +
            msecs(timeoutMs > 60000 ? 60000 : timeoutMs);
        // Change is detected across the whole desktop (the window may move or
        // a dialog may open), but the frame handed to the model is the scoped
        // one, so a timeout does not dump unrelated windows into the request.
        const observation = observeDesktop(before.width, before.height, before.rgb);
        bool changed;
        while (MonoTime.currTime < deadline)
        {
            if (auto why = computerUseStopReason())
                return failedResult("Stopped by " ~ why ~ ".");
            Thread.sleep(msecs(intervalMs));
            auto now = captureScreen();
            if (!now.ok) return failedResult(now.error);
            if (desktopVisiblyChanged(observation, observeDesktop(now.width, now.height, now.rgb)))
            {
                changed = true;
                break;
            }
        }
        return screenshotResult(changed
            ? "Visible screen change detected; this does not verify the intended action succeeded. Inspect this current frame"
            : "No substantial screen change within " ~ to!string(timeoutMs) ~
              " ms; this is the current frame");
    }
}

/// Outcome of one `computer` call. `images` carries any screenshot(s) to stage
/// as a model-visible message; `output` is the text the model reads.
public struct ComputerUseResult
{
    string output;
    bool failed;
    ChatImageAttachment[] images;
}
