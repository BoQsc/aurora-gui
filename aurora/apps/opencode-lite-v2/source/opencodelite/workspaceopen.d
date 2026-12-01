module opencodelite.workspaceopen;

version (Windows)
{
    import core.sys.windows.shellapi : ShellExecuteW;
    import std.utf : toUTF16z;
}

/// Open a directory in the platform file manager.
bool openWorkspace(string path)
{
    version (Windows)
    {
        const operation = toUTF16z("open");
        const target = toUTF16z(path);
        const result = ShellExecuteW(null, operation, target, null, null, 1);
        return cast(size_t) result > 32;
    }
    else
        return false;
}
