module opencodelite.registryview;

import aurora : FileDialogOptions, showFileDialog;
import aurorahost.scene : NodeRegistry;
import opencodelite.controller : FilePurpose, LiteView, fileAction;
import std.json : JSONValue;

// The host owns the callback. A live controller swap while the picker is
// open must dispatch to the new controller, never into a retired DLL.
void showPicker(NodeRegistry registry, FilePurpose purpose, string initialPath)
{
    FileDialogOptions options;
    options.title = cast(string) purpose;
    options.selectFolders = purpose == FilePurpose.workspace;
    options.acceptLabel = options.selectFolders ? "Choose folder" :
        purpose == FilePurpose.conversation ? "Import" : "Attach";
    options.initialPath = initialPath;
    const action = fileAction(purpose);
    auto owner = registry.widget("lite-input");
    if (owner is null) owner = registry.window.root();
    showFileDialog(owner, options,
        (path) { registry.dispatchAction("lite-input", action ~ path); });
}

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

    string pickFile(FilePurpose purpose, string initialPath)
    {
        showPicker(_registry, purpose, initialPath);
        return "";
    }

    bool closeHost()
    {
        _registry.window.close();
        return true;
    }
}
