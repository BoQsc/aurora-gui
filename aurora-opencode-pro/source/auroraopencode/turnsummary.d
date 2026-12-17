module auroraopencode.turnsummary;

import aurora;
import aurora.text.layout : TextLayoutOptions;
import auroraopencode.core : opencodeText, opencodeMuted, opencodeBorder,
    opencodePanel, opencodeAccent, opencodeErrorRed;
import std.utf : toUTF32;
import std.array : join;
import std.conv : to;
import std.string : split, strip;

/// A readable header derived from existing prose, never a generated claim.
public string turnOpeningSentence(string content)
{
    const text = toUTF32(content.split().join(" ").strip());
    enum limit = 240;
    foreach (i, ch; text)
    {
        if (i >= limit) return to!string(text[0 .. limit]).strip() ~ "…";
        if ((ch == '.' || ch == '!' || ch == '?') &&
            (i + 1 == text.length || text[i + 1] == ' '))
            return to!string(text[0 .. i + 1]);
    }
    return to!string(text);
}

/// Presentation only: the original transcript rows remain searchable children.
public final class TurnWorkSummary : VBox
{
    private bool _collapsed;
    // Search reveal opens a collapsed batch temporarily without overwriting the
    // reader's own expand/collapse choice.
    private bool _transientReveal;
    private bool _activity;
    private string _presentationKey;
    private bool[Widget] _visibility;
    private string _title, _detail;
    private TextLayout _titleLayout, _detailLayout;
    private int _headerHeight;
    private bool _hover, _attention, _focused;
    private int rowInset(Widget row) const
    {
        return !_activity ? 18 : row.id() == "oc-activity-reasoning" ? 16 : 0;
    }
    void delegate(bool) onCollapseChanged;

    this(bool activity = false)
    {
        super(6, Insets(0));
        _activity = activity;
        _collapsed = activity;
        setId(activity ? "oc-activity-batch" : "oc-turn-work");
        setFocusable(true);
    }
    bool collapsed() const { return _collapsed && !_transientReveal; }
    bool userCollapsedForTesting() const { return _collapsed; }
    bool transientRevealForTesting() const { return _transientReveal; }
    bool attentionForTesting() const { return _attention; }
    string presentationKeyForTesting() const { return _presentationKey; }
    void setPresentationKey(string key) { _presentationKey = key; }
    string title() const { return _title; }
    string detail() const { return _detail; }
    void setOpening(string value)
    {
        if (value.length == 0 || _title == value) return;
        _title = value;
        invalidate();
    }

    // Restore intrinsic visibility before retained rows participate in a new
    // projection. Collapsing must not become a message's own hidden state.
    void restoreRows()
    {
        foreach (row, visible; _visibility) row.setVisible(visible);
        _visibility = null;
    }

    void update(Widget[] rows, string title, string detail, bool attention)
    {
        restoreRows();
        reconcileChildren(rows);
        _title = title;
        _detail = detail;
        _attention = attention;
        applyVisibility();
        invalidate();
    }

    private void applyVisibility()
    {
        const expanded = !collapsed();
        foreach (row; children())
        {
            if (row !in _visibility) _visibility[row] = row.visible();
            row.setVisible(expanded && _visibility[row]);
        }
    }

    /// Explicit reader/programmatic choice. This becomes the persisted intent.
    void setCollapsed(bool value)
    {
        const before = collapsed();
        _collapsed = value;
        _transientReveal = false;
        applyVisibility();
        const after = collapsed();
        if (before != after && onCollapseChanged !is null) onCollapseChanged(after);
        invalidate();
    }

    /// Automatic presentation state (for example the trailing live batch). It
    /// never records a reader preference and does not clear a search reveal.
    void setAutoCollapsed(bool value)
    {
        if (_collapsed == value) return;
        _collapsed = value;
        applyVisibility();
        invalidate();
    }

    void revealTransiently()
    {
        if (_transientReveal) return;
        _transientReveal = true;
        applyVisibility();
        invalidate();
    }

    void clearTransientReveal()
    {
        if (!_transientReveal) return;
        _transientReveal = false;
        applyVisibility();
        invalidate();
    }

    private void toggleByUser()
    {
        setCollapsed(!collapsed());
    }

    protected override void onFocusChanged(bool focused)
    {
        _focused = focused;
        invalidate();
    }

    protected override Size onMeasure(Size available)
    {
        TextLayoutOptions options;
        options.role = FontRole.ui;
        options.overrideFace = cast() theme().uiFont;
        options.pixelSize = fontPixelSize(1);
        options.wrap = true;
        options.maxWidth = maxInt(1, available.width - 24);
        _titleLayout = fontSystem().textEngine.layout(
            toUTF32((collapsed() ? "▸ " : "▾ ") ~ _title), options);
        _detailLayout = fontSystem().textEngine.layout(toUTF32(_detail), options);
        if (_activity)
        {
            int header = 12 + cast(int) _titleLayout.height;
            if (collapsed() && _detail.length > 0)
                header += 2 + cast(int) _detailLayout.height;
            _headerHeight = header;
        }
        else
            _headerHeight = 24 + cast(int) _titleLayout.height +
                cast(int) _detailLayout.height;
        int body;
        if (!collapsed())
            foreach (row; children())
            {
                if (!row.visible()) continue;
                if (body > 0) body += spacing();
                body += row.measure(Size(maxInt(1, available.width -
                    rowInset(row)), available.height)).height;
            }
        const height = _headerHeight + body;
        layoutHints().preferredWidth = available.width;
        layoutHints().preferredHeight = height;
        return Size(available.width, height);
    }

    protected override void onLayout()
    {
        int y = _headerHeight;
        foreach (row; children())
        {
            if (!row.visible()) continue;
            const hint = row.layoutHints().preferredHeight;
            const height = hint >= 0 ? hint : row.bounds().height;
            const inset = rowInset(row);
            row.setBounds(Rect(inset, y, maxInt(1, bounds().width - inset), height));
            y += height + spacing();
        }
    }

    protected override void onPaint(ref Canvas canvas)
    {
        if (_titleLayout is null || _detailLayout is null) return;
        if (_activity && !collapsed() && bounds().height > _headerHeight)
        {
            bool nestedActivity;
            for (auto ancestor = parent(); ancestor !is null; ancestor = ancestor.parent())
                if (auto summary = cast(TurnWorkSummary) ancestor)
                    nestedActivity |= summary._activity;
            if (!nestedActivity)
                canvas.fillRoundedRect(Rect(0, 0, bounds().width, bounds().height),
                    6, opencodePanel);
        }
        if (!_activity) canvas.drawRoundedRect(Rect(1, 1, maxInt(0, bounds().width - 2),
            maxInt(0, _headerHeight - 6)), 6, opencodePanel,
            opencodeBorder, 1);
        if (_activity)
        {
            canvas.drawLayout(Point(12, 6), _titleLayout,
                (_hover || _focused) ? opencodeText : opencodeMuted);
            if (collapsed() && _detail.length > 0)
                canvas.drawLayout(Point(12, 6 + cast(int) _titleLayout.height + 2),
                    _detailLayout, _attention ? opencodeErrorRed : opencodeMuted);
        }
        else
        {
            canvas.drawLayout(Point(12, 8), _titleLayout, opencodeText);
            canvas.drawLayout(Point(12, 12 + cast(int) _titleLayout.height),
                _detailLayout, opencodeMuted);
        }
        if (_focused)
        {
            auto ring = _activity
                ? Rect(1, 0, maxInt(0, bounds().width - 2),
                    maxInt(0, _headerHeight - 2))
                : Rect(1, 1, maxInt(0, bounds().width - 2),
                    maxInt(0, bounds().height - 2));
            canvas.strokeRect(ring, opencodeAccent, 1);
        }
        if (!_activity && !collapsed() && bounds().height > _headerHeight)
            canvas.drawLine(Point(7, _headerHeight),
                Point(7, bounds().height - 2), opencodeBorder, 1);
    }

    override bool onMouseDown(ref Event event)
    {
        if (event.button != MouseButton.left || event.position.y >= _headerHeight)
            return false;
        requestFocus();
        toggleByUser();
        return true;
    }

    override bool onKeyDown(ref Event event)
    {
        if (event.key != Key.enter && event.key != Key.space)
            return super.onKeyDown(event);
        toggleByUser();
        return true;
    }

    override bool onMouseMove(ref Event event)
    {
        const hover = event.position.y < _headerHeight;
        if (_hover != hover) { _hover = hover; invalidate(); }
        setCursor(hover ? CursorKind.hand : CursorKind.arrow);
        return false;
    }

    protected override void onMouseLeave()
    { _hover = false; setCursor(CursorKind.arrow); invalidate(); }
}

/// One compact control row at the end of a turn with activity batches. Mouse
/// users click either link; keyboard users move between them with the arrow
/// keys and activate the selected action with Enter or Space.
public final class TurnActivityControls : Widget
{
    private int _count;
    private Rect _expandRect, _collapseRect;
    private TextLayout _expandLayout, _collapseLayout;
    private bool _hoverExpand, _hoverCollapse, _focused;
    private int _selected;
    void delegate() onExpandAll;
    void delegate() onCollapseAll;

    this(int count)
    {
        _count = count;
        setId("oc-turn-activity-controls");
        setFocusable(true);
    }

    int count() const { return _count; }
    Rect expandRectForTesting() const { return _expandRect; }
    Rect collapseRectForTesting() const { return _collapseRect; }

    protected override Size onMeasure(Size available)
    {
        TextLayoutOptions options;
        options.role = FontRole.ui;
        options.overrideFace = cast() theme().uiFont;
        options.pixelSize = fontPixelSize(1);
        options.wrap = false;
        options.maxWidth = maxInt(1, available.width - 24);
        _expandLayout = fontSystem().textEngine.layout(
            toUTF32("Expand all activity"), options);
        _collapseLayout = fontSystem().textEngine.layout(
            toUTF32("Collapse all activity"), options);
        const lineH = cast(int)(_expandLayout.height > _collapseLayout.height
            ? _expandLayout.height : _collapseLayout.height);
        const height = lineH + 6;
        int x = 12;
        _expandRect = Rect(x - 4, 1, cast(int) _expandLayout.width + 8,
            height - 2);
        x += cast(int) _expandLayout.width + 16;
        _collapseRect = Rect(x - 4, 1, cast(int) _collapseLayout.width + 8,
            height - 2);
        layoutHints().preferredWidth = available.width;
        layoutHints().preferredHeight = height;
        return Size(available.width, height);
    }

    protected override void onPaint(ref Canvas canvas)
    {
        if (_expandLayout is null || _collapseLayout is null) return;
        if (_focused)
        {
            auto ring = _selected == 0 ? _expandRect : _collapseRect;
            canvas.strokeRect(ring, opencodeAccent, 1);
        }
        canvas.drawLayout(Point(_expandRect.x + 4, 3), _expandLayout,
            (_hoverExpand || (_focused && _selected == 0))
                ? opencodeAccent : opencodeMuted);
        canvas.drawLayout(Point(_collapseRect.x + 4, 3), _collapseLayout,
            (_hoverCollapse || (_focused && _selected == 1))
                ? opencodeAccent : opencodeMuted);
    }

    protected override void onFocusChanged(bool focused)
    {
        _focused = focused;
        invalidate();
    }

    override bool onMouseDown(ref Event event)
    {
        if (event.button != MouseButton.left) return false;
        if (_expandRect.contains(event.position))
        {
            requestFocus();
            if (onExpandAll !is null) onExpandAll();
            return true;
        }
        if (_collapseRect.contains(event.position))
        {
            requestFocus();
            if (onCollapseAll !is null) onCollapseAll();
            return true;
        }
        return false;
    }

    override bool onMouseMove(ref Event event)
    {
        const overExpand = _expandRect.contains(event.position);
        const overCollapse = _collapseRect.contains(event.position);
        if (overExpand != _hoverExpand || overCollapse != _hoverCollapse)
        {
            _hoverExpand = overExpand;
            _hoverCollapse = overCollapse;
            invalidate();
        }
        setCursor((overExpand || overCollapse) ? CursorKind.hand : CursorKind.arrow);
        return overExpand || overCollapse;
    }

    protected override void onMouseLeave()
    {
        if (!_hoverExpand && !_hoverCollapse) return;
        _hoverExpand = false;
        _hoverCollapse = false;
        setCursor(CursorKind.arrow);
        invalidate();
    }

    override bool onKeyDown(ref Event event)
    {
        if (event.key == Key.left || event.key == Key.up)
        {
            if (_selected != 0) { _selected = 0; invalidate(); }
            return true;
        }
        if (event.key == Key.right || event.key == Key.down)
        {
            if (_selected != 1) { _selected = 1; invalidate(); }
            return true;
        }
        if (event.key == Key.enter || event.key == Key.space)
        {
            if (_selected == 0)
            {
                if (onExpandAll !is null) onExpandAll();
            }
            else if (onCollapseAll !is null) onCollapseAll();
            return true;
        }
        return super.onKeyDown(event);
    }
}
