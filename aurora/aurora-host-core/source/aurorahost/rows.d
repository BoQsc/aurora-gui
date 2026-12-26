module aurorahost.rows;

/// Retained cumulative row heights in logical pixels. A module only needs to
/// measure new/changed rows. Keep this independent of widgets and the DLL ABI.
struct RowLayout
{
    private int[] _ends;

    size_t length() const { return _ends.length; }
    int totalHeight() const { return _ends.length ? _ends[$ - 1] : 0; }
    int top(size_t index) const { return index ? _ends[index - 1] : 0; }
    int height(size_t index) const { return _ends[index] - top(index); }

    void append(int height)
    {
        import std.exception : enforce;
        const previous = totalHeight();
        enforce(height > 0 && height <= int.max - previous, "invalid row height");
        _ends ~= previous + height;
    }

    /// Keep a measured prefix, for example when the last row is streaming.
    void invalidateFrom(size_t index = 0)
    {
        if (index < _ends.length)
            _ends.length = index;
    }

    /// First row intersecting [scroll, ...), or length at the end.
    size_t firstVisible(int scroll) const
    {
        size_t low, high = _ends.length;
        while (low < high)
        {
            const middle = low + (high - low) / 2;
            if (_ends[middle] <= scroll)
                low = middle + 1;
            else
                high = middle;
        }
        return low;
    }
}
