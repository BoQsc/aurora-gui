module opencodelite.registryview;

import aurora : FileDialogMode, FileDialogOptions, Theme,
    runFileDialogWindow;
import aurorahost.scene : NodeRegistry;
import opencodelite.controller : LiteView;
import std.json : JSONValue;

/// Embedded host view backed directly by the host scene registry.
final class RegistryLiteView : LiteView
{
    private NodeRegistry _registry;

    this(NodeRegistry registry)
    {
        _registry = registry;
    }

    string text(string id)
    {
        return _registry.text(id);
    }

    bool setText(string id, string text)
    {
        return _registry.setText(id, text);
    }

    bool setEnabled(string id, bool enabled)
    {
        return _registry.setEnabled(id, enabled);
    }

    bool setVisible(string id, bool visible)
    {
        return _registry.setVisible(id, visible);
    }

    bool setHeight(string id, int height)
    {
        return _registry.setHeight(id, height);
    }

    bool setActive(string id, bool active)
    {
        return _registry.setChrome(id, "", "", active ? 1 : 0);
    }

    bool activate(string id)
    {
        return _registry.activate(id);
    }

    bool setMenu(string id, JSONValue[] items)
    {
        return _registry.setMenuItems(id, JSONValue(items)) >= 0;
    }

    string pickFile(string title, string initialPath)
    {
        FileDialogOptions options;
        options.mode = FileDialogMode.open;
        options.title = title;
        options.initialPath = initialPath;
        string path;
        return runFileDialogWindow(_registry.window, options, path,
            Theme.light()) ? path : "";
    }

    bool closeHost()
    {
        _registry.window.close();
        return true;
    }
}
