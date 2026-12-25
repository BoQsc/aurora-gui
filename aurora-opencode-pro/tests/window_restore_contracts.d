module window_restore_contracts;

import aurora.platform.base : WindowOptions;
import std.algorithm.searching : canFind;
import std.file : exists, readText, thisExePath;
import std.path : buildPath, dirName;
import std.stdio : writeln;

private string findPackage()
{
    auto directory = dirName(thisExePath());
    foreach (_; 0 .. 8)
    {
        if (exists(buildPath(directory, "dub.json")) &&
            exists(buildPath(directory, "source", "app.d")) &&
            exists(buildPath(directory, "source", "auroraopencode", "appui.d")))
            return directory;
        const parent = dirName(directory);
        if (parent == directory) break;
        directory = parent;
    }
    return "";
}

int main()
{
    WindowOptions options;
    assert(!options.disableWindowTransitions,
        "Window transitions are disabled by default for unrelated windows");

    const packageDir = findPackage();
    assert(packageDir.length > 0, "Could not locate the Aurora OpenCode package");
    const repository = dirName(packageDir);
    const appSource = readText(buildPath(packageDir, "source", "app.d"));
    const baseSource = readText(buildPath(repository, "vendor",
        "aurora-d-0.4.5", "source", "aurora", "platform", "base.d"));
    const win32Source = readText(buildPath(repository, "vendor",
        "aurora-d-0.4.5", "source", "aurora", "platform", "win32.d"));

    assert(appSource.canFind("options.disableWindowTransitions = true;"),
        "Aurora OpenCode no longer opts out of native restore transitions");
    assert(baseSource.canFind("bool disableWindowTransitions;"),
        "WindowOptions lost the native-transition opt-out");
    assert(win32Source.canFind("dwmwaTransitionsForcedDisabled = 3") &&
        win32Source.canFind("applyWindowTransitions(_hwnd, true)"),
        "Win32 no longer disables DWM transitions for the opted-out window");
    assert(win32Source.canFind("case WM_QUERYOPEN:") &&
        win32Source.canFind("_restorePreparing = true;") &&
        win32Source.canFind("_minimized && !_restorePreparing"),
        "Restoring from minimized no longer presents the existing frame before WM_SIZE");
    writeln("PASS window restore presents the existing frame before WM_SIZE and opts out of DWM transitions");
    return 0;
}
