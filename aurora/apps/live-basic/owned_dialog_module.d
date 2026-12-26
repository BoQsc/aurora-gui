module owned_dialog_module;

/**
 * Hot-swappable owned top-level file dialog for Live Notepad.
 *
 * This module deliberately uses the stable module ABI plus Win32/GDI only.
 * It does not link a second Aurora runtime into the host process; all UI
 * work happens on the host UI thread, with the top-level dialog window owned
 * by the host window and free to move outside the owner's bounds.
 */

import aurorahost.ui_module_abi;

import aurorahost.module_runtime : initializeModuleRuntime, retireModuleRuntime;
import core.sys.windows.windows;
import core.sys.windows.wingdi;

import std.algorithm : sort;
import std.conv : to;
import std.file : exists, readText, remove;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON, toJSON;
import std.path : buildPath;
import std.process : environment;
import std.string : fromStringz, toStringz;
import std.utf : toUTF16, toUTF16z, toUTF8;

version (OwnedDialogV2)
    enum long ModuleRevision = 2;
else
    enum long ModuleRevision = 1;

private enum COLORREF C_BG = 0x0017100b;
private enum COLORREF C_PANEL = 0x00231811;
private enum COLORREF C_ELEVATED = 0x00312117;
private enum COLORREF C_FIELD = 0x001c130c;
private enum COLORREF C_BUTTON = 0x0037261b;
private enum COLORREF C_BUTTON_HOVER = 0x00473224;
private enum COLORREF C_TEXT = 0x00f5ede6;
private enum COLORREF C_MUTED = 0x00b09a8a;
private enum COLORREF C_BORDER = 0x00463224;
private enum COLORREF C_FOCUS = 0x00c99677;
private enum COLORREF C_ACCENT = 0x00f7a27a;
private enum COLORREF C_ACCENT_TEXT = 0x0017100b;
private enum COLORREF C_SELECTION = 0x0068442a;
private enum COLORREF C_DANGER = 0x00756ce0;

private struct Entry
{
    WCHAR[] name;
    bool directory;
    ulong size;
}

private __gshared HostApi _host;
private __gshared bool _runtimeReady;
private __gshared WCHAR[] _className;
private __gshared bool _classReady;
private __gshared HWND _hwnd;
private __gshared HWND _owner;
private __gshared bool _open;
private __gshared string _mode = "open";
private __gshared string _title = "Open File";
private __gshared string _acceptLabel = "Open";
private __gshared string _requestJson = "";
private __gshared string _status = "";
private __gshared WCHAR[] _curDir;
private __gshared WCHAR[] _pathText;
private __gshared WCHAR[] _nameText;
private __gshared WCHAR[] _selectedPath;
private __gshared WCHAR[] _overwritePath;
private __gshared Entry[] _entries;
private __gshared int _selected = -1;
private __gshared int _scroll = 0;
private __gshared int _focusField = 0; // 0 files, 1 path, 2 name
private __gshared string _focusTarget = "files";
private __gshared bool _overwritePending;
private __gshared bool _resultReady;
private __gshared bool _lastAccepted;
private __gshared string _resultPath = "";
private __gshared string _lastError = "";
private __gshared long _resultSerial;
private __gshared long _dispatchedSerial;
private __gshared int _dpi = 96;
private __gshared int _clientW = 760;
private __gshared int _clientH = 540;
private __gshared HFONT _fontNormal;
private __gshared HFONT _fontSmall;
private __gshared HFONT _fontTitle;
private __gshared long _lastClickTime;
private __gshared int _lastClickIndex = -1;
private __gshared bool _shuttingDown;
private __gshared int _classNonce;
private __gshared string _commandFileUtf8;
private __gshared WCHAR[] _commandFileW;

private void moduleLog(string text)
{
    if (_host.log !is null && _host.context !is null)
    {
        try
            _host.log(cast(void*) _host.context, toStringz(text));
        catch (Throwable)
        {
        }
    }
}

private long fieldInt(JSONValue value, string key, long fallback)
{
    if (value.type != JSONType.object) return fallback;
    auto found = key in value.object;
    if (found is null) return fallback;
    if ((*found).type == JSONType.integer) return (*found).integer;
    if ((*found).type == JSONType.uinteger) return cast(long) (*found).uinteger;
    return fallback;
}

private string fieldString(JSONValue value, string key, string fallback = "")
{
    if (value.type != JSONType.object) return fallback;
    auto found = key in value.object;
    if (found is null || (*found).type != JSONType.string) return fallback;
    return (*found).str;
}

private bool fieldBool(JSONValue value, string key, bool fallback = false)
{
    if (value.type != JSONType.object) return fallback;
    auto found = key in value.object;
    if (found is null) return fallback;
    if ((*found).type == JSONType.true_) return true;
    if ((*found).type == JSONType.false_) return false;
    return fallback;
}

private string tempFile(string suffix)
{
    auto temp = environment.get("TEMP", environment.get("TMP", "."));
    return buildPath(temp, "aurora-owned-dialog-" ~
        to!string(GetCurrentProcessId()) ~ suffix);
}

private string requestPath() { return tempFile(".request.json"); }
private string commandPath() { return tempFile(".command.json"); }

private WCHAR[] zW(const WCHAR[] value)
{
    auto result = new WCHAR[value.length + 1];
    if (value.length > 0)
        result[0 .. value.length] = value[];
    result[value.length] = 0;
    return result;
}

private WCHAR[] wFromUtf8(string value)
{
    if (value.length == 0) return null;
    return toUTF16(value).dup;
}

private string utf8FromW(const WCHAR[] value)
{
    if (value.length == 0) return "";
    return toUTF8(value);
}

private bool hasPrefix(string text, string prefix)
{
    if (text.length < prefix.length) return false;
    return text[0 .. prefix.length] == prefix;
}

private int wlen(const WCHAR* text)
{
    if (text is null) return 0;
    int length = 0;
    while (text[length] != 0) ++length;
    return length;
}

private WCHAR[] wFromC(const WCHAR* text)
{
    const length = wlen(text);
    if (length <= 0) return null;
    auto result = new WCHAR[length];
    result[] = text[0 .. length];
    return result;
}

private WCHAR[] wTrim(const WCHAR[] value)
{
    int start = 0;
    int end = cast(int) value.length;
    while (start < end && (value[start] == ' ' || value[start] == '\t' ||
            value[start] == '\r' || value[start] == '\n'))
        ++start;
    while (end > start && (value[end - 1] == ' ' || value[end - 1] == '\t' ||
            value[end - 1] == '\r' || value[end - 1] == '\n'))
        --end;
    return start >= end ? null : value[start .. end].dup;
}

private bool wEqual(const WCHAR[] a, const WCHAR[] b)
{
    if (a.length != b.length) return false;
    foreach (i; 0 .. a.length)
        if (a[i] != b[i]) return false;
    return true;
}

private WCHAR[] wJoin(const WCHAR[] a, const WCHAR[] b)
{
    auto result = new WCHAR[a.length + b.length];
    result[0 .. a.length] = a[];
    result[a.length .. $] = b[];
    return result;
}

private WCHAR[] wAppend(const WCHAR[] a, const WCHAR[] b)
{
    return wJoin(a, b);
}

private int S(int logical)
{
    return cast(int) (logical * _dpi / 96.0 + 0.5);
}

private COLORREF rgbHex(uint value)
{
    return cast(COLORREF) (((value & 0xff) << 16) |
        ((value >> 8) & 0xff00) | ((value >> 16) & 0xff));
}

private bool isAbsolutePath(const WCHAR[] path)
{
    if (path.length >= 3 && path[1] == ':' &&
            (path[2] == '\\' || path[2] == '/'))
        return true;
    if (path.length >= 2 && path[0] == '\\' && path[1] == '\\')
        return true;
    if (path.length >= 1 && path[0] == '\\')
        return true;
    return false;
}

private WCHAR[] getCwdW()
{
    auto buffer = new WCHAR[32768];
    const count = GetCurrentDirectoryW(cast(DWORD) buffer.length, buffer.ptr);
    if (count == 0 || count >= buffer.length) return wFromUtf8(".");
    return buffer[0 .. count].dup;
}

private WCHAR[] resolvePath(const WCHAR[] candidate)
{
    if (candidate.length == 0) return _curDir.dup;
    WCHAR[] raw;
    if (isAbsolutePath(candidate))
        raw = candidate.dup;
    else
    {
        auto base = _curDir.length > 0 ? _curDir : getCwdW();
        raw = wJoin(base, wFromUtf8("\\"));
        raw = wJoin(raw, candidate);
    }
    auto input = zW(raw);
    auto output = new WCHAR[32768];
    const count = GetFullPathNameW(input.ptr, cast(DWORD) output.length,
        output.ptr, null);
    if (count == 0 || count >= output.length) return raw;
    return output[0 .. count].dup;
}

private WCHAR[] parentDir(const WCHAR[] value)
{
    auto path = value.dup;
    while (path.length > 1 && (path[$ - 1] == '\\' || path[$ - 1] == '/'))
        path = path[0 .. $ - 1];
    if (path.length == 3 && path[1] == ':' && (path[2] == '\\' || path[2] == '/'))
        return path;
    if (path.length <= 1) return path;
    int cut = cast(int) path.length - 1;
    while (cut >= 0 && path[cut] != '\\' && path[cut] != '/')
        --cut;
    if (cut < 0) return path;
    if (cut == 2 && path[1] == ':' && (path[2] == '\\' || path[2] == '/'))
        return path[0 .. 3].dup;
    if (cut == 0) return path[0 .. 1].dup;
    return path[0 .. cut].dup;
}

private WCHAR[] baseNameW(const WCHAR[] value)
{
    auto path = value.dup;
    while (path.length > 1 && (path[$ - 1] == '\\' || path[$ - 1] == '/'))
        path = path[0 .. $ - 1];
    int start = cast(int) path.length - 1;
    while (start >= 0 && path[start] != '\\' && path[start] != '/')
        --start;
    ++start;
    if (start < 0) start = 0;
    if (start >= path.length) return null;
    return path[start .. $].dup;
}

private bool dirExists(const WCHAR[] path)
{
    if (path.length == 0) return false;
    auto input = zW(path);
    const attrs = GetFileAttributesW(input.ptr);
    return attrs != INVALID_FILE_ATTRIBUTES &&
        (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0;
}

private bool fileExists(const WCHAR[] path)
{
    if (path.length == 0) return false;
    auto input = zW(path);
    const attrs = GetFileAttributesW(input.ptr);
    return attrs != INVALID_FILE_ATTRIBUTES &&
        (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

private bool entryLess(const ref Entry a, const ref Entry b)
{
    if (a.directory != b.directory) return a.directory;
    auto az = zW(a.name);
    auto bz = zW(b.name);
    return lstrcmpiW(az.ptr, bz.ptr) < 0;
}

private string humanSize(ulong size)
{
    if (size < 1024) return format("%d B", size);
    if (size < 1024 * 1024) return format("%.1f KB", size / 1024.0);
    if (size < 1024UL * 1024 * 1024) return format("%.1f MB", size / (1024.0 * 1024.0));
    return format("%.1f GB", size / (1024.0 * 1024.0 * 1024.0));
}

private void setStatus(string value)
{
    _status = value;
}

private void invalidateDialog()
{
    if (_hwnd !is null)
        InvalidateRect(_hwnd, null, FALSE);
}

private void clearOverwrite()
{
    if (!_overwritePending) return;
    _overwritePending = false;
    _overwritePath = null;
}

private void navigate(const WCHAR[] candidate)
{
    clearOverwrite();
    _selected = -1;
    _scroll = 0;
    _selectedPath = null;
    auto path = resolvePath(candidate);
    moduleLog("owned-dialog navigate: " ~ utf8FromW(baseNameW(path)));
    if (!dirExists(path))
    {
        setStatus("Folder not found: " ~ utf8FromW(baseNameW(path)));
        invalidateDialog();
        return;
    }

    auto pattern = path.dup;
    if (pattern.length == 0 || pattern[$ - 1] != '\\')
        pattern = wJoin(pattern, wFromUtf8("\\"));
    pattern = wJoin(pattern, wFromUtf8("*"));

    Entry[] entries;
    WIN32_FIND_DATAW data;
    auto patternZ = zW(pattern);
    auto find = FindFirstFileW(patternZ.ptr, &data);
    if (find != INVALID_HANDLE_VALUE)
    {
        do
        {
            auto name = wFromC(data.cFileName.ptr);
            if (name.length == 0 || (name.length == 1 && name[0] == '.') ||
                    (name.length == 2 && name[0] == '.' && name[1] == '.'))
                continue;
            Entry entry;
            entry.name = name;
            entry.directory = (data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
            entry.size = (cast(ulong) data.nFileSizeHigh << 32) | data.nFileSizeLow;
            entries ~= entry;
        }
        while (FindNextFileW(find, &data));
        FindClose(find);
    }
    sort!entryLess(entries);
    moduleLog("owned-dialog navigate done");
    _entries = entries;
    _curDir = path;
    _pathText = path.dup;
    if (_mode == "open")
        _nameText = null;
    if (_entries.length == 0)
        setStatus("0 items");
    else
        setStatus(format("%d items", _entries.length));
    invalidateDialog();
}

private void selectEntry(int index)
{
    if (index < 0 || index >= cast(int) _entries.length)
    {
        _selected = -1;
        _selectedPath = null;
        return;
    }
    _selected = index;
    auto entry = _entries[cast(size_t) index];
    _selectedPath = entry.name.dup;
    if (entry.directory)
    {
        setStatus("Folder: " ~ utf8FromW(entry.name));
    }
    else
    {
        _nameText = entry.name.dup;
        clearOverwrite();
        auto display = entry.name;
        if (display.length > 0)
        {
            setStatus(humanSize(entry.size) ~ " - " ~ utf8FromW(display));
            _lastClickIndex = _lastClickIndex;
        }
    }
    invalidateDialog();
}

private void finishResult(bool accepted, WCHAR[] path)
{
    moduleLog(accepted ? "owned-dialog finish accepted" : "owned-dialog finish canceled");
    _resultReady = true;
    _lastAccepted = accepted;
    _resultPath = accepted ? utf8FromW(path) : "";
    _lastError = "";
    ++_resultSerial;
    _open = false;
    if (_hwnd !is null)
    {
        auto closing = _hwnd;
        _hwnd = null;
        DestroyWindow(closing);
    }
}

private void acceptDialog()
{
    if (!_open) return;
    WCHAR[] candidate;
    if (_nameText.length > 0)
        candidate = wTrim(_nameText);
    else if (_selected >= 0 && _selected < cast(int) _entries.length &&
            !_entries[cast(size_t) _selected].directory)
        candidate = _entries[cast(size_t) _selected].name.dup;

    if (candidate.length == 0)
    {
        setStatus("Choose a file.");
        invalidateDialog();
        return;
    }
    auto path = resolvePath(candidate);
    if (dirExists(path))
    {
        navigate(path);
        return;
    }
    if (_mode == "open")
    {
        if (!fileExists(path))
        {
            setStatus("File does not exist: " ~ utf8FromW(baseNameW(path)));
            invalidateDialog();
            return;
        }
        finishResult(true, path);
        return;
    }
    auto parent = parentDir(path);
    if (!dirExists(parent))
    {
        setStatus("Folder does not exist: " ~ utf8FromW(baseNameW(parent)));
        invalidateDialog();
        return;
    }
    if (fileExists(path) && (!_overwritePending || !wEqual(_overwritePath, path)))
    {
        _overwritePending = true;
        _overwritePath = path.dup;
        setStatus("File exists: " ~ utf8FromW(baseNameW(path)) ~
            " — press Overwrite to replace");
        invalidateDialog();
        return;
    }
    finishResult(true, path);
}

private void cancelDialog()
{
    moduleLog("owned-dialog cancelDialog");
    if (!_open) return;
    finishResult(false, null);
}

private void submitPath()
{
    auto written = wTrim(_pathText);
    if (written.length == 0)
    {
        setStatus("Enter a path");
        invalidateDialog();
        return;
    }
    auto path = resolvePath(written);
    if (dirExists(path))
    {
        navigate(path);
        return;
    }
    if (fileExists(path))
    {
        if (_mode == "open")
        {
            finishResult(true, path);
        }
        else
        {
            auto parent = parentDir(path);
            if (dirExists(parent))
            {
                navigate(parent);
                _nameText = baseNameW(path);
                clearOverwrite();
                invalidateDialog();
            }
            else
            {
                setStatus("Folder not found: " ~ utf8FromW(baseNameW(parent)));
                invalidateDialog();
            }
        }
        return;
    }
    setStatus("Path not found: " ~ utf8FromW(baseNameW(path)));
    invalidateDialog();
}

private WCHAR[] homeDirectory()
{
    auto home = environment.get("USERPROFILE", environment.get("HOME", ""));
    return wFromUtf8(home);
}

private WCHAR[] placePath(int index)
{
    auto home = homeDirectory();
    final switch (index)
    {
        case 0: return wJoin(wJoin(home, wFromUtf8("\\")), wFromUtf8("Desktop"));
        case 1: return wJoin(wJoin(home, wFromUtf8("\\")), wFromUtf8("Documents"));
        case 2: return wJoin(wJoin(home, wFromUtf8("\\")), wFromUtf8("Downloads"));
        case 3: return wFromUtf8("C:\\");
    }
}

private string placeLabel(int index)
{
    final switch (index)
    {
        case 0: return "Desktop";
        case 1: return "Documents";
        case 2: return "Downloads";
        case 3: return "This PC";
    }
}

private struct Layout
{
    RECT closeBox;
    RECT upBox;
    RECT homeBox;
    RECT refreshBox;
    RECT pathBox;
    RECT nameBox;
    RECT cancelBox;
    RECT acceptBox;
    RECT sidebarBox;
    RECT filesBox;
    RECT statusBox;
    RECT titleBox;
    int rowHeight;
    int placesHeight;
}

private RECT makeRect(int x, int y, int width, int height)
{
    return RECT(x, y, x + width, y + height);
}

private Layout makeLayout(int width, int height)
{
    Layout layout;
    const pad = S(12);
    const gap = S(8);
    const closeW = S(30);
    const bodyTop = S(88);
    const footerH = S(38);
    const statusH = S(24);
    const footerY = height - S(60) - footerH;
    const statusY = footerY - S(6) - statusH;
    const contentH = statusY - S(6) - bodyTop;

    layout.titleBox = makeRect(pad, 0, width - pad * 2 - closeW - gap, S(40));
    layout.closeBox = makeRect(width - pad - closeW, S(6), closeW, S(28));
    layout.upBox = makeRect(pad, S(44), S(54), S(34));
    layout.homeBox = makeRect(pad + S(60), S(44), S(64), S(34));
    layout.refreshBox = makeRect(pad + S(130), S(44), S(80), S(34));
    layout.pathBox = makeRect(pad + S(216), S(44), width - pad * 2 - S(216), S(34));
    layout.sidebarBox = makeRect(pad, bodyTop, S(144), contentH);
    layout.filesBox = makeRect(pad + S(144) + S(10), bodyTop,
        width - pad * 2 - S(144) - S(10), contentH);
    layout.statusBox = makeRect(pad, statusY, width - pad * 2, statusH);
    layout.nameBox = makeRect(pad + S(42), footerY,
        width - pad * 2 - S(42) - S(78) - S(96) - S(16), footerH);
    layout.cancelBox = makeRect(width - pad - S(96) - S(8) - S(78),
        footerY, S(78), footerH);
    layout.acceptBox = makeRect(width - pad - S(96), footerY, S(96), footerH);
    layout.rowHeight = S(29);
    layout.placesHeight = S(30);
    return layout;
}

private bool inRect(RECT rect, int x, int y)
{
    return x >= rect.left && x < rect.right && y >= rect.top && y < rect.bottom;
}

private void fillColor(HDC dc, RECT rect, COLORREF color)
{
    auto brush = CreateSolidBrush(color);
    FillRect(dc, &rect, brush);
    DeleteObject(brush);
}

private void roundedPanel(HDC dc, RECT rect, int radius, COLORREF fill,
    COLORREF border, int borderWidth = 1)
{
    auto brush = CreateSolidBrush(fill);
    auto pen = CreatePen(PS_SOLID, borderWidth, border);
    auto oldBrush = SelectObject(dc, brush);
    auto oldPen = SelectObject(dc, pen);
    RoundRect(dc, rect.left, rect.top, rect.right, rect.bottom,
        radius * 2, radius * 2);
    SelectObject(dc, oldBrush);
    SelectObject(dc, oldPen);
    DeleteObject(brush);
    DeleteObject(pen);
}

private void paintText(HDC dc, WCHAR[] text, RECT rect, COLORREF color,
    HFONT font, uint flags)
{
    if (text.length == 0 || font is null) return;
    auto oldFont = SelectObject(dc, font);
    SetBkMode(dc, TRANSPARENT);
    SetTextColor(dc, color);
    auto ztext = zW(text);
    auto area = rect;
    DrawTextW(dc, ztext.ptr, cast(int) text.length, &area,
        flags | DT_SINGLELINE | DT_VCENTER);
    SelectObject(dc, oldFont);
}

private void paintDialog(HDC dc)
{
    RECT client;
    GetClientRect(_hwnd, &client);
    const width = client.right;
    const height = client.bottom;
    auto layout = makeLayout(width, height);

    fillColor(dc, client, C_BG);
    paintText(dc, wFromUtf8(_title), layout.titleBox, C_TEXT, _fontTitle,
        DT_LEFT | DT_END_ELLIPSIS);
    roundedPanel(dc, layout.closeBox, S(7), C_BUTTON, C_BORDER);
    paintText(dc, wFromUtf8("x"), layout.closeBox, C_TEXT, _fontNormal,
        DT_CENTER);

    roundedPanel(dc, layout.upBox, S(7), C_BUTTON, C_BORDER);
    paintText(dc, wFromUtf8("Up"), layout.upBox, C_TEXT, _fontSmall, DT_CENTER);
    roundedPanel(dc, layout.homeBox, S(7), C_BUTTON, C_BORDER);
    paintText(dc, wFromUtf8("Home"), layout.homeBox, C_TEXT, _fontSmall, DT_CENTER);
    roundedPanel(dc, layout.refreshBox, S(7), C_BUTTON, C_BORDER);
    paintText(dc, wFromUtf8("Refresh"), layout.refreshBox, C_TEXT, _fontSmall,
        DT_CENTER);

    roundedPanel(dc, layout.pathBox, S(7), C_FIELD,
        _focusField == 1 ? C_FOCUS : C_BORDER);
    auto pathDisplay = _pathText.length > 0 ? _pathText : _curDir;
    paintText(dc, pathDisplay, RECT(layout.pathBox.left + S(10),
        layout.pathBox.top, layout.pathBox.right - S(10), layout.pathBox.bottom),
        C_TEXT, _fontSmall, DT_RIGHT | DT_END_ELLIPSIS);

    roundedPanel(dc, layout.sidebarBox, S(10), C_PANEL, C_BORDER);
    foreach (index; 0 .. 4)
    {
        RECT row = makeRect(layout.sidebarBox.left + S(8),
            layout.sidebarBox.top + S(8) + index * layout.placesHeight,
            layout.sidebarBox.right - layout.sidebarBox.left - S(16),
            layout.placesHeight - S(2));
        paintText(dc, wFromUtf8(placeLabel(index)),
            RECT(row.left + S(6), row.top, row.right, row.bottom),
            C_TEXT, _fontSmall, DT_LEFT);
    }

    roundedPanel(dc, layout.filesBox, S(10), C_PANEL, C_BORDER);
    const rows = layout.rowHeight > 0 ?
        (layout.filesBox.bottom - layout.filesBox.top - S(8)) / layout.rowHeight : 1;
    const visibleRows = rows > 0 ? rows : 1;
    if (_scroll > cast(int) _entries.length - visibleRows)
        _scroll = cast(int) _entries.length - visibleRows;
    if (_scroll < 0) _scroll = 0;
    if (_entries.length == 0)
    {
        paintText(dc, wFromUtf8("No files in this folder"),
            layout.filesBox, C_MUTED, _fontSmall, DT_CENTER);
    }
    else
    {
        foreach (row; 0 .. visibleRows)
        {
            const index = _scroll + row;
            if (index >= cast(int) _entries.length) break;
            auto entry = _entries[cast(size_t) index];
            RECT rowRect = makeRect(layout.filesBox.left + S(6),
                layout.filesBox.top + S(4) + row * layout.rowHeight,
                layout.filesBox.right - layout.filesBox.left - S(12),
                layout.rowHeight - S(2));
            if (index == _selected)
                roundedPanel(dc, rowRect, S(6), C_SELECTION, C_SELECTION);
            auto display = entry.name.dup;
            if (entry.directory)
                display = wJoin(display, wFromUtf8("\\"));
            paintText(dc, display,
                RECT(rowRect.left + S(8), rowRect.top,
                    rowRect.right - (entry.directory ? S(8) : S(90)), rowRect.bottom),
                entry.directory ? C_ACCENT : C_TEXT, _fontSmall,
                DT_LEFT | DT_END_ELLIPSIS);
            if (!entry.directory)
                paintText(dc, wFromUtf8(humanSize(entry.size)),
                    RECT(rowRect.right - S(84), rowRect.top, rowRect.right - S(6),
                        rowRect.bottom), C_MUTED, _fontSmall, DT_RIGHT);
        }
        if (_entries.length > visibleRows)
        {
            const trackHeight = layout.filesBox.bottom - layout.filesBox.top - S(14);
            const thumbHeight = trackHeight > 0 ? (visibleRows * trackHeight /
                cast(int) _entries.length) : 1;
            const thumbY = layout.filesBox.top + S(7) +
                (_scroll * (trackHeight - thumbHeight) /
                    (cast(int) _entries.length - visibleRows));
            roundedPanel(dc, makeRect(layout.filesBox.right - S(8), thumbY,
                S(4), thumbHeight > 4 ? thumbHeight : 4), S(2), C_ELEVATED, C_ELEVATED);
        }
    }

    paintText(dc, wFromUtf8(_status), layout.statusBox,
        hasPrefix(_status, "File does not exist") ||
        hasPrefix(_status, "Folder does not exist") ||
        hasPrefix(_status, "Folder not found") ||
        hasPrefix(_status, "Path not found") ? C_DANGER : C_MUTED,
        _fontSmall, DT_LEFT | DT_END_ELLIPSIS);

    paintText(dc, wFromUtf8("File"),
        RECT(layout.nameBox.left - S(40), layout.nameBox.top, layout.nameBox.left,
            layout.nameBox.bottom), C_MUTED, _fontSmall, DT_LEFT);
    roundedPanel(dc, layout.nameBox, S(7), C_FIELD,
        _focusField == 2 ? C_FOCUS : C_BORDER);
    paintText(dc, _nameText, RECT(layout.nameBox.left + S(10),
        layout.nameBox.top, layout.nameBox.right - S(10), layout.nameBox.bottom),
        C_TEXT, _fontSmall, DT_LEFT | DT_END_ELLIPSIS);
    roundedPanel(dc, layout.cancelBox, S(7), C_BUTTON, C_BORDER);
    paintText(dc, wFromUtf8("Cancel"), layout.cancelBox, C_TEXT, _fontSmall,
        DT_CENTER);
    roundedPanel(dc, layout.acceptBox, S(7), C_ACCENT, C_ACCENT, S(1));
    auto acceptText = _overwritePending ? "Overwrite" : _acceptLabel;
    paintText(dc, wFromUtf8(acceptText), layout.acceptBox, C_ACCENT_TEXT,
        _fontNormal, DT_CENTER);
}

private void createFonts()
{
    auto face = zW(wFromUtf8("Segoe UI"));
    _fontNormal = CreateFontW(-S(15), 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 5,
        cast(DWORD) 0, face.ptr);
    _fontSmall = CreateFontW(-S(13), 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 5,
        cast(DWORD) 0, face.ptr);
    _fontTitle = CreateFontW(-S(17), 0, 0, 0, 600, 0, 0, 0, 1, 0, 0, 5,
        cast(DWORD) 0, face.ptr);
}

private void destroyFonts()
{
    if (_fontNormal !is null) { DeleteObject(_fontNormal); _fontNormal = null; }
    if (_fontSmall !is null) { DeleteObject(_fontSmall); _fontSmall = null; }
    if (_fontTitle !is null) { DeleteObject(_fontTitle); _fontTitle = null; }
}

private extern(Windows) LRESULT dialogProc(HWND hwnd, UINT message,
    WPARAM wParam, LPARAM lParam) nothrow
{
    try
    {
        switch (message)
        {
            case WM_ERASEBKGND:
                return 1;
            case WM_NCCALCSIZE:
                return 0;
            case WM_PAINT:
            {
                PAINTSTRUCT paint;
                auto dc = BeginPaint(hwnd, &paint);
                RECT client;
                GetClientRect(hwnd, &client);
                _clientW = client.right;
                _clientH = client.bottom;
                auto mem = CreateCompatibleDC(dc);
                auto bitmap = CreateCompatibleBitmap(dc, _clientW, _clientH);
                auto old = SelectObject(mem, bitmap);
                paintDialog(mem);
                BitBlt(dc, 0, 0, _clientW, _clientH, mem, 0, 0, 0x00CC0020);
                SelectObject(mem, old);
                DeleteObject(bitmap);
                DeleteDC(mem);
                EndPaint(hwnd, &paint);
                return 0;
            }
            case WM_SIZE:
                _clientW = cast(int) (lParam & 0xFFFF);
                _clientH = cast(int) ((lParam >> 16) & 0xFFFF);
                InvalidateRect(hwnd, null, FALSE);
                return 0;
            case WM_GETMINMAXINFO:
            {
                auto info = cast(MINMAXINFO*) lParam;
                if (info !is null)
                {
                    info.ptMinTrackSize.x = S(520);
                    info.ptMinTrackSize.y = S(380);
                }
                return 0;
            }
            case WM_NCHITTEST:
            {
                POINT point;
                point.x = cast(short) (lParam & 0xFFFF);
                point.y = cast(short) ((lParam >> 16) & 0xFFFF);
                ScreenToClient(hwnd, &point);
                RECT client;
                GetClientRect(hwnd, &client);
                const border = S(6);
                const left = point.x < border;
                const right = point.x >= client.right - border;
                const top = point.y < border;
                const bottom = point.y >= client.bottom - border;
                if (top && left) return HTTOPLEFT;
                if (top && right) return HTTOPRIGHT;
                if (bottom && left) return HTBOTTOMLEFT;
                if (bottom && right) return HTBOTTOMRIGHT;
                if (left) return HTLEFT;
                if (right) return HTRIGHT;
                if (top) return HTTOP;
                if (bottom) return HTBOTTOM;
                if (point.y < S(38))
                    return HTCAPTION;
                return HTCLIENT;
            }
            case WM_LBUTTONDOWN:
            {
                SetFocus(hwnd);
                const x = cast(int) (lParam & 0xFFFF);
                const y = cast(int) ((lParam >> 16) & 0xFFFF);
                auto layout = makeLayout(_clientW, _clientH);
                if (inRect(layout.closeBox, x, y))
                {
                    cancelDialog();
                    return 0;
                }
                if (inRect(layout.upBox, x, y))
                {
                    auto parent = parentDir(_curDir);
                    if (parent.length > 0 && !wEqual(parent, _curDir))
                        navigate(parent);
                    return 0;
                }
                if (inRect(layout.homeBox, x, y))
                {
                    navigate(homeDirectory());
                    return 0;
                }
                if (inRect(layout.refreshBox, x, y))
                {
                    navigate(_curDir);
                    return 0;
                }
                if (inRect(layout.pathBox, x, y))
                {
                    _focusField = 1;
                    _focusTarget = "path";
                    invalidateDialog();
                    return 0;
                }
                if (inRect(layout.nameBox, x, y))
                {
                    _focusField = 2;
                    _focusTarget = "name";
                    invalidateDialog();
                    return 0;
                }
                if (inRect(layout.cancelBox, x, y))
                {
                    cancelDialog();
                    return 0;
                }
                if (inRect(layout.acceptBox, x, y))
                {
                    acceptDialog();
                    return 0;
                }
                if (inRect(layout.sidebarBox, x, y))
                {
                    const row = (y - layout.sidebarBox.top - S(8)) / layout.placesHeight;
                    if (row >= 0 && row < 4)
                    {
                        auto place = placePath(row);
                        if (dirExists(place))
                            navigate(place);
                        else
                        {
                            setStatus("Folder not found: " ~ placeLabel(row));
                            invalidateDialog();
                        }
                    }
                    return 0;
                }
                if (inRect(layout.filesBox, x, y))
                {
                    _focusField = 0;
                    _focusTarget = "files";
                    const row = (y - layout.filesBox.top - S(4)) / layout.rowHeight;
                    const index = _scroll + row;
                    if (index >= 0 && index < cast(int) _entries.length)
                    {
                        const now = GetMessageTime();
                        const doubleClick = index == _lastClickIndex &&
                            now - _lastClickTime <= cast(long) GetDoubleClickTime();
                        _lastClickTime = now;
                        _lastClickIndex = index;
                        selectEntry(index);
                        if (doubleClick)
                        {
                            if (_entries[cast(size_t) index].directory)
                                navigate(_entries[cast(size_t) index].name);
                            else
                                acceptDialog();
                        }
                    }
                    invalidateDialog();
                    return 0;
                }
                invalidateDialog();
                return 0;
            }
            case WM_MOUSEWHEEL:
            {
                const delta = cast(short) ((wParam >> 16) & 0xFFFF);
                const steps = delta > 0 ? (delta / 120) : (delta / 120);
                if (steps != 0)
                {
                    _scroll -= cast(int) steps * 3;
                    if (_scroll < 0) _scroll = 0;
                    auto layout = makeLayout(_clientW, _clientH);
                    const visibleRows = layout.rowHeight > 0 ?
                        (layout.filesBox.bottom - layout.filesBox.top - S(8)) /
                            layout.rowHeight : 1;
                    const maxScroll = cast(int) _entries.length - (visibleRows > 0 ?
                        visibleRows : 1);
                    if (_scroll > maxScroll) _scroll = maxScroll < 0 ? 0 : maxScroll;
                    invalidateDialog();
                }
                return 0;
            }
            case WM_CHAR:
            {
                const ch = cast(WCHAR) (wParam & 0xFFFF);
                if (_focusField == 1 || _focusField == 2)
                {
                    if (ch >= 32)
                    {
                        auto target = _focusField == 1 ? _pathText : _nameText;
                        target ~= ch;
                        if (_focusField == 1) _pathText = target;
                        else
                        {
                            _nameText = target;
                            clearOverwrite();
                        }
                        invalidateDialog();
                    }
                }
                return 0;
            }
            case WM_KEYDOWN:
            {
                const vk = cast(int) (wParam & 0xFFFF);
                const alt = (GetKeyState(0x12) & 0x8000) != 0;
                const ctrl = (GetKeyState(0x11) & 0x8000) != 0;
                if (vk == 0x1B) // Escape
                {
                    cancelDialog();
                    return 0;
                }
                if (vk == 0x0D) // Enter
                {
                    if (_focusField == 1)
                        submitPath();
                    else
                        acceptDialog();
                    return 0;
                }
                if (vk == 0x09) // Tab
                {
                    _focusField = (_focusField + 1) % 3;
                    _focusTarget = _focusField == 0 ? "files" :
                        (_focusField == 1 ? "path" : "name");
                    invalidateDialog();
                    return 0;
                }
                if (vk == 0x08) // Backspace
                {
                    if (_focusField == 1 && _pathText.length > 0)
                    {
                        _pathText = _pathText[0 .. $ - 1];
                        clearOverwrite();
                        invalidateDialog();
                    }
                    else if (_focusField == 2 && _nameText.length > 0)
                    {
                        _nameText = _nameText[0 .. $ - 1];
                        clearOverwrite();
                        invalidateDialog();
                    }
                    return 0;
                }
                if (vk == 0x4C && ctrl) // Ctrl+L
                {
                    _focusField = 1;
                    _focusTarget = "path";
                    invalidateDialog();
                    return 0;
                }
                if (vk == 0x74) // F5
                {
                    navigate(_curDir);
                    return 0;
                }
                if (vk == 0x26 && alt) // Alt+Up
                {
                    auto parent = parentDir(_curDir);
                    if (parent.length > 0 && !wEqual(parent, _curDir))
                        navigate(parent);
                    return 0;
                }
                if (vk == 0x26 || vk == 0x28) // Up/Down
                {
                    if (_focusField == 0 && _entries.length > 0)
                    {
                        int next = _selected < 0 ? 0 : _selected + (vk == 0x28 ? 1 : -1);
                        if (next >= cast(int) _entries.length) next = cast(int) _entries.length - 1;
                        if (next < 0) next = 0;
                        selectEntry(next);
                        if (next < _scroll) _scroll = next;
                        auto layout = makeLayout(_clientW, _clientH);
                        const visibleRows = layout.rowHeight > 0 ?
                            (layout.filesBox.bottom - layout.filesBox.top - S(8)) /
                                layout.rowHeight : 1;
                        if (next >= _scroll + visibleRows) _scroll = next - visibleRows + 1;
                        invalidateDialog();
                    }
                    return 0;
                }
                return 0;
            }
            case WM_CLOSE:
                moduleLog("owned-dialog WM_CLOSE");
                if (!_shuttingDown)
                    cancelDialog();
                else
                    DestroyWindow(hwnd);
                return 0;
            case WM_DESTROY:
                destroyFonts();
                if (_hwnd is hwnd) _hwnd = null;
                _open = false;
                return 0;
            default:
                break;
        }
    }
    catch (Throwable)
    {
        return 0;
    }
    return DefWindowProcW(hwnd, message, wParam, lParam);
}

private bool registerWindowClass()
{
    if (_classReady) return true;
    const name = format("AuroraOwnedDialog-%d-%x", GetCurrentProcessId(),
        cast(ulong) &_classNonce);
    _className = wFromUtf8(name);
    auto classZ = zW(_className);
    WNDCLASSEXW wc;
    wc.cbSize = WNDCLASSEXW.sizeof;
    wc.style = CS_HREDRAW | CS_VREDRAW;
    wc.lpfnWndProc = &dialogProc;
    wc.cbClsExtra = 0;
    wc.cbWndExtra = 0;
    wc.hInstance = GetModuleHandleW(null);
    wc.hIcon = null;
    wc.hCursor = LoadCursorW(null, cast(WCHAR*) 32512); // IDC_ARROW
    wc.hbrBackground = null;
    wc.lpszMenuName = null;
    wc.lpszClassName = classZ.ptr;
    wc.hIconSm = null;
    _classReady = RegisterClassExW(&wc) != 0;
    return _classReady;
}

private extern(Windows) BOOL ownerEnumProc(HWND hwnd, LPARAM lParam) nothrow
{
    DWORD pid;
    GetWindowThreadProcessId(hwnd, &pid);
    if (pid != GetCurrentProcessId() || !IsWindowVisible(hwnd))
        return TRUE;
    if (GetWindow(hwnd, GW_OWNER) !is null)
        return TRUE;
    RECT rect;
    if (!GetWindowRect(hwnd, &rect)) return TRUE;
    const area = cast(long) (rect.right - rect.left) * (rect.bottom - rect.top);
    auto state = cast(long*) lParam;
    if (state !is null && area > state[0])
    {
        state[0] = area;
        state[1] = cast(long) cast(void*) hwnd;
    }
    return TRUE;
}

private HWND findOwnerWindow()
{
    long[2] state;
    state[0] = 0;
    state[1] = 0;
    EnumWindows(&ownerEnumProc, cast(LPARAM) state.ptr);
    return cast(HWND) cast(void*) state[1];
}

private int queryDpi(HWND owner)
{
    alias GetDpiForWindowFn = extern(Windows) UINT function(HWND);
    auto proc = GetProcAddress(GetModuleHandleW("user32.dll"), "GetDpiForWindow");
    if (proc !is null && owner !is null)
    {
        auto fn = cast(GetDpiForWindowFn) proc;
        const dpi = fn(owner);
        if (dpi >= 72 && dpi <= 480) return cast(int) dpi;
    }
    auto screen = GetDC(null);
    if (screen is null) return 96;
    const dpi = GetDeviceCaps(screen, 88); // LOGPIXELSX
    ReleaseDC(null, screen);
    return dpi >= 72 && dpi <= 480 ? dpi : 96;
}

private void positionOwned(HWND dialog, HWND owner)
{
    if (dialog is null || owner is null) return;
    RECT ownerRect, dialogRect;
    if (!GetWindowRect(owner, &ownerRect) || !GetWindowRect(dialog, &dialogRect))
        return;
    const width = dialogRect.right - dialogRect.left;
    const height = dialogRect.bottom - dialogRect.top;
    int x = ownerRect.left + ((ownerRect.right - ownerRect.left) - width) / 2;
    int y = ownerRect.top + ((ownerRect.bottom - ownerRect.top) - height) / 2;
    MONITORINFO info;
    info.cbSize = MONITORINFO.sizeof;
    auto monitor = MonitorFromWindow(owner, MONITOR_DEFAULTTONEAREST);
    if (monitor !is null && GetMonitorInfoW(monitor, &info))
    {
        if (x + width > info.rcWork.right) x = info.rcWork.right - width;
        if (y + height > info.rcWork.bottom) y = info.rcWork.bottom - height;
        if (x < info.rcWork.left) x = info.rcWork.left;
        if (y < info.rcWork.top) y = info.rcWork.top;
    }
    SetWindowPos(dialog, null, x, y, 0, 0,
        SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
}

private void openOwnedWindow(string request, string restoreDir = "",
    string restorePath = "", string restoreName = "", string restoreFocus = "")
{
    if (!_runtimeReady || !registerWindowClass())
        throw new Exception("owned dialog class unavailable");
    auto parsed = parseJSON(request);
    _requestJson = request;
    _mode = fieldString(parsed, "mode", "open");
    _title = fieldString(parsed, "title",
        _mode == "save" ? "Save File" : "Open File");
    _acceptLabel = fieldString(parsed, "acceptLabel",
        _mode == "save" ? "Save" : "Open");
    const width = cast(int) fieldInt(parsed, "width", 760);
    const height = cast(int) fieldInt(parsed, "height", 540);

    _owner = findOwnerWindow();
    _dpi = queryDpi(_owner);
    createFonts();

    auto initial = wFromUtf8(restoreDir.length > 0 ? restoreDir :
        fieldString(parsed, "initialPath"));
    auto defaultName = wFromUtf8(restoreName.length > 0 ? restoreName :
        fieldString(parsed, "defaultFileName"));
    auto resolved = initial.length > 0 ? resolvePath(initial) : getCwdW();
    WCHAR[] startDir;
    WCHAR[] startName;
    if (dirExists(resolved))
    {
        startDir = resolved;
        startName = _mode == "save" ? defaultName : null;
        if (_mode == "save" && startName.length == 0)
            startName = wFromUtf8("Untitled.txt");
    }
    else
    {
        auto parent = parentDir(resolved);
        if (parent.length > 0 && dirExists(parent))
            startDir = parent;
        else
            startDir = getCwdW();
        auto base = baseNameW(resolved);
        if (_mode == "save")
            startName = base.length > 0 ? base : defaultName;
    }
    _curDir = startDir;
    navigate(startDir);
    if (restoreName.length > 0)
        _nameText = wFromUtf8(restoreName);
    else if (startName.length > 0)
        _nameText = startName.dup;
    if (restorePath.length > 0)
        _pathText = wFromUtf8(restorePath);
    if (restoreFocus.length > 0)
        _focusTarget = restoreFocus;
    else
        _focusTarget = _mode == "save" ? "name" : "files";
    _focusField = _focusTarget == "name" ? 2 :
        (_focusTarget == "path" ? 1 : 0);
    _overwritePending = false;
    _resultReady = false;
    _lastAccepted = false;
    _resultPath = "";
    _lastError = "";
    _selected = -1;
    _scroll = 0;

    RECT ownerRect;
    int x = 0, y = 0;
    const logicalW = width > 0 ? width : 760;
    const logicalH = height > 0 ? height : 540;
    const physicalW = S(logicalW);
    const physicalH = S(logicalH);
    if (_owner !is null && GetWindowRect(_owner, &ownerRect))
    {
        x = ownerRect.left + ((ownerRect.right - ownerRect.left) - physicalW) / 2;
        y = ownerRect.top + ((ownerRect.bottom - ownerRect.top) - physicalH) / 2;
    }
    auto classZ = zW(_className);
    auto titleZ = toUTF16z(_title);
    _hwnd = CreateWindowExW(0, classZ.ptr, titleZ,
        WS_POPUP | WS_THICKFRAME, x, y, physicalW, physicalH,
        _owner, null, GetModuleHandleW(null), null);
    if (_hwnd is null)
    {
        destroyFonts();
        throw new Exception("could not create owned dialog window");
    }
    _open = true;
    RECT clientRect;
    GetClientRect(_hwnd, &clientRect);
    _clientW = clientRect.right;
    _clientH = clientRect.bottom;
    positionOwned(_hwnd, _owner);
    ShowWindow(_hwnd, SW_SHOW);
    UpdateWindow(_hwnd);
    SetForegroundWindow(_hwnd);
    SetFocus(_hwnd);
    moduleLog("owned dialog opened");
}

export extern(C) int aurora_ui_module_version()
{
    return ModuleAbiVersion;
}

export extern(C) int aurora_ui_module_init(const(HostApi)* host)
{
    if (host !is null) _host = cast(HostApi) (*host);
    if (!_runtimeReady)
    {
        if (!initializeModuleRuntime())
        {
            moduleLog("owned-dialog: rt_init failed");
            return 1;
        }
        _runtimeReady = true;
    }
    _classReady = false;
    _className = null;
    _hwnd = null;
    _owner = null;
    _open = false;
    _resultReady = false;
    _resultSerial = 0;
    _dispatchedSerial = 0;
    _lastAccepted = false;
    _resultPath = "";
    _lastError = "";
    _status = "";
    _curDir = null;
    _pathText = null;
    _nameText = null;
    _entries = null;
    _commandFileUtf8 = tempFile(".command.json");
    _commandFileW = zW(wFromUtf8(_commandFileUtf8));
    moduleLog("owned-dialog init");
    return 0;
}

export extern(C) void aurora_ui_module_shutdown()
{
    _shuttingDown = true;
    if (_hwnd !is null)
    {
        auto closing = _hwnd;
        _hwnd = null;
        DestroyWindow(closing);
    }
    destroyFonts();
    if (_classReady && _className.length > 0)
    {
        auto classZ = zW(_className);
        if (UnregisterClassW(classZ.ptr, GetModuleHandleW(null)))
            _classReady = false;
    }
    _shuttingDown = false;
    _open = false;
}

// The registered class owns a WndProc in this image. Windows refuses to
// unregister it if a window is still alive. Keep the image in that case.
export extern(C) int aurora_module_retire()
{
    if (_classReady) return 0;
    _runtimeReady = false;
    return retireModuleRuntime();
}

private void processCommand(string text)
{
    try
    {
        const command = parseJSON(text);
        const action = fieldString(command, "action");
        moduleLog("owned-dialog command: " ~ action);
        if (!_open && action != "noop")
            return;
        if (action == "setPath")
            _pathText = wFromUtf8(fieldString(command, "text"));
        else if (action == "submitPath")
            submitPath();
        else if (action == "setName")
        {
            _nameText = wFromUtf8(fieldString(command, "text"));
            clearOverwrite();
        }
        else if (action == "accept")
            acceptDialog();
        else if (action == "cancel")
            cancelDialog();
        else if (action == "activate")
        {
            const index = cast(int) fieldInt(command, "index", -1);
            if (index >= 0 && index < cast(int) _entries.length)
            {
                if (_entries[cast(size_t) index].directory)
                    navigate(_entries[cast(size_t) index].name);
                else
                {
                    _nameText = _entries[cast(size_t) index].name.dup;
                    acceptDialog();
                }
            }
        }
        else if (action == "focusPath")
        {
            _focusField = 1;
            _focusTarget = "path";
        }
        else if (action == "focusName")
        {
            _focusField = 2;
            _focusTarget = "name";
        }
        else if (action == "windowClose")
            cancelDialog();
        else if (action == "drag")
        {
            RECT rect;
            if (GetWindowRect(_hwnd, &rect))
            {
                const dx = cast(int) fieldInt(command, "dx", 0);
                const dy = cast(int) fieldInt(command, "dy", 0);
                SetWindowPos(_hwnd, null, rect.left + S(dx), rect.top + S(dy),
                    0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
            }
        }
        else if (action == "screenshot")
        {
            const path = fieldString(command, "path");
            if (path.length > 0 && _hwnd !is null)
            {
                moduleLog("owned-dialog screenshot start");
                RECT rect;
                GetClientRect(_hwnd, &rect);
                const width = rect.right > 0 ? rect.right : _clientW;
                const height = rect.bottom > 0 ? rect.bottom : _clientH;
                auto screen = GetDC(null);
                auto mem = CreateCompatibleDC(screen);
                auto bitmap = CreateCompatibleBitmap(screen, width, height);
                auto old = SelectObject(mem, bitmap);
                moduleLog("owned-dialog screenshot paint");
                paintDialog(mem);
                SelectObject(mem, old);
                moduleLog("owned-dialog screenshot capture");
                captureBitmapToPpm(mem, bitmap, width, height, path);
                moduleLog("owned-dialog screenshot done");
                DeleteObject(bitmap);
                DeleteDC(mem);
                ReleaseDC(null, screen);
            }
        }
    }
    catch (Exception error)
    {
        _lastError = "command failed: " ~ error.msg;
    }
}

private void captureBitmapToPpm(HDC dc, HBITMAP bitmap, int width, int height,
    string path)
{
    moduleLog("capture: info");
    BITMAPINFO info;
    info.bmiHeader.biSize = BITMAPINFOHEADER.sizeof;
    info.bmiHeader.biWidth = width;
    info.bmiHeader.biHeight = -height;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 24;
    info.bmiHeader.biCompression = 0;
    const stride = (width * 3 + 3) & ~3;
    auto pixels = new ubyte[stride * height];
    moduleLog("capture: getdibits");
    GetDIBits(dc, bitmap, 0, cast(UINT) height, pixels.ptr, &info, 0);
    moduleLog("capture: pixels");
    auto data = new char[width * height * 3];
    size_t outIndex = 0;
    foreach (row; 0 .. height)
    {
        const source = row * stride;
        foreach (col; 0 .. width)
        {
            data[outIndex++] = cast(char) pixels[source + col * 3 + 2];
            data[outIndex++] = cast(char) pixels[source + col * 3 + 1];
            data[outIndex++] = cast(char) pixels[source + col * 3];
        }
    }
    moduleLog("capture: write");
    auto pathW = toUTF16z(path);
    auto file = CreateFileW(pathW, 0x40000000, 0, null, 2, 0x80, null);
    if (file != cast(HANDLE) -1)
    {
        auto header = format("P6\n%d %d\n255\n", width, height);
        DWORD written;
        WriteFile(file, header.ptr, cast(DWORD) header.length, &written, null);
        WriteFile(file, data.ptr, cast(DWORD) data.length, &written, null);
        CloseHandle(file);
    }
    moduleLog("capture: written");
}

export extern(C) const(char)* aurora_ui_module_state()
{
    JSONValue doc = JSONValue(string[string].init);
    HWND hwnd = _hwnd;
    HWND owner = _owner;
    RECT ownerRect, dialogRect;
    const bool hasOwnerRect = owner !is null && GetWindowRect(owner, &ownerRect);
    const bool hasDialogRect = hwnd !is null && GetWindowRect(hwnd, &dialogRect);
    doc.object["open"] = JSONValue(_open && hwnd !is null);
    doc.object["ownerHwnd"] = JSONValue(cast(long) cast(void*) owner);
    doc.object["dialogHwnd"] = JSONValue(cast(long) cast(void*) hwnd);
    doc.object["owned"] = JSONValue(hwnd !is null && owner !is null &&
        GetWindow(hwnd, GW_OWNER) == owner);
    doc.object["ownerRect"] = rectValue(hasOwnerRect, ownerRect);
    doc.object["dialogRect"] = rectValue(hasDialogRect, dialogRect);
    doc.object["mode"] = JSONValue(_mode);
    doc.object["title"] = JSONValue(_title);
    doc.object["request"] = JSONValue(_requestJson);
    doc.object["directory"] = JSONValue(utf8FromW(_curDir));
    doc.object["pathText"] = JSONValue(utf8FromW(_pathText));
    doc.object["nameText"] = JSONValue(utf8FromW(_nameText));
    doc.object["status"] = JSONValue(_status);
    doc.object["selectedPath"] = JSONValue(utf8FromW(_selectedPath));
    doc.object["acceptButton"] = JSONValue(_overwritePending ? "Overwrite" : _acceptLabel);
    doc.object["focused"] = JSONValue(_focusField == 1 ? "path" :
        (_focusField == 2 ? "name" : "files"));
    doc.object["focusTarget"] = JSONValue(_focusTarget);
    doc.object["overwritePending"] = JSONValue(_overwritePending);
    doc.object["overwritePath"] = JSONValue(utf8FromW(_overwritePath));
    doc.object["selected"] = JSONValue(cast(long) _selected);
    doc.object["scroll"] = JSONValue(cast(long) _scroll);
    doc.object["entryCount"] = JSONValue(cast(long) _entries.length);
    JSONValue[] entryValues;
    foreach (entry; _entries)
        entryValues ~= JSONValue(utf8FromW(entry.name));
    doc.object["entries"] = JSONValue(entryValues);
    doc.object["resultReady"] = JSONValue(_resultReady);
    doc.object["accepted"] = JSONValue(_lastAccepted);
    doc.object["resultPath"] = JSONValue(_resultPath);
    doc.object["resultSerial"] = JSONValue(cast(long) _resultSerial);
    doc.object["dispatchedSerial"] = JSONValue(cast(long) _dispatchedSerial);
    doc.object["error"] = JSONValue(_lastError);
    doc.object["revision"] = JSONValue(cast(long) ModuleRevision);
    static __gshared string buffer;
    buffer = toJSON(doc);
    return toStringz(buffer);
}

private JSONValue rectValue(bool valid, RECT rect)
{
    JSONValue value = JSONValue(string[string].init);
    value.object["valid"] = JSONValue(valid);
    value.object["x"] = JSONValue(valid ? cast(long) rect.left : 0);
    value.object["y"] = JSONValue(valid ? cast(long) rect.top : 0);
    value.object["width"] = JSONValue(valid ? cast(long) (rect.right - rect.left) : 0);
    value.object["height"] = JSONValue(valid ? cast(long) (rect.bottom - rect.top) : 0);
    return value;
}

export extern(C) void aurora_ui_module_restore(const(char)* state)
{
    if (state is null) return;
    const text = fromStringz(state).idup;
    if (text.length == 0) return;
    JSONValue parsed;
    try
        parsed = parseJSON(text);
    catch (Exception)
        return;
    const savedSerial = fieldInt(parsed, "resultSerial", 0);
    const savedDispatched = fieldInt(parsed, "dispatchedSerial", 0);
    const savedAccepted = fieldBool(parsed, "accepted");
    const savedPath = fieldString(parsed, "resultPath");
    string savedError = fieldString(parsed, "error");
    _resultSerial = savedSerial;
    _dispatchedSerial = savedDispatched;
    if (fieldBool(parsed, "open"))
    {
        const request = fieldString(parsed, "request");
        if (request.length > 0)
        {
            try
            {
                openOwnedWindow(request, fieldString(parsed, "directory"),
                    fieldString(parsed, "pathText"),
                    fieldString(parsed, "nameText"),
                    fieldString(parsed, "focusTarget"));
                _status = fieldString(parsed, "status");
                _overwritePending = fieldBool(parsed, "overwritePending");
                _overwritePath = wFromUtf8(fieldString(parsed, "overwritePath"));
                _selected = cast(int) fieldInt(parsed, "selected", -1);
                _scroll = cast(int) fieldInt(parsed, "scroll", 0);
                _selectedPath = wFromUtf8(fieldString(parsed, "selectedPath"));
                if (_selected < -1 || _selected >= cast(int) _entries.length)
                    _selected = -1;
            }
            catch (Exception error)
            {
                savedError = "restore failed: " ~ error.msg;
            }
        }
    }
    _lastAccepted = savedAccepted;
    _resultPath = savedPath;
    _lastError = savedError;
}

export extern(C) int aurora_ui_module_tick(double deltaSeconds)
{
    bool changed = false;
    if (_commandFileW.length > 0 &&
            GetFileAttributesW(_commandFileW.ptr) != INVALID_FILE_ATTRIBUTES)
    {
        string text;
        try
        {
            text = readText(_commandFileUtf8);
            remove(_commandFileUtf8);
        }
        catch (Exception)
        {
            text = "";
        }
        if (text.length > 0)
        {
            processCommand(text);
            changed = true;
        }
    }
    if (_resultReady && _resultSerial > _dispatchedSerial)
    {
        _dispatchedSerial = _resultSerial;
        _resultReady = false;
        if (_host.dispatch !is null && _host.context !is null)
        {
            try
                _host.dispatch(cast(void*) _host.context, toStringz("owned.dialog.result"));
            catch (Throwable)
            {
            }
        }
        changed = true;
    }
    return changed ? 1 : 0;
}

export extern(C) void aurora_ui_module_paint(const(CanvasApi)* canvas,
    int width, int height)
{
    if (canvas is null || canvas.fillRect is null)
        return;
    canvas.fillRect(cast(void*) canvas.context, 0, 0, width, height, 0xff0b1017);
}

export extern(C) int aurora_ui_module_input(int kind, int x, int y,
    int button, int wheel, int width, int height, int key, uint modifiers)
{
    if (kind != ModuleInputKind.pointerDown || (button != 1 && button != 0))
        return 0;
    moduleLog(format("owned-dialog input %d,%d button=%d size=%dx%d", x, y,
        button, width, height));
    if (_hwnd !is null && IsWindow(_hwnd))
    {
        moduleLog("owned-dialog toggle WM_CLOSE");
        PostMessageW(_hwnd, WM_CLOSE, 0, 0);
        return 1;
    }
    const path = requestPath();
    if (!exists(path)) return 0;
    string request;
    try
        request = readText(path);
    catch (Exception)
        return 0;
    if (request.length == 0) return 0;
    try
        remove(path);
    catch (Exception)
    {
    }
    try
        openOwnedWindow(request);
    catch (Exception error)
    {
        _lastError = "open failed: " ~ error.msg;
        return 0;
    }
    return 1;
}
