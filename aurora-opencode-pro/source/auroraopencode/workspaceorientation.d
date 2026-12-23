module auroraopencode.workspaceorientation;

// Bounded workspace orientation for the system prompt. The project-instructions
// loader applies only files at the workspace root, so a monorepo or parent
// folder leaves its nested rules invisible. This module lists the actual
// top-level layout and where nested AGENTS.md/AURORA.md files live, without
// silently applying them: the agent still has to read the guidance for the
// subproject it is working in before editing or running its tooling.

import auroraopencode.projectinstructions : projectInstructionFileNames;
import std.algorithm : sort;
import std.array : appender;
import std.conv : to;
import std.file : dirEntries, exists, getSize, isDir, SpanMode, timeLastModified;
import std.path : baseName, buildPath;

/// Caps keep the prompt section small even in a large generated tree.
public enum size_t workspaceOrientationFolderLimit = 64;
public enum size_t workspaceOrientationGuidanceLimit = 16;
public enum size_t workspaceOrientationScanDirLimit = 128;

private immutable string[] generatedDirectories = [
    "build", "target", "dist", "obj", "generated", "node_modules", "__pycache__",
];

private bool ignoredDirectory(string name)
{
    if (name.length == 0 || name[0] == '.') return true;
    foreach (entry; generatedDirectories)
        if (name == entry) return true;
    return false;
}

private struct GuidanceEntry
{
    string path;
    ulong size;
    long modified;
}

private struct OrientationScan
{
    string[] folders;
    size_t folderTotal;
    GuidanceEntry[] guidance;
    bool guidanceTruncated;
}

private void collectGuidance(ref OrientationScan scan, string directory,
    string relative)
{
    foreach (name; projectInstructionFileNames)
    {
        const full = buildPath(directory, name);
        bool present;
        try present = exists(full);
        catch (Exception) continue;
        if (!present) continue;
        if (scan.guidance.length >= workspaceOrientationGuidanceLimit)
        {
            scan.guidanceTruncated = true;
            continue;
        }
        GuidanceEntry entry;
        entry.path = relative ~ "/" ~ name;
        try
        {
            entry.size = getSize(full);
            entry.modified = timeLastModified(full).stdTime;
        }
        catch (Exception) {}
        scan.guidance ~= entry;
    }
}

private OrientationScan scanWorkspace(string workspace)
{
    OrientationScan scan;
    if (workspace.length == 0) return scan;
    try
    {
        if (!exists(workspace) || !isDir(workspace)) return scan;
    }
    catch (Exception) return scan;

    string[] topLevel;
    try
    {
        foreach (entry; dirEntries(workspace, SpanMode.shallow))
        {
            if (!entry.isDir) continue;
            const name = baseName(entry.name);
            if (ignoredDirectory(name)) continue;
            topLevel ~= name;
        }
    }
    catch (Exception) return scan;

    topLevel.sort();
    scan.folderTotal = topLevel.length;
    foreach (name; topLevel)
    {
        if (scan.folders.length >= workspaceOrientationFolderLimit) break;
        scan.folders ~= name;
    }

    size_t visited;
    foreach (top; topLevel)
    {
        if (visited >= workspaceOrientationScanDirLimit) break;
        ++visited;
        const topPath = buildPath(workspace, top);
        collectGuidance(scan, topPath, top);
        string[] children;
        try
        {
            foreach (entry; dirEntries(topPath, SpanMode.shallow))
            {
                if (!entry.isDir) continue;
                const name = baseName(entry.name);
                if (ignoredDirectory(name)) continue;
                children ~= name;
            }
        }
        catch (Exception) continue;
        children.sort();
        foreach (child; children)
        {
            if (visited >= workspaceOrientationScanDirLimit) break;
            ++visited;
            collectGuidance(scan, buildPath(topPath, child), top ~ "/" ~ child);
        }
    }
    scan.guidance.sort!((a, b) => a.path < b.path)();
    return scan;
}

/// The orientation body, or "" when the workspace has nothing to show (missing
/// directory, or an empty project). Callers concatenate unconditionally.
public string workspaceOrientationText(string workspace)
{
    const scan = scanWorkspace(workspace);
    auto builder = appender!string();
    if (scan.folders.length > 0)
    {
        builder.put("Top-level folders: ");
        foreach (index, folder; scan.folders)
        {
            if (index) builder.put(", ");
            builder.put(folder);
        }
        if (scan.folderTotal > scan.folders.length)
            builder.put(" (+" ~ to!string(scan.folderTotal - scan.folders.length) ~ " more)");
        builder.put("\n");
    }
    if (scan.guidance.length > 0)
    {
        builder.put("Nested project guidance files under this workspace are not applied automatically as rules. ");
        builder.put("Read the guidance for the subproject you are working in before editing or running its tooling:\n");
        foreach (entry; scan.guidance)
            builder.put("- " ~ entry.path ~ "\n");
        if (scan.guidanceTruncated)
            builder.put("_(more guidance files exist but were not listed)_\n");
    }
    return builder.data;
}

/// The prompt section. Empty when `workspaceOrientationText` is empty, so a
/// missing or empty project keeps the stock prompt unchanged.
public string workspaceOrientationSection(string workspace)
{
    const body = workspaceOrientationText(workspace);
    if (body.length == 0) return "";
    return "\n# Workspace orientation\n" ~
        "Bounded listing of the actual workspace layout. Inspect the relevant folder and read its guidance before guessing paths or running project tooling.\n" ~
        body;
}

/// Cheap change key for the prompt cache: folder names, nested guidance paths
/// and each guidance file's size and modification time. Editing a nested
/// AGENTS.md invalidates the cached prompt even though the root instruction
/// signature is unchanged.
public string workspaceOrientationSignature(string workspace)
{
    const scan = scanWorkspace(workspace);
    auto key = appender!string();
    foreach (folder; scan.folders)
    {
        key.put(folder);
        key.put(',');
    }
    key.put(to!string(scan.folderTotal));
    key.put('|');
    foreach (entry; scan.guidance)
    {
        key.put(entry.path);
        key.put(':');
        key.put(to!string(entry.size));
        key.put(':');
        key.put(to!string(entry.modified));
        key.put(';');
    }
    if (scan.guidanceTruncated) key.put('+');
    return key.data;
}

unittest
{
    assert(workspaceOrientationText("/does/not/exist-aurora") == "");
    assert(workspaceOrientationSection("/does/not/exist-aurora") == "");
    assert(workspaceOrientationSignature("/does/not/exist-aurora").length > 0);
}
