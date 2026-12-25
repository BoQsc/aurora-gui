module auroraopencode.transcriptpresenter;

import aurora : VBox, Widget, ScrollView, Size, Rect, Insets, maxInt;

// Shared with the projection so deferred construction and viewport measurement
// start together. Medium conversations already benefit: concrete bubble
// construction made startup/switching slower as the visible page grew.
public enum size_t transcriptVirtualThreshold = 32;

/// A cheap transcript descriptor. Expensive text/markdown widgets are created
/// only when this row enters the measured viewport, and retained while visible.
public final class DeferredTranscriptRow : Widget
{
    private Widget delegate() _factory;
    private Widget _row;
    bool delegate(Widget) allowRelease;
    long messageIndex = -1;
    // A collapsed action group can summarize a result without constructing
    // its text, diff, images or interaction controls.
    string toolName;
    bool toolFailed;
    int additions, deletions;
    long elapsedMs;
    this(Widget delegate() factory) { _factory = factory; }
    Widget materialized() { return _row; }
    Widget ensureMaterialized()
    {
        if (_row is null) { _row = _factory(); add(_row); }
        return _row;
    }
    void release()
    {
        if (_row is null || (allowRelease !is null && !allowRelease(_row))) return;
        clearChildren();
        _row = null;
    }
    protected override Size onMeasure(Size available)
    {
        ensureMaterialized();
        const measured = _row.measure(available);
        // The ordinary VBox path places children from their layout hints.
        // Deferred rows also occur below the presenter's virtualization limit.
        layoutHints().preferredWidth = measured.width;
        layoutHints().preferredHeight = measured.height;
        return measured;
    }
    protected override void onLayout()
    {
        if (_row !is null) _row.setBounds(Rect(0, 0, bounds().width, bounds().height));
    }
}

/// Retain row instances by item identity and presentation revision. The caller
/// supplies the revision key; this cache owns no conversation execution state.
public final class StableRowCache(T, Version)
{
    private enum size_t maxRetainedThreads = 4;
    private struct Entry { T row; Version presentation; ulong used; string thread; }
    private Entry[string] _entries;
    private ulong _projection;
    private string _thread;
    private string[] _retainedThreads;
    private string cacheKey(string id) const
    {
        return _thread ~ "\0" ~ id;
    }
    void begin(string thread)
    {
        if (thread != _thread)
        {
            _thread = thread;
            bool known;
            foreach (existing; _retainedThreads)
                if (existing == thread) { known = true; break; }
            if (!known)
            {
                _retainedThreads ~= thread;
                while (_retainedThreads.length > maxRetainedThreads)
                {
                    const dropped = _retainedThreads[0];
                    _retainedThreads = _retainedThreads[1 .. $];
                    string[] expired;
                    foreach (key, entry; _entries)
                        if (entry.thread == dropped) expired ~= key;
                    foreach (key; expired) _entries.remove(key);
                }
            }
        }
        ++_projection;
    }
    T find(string id, const ref Version presentation)
    {
        auto entry = cacheKey(id) in _entries;
        if (entry is null || entry.presentation != presentation) return T.init;
        entry.used = _projection;
        return entry.row;
    }
    void remember(string id, Version presentation, T row)
    {
        _entries[cacheKey(id)] = Entry(row, presentation, _projection, _thread);
    }
    void end()
    {
        string[] expired;
        foreach (key, entry; _entries)
            if (entry.thread == _thread && entry.used != _projection)
                expired ~= key;
        foreach (key; expired) _entries.remove(key);
    }
    void forget(string id) { _entries.remove(cacheKey(id)); }
}

/// Long materialized pages lay out only the viewport plus overscan. Offscreen
/// row heights remain in the index; estimates are corrected when visited.
/// Short pages retain exact eager measurement for existing paging behavior.
public final class TranscriptPresenter : VBox
{
    private struct Height { int width = -1; int pixels = 64; ulong revision; bool known; }
    private Height[Widget] _heights;
    private bool[Widget] _virtualHidden;
    private int[] _rowHeights;
    private int _totalHeight;
    private int _measuredTop = int.min;
    private Widget _insertAnchor;
    private int _insertAnchorScreenY;
    private int _insertAnchorTop;
    private bool _projecting;
    private Widget[] _projectedRows;
    // A paged transcript can contain fewer top-level row groups than the
    // threshold while still representing a full 120-message page. Let the
    // projection request virtualization explicitly for those pages.
    bool forceVirtual;
    private enum size_t virtualThreshold = transcriptVirtualThreshold;
    private enum int overscan = 700;
    // Height corrections above the viewport move the measuring window upward,
    // so a single measure can need a few settled passes. A real transcript
    // settles in one or two; the cap only bounds a pathological oscillation.
    private enum size_t maximumMeasurePasses = 4;
    bool delegate() following;
    void delegate(int) onAnchorCorrection;

    this(int spacing = 0, Insets padding = Insets(0)) { super(spacing, padding); }

    void setRowVisible(Widget row, bool visible)
    {
        _virtualHidden.remove(row);
        row.setVisible(visible);
    }

    /// Preserve a retained row's screen position while older descriptors are
    /// prepended. Total-height deltas include unrelated offscreen estimates;
    /// anchor to the row itself instead, without measuring the whole history.
    void preserveTopInsertAnchor(Widget row)
    {
        auto view = viewport();
        if (row is null || view is null) return;
        _insertAnchor = row;
        _insertAnchorTop = view.scrollY();
        _insertAnchorScreenY = row.bounds().y - _insertAnchorTop;
    }

    void beginProjection()
    {
        assert(!_projecting);
        _projecting = true;
        _projectedRows = null;
    }

    protected override void addChild(Widget child)
    {
        if (_projecting) _projectedRows ~= child;
        else super.addChild(child);
    }

    override void clearChildren()
    {
        if (_projecting) _projectedRows = null;
        else super.clearChildren();
    }

    override Widget[] children() @safe pure nothrow @nogc
    { return _projecting ? _projectedRows : super.children(); }
    override const(Widget)[] children() const @safe pure nothrow @nogc
    { return _projecting ? _projectedRows : super.children(); }

    void endProjection()
    {
        assert(_projecting);
        _projecting = false;
        const changed = reconcileChildren(_projectedRows);
        _projectedRows = null;
        // Streaming commonly projects the same retained rows. Their height
        // revisions are checked during measurement; rebuilding both indexes
        // here only allocates and hashes the unchanged history again.
        if (!changed) return;
        const virtualUi = forceVirtual || children().length >= virtualThreshold;
        Height[Widget] kept;
        bool[Widget] hidden;
        bool[Widget] projected;
        foreach (row; children())
        {
            projected[row] = true;
            if (auto height = row in _heights) kept[row] = *height;
            if (row in _virtualHidden)
            {
                // Keep presenter-hidden rows hidden only while this column
                // still virtualizes them; otherwise hand visibility back.
                if (virtualUi) hidden[row] = true;
                else row.setVisible(true);
            }
        }
        // Detached rows (`reconcileChildren`) keep their own visibility. A row
        // this presenter hid for virtualization must become visible again
        // before it is detached: retained-row caches reuse it in another
        // projection or conversation, where an invisible row not tracked in
        // `_virtualHidden` reads as intrinsically hidden and measures to zero.
        foreach (row, hiddenRow; _virtualHidden)
            if (row !in projected) row.setVisible(true);
        _heights = kept;
        _virtualHidden = hidden;
    }

    private ScrollView viewport()
    {
        for (auto node = parent(); node !is null; node = node.parent())
            if (auto view = cast(ScrollView) node) return view;
        return null;
    }

    private int viewportTop(ScrollView view)
    {
        if (view is null) return 0;
        int offset;
        for (Widget node = this; node.parent() !is null && node.parent() !is view; node = node.parent())
            offset += node.bounds().y;
        return view.scrollY() - offset;
    }

    protected override Size onMeasure(Size available)
    {
        if (!forceVirtual && children().length < virtualThreshold)
            return super.onMeasure(available);
        auto view = viewport();
        const pad = padding();
        const width = maxInt(0, available.width - pad.left - pad.right);
        const page = view !is null ? maxInt(1, view.bounds().height) : 700;
        const measuredTop = viewportTop(view);
        const follow = following !is null && following();
        // Correcting the height of a row above the viewport shifts the offset
        // the ScrollView is about to apply, which moves the measuring window up
        // and exposes the next band of rows that still carry estimates. Settle
        // that inside this measure instead of one band per layout: every late
        // band moved the scrollbar again after the reader had stopped scrolling,
        // and left "jump to latest" one step short of the end.
        int top = measuredTop;
        int totalCorrection;
        int anchorTop;
        bool anchored;
        foreach (pass; 0 .. maximumMeasurePasses)
        {
            int passTop = top;
            int estimatedBottom = pad.top + pad.bottom;
            int estimatedCursor = pad.top;
            bool passAnchored;
            foreach (row; children())
            {
                if (row is _insertAnchor)
                {
                    passTop = estimatedCursor - _insertAnchorScreenY;
                    passAnchored = true;
                }
                if (!row.visible() && row !in _virtualHidden) continue;
                auto indexed = row in _heights;
                const pixels = indexed is null ? 64 : indexed.pixels;
                estimatedBottom += pixels + (pixels > 0 ? spacing() : 0);
                estimatedCursor += pixels + (pixels > 0 ? spacing() : 0);
            }
            const lower = follow ? maxInt(0, estimatedBottom - page - overscan) :
                maxInt(0, passTop - overscan);
            const upper = follow ? int.max : passTop + page + overscan;
            _rowHeights.length = children().length;
            int cursor = pad.top;
            int correction;
            int passAnchorTop;
            foreach (i, row; children())
            {
                if (passAnchored && row is _insertAnchor)
                    passAnchorTop = cursor - _insertAnchorScreenY;
                auto old = row in _heights;
                Height height = old is null ? Height.init : *old;
                const before = height.pixels;
                const intrinsicallyVisible = row.visible() || row in _virtualHidden;
                if (!intrinsicallyVisible) height.pixels = 0;
                else if (cursor + before >= lower && cursor <= upper)
                {
                    row.setVisible(true);
                    _virtualHidden.remove(row);
                    if (!height.known || height.width != width ||
                        height.revision != row.layoutRevision())
                    {
                        height.pixels = row.measure(Size(width, int.max)).height;
                        height.width = width;
                        height.revision = row.layoutRevision();
                        height.known = true;
                    }
                    if (!follow && !passAnchored && cursor + before <= passTop)
                        correction += height.pixels - before;
                }
                _heights[row] = height;
                _rowHeights[i] = height.pixels;
                cursor += height.pixels + (height.pixels > 0 ? spacing() : 0);
            }
            _totalHeight = cursor + pad.bottom;
            anchored = passAnchored;
            if (anchored)
            {
                // Older history was inserted above a retained row the reader is
                // looking at: move the offset by exactly the shift of that row.
                anchorTop = passAnchorTop;
                totalCorrection += anchorTop - _insertAnchorTop;
                break;
            }
            // Following pins the viewport to the measured bottom, so the
            // position of the rows above it does not matter.
            if (follow) break;
            totalCorrection += correction;
            if (correction == 0) break;
            top += correction;
        }
        if (anchored)
        {
            _insertAnchorTop = anchorTop;
            _measuredTop = anchorTop;
        }
        else
            _measuredTop = top;
        if (totalCorrection != 0 && onAnchorCorrection !is null)
            onAnchorCorrection(totalCorrection);
        return Size(available.width, _totalHeight);
    }

    protected override void onLayout()
    {
        scope(exit) _insertAnchor = null;
        if (!forceVirtual && children().length < virtualThreshold)
        {
            super.onLayout();
            return;
        }
        auto view = viewport();
        const top = viewportTop(view);
        const page = view !is null ? view.bounds().height : 700;
        const pad = padding();
        // ScrollView does not invalidate a child's measure cache when its
        // offset changes. Measure the newly exposed range before laying it out.
        if (top != _measuredTop)
        {
            const before = _totalHeight;
            onMeasure(Size(bounds().width, int.max));
            if (before != _totalHeight) invalidate();
        }
        int cursor = pad.top;
        foreach (i, row; children())
        {
            const height = i < _rowHeights.length ? _rowHeights[i] : 64;
            const visible = height > 0 && cursor + height >= top - overscan && cursor <= top + page + overscan;
            if (visible)
            {
                if (row in _virtualHidden) { row.setVisible(true); _virtualHidden.remove(row); }
            }
            else if (row.visible()) { row.setVisible(false); _virtualHidden[row] = true; }
            if (!visible)
                if (auto deferred = cast(DeferredTranscriptRow) row) deferred.release();
            row.setBounds(Rect(pad.left, cursor,
                maxInt(0, bounds().width - pad.left - pad.right), height));
            cursor += height + (height > 0 ? spacing() : 0);
        }
    }
}
