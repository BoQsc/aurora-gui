module plugin_main;

import aurorahost.module_runtime : initializeModuleRuntime, releaseModuleMemory,
    RetirableModule;

mixin RetirableModule;
import opencodelite.controller : FilePurpose, LiteController, LiteView;
import opencodelite.pluginloader : LitePluginApi, folderDialogPrefix;
import opencodelite.settings : loadSettings;
import std.json : JSONValue;
import std.string : fromStringz, toStringz;

private __gshared LitePluginApi api;
private __gshared LiteController controller;

final class PluginView : LiteView
{
    string text(string id)
    {
        if (api.getText is null)
            return "";
        auto value = api.getText(api.context, toStringz(id));
        return value is null ? "" : fromStringz(value).idup;
    }

    bool setText(string id, string text)
    {
        if (api.setText is null)
            return false;
        api.setText(api.context, toStringz(id), toStringz(text));
        return true;
    }

    bool setEnabled(string id, bool enabled)
    {
        if (api.setEnabled is null)
            return false;
        api.setEnabled(api.context, toStringz(id), enabled ? 1 : 0);
        return true;
    }

    bool setVisible(string id, bool visible)
    {
        if (api.setVisible is null)
            return false;
        api.setVisible(api.context, toStringz(id), visible ? 1 : 0);
        return true;
    }

    bool setHeight(string id, int height)
    {
        if (api.setHeight is null)
            return false;
        api.setHeight(api.context, toStringz(id), height);
        return true;
    }

    bool setActive(string id, bool active)
    {
        if (api.setActive is null)
            return false;
        api.setActive(api.context, toStringz(id), active ? 1 : 0);
        return true;
    }

    bool activate(string id)
    {
        return api.activate !is null &&
            api.activate(api.context, toStringz(id)) != 0;
    }

    bool setMenu(string id, JSONValue[] items)
    {
        if (api.setMenu is null)
            return false;
        return api.setMenu(api.context, toStringz(id),
            toStringz(JSONValue(items).toString())) != 0;
    }

    string pickFile(FilePurpose purpose, string initialPath)
    {
        if (api.pickFile is null)
            return "";
        const title = (purpose == FilePurpose.workspace ? folderDialogPrefix : "") ~ cast(string) purpose;
        char[] buffer = new char[32768];
        if (!api.pickFile(api.context, toStringz(title),
                toStringz(initialPath), buffer.ptr,
                cast(int) buffer.length))
            return "";
        return fromStringz(buffer.ptr).idup;
    }

    bool closeHost()
    {
        if (api.closeHost is null)
            return false;
        api.closeHost(api.context);
        return true;
    }
}

extern(C) export int aurora_lite_plugin_init(LitePluginApi* value)
{
    if (!initializeModuleRuntime()) return 1;
    api = *value;
    try
    {
        controller = new LiteController(new PluginView(), loadSettings());
        return 0;
    }
    catch (Exception)
    {
        return 1;
    }
}

extern(C) export int aurora_lite_plugin_can_reload()
{
    return controller is null || controller.canReload();
}

// A D exception must be caught by the private runtime that raised it.
private void invoke(scope void delegate() work)
{
    if (controller is null) return;
    try work();
    catch (Exception error)
    {
        if (api.setText !is null)
            api.setText(api.context, "app-status", toStringz("Controller error: " ~ error.msg));
    }
}

extern(C) export void aurora_lite_plugin_action(const(char)* node,
    const(char)* action)
{
    invoke(() => controller.handleAction(fromStringz(node).idup, fromStringz(action).idup));
}

extern(C) export void aurora_lite_plugin_tick()
{
    invoke(() => controller.service(0.016));
}

extern(C) export void aurora_lite_plugin_refresh()
{
    invoke(() => controller.refreshView());
}

extern(C) export void aurora_lite_plugin_closing()
{
    invoke(() => controller.prepareClose());
}

extern(C) export void aurora_lite_plugin_shutdown()
{
    controller = null;
    releaseModuleMemory();
}
