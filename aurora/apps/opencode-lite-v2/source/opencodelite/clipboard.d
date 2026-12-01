module opencodelite.clipboard;

version (Windows)
{
    import core.sys.windows.windows : CF_UNICODETEXT, CloseClipboard,
        EmptyClipboard, GMEM_MOVEABLE, GlobalAlloc, GlobalFree, GlobalLock,
        GlobalUnlock, HGLOBAL, OpenClipboard, SetClipboardData;
    import core.thread : Thread;
    import core.time : msecs;
    import std.utf : toUTF16;
}

/// Copy one UTF-8 string to the Windows clipboard. The controller process has
/// no foreground window, so it opens the clipboard without an owner; Windows
/// accepts that for a short ownerless write.
bool copyText(string text)
{
    version (Windows)
    {
        bool opened;
        foreach (_; 0 .. 8)
        {
            if (OpenClipboard(null))
            {
                opened = true;
                break;
            }
            Thread.sleep(15.msecs);
        }
        if (!opened)
            return false;
        scope (exit) CloseClipboard();
        if (!EmptyClipboard())
            return false;
        auto encoded = toUTF16(text);
        const bytes = (encoded.length + 1) * wchar.sizeof;
        auto memory = GlobalAlloc(GMEM_MOVEABLE, bytes);
        if (memory is null)
            return false;
        auto target = cast(wchar*) GlobalLock(memory);
        if (target is null)
        {
            GlobalFree(memory);
            return false;
        }
        foreach (index, ch; encoded)
            target[index] = ch;
        target[encoded.length] = 0;
        GlobalUnlock(memory);
        if (SetClipboardData(CF_UNICODETEXT, memory) is null)
        {
            GlobalFree(memory);
            return false;
        }
        return true;
    }
    else
        return false;
}
