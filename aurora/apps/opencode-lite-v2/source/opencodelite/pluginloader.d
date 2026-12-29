module opencodelite.pluginloader;

import aurorahost.scene : NodeRegistry;
import aurorahost.console : errLine;
import opencodelite.controller : FilePurpose;
import opencodelite.registryview : showPicker;
import aurorahost.live_library : LiveLibrary, ReloadSource;
import core.sys.windows.windows : GetCurrentProcessId;
import std.conv : to;
import std.file : tempDir;
import std.json : JSONValue, parseJSON;
import std.path : buildPath;

import std.string : fromStringz, startsWith, toStringz;

// Keep the pickFile ABI compatible with already running development hosts.
enum folderDialogPrefix = "folder:";

alias PluginInit = extern(C) int function(LitePluginApi*);
alias PluginAction = extern(C) void function(const(char)*, const(char)*);
alias PluginTick = extern(C) void function();
alias PluginRefresh = extern(C) void function();
alias PluginShutdown = extern(C) void function();
alias PluginCanReload = extern(C) int function();

struct LitePluginApi
{
    void* context;
    extern(C) void function(void*, const(char)*, const(char)*) setText;
    extern(C) const(char)* function(void*, const(char)*) getText;
    extern(C) void function(void*, const(char)*, int) setEnabled;
    extern(C) void function(void*, const(char)*, int) setVisible;
    extern(C) void function(void*, const(char)*, int) setHeight;
    extern(C) void function(void*, const(char)*, int) setActive;
    extern(C) int function(void*, const(char)*) activate;
    extern(C) int function(void*, const(char)*, const(char)*) setMenu;
    extern(C) int function(void*, const(char)*, const(char)*, char*, int)
        pickFile;
    extern(C) void function(void*) closeHost;
}

extern(C) private void pluginSetText(void* context, const(char)* node,
    const(char)* text)
{
    auto self = cast(LitePlugin) context;
    self.registry.setText(fromStringz(node).idup, fromStringz(text).idup);
}

extern(C) private const(char)* pluginGetText(void* context, const(char)* node)
{
    auto self = cast(LitePlugin) context;
    self.textBuffer = self.registry.text(fromStringz(node).idup);
    return toStringz(self.textBuffer);
}

extern(C) private void pluginSetEnabled(void* context, const(char)* node,
    int enabled)
{
    auto self = cast(LitePlugin) context;
    self.registry.setEnabled(fromStringz(node).idup, enabled != 0);
}

extern(C) private void pluginSetVisible(void* context, const(char)* node,
    int visible)
{
    auto self = cast(LitePlugin) context;
    self.registry.setVisible(fromStringz(node).idup, visible != 0);
}

extern(C) private void pluginSetHeight(void* context, const(char)* node,
    int height)
{
    auto self = cast(LitePlugin) context;
    self.registry.setHeight(fromStringz(node).idup, height);
}

extern(C) private void pluginSetActive(void* context, const(char)* node,
    int active)
{
    auto self = cast(LitePlugin) context;
    self.registry.setChrome(fromStringz(node).idup, "", "", active ? 1 : 0);
}

extern(C) private int pluginActivate(void* context, const(char)* node)
{
    auto self = cast(LitePlugin) context;
    return self.registry.activate(fromStringz(node).idup) ? 1 : 0;
}

extern(C) private int pluginSetMenu(void* context, const(char)* node,
    const(char)* items)
{
    auto self = cast(LitePlugin) context;
    try
    {
        return self.registry.setMenuItems(fromStringz(node).idup,
            parseJSON(fromStringz(items))) >= 0 ? 1 : 0;
    }
    catch (Exception)
    {
        return 0;
    }
}

extern(C) private int pluginPickFile(void* context, const(char)* title,
    const(char)* initialPath, char* output, int capacity)
{
    auto self = cast(LitePlugin) context;
    try
    {
        auto name = fromStringz(title).idup;
        if (name.startsWith(folderDialogPrefix)) name = name[folderDialogPrefix.length .. $];
        import std.traits : EnumMembers;
        foreach (purpose; EnumMembers!FilePurpose)
            if (name == cast(string) purpose)
            {
                showPicker(self.registry, purpose, fromStringz(initialPath).idup);
                break;
            }
        return 0;
    }
    catch (Exception)
    {
        return 0;
    }
}

extern(C) private void pluginCloseHost(void* context)
{
    auto self = cast(LitePlugin) context;
    if (self.registry.window !is null)
        self.registry.window.close();
}

/// Loads an optional controller DLL. The host scene and window are never
/// recreated when the DLL is replaced; only the controller is reinitialized.
///
/// A candidate is copied to a unique cache path before loading, so the source
/// DLL remains replaceable. A failed candidate is discarded without disturbing
/// the last good module.
final class LitePlugin
{
    NodeRegistry registry;
    private LiveLibrary _module;
    private ReloadSource _reload;
    private string _lastError;
    private LitePluginApi _api;
    private PluginAction _action;
    private PluginTick _tick;
    private PluginRefresh _refresh;
    private PluginCanReload _canReload;
    private PluginShutdown _closing;
    string textBuffer;

    this(NodeRegistry registry, string path)
    {
        this.registry = registry;
        _reload = new ReloadSource(path, buildPath(tempDir(),
            "aurora-lite-controller-" ~ to!string(GetCurrentProcessId())),
            registry.window is null ? null : registry.window.serviceWake());
        _api.context = cast(void*) this;
        _api.setText = &pluginSetText;
        _api.getText = &pluginGetText;
        _api.setEnabled = &pluginSetEnabled;
        _api.setVisible = &pluginSetVisible;
        _api.setHeight = &pluginSetHeight;
        _api.setActive = &pluginSetActive;
        _api.activate = &pluginActivate;
        _api.setMenu = &pluginSetMenu;
        _api.pickFile = &pluginPickFile;
        _api.closeHost = &pluginCloseHost;
        if (!loadCandidate())
            throw new Exception(_lastError);
        registry.onAction = delegate(string node, string action)
        {
            if (_action is null)
                return;
            auto call = _module.enter();
            try
                _action(toStringz(node), toStringz(action));
            catch (Throwable error)
                reportError("action", error);
        };
        registry.onService = delegate(double delta)
        {
            if (_tick !is null)
            {
                auto call = _module.enter();
                try
                    _tick();
                catch (Throwable error)
                    reportError("service", error);
            }
            poll();
        };
        registry.onAfterApply = delegate()
        {
            if (_refresh is null)
                return;
            auto call = _module.enter();
            try
                _refresh();
            catch (Throwable error)
                reportError("refresh", error);
        };
    }

    void dispose()
    {
        if (_closing !is null)
        {
            auto call = _module.enter();
            _closing();
        }
        registry.onAction = null;
        registry.onService = null;
        registry.onAfterApply = null;
        _reload.dispose();
        // Never unload a controller that is still doing I/O at process exit.
        if (_canReload is null || _canReload()) _module.close();
    }

    private bool loadCandidate(bool watched = false)
    {
        LiveLibrary candidate;
        scope (exit) if (candidate !is null) candidate.close();
        try
        {
            import std.exception : enforce;
            candidate = _reload.next(watched);
            if (candidate is null) return false;
            auto init = candidate.symbol!PluginInit("aurora_lite_plugin_init");
            auto action = candidate.symbol!PluginAction("aurora_lite_plugin_action");
            auto tick = candidate.symbol!PluginTick("aurora_lite_plugin_tick");
            auto refresh = candidate.symbol!PluginRefresh("aurora_lite_plugin_refresh");
            auto shutdown = candidate.symbol!PluginShutdown("aurora_lite_plugin_shutdown");
            auto closing = candidate.symbol!PluginShutdown("aurora_lite_plugin_closing");
            auto canReload = candidate.symbol!PluginCanReload("aurora_lite_plugin_can_reload");
            enforce(init !is null && action !is null && tick !is null &&
                refresh !is null, "controller plugin exports are incomplete");
            candidate.begin(shutdown);
            enforce(init(&_api) == 0, "controller plugin init failed");

            auto old = _module;
            _module = candidate;
            candidate = null;
            _action = action;
            _tick = tick;
            _refresh = refresh;
            _canReload = canReload;
            _closing = closing;
            _reload.accept(old);
            _lastError = "";
            return true;
        }
        catch (Exception error)
        {
            _reload.reject();
            _lastError = "controller plugin load failed: " ~ error.msg;
            stampAndReport();
            return false;
        }
    }

    private void stampAndReport()
    {
        errLine("aurora-host: " ~ _lastError);
        registry.setText("lite-status", "Controller error: " ~ _lastError);
    }

    private void reportError(string where, Throwable error)
    {
        errLine("aurora-host: controller " ~ where ~ " failed: " ~
            error.msg);
        registry.setText("lite-status", "Controller error: " ~ error.msg);
    }

    private void poll()
    {
        // Leave an in-flight reply and its approval UI with their owner.
        if (_module.busy() || (_canReload !is null && !_canReload())) return;
        loadCandidate(true);
    }
}
