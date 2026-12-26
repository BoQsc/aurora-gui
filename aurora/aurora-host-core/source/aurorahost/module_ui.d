module aurorahost.module_ui;

import aurorahost.ui_module_abi;
import aurorahost.text_preview : utf8Prefix;

/// Pixel and index comparisons for hot entry points. Keep Phobos imports
/// local to compiled helpers so editing a view skips their dependency tree.
int moduleMax(int a, int b) { return a > b ? a : b; }
int moduleMin(int a, int b) { return a < b ? a : b; }
size_t moduleMin(size_t a, size_t b) { return a < b ? a : b; }

/// Keep C string conversion on the compiled side of the module helpers.
/// In particular, ModuleControls users need no imports from std.string.
const(char)* moduleCString(string value)
{
    import std.string : toStringz;
    return toStringz(value);
}

string moduleString(const(char)* value)
{
    import std.string : fromStringz;
    return value is null ? null : fromStringz(value).idup;
}

/// Input targets use the same local rectangles as painting. Later targets
/// (e.g. a popup over a list) take precedence while hit testing.
struct ModuleHit
{
    int kind;
    int x, y, width, height;
    string data;
    int cursor = 1;

    bool contains(int px, int py) const
    {
        return px >= x && py >= y && px < x + width && py < y + height;
    }
}

/// Keep exceptions from input-triggered operations (for example a failed
/// save) in the D runtime that raised them. Report the failure via HostApi.
mixin template ModuleInputHandler(alias handle)
{
    export extern(C) int aurora_ui_module_input(int kind, int x, int y,
        int button, int wheel, int width, int height, int key, uint modifiers)
    {
        try return handle(kind, x, y, button, wheel, width, height, key, modifiers);
        catch (Exception error)
        {
            log("Input failed: " ~ error.msg);
            return 0;
        }
    }
}

/// One instance per UI DLL, including popups. No references cross the ABI.
mixin template ModuleControls()
{
    private alias Hit = ModuleHit;
    private __gshared const(HostApi)* host;
    private __gshared Hit[] hits;
    private __gshared Hit hover;

    private uint color(string name, uint fallback)
    {
        if (host !is null && host.color !is null)
        {
            const value = host.color(cast(void*) host.context, moduleCString(name));
            if (value) return value;
        }
        return fallback;
    }

    private void dispatch(string action)
    {
        if (host !is null && host.dispatch !is null && action.length)
            host.dispatch(cast(void*) host.context, moduleCString(action));
    }

    private void log(string value)
    {
        if (host !is null && host.log !is null)
            host.log(cast(void*) host.context, moduleCString(value));
    }

    private void closePopup()
    {
        if (host !is null && host.popupClose !is null)
            host.popupClose(cast(void*) host.context);
    }

    private void addHit(int kind, int x, int y, int width, int height,
        string data = "", int cursor = 1)
    {
        if (width > 0 && height > 0)
            hits ~= Hit(kind, x, y, width, height, data, cursor);
    }

    private int updateCursor(int x, int y)
    {
        Hit next;
        foreach_reverse (ref target; hits)
            if (target.contains(x, y))
            {
                next = target;
                break;
            }
        if (host !is null && host.setCursor !is null)
            host.setCursor(cast(void*) host.context, next.kind ? next.cursor : 0);
        if (hover == next) return 0;
        hover = next;
        return 1;
    }
}

void measure(CanvasApi* canvas, string value, int pixelSize, int maxWidth,
    int wrap, int role, out int width, out int height)
{
    width = 0;
    height = pixelSize + 4;
    if (canvas !is null && canvas.measureText !is null && value.length)
        canvas.measureText(canvas.context, moduleCString(value), pixelSize, maxWidth,
            wrap, role, &width, &height);
}

void text(CanvasApi* canvas, int x, int y, int width, int height,
    string value, uint argb, int size, ModuleAlignment alignment,
    int wrap = 0, int role = 0)
{
    if (canvas !is null && canvas.text !is null && value.length && width > 0 && height > 0)
        canvas.text(canvas.context, x, y, width, height, moduleCString(value),
            argb, size, cast(int) alignment, wrap, role);
}

/// Keep frequently used measurements inside one UI module. Use a short
/// bounded key and clear the cache whenever font or scale inputs change.
struct TextMetricsCache
{
    private struct Key
    {
        string value;
        int size, width, role;
    }
    private struct Size { int w, h; }
    private Size[Key] _entries;

    private size_t _bytes;

    void clear()
    {
        _entries = null;
        _bytes = 0;
    }

    /// Only the fitting case needs an exact unwrapped width. Avoid shaping
    /// a whole unbroken stream twice just to discover that it must wrap.
    bool fitsInline(CanvasApi* canvas, string value, int size, int limit,
        int role, out int w, out int h)
    {
        if (value.length > 256)
        {
            get(canvas, utf8Prefix(value, 256), size, 0, role, w, h);
            if (w > limit + size * 2) return false;
        }
        get(canvas, value, size, 0, role, w, h);
        return w <= limit;
    }

    void get(CanvasApi* canvas, string value, int size, int width, int role,
        out int w, out int h)
    {
        const key = Key(value, size, width, role);
        if (auto hit = key in _entries)
        {
            w = hit.w;
            h = hit.h;
            return;
        }
        measure(canvas, value, size, width, width > 0 ? 1 : 0, role, w, h);
        if (value.length > 64 * 1024) return;
        if (_entries.length >= 4096 || _bytes + value.length > 512 * 1024)
            clear();
        // A byte budget also permits long wrapped lines without pinning
        // their containing documents through slices.
        _bytes += value.length;
        _entries[Key(value.idup, size, width, role)] = Size(w, h);
    }
}

/// Measure against the real host font. Cut only at UTF-8 boundaries.
string fitText(CanvasApi* canvas, string value, int width, int size, bool tail = false)
{
    int w, h;
    measure(canvas, value, size, 0, 0, 0, w, h);
    if (w <= width) return value;
    size_t low, high = value.length;
    string best;
    while (low < high)
    {
        const middle = low + (high - low) / 2;
        size_t index = tail ? value.length - middle : middle;
        while (index && index < value.length && (value[index] & 0xC0) == 0x80)
            --index;
        const candidate = tail ? "…" ~ value[index .. $] : value[0 .. index] ~ "…";
        measure(canvas, candidate, size, 0, 0, 0, w, h);
        if (w <= width)
        {
            best = candidate;
            low = middle + 1;
        }
        else high = middle;
    }
    return best;
}

/// Bound selection and viewport together, including after filtering a list.
struct ListCursor
{
    int current;
    int first;

    void reveal(int count, int page)
    {
        import std.algorithm.comparison : clamp, max, min;
        page = max(1, page);
        current = clamp(current, 0, max(0, count - 1));
        first = clamp(first, max(0, current - page + 1),
            min(current, max(0, count - page)));
    }

    bool navigate(int key, int count, int page)
    {
        switch (key)
        {
            case ModuleKey.home: current = 0; break;
            case ModuleKey.end: current = count - 1; break;
            case ModuleKey.up: --current; break;
            case ModuleKey.down: ++current; break;
            case ModuleKey.pageUp: current -= page; break;
            case ModuleKey.pageDown: current += page; break;
            default: return false;
        }
        reveal(count, page);
        return true;
    }
}

/// Small single-line editors for ABI v3 popups. The host's scene text
/// controls remain the full document editor.
struct ModuleLineEdit
{
    private size_t _cursor = size_t.max;
    private bool _all;

    void reset() { this = ModuleLineEdit.init; }

    bool selected() const { return _all; }

    string display(string value, bool secret = false) const
    {
        size_t at = utf8Prefix(value, _cursor).length;
        if (secret)
        {
            import std.array : replicate;
            import std.utf : count;
            at = count(value[0 .. at]);
            value = replicate("*", count(value));
        }
        if (_all) return value;
        return value[0 .. at] ~ "|" ~ value[at .. $];
    }

    bool input(ref string value, int key, uint modifiers)
    {
        import std.utf : stride;
        if (modifiers & ModuleModifier.alt) return false;
        size_t at = utf8Prefix(value, _cursor).length;
        string insert;
        if (modifiers & ModuleModifier.control)
        {
            if (key == 26) // Ctrl+A
            {
                _all = true;
                return true;
            }
            if (key != 47) return false; // Ctrl+V
            insert = clipboardLine();
            if (!insert.length) return true;
        }
        else if (key == ModuleKey.left || key == ModuleKey.right ||
            key == ModuleKey.home || key == ModuleKey.end)
        {
            if (key == ModuleKey.home || (_all && key == ModuleKey.left)) at = 0;
            else if (key == ModuleKey.end || _all) at = value.length;
            else if (key == ModuleKey.left && at) at = utf8Prefix(value, at - 1).length;
            else if (key == ModuleKey.right && at < value.length) at += stride(value, at);
            _cursor = at;
            _all = false;
            return true;
        }
        else if (key != ModuleKey.backspace && key != 15)
        {
            const ch = keyChar(key, modifiers);
            if (!ch) return false;
            insert = [ch].idup;
        }
        size_t start = _all ? 0 : at, end = _all ? value.length : at;
        if (!_all && key == ModuleKey.backspace && start) start = utf8Prefix(value, start - 1).length;
        if (!_all && key == 15 && end < value.length) end += stride(value, end);
        value = value[0 .. start] ~ insert ~ value[end .. $];
        _cursor = start + insert.length;
        _all = false;
        return true;
    }
}

private string clipboardLine()
{
    version (Windows)
    {
        import core.sys.windows.windows : CF_UNICODETEXT, GetClipboardData,
            OpenClipboard, CloseClipboard, GlobalLock, GlobalUnlock, GlobalSize;
        import std.utf : toUTF8;
        if (!OpenClipboard(null)) return null;
        scope (exit) CloseClipboard();
        auto handle = GetClipboardData(CF_UNICODETEXT);
        if (handle is null) return null;
        auto ptr = cast(const(wchar)*) GlobalLock(handle);
        if (ptr is null) return null;
        scope (exit) GlobalUnlock(handle);
        import std.algorithm.comparison : min;
        const limit = min(32_768, GlobalSize(handle) / wchar.sizeof);
        size_t n;
        while (n < limit && ptr[n] && ptr[n] != '\n' && ptr[n] != '\r') ++n;
        if (n < limit)
            try return toUTF8(ptr[0 .. n]);
            catch (Exception) {}
    }
    return null;
}

private char keyChar(int key, uint modifiers)
{
    const shift = (modifiers & ModuleModifier.shift) != 0;
    if (key >= 26 && key <= 51)
    {
        char value = cast(char) ('a' + key - 26);
        return shift ? cast(char) (value - 'a' + 'A') : value;
    }
    if (key >= 16 && key <= 25)
        return shift ? ")!@#$%^&*("[key - 16] : cast(char) ('0' + key - 16);
    switch (key)
    {
        case ModuleKey.space: return ' ';
        case 64: return shift ? '_' : '-';
        case 65: return shift ? '+' : '=';
        case 66: return shift ? '{' : '[';
        case 67: return shift ? '}' : ']';
        case 68: return shift ? '|' : '\\';
        case 69: return shift ? ':' : ';';
        case 70: return shift ? '"' : '\'';
        case 71: return shift ? '~' : '`';
        case 72: return shift ? '<' : ',';
        case 73: return shift ? '>' : '.';
        case 74: return shift ? '?' : '/';
        default: return 0;
    }
}

