module aurorahost.dev_panel;

import aurorahost.host_editor : EditorTextStyle, HostTextArea;
import aurorahost.host_ui : ChromeButton, ChromeStyle;
import aurorahost.file_watch : FileWatch;
import aurorahost.project : exportScene, publishScene;
import aurorahost.scene : applyScene, describeScene, parseScene, NodeRegistry, validateComponents;
import aurora : FileDialogOptions, showFileDialog;
import aurora : Canvas, Color, GuiWindow, IconKind, Label, Rect, TextField, Widget;
import std.algorithm : canFind, max, sort;
import std.conv : to;
import std.exception : enforce;
import std.datetime : SysTime;
import std.file : exists, readText, timeLastModified;
import std.json : JSONType, JSONValue, parseJSON, toJSON;
import std.path : absolutePath, baseName, buildNormalizedPath, dirName, stripExtension;
import std.string : endsWith, strip;

/**
 * Mutable project state for the dev panel. The panel can switch the scene path
 * without recreating the host window.
 */
class DevProject
{
    private GuiWindow _window;
    private NodeRegistry _registry;
    private string _path;
    private string _starter;
    private string _diskSource;
    private FileWatch _watch;

    this(GuiWindow window, NodeRegistry registry, string path, string starter,
        string source, SysTime stamp)
    {
        _window = window;
        _registry = registry;
        _starter = starter;
        track(path, source, stamp);
    }

    string path() const
    {
        return _path;
    }

    NodeRegistry registry()
    {
        return _registry;
    }

    /**
     * Style names declared by the current scene source, sorted for a stable
     * inspector list. An absent design block simply has no styles.
     */
    string[] styleNames(string source)
    {
        auto document = sceneDocument(source);
        auto design = "design" in document.object;
        if (design is null)
            return [];
        enforce((*design).type == JSONType.object,
            "scene.design must be an object");
        auto styles = "styles" in (*design).object;
        if (styles is null)
            return [];
        enforce((*styles).type == JSONType.object,
            "scene.design.styles must be an object");
        auto names = (*styles).object.keys;
        sort(names);
        return names;
    }

    /** Read one raw style field (token text, hex, or integer) for display. */
    string styleField(string source, string style, string field)
    {
        auto document = sceneDocument(source);
        auto design = "design" in document.object;
        if (design is null || (*design).type != JSONType.object)
            return "";
        auto styles = "styles" in (*design).object;
        if (styles is null || (*styles).type != JSONType.object)
            return "";
        auto styleValue = style in (*styles).object;
        if (styleValue is null)
            return "";
        enforce((*styleValue).type == JSONType.object,
            "style '" ~ style ~ "' must be an object");
        auto value = field in (*styleValue).object;
        if (value is null)
            return "";
        switch ((*value).type)
        {
            case JSONType.string:
                return (*value).str;
            case JSONType.integer:
                return to!string((*value).integer);
            default:
                throw new Exception("style '" ~ style ~ "." ~ field ~
                    "' must be a string or integer");
        }
    }

    /** Add an empty style and return the rewritten scene source. */
    string addStyle(string source, string style)
    {
        enforce(validDesignName(style),
            "style name must start with a letter and use letters, digits, _ or -");
        auto document = sceneDocument(source);
        auto styles = stylesObject(document);
        enforce((style in (*styles).object) is null,
            "style '" ~ style ~ "' already exists");
        (*styles).object[style] = JSONValue.emptyObject;
        return toJSON(document, true) ~ "\n";
    }

    /**
     * Apply inspector values to one style and return the rewritten scene
     * source. Blank fields remove the property.
     */
    string updateStyle(string source, string style, const string[] fields,
        string[] values)
    {
        enforce(fields.length == values.length,
            "style field/value count mismatch");
        auto document = sceneDocument(source);
        auto styles = stylesObject(document);
        auto styleValue = style in (*styles).object;
        enforce(styleValue !is null, "style '" ~ style ~ "' does not exist");
        enforce((*styleValue).type == JSONType.object,
            "style '" ~ style ~ "' must be an object");
        foreach (index, field; fields)
        {
            const value = values[index].strip;
            if (value.length == 0)
            {
                (*styleValue).object.remove(field);
                continue;
            }
            int minimum;
            int maximum;
            if (numericStyleField(field, minimum, maximum))
            {
                if (value.length > 0 && value[0] == '$')
                {
                    // Keep a metric token; the scene validator resolves it.
                    (*styleValue).object[field] = JSONValue(value);
                    continue;
                }
                long number;
                try
                    number = to!long(value);
                catch (Exception)
                    throw new Exception("style." ~ field ~
                        " must be an integer");
                enforce(number >= minimum && number <= maximum,
                    "style." ~ field ~ " must be between " ~
                    to!string(minimum) ~ " and " ~ to!string(maximum));
                (*styleValue).object[field] = JSONValue(cast(int) number);
            }
            else if (field == "align")
            {
                enforce(value == "left" || value == "center" ||
                    value == "right",
                    "style.align must be left, center, or right");
                (*styleValue).object[field] = JSONValue(value);
            }
            else
                (*styleValue).object[field] = JSONValue(value);
        }
        return toJSON(document, true) ~ "\n";
    }

    /** Sorted custom names in design.colors or design.metrics. */
    string[] designNames(string source, string section)
    {
        requireDesignSection(section);
        auto document = sceneDocument(source);
        auto design = "design" in document.object;
        if (design is null)
            return [];
        enforce((*design).type == JSONType.object,
            "scene.design must be an object");
        auto entries = section in (*design).object;
        if (entries is null)
            return [];
        enforce((*entries).type == JSONType.object,
            "scene.design." ~ section ~ " must be an object");
        auto names = (*entries).object.keys;
        sort(names);
        return names;
    }

    /** Read a design color or metric value for the inspector. */
    string designValue(string source, string section, string name)
    {
        requireDesignSection(section);
        auto document = sceneDocument(source);
        auto design = "design" in document.object;
        if (design is null || (*design).type != JSONType.object)
            return "";
        auto entries = section in (*design).object;
        if (entries is null || (*entries).type != JSONType.object)
            return "";
        auto value = name in (*entries).object;
        if (value is null)
            return "";
        switch ((*value).type)
        {
            case JSONType.string:
                return (*value).str;
            case JSONType.integer:
                return to!string((*value).integer);
            default:
                throw new Exception("design." ~ section ~ "." ~ name ~
                    " must be a string or integer");
        }
    }

    string addDesignValue(string source, string section, string name,
        string value)
    {
        requireDesignSection(section);
        enforce(validDesignName(name),
            "name must start with a letter and use letters, digits, _ or -");
        auto document = sceneDocument(source);
        auto entries = designSection(document, section);
        enforce((name in (*entries).object) is null,
            section ~ " entry '" ~ name ~ "' already exists");
        (*entries).object[name] = designEntryJson(section, value);
        return toJSON(document, true) ~ "\n";
    }

    string updateDesignValue(string source, string section, string name,
        string value)
    {
        requireDesignSection(section);
        auto document = sceneDocument(source);
        auto entries = designSection(document, section);
        enforce((name in (*entries).object) !is null,
            section ~ " entry '" ~ name ~ "' does not exist");
        (*entries).object[name] = designEntryJson(section, value);
        return toJSON(document, true) ~ "\n";
    }

    string removeDesignValue(string source, string section, string name)
    {
        requireDesignSection(section);
        auto document = sceneDocument(source);
        auto design = "design" in document.object;
        enforce(design !is null && (*design).type == JSONType.object,
            "scene.design must be an object");
        auto entries = section in (*design).object;
        enforce(entries !is null && (*entries).type == JSONType.object,
            "scene.design." ~ section ~ " must be an object");
        enforce((name in (*entries).object) !is null,
            section ~ " entry '" ~ name ~ "' does not exist");
        (*entries).object.remove(name);
        return toJSON(document, true) ~ "\n";
    }

    string removeStyle(string source, string style)
    {
        auto document = sceneDocument(source);
        auto styles = stylesObject(document);
        enforce((style in (*styles).object) !is null,
            "style '" ~ style ~ "' does not exist");
        (*styles).object.remove(style);
        return toJSON(document, true) ~ "\n";
    }

    private static JSONValue sceneDocument(string source)
    {
        auto document = parseJSON(source);
        enforce(document.type == JSONType.object,
            "scene source must be a JSON object");
        return document;
    }

    private static void requireDesignSection(string section)
    {
        enforce(section == "colors" || section == "metrics",
            "unsupported design section: " ~ section);
    }

    private static JSONValue* designSection(ref JSONValue document,
        string section)
    {
        auto design = "design" in document.object;
        if (design is null)
        {
            document.object["design"] = JSONValue.emptyObject;
            design = "design" in document.object;
        }
        enforce((*design).type == JSONType.object,
            "scene.design must be an object");
        auto entries = section in (*design).object;
        if (entries is null)
        {
            (*design).object[section] = JSONValue.emptyObject;
            entries = section in (*design).object;
        }
        enforce((*entries).type == JSONType.object,
            "scene.design." ~ section ~ " must be an object");
        return entries;
    }

    private static JSONValue designEntryJson(string section, string value)
    {
        const text = value.strip;
        enforce(text.length > 0, "A value is required");
        if (section == "metrics")
        {
            long number;
            try
                number = to!long(text);
            catch (Exception)
                throw new Exception("metric value must be an integer");
            enforce(number >= 0 && number <= 10000,
                "metric value must be between 0 and 10000");
            return JSONValue(cast(int) number);
        }
        return JSONValue(text);
    }

    private static JSONValue* stylesObject(ref JSONValue document)
    {
        auto design = "design" in document.object;
        if (design is null)
        {
            document.object["design"] = JSONValue.emptyObject;
            design = "design" in document.object;
        }
        enforce((*design).type == JSONType.object,
            "scene.design must be an object");
        auto styles = "styles" in (*design).object;
        if (styles is null)
        {
            (*design).object["styles"] = JSONValue.emptyObject;
            styles = "styles" in (*design).object;
        }
        enforce((*styles).type == JSONType.object,
            "scene.design.styles must be an object");
        return styles;
    }

    private static bool validDesignName(string name)
    {
        if (name.length == 0)
            return false;
        foreach (index, character; name)
        {
            const digit = character >= '0' && character <= '9';
            const letter = (character >= 'a' && character <= 'z') ||
                (character >= 'A' && character <= 'Z');
            if (!digit && !letter && character != '_' && character != '-')
                return false;
            if (index == 0 && digit)
                return false;
        }
        return true;
    }

    private static bool numericStyleField(string field, out int minimum,
        out int maximum)
    {
        switch (field)
        {
            case "radius":
                minimum = 0;
                maximum = 64;
                return true;
            case "padding":
            case "spacing":
                minimum = 0;
                maximum = 64;
                return true;
            case "fontSize":
                minimum = 8;
                maximum = 96;
                return true;
            case "scale":
                minimum = 1;
                maximum = 8;
                return true;
            case "width":
            case "height":
                minimum = 0;
                maximum = 10000;
                return true;
            case "flex":
                minimum = 0;
                maximum = 1000;
                return true;
            default:
                return false;
        }
    }

    private void track(string path, string source, SysTime stamp)
    {
        _path = path;
        _registry.scenePath = path;
        _diskSource = source;
        _watch.accept(stamp);
    }

    private bool samePath(string path)
    {
        import std.string : icmp;
        return !icmp(buildNormalizedPath(absolutePath(_path)),
            buildNormalizedPath(absolutePath(path)));
    }

    private void publish(string path, string source, bool replacing)
    {
        if (replacing)
        {
            enforce(exists(path) && readText(path) == _diskSource,
                "Disk changed. Save As a new file or Open to use disk.");
            if (source == _diskSource)
                return;
        }
        publishScene(path, source, replacing);
        track(path, source, timeLastModified(path));
    }

    string apply(string source)
    {
        try
        {
            const next = parseScene(source, _path);
            applyScene(_window, next, _registry,
                delegate() { publish(_path, source, true); });
            _registry.notifySceneReloaded();
            return "";
        }
        catch (Exception error)
            return error.msg;
    }

    string save(string source)
    {
        return saveAs(source, _path);
    }

    string create(string path, out string source)
    {
        source = _starter;
        try
        {
            const next = parseScene(source, path);
            const starter = _starter;
            applyScene(_window, next, _registry,
                delegate() { publish(path, starter, false); }, true);
            _registry.notifySceneReloaded();
            return "";
        }
        catch (Exception error)
            return error.msg;
    }

    string open(string path, out string source)
    {
        const stamp = timeLastModified(path);
        source = readText(path);
        const next = parseScene(source, path);
        applyScene(_window, next, _registry, null, !samePath(path));
        track(path, source, stamp);
        _registry.notifySceneReloaded();
        return describeScene(next);
    }

    bool changed(out SysTime stamp)
    {
        const changed = _watch.changed(_path, stamp);
        _registry.sceneChecks = _watch.checks;
        return changed;
    }

    string saveAs(string source, string path)
    {
        try
        {
            validateComponents(parseScene(source, path));
            publish(path, source, samePath(path));
            return "";
        }
        catch (Exception error)
            return error.msg;
    }
}

/// Keep the preview independent from the editor, including across root
/// replacement. Narrow windows temporarily overlay the panel.
final class DevWorkspace : Widget
{
    private Widget _preview;
    private DevPanel _panel;
    private int _minimum;

    Widget present(Widget preview, int minimum)
    {
        _minimum = max(420, minimum);
        if (_preview !is preview)
        {
            _preview = preview;
            if (_panel is null)
                add(preview);
            else
                reconcileChildren([preview, cast(Widget) _panel]);
        }
        return this;
    }

    void attach(DevPanel panel)
    {
        if (_panel is null)
        {
            _panel = panel;
            add(panel);
        }
        panel.registerNodes();
        if (panel._stylesMode)
            panel.refreshInspector(false);
        layoutTree();
    }

    protected override void onLayout()
    {
        const size = bounds();
        const split = _panel !is null && !_panel._collapsed &&
            size.width >= _minimum + 536;
        _preview.setBounds(Rect(0, 0, split ? size.width - 536 : size.width, size.height));
        if (_panel is null)
            return;
        const top = !split && !_panel._registry.decorated ? 46 : 12;
        const width = _panel._collapsed ? 64 : 520;
        const height = _panel._collapsed ? 44 : max(360, size.height - top - 12);
        _panel.setBounds(Rect(max(0, size.width - width - 8), top, width, height));
    }

    protected override void onPaint(ref Canvas canvas)
    {
        canvas.fillRect(Rect(0, 0, bounds().width, bounds().height),
            Color.rgb(11, 18, 32));
    }
}

/**
 * Host-owned scene source panel.
 *
 * It shares the workspace with the preview, survives reloads, and is the
 * single-executable development loop: edit the source, reload it in place, or
 * save without reloading. The panel is not part of the application scene and
 * does not affect its layout.
 */
private enum InspectorKind
{
    presets,
    colors,
    metrics,
}

class DevPanel : Widget
{
    private DevProject _project;
    private NodeRegistry _registry;
    private HostTextArea _editor;
    private TextField _pathField;
    private Label _title;
    private Label _status;
    private ChromeButton _reload;
    private ChromeButton _save;
    private ChromeButton _liveButton;
    private ChromeButton _hideButton;
    private ChromeButton _expandButton;
    private ChromeButton _newButton;
    private ChromeButton _openButton;
    private ChromeButton _saveAsButton;
    private ChromeButton _browseButton;
    private ChromeButton _exportButton;
    private ChromeButton _sourceMode;
    private ChromeButton _stylesModeButton;
    private ChromeButton _applyEntryButton;
    private ChromeButton _resetStyleButton;
    private TextField _entryName;
    private ChromeButton _entryLoad;
    private ChromeButton _entryAdd;
    private Label _entryCount;
    private Label _valueHint;
    private ChromeButton _presetsTab;
    private ChromeButton _colorsTab;
    private ChromeButton _metricsTab;
    private ChromeButton _deleteButton;
    private TextField _valueInput;
    private Label _valueLabel;
    private TextField[] _styleInputs;
    private Label[] _styleLabels;
    private bool _live = true;
    private bool _dirty;
    private bool _collapsed;
    private bool _stylesMode;
    private double _liveTimer;
    private string _lastApplied;
    private string _savedSource;
    private string _selectedEntry;
    private string _deleteArmed;
    private InspectorKind _kind = InspectorKind.presets;

    private static immutable string[] StyleFields = [
        "background", "border", "textColor", "radius", "padding", "spacing",
        "fontSize", "scale", "width", "height", "flex", "align",
    ];

    private static immutable string[] StyleLabels = [
        "Background", "Border", "Text", "Radius", "Padding", "Spacing",
        "Font size", "Scale", "Width", "Height", "Flex", "Align",
    ];

    this(DevProject project, string source, string initialError = null)
    {
        _project = project;
        _registry = project.registry();
        layoutHints().excludeFromLayout = true;

        _title = new Label("Aurora Host");
        _title.setScale(2);
        _title.setColor(Color.rgba(226, 232, 240, 255));
        add(_title);

        _pathField = new TextField(project.path());
        _pathField.setTextColor(Color.rgba(203, 213, 225, 255));
        add(_pathField);

        _newButton = new ChromeButton("New", IconKind.newDocument, ChromeStyle.toolbar);
        _newButton.setTextColor(Color.rgba(226, 232, 240, 255));
        _newButton.onClick = delegate() { newProject(); };
        add(_newButton);

        _openButton = new ChromeButton("Open", IconKind.none, ChromeStyle.toolbar);
        _openButton.setTextColor(Color.rgba(226, 232, 240, 255));
        _openButton.onClick = delegate() { openProject(); };
        add(_openButton);

        _saveAsButton = new ChromeButton("Save As", IconKind.none,
            ChromeStyle.toolbar);
        _saveAsButton.setTextColor(Color.rgba(226, 232, 240, 255));
        _saveAsButton.onClick = delegate() { saveAsProject(); };
        add(_saveAsButton);

        _browseButton = new ChromeButton("Browse", IconKind.folder, ChromeStyle.toolbar);
        _browseButton.setTextColor(Color.rgba(226, 232, 240, 255));
        _browseButton.onClick = delegate() { browse(); };
        add(_browseButton);

        _exportButton = new ChromeButton("Export scene", IconKind.none, ChromeStyle.standard);
        _exportButton.setTextColor(Color.rgba(226, 232, 240, 255));
        _exportButton.onClick = delegate() { exportProject(); };
        add(_exportButton);

        _editor = new HostTextArea(source);
        _editor.setLineNumbers(true);
        _editor.setFontPixelSize(14);
        _editor.setWordWrap(false);
        _editor.setTextColor(Color.rgba(203, 213, 225, 255));
        _editor.setSelection(0, 0);
        highlightSource();
        _editor.onChanged = delegate() { markDirty(); };
        add(_editor);
        _savedSource = _lastApplied = _editor.textUtf8();
        _registry.reloadFromDisk = &reloadFromDisk;

        _status = new Label("Live · Edit here or save changes in your editor.");
        _status.setScale(1);
        _status.setColor(Color.rgba(148, 163, 184, 255));
        add(_status);
        if (initialError.length)
        {
            _registry.sceneGeneration = 0;
            showResult(initialError, "");
        }

        _reload = new ChromeButton("Reload", IconKind.none, ChromeStyle.toolbar);
        _reload.setTextColor(Color.rgba(226, 232, 240, 255));
        _reload.onClick = delegate() { reload(); };
        add(_reload);

        _save = new ChromeButton("Save", IconKind.none, ChromeStyle.toolbar);
        _save.setTextColor(Color.rgba(226, 232, 240, 255));
        _save.onClick = delegate() { save(); };
        add(_save);

        _liveButton = new ChromeButton("Live", IconKind.none, ChromeStyle.toolbar);
        _liveButton.setTextColor(Color.rgba(226, 232, 240, 255));
        _liveButton.setActive(true);
        _liveButton.onClick = delegate() { toggleLive(); };
        add(_liveButton);

        _hideButton = new ChromeButton("Hide", IconKind.none, ChromeStyle.toolbar);
        _hideButton.setTextColor(Color.rgba(226, 232, 240, 255));
        _hideButton.onClick = delegate() { setCollapsed(true); };
        add(_hideButton);

        _expandButton = new ChromeButton("DEV", IconKind.none, ChromeStyle.toolbar);
        _expandButton.setTextColor(Color.rgba(226, 232, 240, 255));
        _expandButton.setActive(true);
        _expandButton.onClick = delegate() { setCollapsed(false); };
        _expandButton.setVisible(false);
        add(_expandButton);

        _sourceMode = new ChromeButton("Source", IconKind.none,
            ChromeStyle.toolbar);
        _sourceMode.setTextColor(Color.rgba(226, 232, 240, 255));
        _sourceMode.setActive(true);
        _sourceMode.onClick = delegate() { setStylesMode(false); };
        add(_sourceMode);

        _stylesModeButton = new ChromeButton("Styles", IconKind.none,
            ChromeStyle.toolbar);
        _stylesModeButton.setTextColor(Color.rgba(226, 232, 240, 255));
        _stylesModeButton.onClick = delegate() { setStylesMode(true); };
        add(_stylesModeButton);

        _applyEntryButton = new ChromeButton("Apply", IconKind.none,
            ChromeStyle.standard);
        _applyEntryButton.setTextColor(Color.rgba(226, 232, 240, 255));
        _applyEntryButton.onClick = delegate() { applyEntry(); };
        add(_applyEntryButton);

        _resetStyleButton = new ChromeButton("Reset", IconKind.none,
            ChromeStyle.toolbar);
        _resetStyleButton.setTextColor(Color.rgba(226, 232, 240, 255));
        _resetStyleButton.onClick = delegate() { refreshInspector(); };
        add(_resetStyleButton);

        _presetsTab = new ChromeButton("Presets", IconKind.none,
            ChromeStyle.toolbar);
        _presetsTab.setTextColor(Color.rgba(226, 232, 240, 255));
        _presetsTab.setActive(true);
        _presetsTab.onClick = delegate() { setKind(InspectorKind.presets); };
        add(_presetsTab);

        _colorsTab = new ChromeButton("Colors", IconKind.none,
            ChromeStyle.toolbar);
        _colorsTab.setTextColor(Color.rgba(226, 232, 240, 255));
        _colorsTab.onClick = delegate() { setKind(InspectorKind.colors); };
        add(_colorsTab);

        _metricsTab = new ChromeButton("Metrics", IconKind.none,
            ChromeStyle.toolbar);
        _metricsTab.setTextColor(Color.rgba(226, 232, 240, 255));
        _metricsTab.onClick = delegate() { setKind(InspectorKind.metrics); };
        add(_metricsTab);

        _entryName = new TextField();
        _entryName.setPlaceholder("Preset name");
        _entryName.setTextColor(Color.rgba(226, 232, 240, 255));
        _entryName.setPixelSizeOverride(13);
        _entryName.onSubmitted = delegate() { loadEntry(); };
        add(_entryName);

        _entryLoad = new ChromeButton("Load", IconKind.none,
            ChromeStyle.toolbar);
        _entryLoad.setTextColor(Color.rgba(226, 232, 240, 255));
        _entryLoad.onClick = delegate() { loadEntry(); };
        add(_entryLoad);

        _entryAdd = new ChromeButton("Add", IconKind.none, ChromeStyle.toolbar);
        _entryAdd.setTextColor(Color.rgba(226, 232, 240, 255));
        _entryAdd.onClick = delegate() { addEntry(); };
        add(_entryAdd);

        _deleteButton = new ChromeButton("Delete", IconKind.none,
            ChromeStyle.toolbar);
        _deleteButton.setTextColor(Color.rgba(248, 113, 113, 255));
        _deleteButton.onClick = delegate() { deleteEntry(); };
        add(_deleteButton);

        _entryCount = new Label("");
        _entryCount.setScale(1);
        _entryCount.setColor(Color.rgba(148, 163, 184, 255));
        add(_entryCount);

        _valueLabel = new Label("Value");
        _valueLabel.setScale(1);
        _valueLabel.setColor(Color.rgba(148, 163, 184, 255));
        add(_valueLabel);

        _valueInput = new TextField();
        _valueInput.setTextColor(Color.rgba(226, 232, 240, 255));
        _valueInput.setPixelSizeOverride(13);
        _valueInput.onSubmitted = delegate() { applyEntry(); };
        add(_valueInput);

        foreach (index, field; StyleFields)
        {
            auto label = new Label(StyleLabels[index]);
            label.setScale(1);
            label.setColor(Color.rgba(148, 163, 184, 255));
            add(label);
            _styleLabels ~= label;

            auto input = new TextField();
            input.setTextColor(Color.rgba(226, 232, 240, 255));
            input.setPixelSizeOverride(13);
            input.onSubmitted = delegate() { applyEntry(); };
            add(input);
            _styleInputs ~= input;
        }

        _valueHint = new Label(
            "Blank style fields remove properties; colors accept #hex or $tokens.");
        _valueHint.setScale(1);
        _valueHint.setColor(Color.rgba(100, 116, 139, 255));
        add(_valueHint);

        setBounds(Rect(0, 0, 520, 640));
        layoutChildren();
    }

    protected override void onBoundsChanged()
    {
        layoutChildren();
    }

    private void layoutChildren()
    {
        const width = bounds().width;
        const height = bounds().height;
        _browseButton.setVisible(!_collapsed && !_stylesMode);
        _exportButton.setVisible(!_collapsed && !_stylesMode);
        if (_collapsed)
        {
            _title.setVisible(false);
            _pathField.setVisible(false);
            _newButton.setVisible(false);
            _openButton.setVisible(false);
            _saveAsButton.setVisible(false);
            _sourceMode.setVisible(false);
            _stylesModeButton.setVisible(false);
            _applyEntryButton.setVisible(false);
            _resetStyleButton.setVisible(false);
            _entryName.setVisible(false);
            _entryLoad.setVisible(false);
            _entryAdd.setVisible(false);
            _deleteButton.setVisible(false);
            _entryCount.setVisible(false);
            _valueHint.setVisible(false);
            _presetsTab.setVisible(false);
            _colorsTab.setVisible(false);
            _metricsTab.setVisible(false);
            _valueLabel.setVisible(false);
            _valueInput.setVisible(false);
            foreach (label; _styleLabels)
                label.setVisible(false);
            foreach (input; _styleInputs)
                input.setVisible(false);
            _editor.setVisible(false);
            _status.setVisible(false);
            _reload.setVisible(false);
            _save.setVisible(false);
            _liveButton.setVisible(false);
            _hideButton.setVisible(false);
            _expandButton.setVisible(true);
            _expandButton.setBounds(Rect(8, 6, 48, 32));
            return;
        }
        _title.setVisible(true);
        _pathField.setVisible(true);
        _sourceMode.setVisible(true);
        _stylesModeButton.setVisible(true);
        _status.setVisible(true);
        _reload.setVisible(true);
        _save.setVisible(true);
        _liveButton.setVisible(true);
        _hideButton.setVisible(true);
        _expandButton.setVisible(false);
        _applyEntryButton.setVisible(_stylesMode);
        _resetStyleButton.setVisible(_stylesMode);
        _entryName.setVisible(_stylesMode);
        _entryLoad.setVisible(_stylesMode);
        _entryAdd.setVisible(_stylesMode);
        _deleteButton.setVisible(_stylesMode);
        _entryCount.setVisible(_stylesMode);
        _valueHint.setVisible(_stylesMode);
        _presetsTab.setVisible(_stylesMode);
        _colorsTab.setVisible(_stylesMode);
        _metricsTab.setVisible(_stylesMode);
        const bool presetFields = _stylesMode && _kind == InspectorKind.presets;
        _valueLabel.setVisible(_stylesMode && !presetFields);
        _valueInput.setVisible(_stylesMode && !presetFields);
        foreach (label; _styleLabels)
            label.setVisible(presetFields);
        foreach (input; _styleInputs)
            input.setVisible(presetFields);

        const pad = 16;
        const inner = max(80, width - pad * 2);
        _title.setBounds(Rect(pad, 14, 220, 28));
        _sourceMode.setBounds(Rect(width - 244, 14, 60, 28));
        _stylesModeButton.setBounds(Rect(width - 180, 14, 60, 28));
        _applyEntryButton.setBounds(Rect(width - 116, 14, 52, 28));
        _resetStyleButton.setBounds(Rect(width - 60, 14, 44, 28));
        _pathField.setBounds(Rect(pad, 44, inner, 28));

        if (!_stylesMode)
        {
            _newButton.setVisible(true);
            _openButton.setVisible(true);
            _saveAsButton.setVisible(true);
            _editor.setVisible(true);
            _newButton.setBounds(Rect(pad, 78, 78, 28));
            _openButton.setBounds(Rect(pad + 84, 78, 64, 28));
            _saveAsButton.setBounds(Rect(pad + 152, 78, 80, 28));
            _browseButton.setBounds(Rect(pad + 240, 78, 104, 28));
            _exportButton.setBounds(Rect(width - pad - 120, 78, 120, 28));
            const editorTop = 116;
            const editorHeight = max(120, height - editorTop - 88);
            _editor.setBounds(Rect(pad, editorTop, inner, editorHeight));
            _status.setBounds(Rect(pad, editorTop + editorHeight + 8, inner,
                20));
        }
        else
        {
            _newButton.setVisible(false);
            _openButton.setVisible(false);
            _saveAsButton.setVisible(false);
            _editor.setVisible(false);
            _presetsTab.setBounds(Rect(pad, 72, 76, 26));
            _colorsTab.setBounds(Rect(pad + 80, 72, 68, 26));
            _metricsTab.setBounds(Rect(pad + 152, 72, 72, 26));
            _entryName.setBounds(Rect(pad, 104, 150, 26));
            _entryLoad.setBounds(Rect(pad + 154, 104, 56, 26));
            _entryAdd.setBounds(Rect(pad + 214, 104, 48, 26));
            _deleteButton.setBounds(Rect(pad + 266, 104, 64, 26));
            _entryCount.setBounds(Rect(pad + 334, 104, inner - 334, 26));
            const rowTop = 138;
            const rowStep = 24;
            foreach (index; 0 .. StyleFields.length)
            {
                const column = cast(int) index / 6;
                const row = cast(int) index % 6;
                const x = pad + column * 248;
                _styleLabels[index].setBounds(Rect(x, rowTop + row * rowStep,
                    72, 20));
                _styleInputs[index].setBounds(Rect(x + 76,
                    rowTop + row * rowStep, 160, 20));
            }
            _valueLabel.setBounds(Rect(pad, 142, 56, 24));
            _valueInput.setBounds(Rect(pad + 60, 142, 300, 24));
            const hintTop = presetFields ? rowTop + 6 * rowStep : 174;
            _valueHint.setBounds(Rect(pad, hintTop, inner, 16));
            _status.setBounds(Rect(pad, height - 62, inner, 20));
        }

        const buttonY = height - 40;
        _reload.setBounds(Rect(pad, buttonY, 100, 30));
        _save.setBounds(Rect(pad + 108, buttonY, 84, 30));
        _liveButton.setBounds(Rect(pad + 200, buttonY, 84, 30));
        _hideButton.setBounds(Rect(width - 80, buttonY, 64, 30));
    }

    private void registerNodes()
    {
        if (_registry is null ||
            _registry.widget("aurora.dev.source") !is null)
            return;
        _registry.registerNode("aurora.dev.source", "textArea", _editor, "");
        _registry.setQuiet("aurora.dev.source");
        _registry.registerNode("aurora.dev.path", "textField", _pathField,
            _project.path());
        _registry.registerNode("aurora.dev.reload", "button", _reload, "Reload");
        _registry.registerNode("aurora.dev.save", "button", _save, "Save");
        _registry.registerNode("aurora.dev.live", "button", _liveButton, "Live");
        _registry.registerNode("aurora.dev.hide", "button", _hideButton, "Hide");
        _registry.registerNode("aurora.dev.expand", "button", _expandButton, "DEV");
        _registry.registerNode("aurora.dev.new", "button", _newButton, "New");
        _registry.registerNode("aurora.dev.open", "button", _openButton, "Open");
        _registry.registerNode("aurora.dev.saveas", "button", _saveAsButton,
            "Save As");
        _registry.registerNode("aurora.dev.browse", "button", _browseButton, "Browse");
        _registry.registerNode("aurora.dev.export", "button", _exportButton, "Export scene");
        _registry.registerNode("aurora.dev.status", "label", _status, "status");
        _registry.registerNode("aurora.dev.mode.source", "button", _sourceMode,
            "Source");
        _registry.registerNode("aurora.dev.mode.styles", "button",
            _stylesModeButton, "Styles");
        _registry.registerNode("aurora.dev.style.name", "textField", _entryName,
            "");
        _registry.registerNode("aurora.dev.style.load", "button", _entryLoad,
            "Load");
        _registry.registerNode("aurora.dev.style.add", "button", _entryAdd,
            "Add");
        _registry.registerNode("aurora.dev.style.apply", "button",
            _applyEntryButton, "Apply");
        _registry.registerNode("aurora.dev.style.reset", "button",
            _resetStyleButton, "Reset");
        _registry.registerNode("aurora.dev.kind.presets", "button",
            _presetsTab, "Presets");
        _registry.registerNode("aurora.dev.kind.colors", "button", _colorsTab,
            "Colors");
        _registry.registerNode("aurora.dev.kind.metrics", "button",
            _metricsTab, "Metrics");
        _registry.registerNode("aurora.dev.delete", "button", _deleteButton,
            "Delete");
        _registry.registerNode("aurora.dev.value", "textField", _valueInput,
            "");
        foreach (index, field; StyleFields)
            _registry.registerNode("aurora.dev.style.field." ~ field,
                "textField", _styleInputs[index], "");
    }


    private void browse()
    {
        FileDialogOptions options;
        options.title = "Choose a scene";
        options.initialPath = dirName(absolutePath(_project.path()));
        options.acceptLabel = "Select";
        showFileDialog(_registry.window.root, options,
            delegate(string path)
            {
                _pathField.setText(path);
                setStatus("Selected. Open to load this scene.",
                    Color.rgba(148, 163, 184, 255));
            }, delegate() {});
    }

    private void exportProject()
    {
        try
        {
            const path = _project.path();
            const destination = (path.endsWith(".scene.json") ?
                stripExtension(stripExtension(path)) : stripExtension(path)) ~ "-portable";
            const exe = exportScene(_editor.textUtf8(), path, destination);
            _registry.reloadError = null;
            setStatus("Exported " ~ baseName(destination) ~ "/" ~ baseName(exe),
                Color.rgba(52, 211, 153, 255));
        }
        catch (Exception error)
            showResult(error.msg, "");
    }

    // Style the editor's code point ranges after a pause, outside the paint
    // loop. An incomplete string is legal here while a user is typing.
    private void highlightSource()
    {
        const input = _editor.textView();
        if (input.length > 256 * 1024)
        {
            _editor.setTextStyles(null);
            return;
        }
        EditorTextStyle[] styles;
        size_t i;
        while (i < input.length)
        {
            const start = i;
            const ch = input[i++];
            Color color;
            if (ch == '"')
            {
                while (i < input.length)
                {
                    const next = input[i++];
                    if (next == '"' || next == '\n')
                        break;
                    if (next == '\\' && i < input.length)
                        ++i;
                }
                auto after = i;
                while (after < input.length && input[after] == ' ')
                    ++after;
                color = after < input.length && input[after] == ':'
                    ? Color.rgb(149, 194, 255) : Color.rgb(112, 220, 193);
            }
            else if ((ch >= '0' && ch <= '9') || ch == '-' || ch == 't' ||
                     ch == 'f' || ch == 'n')
            {
                while (i < input.length && !",]} \n\t"d.canFind(input[i]))
                    ++i;
                color = Color.rgb(249, 191, 129);
            }
            else
                continue;
            styles ~= EditorTextStyle(start, i, color);
        }
        _editor.setTextStyles(styles);
    }

    private void replaceSource(string source, bool preserveCaret)
    {
        const anchor = preserveCaret ? _editor.selectionAnchor() : 0;
        const cursor = preserveCaret ? _editor.cursorIndex() : 0;
        const scroll = preserveCaret ? _editor.scrollLine() : 0;
        _editor.setText(source, false);
        _editor.setSelection(anchor, cursor);
        _editor.restoreScrollLine(scroll);
        highlightSource();
        _savedSource = _lastApplied = _editor.textUtf8();
        _dirty = false;
        if (_stylesMode)
            refreshInspector(false);
    }

    private void newProject()
    {
        const path = _pathField.textUtf8().strip;
        if (!path.length || _editor.textUtf8() != _savedSource)
        {
            showResult(!path.length ? "A project path is required" :
                "Save your edits before creating a project.", "");
            return;
        }
        string source;
        const error = _project.create(path, source);
        if (!error.length)
            replaceSource(source, false);
        showResult(error, "Created");
    }

    private void openProject()
    {
        const path = _pathField.textUtf8().strip;
        try
        {
            enforce(path.length, "A project path is required");
            string source;
            _project.open(path, source);
            replaceSource(source, false);
            showResult("", "Opened");
        }
        catch (Exception error)
            showResult(error.msg, "");
    }

    private void saveAsProject()
    {
        const path = _pathField.textUtf8().strip;
        const source = _editor.textUtf8();
        const error = path.length ? _project.saveAs(source, path) :
            "A project path is required";
        if (!error.length)
            _savedSource = source;
        showResult(error, "Saved as");
    }

    private string reloadFromDisk(bool ifChanged = false)
    {
        enforce(_editor.textUtf8() == _savedSource,
            "Disk changed. Save As a new file or Open to use disk.");
        string source;
        const description = _project.open(_project.path(), source);
        replaceSource(source, true);
        showResult("", "Updated from disk");
        return description;
    }

    /** Service both external saves and debounced in-panel edits. */
    void service(double delta)
    {
        if (!_live)
            return;
        SysTime stamp;
        if (_project.changed(stamp))
        {
            try
                reloadFromDisk();
            catch (Exception error)
            {
                _project._watch.reject(stamp);
                if (error.msg != _registry.reloadError)
                    showResult(error.msg, "");
            }
        }
        if (!_dirty)
            return;
        _liveTimer += delta;
        if (_liveTimer < 0.25)
            return;
        _dirty = false;
        _liveTimer = 0;
        if (_editor.textUtf8() != _lastApplied)
            reload();
    }

    private void markDirty()
    {
        _dirty = true;
        _liveTimer = 0;
    }

    private void toggleLive()
    {
        _live = !_live;
        _liveButton.setActive(_live);
        if (_live)
        {
            markDirty();
            setStatus("Live on — changes apply after a pause",
                Color.rgba(52, 211, 153, 255));
        }
        else
        {
            _dirty = false;
            _liveTimer = 0;
            setStatus("Live off — use Reload",
                Color.rgba(148, 163, 184, 255));
        }
    }

    private string reload()
    {
        const source = _editor.textUtf8();
        highlightSource();
        const hadFocus = _editor.focused();
        const cursor = _editor.cursorIndex();
        const anchor = _editor.selectionAnchor();
        string error;
        try
            error = _project.apply(source);
        catch (Exception exception)
            error = exception.msg;
        if (hadFocus)
        {
            _editor.requestFocus();
            _editor.setSelection(anchor, cursor);
        }
        if (error.length == 0)
        {
            _savedSource = _lastApplied = source;
            _dirty = false;
            _liveTimer = 0;
        }
        showResult(error, "Reloaded");
        return error;
    }

    private void save()
    {
        string error;
        try
            error = _project.save(_editor.textUtf8());
        catch (Exception exception)
            error = exception.msg;
        if (!error.length)
            _savedSource = _editor.textUtf8();
        showResult(error, "Saved");
    }

    private void setStylesMode(bool styles)
    {
        if (_stylesMode == styles)
            return;
        _stylesMode = styles;
        _title.setText(styles ? "Design system" : "Aurora Host");
        _sourceMode.setActive(!styles);
        _stylesModeButton.setActive(styles);
        _presetsTab.setActive(_kind == InspectorKind.presets);
        _colorsTab.setActive(_kind == InspectorKind.colors);
        _metricsTab.setActive(_kind == InspectorKind.metrics);
        _deleteArmed = "";
        layoutChildren();
        if (styles)
        {
            refreshInspector();
            if (!_collapsed)
                _entryName.requestFocus();
        }
        else if (!_collapsed)
            _editor.requestFocus();
    }

    private static string kindName(InspectorKind kind)
    {
        switch (kind)
        {
            case InspectorKind.colors:
                return "color";
            case InspectorKind.metrics:
                return "metric";
            default:
                return "preset";
        }
    }

    private static string kindPlural(InspectorKind kind)
    {
        switch (kind)
        {
            case InspectorKind.colors:
                return "colors";
            case InspectorKind.metrics:
                return "metrics";
            default:
                return "presets";
        }
    }

    private static string kindSection(InspectorKind kind)
    {
        switch (kind)
        {
            case InspectorKind.colors:
                return "colors";
            case InspectorKind.metrics:
                return "metrics";
            default:
                return "styles";
        }
    }

    private void setKind(InspectorKind kind)
    {
        if (_kind == kind)
            return;
        _kind = kind;
        _deleteArmed = "";
        _selectedEntry = "";
        _presetsTab.setActive(kind == InspectorKind.presets);
        _colorsTab.setActive(kind == InspectorKind.colors);
        _metricsTab.setActive(kind == InspectorKind.metrics);
        layoutChildren();
        if (_stylesMode)
            refreshInspector();
    }

    private void refreshInspector(bool announce = true)
    {
        if (!_stylesMode)
            return;
        _deleteArmed = "";
        const source = _editor.textUtf8();
        string[] names;
        string error;
        try
            names = _kind == InspectorKind.presets
                ? _project.styleNames(source)
                : _project.designNames(source, kindSection(_kind));
        catch (Exception exception)
            error = exception.msg;
        _entryName.setPlaceholder(kindName(_kind) ~ " name");
        _valueHint.setText(_kind == InspectorKind.presets
            ? "Blank fields remove properties. Colors accept #hex or $tokens."
            : _kind == InspectorKind.colors
                ? "Custom color token. Use #RRGGBB, #RRGGBBAA, or $themeRole."
                : "Named integer reused by style fields, 0-10000.");
        if (error.length > 0)
        {
            _entryCount.setText("Invalid JSON");
            _entryName.setText("", false);
            foreach (input; _styleInputs)
            {
                input.setText("", false);
                input.setEnabled(false);
            }
            _valueInput.setText("", false);
            _valueInput.setEnabled(false);
            _applyEntryButton.setEnabled(false);
            _resetStyleButton.setEnabled(false);
            _deleteButton.setEnabled(false);
            setStatus("Error: " ~ error, Color.rgba(248, 113, 113, 255));
            return;
        }
        _entryCount.setText(names.length == 1
            ? "1 " ~ kindName(_kind)
            : to!string(names.length) ~ " " ~ kindPlural(_kind));
        if (_selectedEntry.length == 0 || !names.canFind(_selectedEntry))
            _selectedEntry = names.length > 0 ? names[0] : "";
        _entryName.setText(_selectedEntry, false);
        const haveEntry = _selectedEntry.length > 0;
        foreach (index, field; StyleFields)
        {
            string value;
            if (haveEntry && _kind == InspectorKind.presets)
            {
                try
                    value = _project.styleField(source, _selectedEntry, field);
                catch (Exception exception)
                    error = exception.msg;
            }
            _styleInputs[index].setText(value, false);
            _styleInputs[index].setEnabled(haveEntry &&
                _kind == InspectorKind.presets);
        }
        if (_kind == InspectorKind.presets)
        {
            _valueInput.setText("", false);
            _valueInput.setEnabled(false);
        }
        else
        {
            string value;
            if (haveEntry)
            {
                try
                    value = _project.designValue(source, kindSection(_kind),
                        _selectedEntry);
                catch (Exception exception)
                    error = exception.msg;
            }
            _valueInput.setText(value, false);
            _valueInput.setEnabled(true);
        }
        _applyEntryButton.setEnabled(haveEntry);
        _resetStyleButton.setEnabled(haveEntry);
        _deleteButton.setEnabled(haveEntry);
        if (error.length > 0)
            setStatus("Error: " ~ error, Color.rgba(248, 113, 113, 255));
        else if (announce)
            setStatus(haveEntry
                ? "Editing " ~ kindName(_kind) ~ " '" ~ _selectedEntry ~ "'"
                : "No " ~ kindPlural(_kind) ~ " — type a name and Add",
                haveEntry ? Color.rgba(52, 211, 153, 255)
                : Color.rgba(148, 163, 184, 255));
    }

    private void loadEntry()
    {
        const name = _entryName.textUtf8().strip;
        if (name.length == 0)
        {
            setStatus("A " ~ kindName(_kind) ~ " name is required",
                Color.rgba(248, 113, 113, 255));
            return;
        }
        _deleteArmed = "";
        try
        {
            const names = _kind == InspectorKind.presets
                ? _project.styleNames(_editor.textUtf8())
                : _project.designNames(_editor.textUtf8(),
                    kindSection(_kind));
            enforce(names.canFind(name),
                "Unknown " ~ kindName(_kind) ~ " '" ~ name ~
                "'. Use Add to create it.");
            _selectedEntry = name;
            refreshInspector(false);
            setStatus("Loaded " ~ kindName(_kind) ~ " '" ~ name ~ "'",
                Color.rgba(52, 211, 153, 255));
        }
        catch (Exception error)
            setStatus("Error: " ~ error.msg, Color.rgba(248, 113, 113, 255));
    }

    private void addEntry()
    {
        const name = _entryName.textUtf8().strip;
        if (name.length == 0)
        {
            setStatus("A " ~ kindName(_kind) ~ " name is required",
                Color.rgba(248, 113, 113, 255));
            return;
        }
        _deleteArmed = "";
        string next;
        try
            next = _kind == InspectorKind.presets
                ? _project.addStyle(_editor.textUtf8(), name)
                : _project.addDesignValue(_editor.textUtf8(),
                    kindSection(_kind), name, _valueInput.textUtf8());
        catch (Exception error)
        {
            setStatus("Error: " ~ error.msg, Color.rgba(248, 113, 113, 255));
            return;
        }
        _editor.setText(next, false);
        const error = reload();
        if (error.length > 0)
        {
            setStatus("Error: " ~ error, Color.rgba(248, 113, 113, 255));
            return;
        }
        _selectedEntry = name;
        refreshInspector(false);
        setStatus("Added " ~ kindName(_kind) ~ " '" ~ name ~ "'",
            Color.rgba(52, 211, 153, 255));
    }

    private void applyEntry()
    {
        if (!_stylesMode || _selectedEntry.length == 0)
            return;
        _deleteArmed = "";
        string next;
        try
        {
            if (_kind == InspectorKind.presets)
            {
                string[] values;
                foreach (input; _styleInputs)
                    values ~= input.textUtf8();
                next = _project.updateStyle(_editor.textUtf8(), _selectedEntry,
                    StyleFields, values);
            }
            else
                next = _project.updateDesignValue(_editor.textUtf8(),
                    kindSection(_kind), _selectedEntry,
                    _valueInput.textUtf8());
        }
        catch (Exception error)
        {
            setStatus("Error: " ~ error.msg, Color.rgba(248, 113, 113, 255));
            return;
        }
        _editor.setText(next, false);
        const error = reload();
        refreshInspector(false);
        if (error.length == 0)
            setStatus("Applied " ~ kindName(_kind) ~ " '" ~ _selectedEntry ~ "'",
                Color.rgba(52, 211, 153, 255));
        else
            setStatus("Error: " ~ error, Color.rgba(248, 113, 113, 255));
    }

    private void deleteEntry()
    {
        if (!_stylesMode || _selectedEntry.length == 0)
            return;
        const key = kindName(_kind) ~ "|" ~ _selectedEntry;
        if (_deleteArmed != key)
        {
            _deleteArmed = key;
            setStatus("Click Delete again to remove " ~ kindName(_kind) ~
                " '" ~ _selectedEntry ~ "'",
                Color.rgba(251, 191, 36, 255));
            return;
        }
        _deleteArmed = "";
        const removed = _selectedEntry;
        string next;
        try
            next = _kind == InspectorKind.presets
                ? _project.removeStyle(_editor.textUtf8(), removed)
                : _project.removeDesignValue(_editor.textUtf8(),
                    kindSection(_kind), removed);
        catch (Exception error)
        {
            setStatus("Error: " ~ error.msg, Color.rgba(248, 113, 113, 255));
            return;
        }
        _editor.setText(next, false);
        const error = reload();
        _selectedEntry = "";
        refreshInspector(false);
        if (error.length == 0)
            setStatus("Deleted " ~ kindName(_kind) ~ " '" ~ removed ~ "'",
                Color.rgba(52, 211, 153, 255));
        else
            setStatus("Error: " ~ error, Color.rgba(248, 113, 113, 255));
    }

    private void showResult(string error, string success)
    {
        _registry.reloadError = error;
        if (error.length > 0)
            setStatus("Error: " ~ error, Color.rgba(248, 113, 113, 255));
        else
            setStatus(success ~ " — " ~ baseName(_project.path()),
                Color.rgba(52, 211, 153, 255));
    }

    private void setStatus(string message, Color color)
    {
        _status.setText(message);
        _status.setColor(color);
        invalidate();
    }

    private void setCollapsed(bool collapsed)
    {
        _collapsed = collapsed;
        if (parent() !is null)
        {
            parent().layoutTree();
            parent().invalidate();
        }
        if (!_collapsed)
            _editor.requestFocus();
    }

    protected override void onPaint(ref Canvas canvas)
    {
        const width = bounds().width;
        const height = bounds().height;
        if (width <= 0 || height <= 0)
            return;
        const body = Rect(0, 0, width, height);
        canvas.fillRoundedRect(body, 12, Color.rgba(11, 18, 32, 250));
        canvas.drawRoundedRect(body, 12, Color.rgba(11, 18, 32, 250),
            Color.rgba(45, 212, 191, 120), 1);
        canvas.fillRect(Rect(0, 0, width, 3), Color.rgba(45, 212, 191, 255));
    }
}
