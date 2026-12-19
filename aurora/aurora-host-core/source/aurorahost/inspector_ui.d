module aurorahost.inspector_ui;

import aurorahost.component : ComponentContext;
import aurorahost.host_ui : ChromeButton, ChromeStyle;
import aurora;
import aurora.widgets.contextmenu : ContextMenuItem, showContextMenu;
import std.conv : to;
import std.file : exists, mkdirRecurse, readText, write;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath, dirName, isAbsolute;
import std.utf : toUTF32;

private struct InspectorItem
{
    string id;
    string title;
    string detail;
    string status;
}

private string propString(JSONValue props, string key, string fallback)
{
    if (props.type != JSONType.object) return fallback;
    auto found = key in props.object;
    if (found is null) return fallback;
    if ((*found).type != JSONType.string)
        throw new Exception("host.inspector." ~ key ~ " must be a string");
    return (*found).str;
}

private bool propBool(JSONValue props, string key, bool fallback)
{
    if (props.type != JSONType.object) return fallback;
    auto found = key in props.object;
    if (found is null) return fallback;
    if ((*found).type == JSONType.true_) return true;
    if ((*found).type == JSONType.false_) return false;
    throw new Exception("host.inspector." ~ key ~ " must be a boolean");
}

private int propInt(JSONValue props, string key, int fallback)
{
    if (props.type != JSONType.object) return fallback;
    auto found = key in props.object;
    if (found is null) return fallback;
    if ((*found).type != JSONType.integer)
        throw new Exception("host.inspector." ~ key ~ " must be an integer");
    return cast(int) (*found).integer;
}

private InspectorItem[] parseItems(JSONValue props)
{
    InspectorItem[] items;
    if (props.type != JSONType.object) return items;
    auto found = "items" in props.object;
    if (found is null) return items;
    if ((*found).type != JSONType.array)
        throw new Exception("host.inspector.items must be an array");
    foreach (index, entry; (*found).array)
    {
        if (entry.type != JSONType.object)
            throw new Exception("host.inspector.items entries must be objects");
        InspectorItem item;
        const fallbackId = "item-" ~ to!string(index + 1);
        item.id = propString(entry, "id", fallbackId);
        if (item.id.length == 0) item.id = fallbackId;
        item.title = propString(entry, "title", item.id);
        if (item.title.length == 0) item.title = item.id;
        item.detail = propString(entry, "detail",
            "No further details are recorded for this item.");
        item.status = propString(entry, "status", "Ready");
        items ~= item;
    }
    return items;
}

private final class InspectorWrappedLabel : Widget
{
    private string _text;
    private Color _color;
    private int _pixelSize;
    private int _wrapWidth;

    this(string text, Color color, int pixelSize, int wrapWidth)
    {
        _text = text;
        _color = color;
        _pixelSize = pixelSize;
        _wrapWidth = wrapWidth > 0 ? wrapWidth : 280;
        layoutHints().preferredWidth = _wrapWidth;
        layoutHints().preferredHeight = wrapHeight(_wrapWidth);
    }

    private TextLayout textLayout(int width)
    {
        TextLayoutOptions options;
        options.role = FontRole.ui;
        options.pixelSize = _pixelSize;
        options.wrap = true;
        options.maxWidth = width;
        return fontSystem().textEngine.layout(toUTF32(_text), options);
    }

    private int wrapHeight(int width)
    {
        return textLayout(width).measuredSize().height;
    }

    void setText(string text)
    {
        if (_text == text) return;
        _text = text;
        layoutHints().preferredHeight = wrapHeight(_wrapWidth);
        invalidate();
    }

    void setWrapWidth(int width)
    {
        const next = width > 0 ? width : 280;
        if (next == _wrapWidth) return;
        _wrapWidth = next;
        layoutHints().preferredWidth = _wrapWidth;
        layoutHints().preferredHeight = wrapHeight(_wrapWidth);
        invalidate();
    }

    protected override Size onMeasure(Size available)
    {
        const width = available.width > 0 && available.width < _wrapWidth
            ? available.width : _wrapWidth;
        return Size(width, wrapHeight(width));
    }

    protected override void onPaint(ref Canvas canvas)
    {
        const width = bounds().width > 0 ? bounds().width : _wrapWidth;
        canvas.drawLayout(Point(0, 0), textLayout(width), _color);
    }
}

private final class InspectorWidget : Widget
{
    private ComponentContext _context;
    private InspectorItem[] _items;
    private string _title;
    private string _emptyTitle;
    private string _emptyBody;
    private string _selectedId;
    private bool _showDetails = true;
    private bool _compact;
    private string _statePath;
    private int _compactBreakpoint;
    private Color _background;
    private int _radius;

    private HBox _header;
    private Label _titleLabel;
    private Label _selectedLabel;
    private ChromeButton _actions;
    private HBox _body;
    private VBox _listPanel;
    private VBox _detailPanel;
    private VBox _emptyPanel;
    private ChromeButton[] _itemButtons;
    private Label _detailTitle;
    private InspectorWrappedLabel _detailBody;
    private Label _detailStatus;
    private Label _detailMeta;
    private Label _emptyTitleLabel;
    private InspectorWrappedLabel _emptyBodyLabel;

    this(ComponentContext context, string title, InspectorItem[] items,
        string selected, bool showDetails, string emptyTitle, string emptyBody,
        string statePath, int compactBreakpoint)
    {
        _context = context;
        _items = items;
        _title = title.length ? title : "Inspector";
        _emptyTitle = emptyTitle.length ? emptyTitle : "Nothing to inspect";
        _emptyBody = emptyBody.length
            ? emptyBody : "Select an item to see its details.";
        _selectedId = selected;
        _showDetails = showDetails;
        _statePath = statePath;
        _compactBreakpoint = compactBreakpoint > 0 ? compactBreakpoint : 620;
        _background = context.color("$panelBackground");
        _radius = context.theme.cornerRadius + 4;
        layoutHints().minWidth = 300;
        layoutHints().minHeight = 220;

        auto header = new HBox(8, Insets(0));
        _header = header;
        _titleLabel = new Label(_title);
        _titleLabel.setScale(2);
        _titleLabel.setColor(context.color("$text"));
        _titleLabel.layoutHints().flex = 1.0;
        _titleLabel.setTooltipText("Inspector title");
        _selectedLabel = new Label("");
        _selectedLabel.setScale(1);
        _selectedLabel.setPixelSize(12);
        _selectedLabel.setColor(context.color("$textMuted"));
        _selectedLabel.setAlignment(HorizontalAlign.right);
        _selectedLabel.layoutHints().preferredWidth = 220;
        _selectedLabel.layoutHints().preferredHeight = 28;
        _selectedLabel.layoutHints().fillCrossAxis = false;
        _selectedLabel.setTooltipText("Current selection");
        _actions = new ChromeButton("Actions", IconKind.none, ChromeStyle.toolbar);
        _actions.layoutHints().preferredWidth = 96;
        _actions.layoutHints().preferredHeight = 30;
        _actions.layoutHints().fillCrossAxis = false;
        _actions.setTooltipText("Open inspector actions menu");
        _actions.onClick = delegate() { showActions(); };
        _header.add(_titleLabel);
        _header.add(_selectedLabel);
        _header.add(_actions);
        add(_header);

        _listPanel = new VBox(6, Insets(8));
        _listPanel.setBackground(context.color("$panelElevated"));
        _listPanel.setBorder(context.color("$border"), context.theme.cornerRadius);
        auto listHeading = new Label("ITEMS");
        listHeading.setScale(1);
        listHeading.setPixelSize(11);
        listHeading.setColor(context.color("$textMuted"));
        listHeading.layoutHints().preferredHeight = 18;
        listHeading.layoutHints().fillCrossAxis = true;
        listHeading.setTooltipText("Inspector items");
        _listPanel.add(listHeading);
        foreach (index; 0 .. _items.length)
            addItemButton(index);

        _detailPanel = new VBox(6, Insets(10));
        _detailPanel.setBackground(context.color("$panelElevated"));
        _detailPanel.setBorder(context.color("$border"), context.theme.cornerRadius);
        auto detailHeading = new Label("DETAILS");
        detailHeading.setScale(1);
        detailHeading.setPixelSize(11);
        detailHeading.setColor(context.color("$accent"));
        detailHeading.layoutHints().preferredHeight = 18;
        detailHeading.setTooltipText("Selected item details");
        _detailTitle = new Label("");
        _detailTitle.setScale(2);
        _detailTitle.setColor(context.color("$text"));
        _detailTitle.layoutHints().preferredHeight = 28;
        _detailBody = new InspectorWrappedLabel("", context.color("$textMuted"),
            13, 300);
        _detailStatus = new Label("");
        _detailStatus.setScale(1);
        _detailStatus.setPixelSize(12);
        _detailStatus.setColor(context.color("$accent"));
        _detailStatus.layoutHints().preferredHeight = 22;
        _detailStatus.setTooltipText("Selected item status");
        _detailMeta = new Label("State persists across reloads and restarts.");
        _detailMeta.setScale(1);
        _detailMeta.setPixelSize(11);
        _detailMeta.setColor(context.color("$textMuted"));
        _detailMeta.layoutHints().preferredHeight = 20;
        _detailMeta.setTooltipText("Inspector state persistence");
        _detailPanel.add(detailHeading);
        _detailPanel.add(_detailTitle);
        _detailPanel.add(_detailBody);
        _detailPanel.add(_detailStatus);
        _detailPanel.add(_detailMeta);

        _emptyPanel = new VBox(8, Insets(16));
        _emptyPanel.setBackground(context.color("$panelElevated"));
        _emptyPanel.setBorder(context.color("$border"), context.theme.cornerRadius);
        auto emptyKicker = new Label("INSPECTOR");
        emptyKicker.setScale(1);
        emptyKicker.setPixelSize(11);
        emptyKicker.setColor(context.color("$accent"));
        emptyKicker.layoutHints().preferredHeight = 18;
        _emptyTitleLabel = new Label(_emptyTitle);
        _emptyTitleLabel.setScale(2);
        _emptyTitleLabel.setColor(context.color("$text"));
        _emptyTitleLabel.layoutHints().preferredHeight = 28;
        _emptyBodyLabel = new InspectorWrappedLabel(_emptyBody,
            context.color("$textMuted"), 13, 420);
        _emptyPanel.add(emptyKicker);
        _emptyPanel.add(_emptyTitleLabel);
        _emptyPanel.add(_emptyBodyLabel);

        _body = new HBox(10, Insets(0));
        _body.add(_listPanel);
        _body.add(_detailPanel);
        add(_body);
        add(_emptyPanel);

        loadState();
        updateContent();
    }

    private void addItemButton(size_t index)
    {
        const itemId = _items[index].id;
        const itemTitle = _items[index].title;
        auto button = new ChromeButton(itemTitle, IconKind.none,
            ChromeStyle.toolbar);
        button.layoutHints().preferredHeight = 30;
        button.setTooltipText("Show details for " ~ itemTitle);
        button.onClick = delegate() { selectItem(itemId); };
        _itemButtons ~= button;
        _listPanel.add(button);
    }

    private InspectorItem* selectedItem()
    {
        foreach (ref item; _items)
            if (item.id == _selectedId)
                return &item;
        return null;
    }

    private void updateHeader()
    {
        auto selected = selectedItem();
        if (_items.length == 0)
            _selectedLabel.setText("No items");
        else if (selected !is null)
            _selectedLabel.setText("Selected: " ~ selected.title);
        else
            _selectedLabel.setText("No selection");
        _selectedLabel.setVisible(!_compact);
    }

    private void updateContent()
    {
        _emptyPanel.setVisible(_items.length == 0);
        _body.setVisible(_items.length > 0);
        auto selected = selectedItem();
        if (_items.length == 0)
        {
            _detailTitle.setText("");
            _detailBody.setText("");
            _detailStatus.setText("");
        }
        else if (selected is null)
        {
            _detailTitle.setText("No selection");
            _detailBody.setText("Select an item from the list to inspect it.");
            _detailStatus.setText("Idle");
        }
        else
        {
            _detailTitle.setText(selected.title);
            _detailBody.setText(selected.detail);
            _detailStatus.setText(selected.status);
        }
        if (selected !is null)
        {
            _detailTitle.setTooltipText("Selected item: " ~ selected.title);
            _detailBody.setTooltipText("Details for " ~ selected.title);
        }
        foreach (index, button; _itemButtons)
            button.setActive(_items[index].id == _selectedId);
        updateHeader();
        invalidate();
    }

    private void loadState()
    {
        if (_statePath.length == 0 || !exists(_statePath)) return;
        try
        {
            auto root = parseJSON(readText(_statePath));
            if (root.type != JSONType.object) return;
            if (auto found = "selected" in root.object)
                if ((*found).type == JSONType.string)
                    _selectedId = (*found).str;
            if (auto found = "showDetails" in root.object)
            {
                if ((*found).type == JSONType.true_)
                    _showDetails = true;
                else if ((*found).type == JSONType.false_)
                    _showDetails = false;
            }
        }
        catch (Exception)
        {
        }
    }

    private void persistState()
    {
        if (_statePath.length == 0) return;
        try
        {
            auto parent = dirName(_statePath);
            if (parent.length && !exists(parent))
                mkdirRecurse(parent);
            JSONValue state;
            state["selected"] = JSONValue(_selectedId);
            state["showDetails"] = JSONValue(_showDetails);
            write(_statePath, state.toPrettyString() ~ "\n");
        }
        catch (Exception)
        {
        }
    }

    private void dispatch(string action)
    {
        if (_context.dispatchAction !is null)
            _context.dispatchAction(action);
    }

    private void selectItem(string id)
    {
        _selectedId = id;
        _showDetails = true;
        updateContent();
        persistState();
        dispatch("inspector.select:" ~ id);
    }

    private void clearSelection()
    {
        _selectedId = "";
        updateContent();
        persistState();
        dispatch("inspector.clear");
    }

    private void toggleDetails()
    {
        _showDetails = !_showDetails;
        updateContent();
        persistState();
        dispatch("inspector.details:" ~ (_showDetails ? "on" : "off"));
    }

    private void selectFirst()
    {
        if (_items.length > 0)
            selectItem(_items[0].id);
    }

    private void resetInspector()
    {
        _selectedId = _items.length > 0 ? _items[0].id : "";
        _showDetails = true;
        updateContent();
        persistState();
        dispatch("inspector.reset");
    }

    private ContextMenuItem[] actionMenuItems()
    {
        return [
            ContextMenuItem.check("Show details", _showDetails,
                delegate() { toggleDetails(); }),
            ContextMenuItem.command("Select first item",
                delegate() { selectFirst(); }),
            ContextMenuItem.command("Clear selection",
                delegate() { clearSelection(); }),
            ContextMenuItem.separatorItem(),
            ContextMenuItem.command("Reset inspector",
                delegate() { resetInspector(); }),
        ];
    }

    private void showActions()
    {
        const origin = _actions.globalOrigin();
        showContextMenu(_actions,
            Point(origin.x, origin.y + _actions.bounds().height + 1),
            actionMenuItems());
    }

    protected override Size onMeasure(Size available)
    {
        const width = available.width > 0 && available.width < 680
            ? available.width : 680;
        const height = available.height > 0 && available.height < 360
            ? available.height : 360;
        return Size(width, height);
    }

    protected override void onLayout()
    {
        const width = bounds().width;
        const height = bounds().height;
        const pad = 12;
        const headerHeight = 36;
        const gap = 8;
        const innerWidth = maxInt(0, width - pad * 2);
        const bodyY = pad + headerHeight + gap;
        const bodyHeight = maxInt(0, height - bodyY - pad);
        _header.setBounds(Rect(pad, pad, innerWidth, headerHeight));

        _compact = width < _compactBreakpoint;
        _selectedLabel.setVisible(!_compact);
        _header.layoutHints().preferredWidth = innerWidth;
        if (_items.length == 0)
        {
            _body.setVisible(false);
            _emptyPanel.setVisible(true);
            _emptyPanel.setBounds(Rect(pad, bodyY, innerWidth, bodyHeight));
            _emptyBodyLabel.setWrapWidth(maxInt(120, innerWidth - 32));
            return;
        }
        _body.setVisible(true);
        _emptyPanel.setVisible(false);
        _detailPanel.setVisible(_showDetails && !_compact);
        if (_compact)
        {
            _listPanel.layoutHints().flex = 1.0;
            _listPanel.layoutHints().preferredWidth = 0;
        }
        else
        {
            int listWidth = innerWidth * 38 / 100;
            if (listWidth < 180) listWidth = 180;
            if (listWidth > 280) listWidth = 280;
            if (listWidth > innerWidth / 2) listWidth = innerWidth / 2;
            _listPanel.layoutHints().flex = 0.0;
            _listPanel.layoutHints().preferredWidth = maxInt(120, listWidth);
            const detailWidth = maxInt(80, innerWidth - listWidth - 10);
            _detailBody.setWrapWidth(maxInt(80, detailWidth - 20));
        }
        _body.setBounds(Rect(pad, bodyY, innerWidth, bodyHeight));
        updateHeader();
    }

    protected override void onPaint(ref Canvas canvas)
    {
        const b = bounds();
        if (b.width <= 0 || b.height <= 0) return;
        canvas.fillRoundedRect(Rect(0, 0, b.width, b.height), _radius,
            _background);
    }
}

Widget createInspector(ComponentContext context, JSONValue props)
{
    const title = propString(props, "title", "Inspector");
    const selected = propString(props, "selected", "");
    const showDetails = propBool(props, "showDetails", true);
    const emptyTitle = propString(props, "emptyTitle", "Nothing to inspect");
    const emptyBody = propString(props, "emptyBody",
        "Select an item to see its details.");
    auto statePath = propString(props, "statePath", "");
    if (statePath.length && !isAbsolute(statePath))
        statePath = buildPath(context.assetBase, statePath);
    const breakpoint = propInt(props, "compactBreakpoint", 620);
    return new InspectorWidget(context, title, parseItems(props), selected,
        showDetails, emptyTitle, emptyBody, statePath, breakpoint);
}