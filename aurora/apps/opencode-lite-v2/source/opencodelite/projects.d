module opencodelite.projects;

import aurorahost.atomic_file : publishFile, readPublishedText;
import aurorahost.text_preview : previewText;
import opencodelite.settings : LiteSettings, defaultSettingsPath, sameWorkspace;
import std.algorithm.comparison : min;
import std.conv : to;
import std.exception : enforce;
import std.file : exists, isDir, mkdirRecurse;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : baseName, buildPath, dirName, isAbsolute;
import std.process : environment;
import std.string : indexOf, splitLines, strip, toLower;

enum consoleProjectName = "Command Line Conversations";

/// Source-only commands are available in a developer build, including the
/// staged host. A portable copy should never guess a project to operate on.
string liteSourceRoot()
{
    import std.file : thisExePath;
    for (string dir = dirName(thisExePath()); ; dir = dirName(dir))
    {
        if (baseName(dir) == "opencode-lite-v2" &&
            exists(buildPath(dir, "source", "hostlite.d")) &&
            exists(buildPath(dir, "tools", "run_live.py"))) return dir;
        if (dir == dirName(dir)) return "";
    }
}

struct Project
{
    string id, name, path;
    // Only the ID links to a Pro project. Changes to this catalogue are local.
    string source;
    bool console;
}

struct Projects
{
    Project[] items;
    string active;
    bool collapsed = true;
    double ratio = 0.18;
    bool showPro = true;

    int index(string id) const
    {
        foreach (i, ref p; items) if (p.id == id) return cast(int) i;
        return -1;
    }

    int byFolder(string path) const
    {
        foreach (i, ref p; items)
            if (sameWorkspace(p.path, path)) return cast(int) i;
        return -1;
    }

    size_t normalCount() const
    {
        return items.length - (items.length && items[$ - 1].console ? 1 : 0);
    }

    private string newId() const
    {
        for (size_t i = 1; ; ++i)
        {
            const id = "p" ~ to!string(i);
            if (index(id) < 0) return id;
        }
    }

    string add(string path, string name = "", string source = "", bool console = false)
    {
        const existing = byFolder(path);
        if (existing >= 0) return items[existing].id;
        if (!name.length) name = path.length ? baseName(path) : "Local chats";
        if (!name.length) name = path;
        const id = newId();
        auto project = Project(id, previewText(name, 100), path, source, console);
        auto slot = console ? items.length : normalCount;
        items = items[0 .. slot] ~ project ~ items[slot .. $];
        return id;
    }

    void reorder(string from, string before)
    {
        const indexFrom = index(from);
        if (indexFrom < 0 || items[indexFrom].console || from == before) return;
        const item = items[indexFrom];
        items = items[0 .. indexFrom] ~ items[indexFrom + 1 .. $];
        auto dest = index(before);
        size_t slot = dest >= 0 ? dest : normalCount;
        items = items[0 .. slot] ~ item ~ items[slot .. $];
    }

    void forget(string id)
    {
        const i = index(id);
        enforce(i >= 0 && !items[i].console && normalCount > 1, "Keep at least one project.");
        items = items[0 .. i] ~ items[i + 1 .. $];
        if (active == id) active = items[min(cast(size_t) i, normalCount - 1)].id;
    }

    string newSandbox()
    {
        const root = buildPath(dirName(projectsPath()), "sandbox");
        for (int n = 1; ; ++n)
        {
            const name = "sandbox " ~ to!string(n);
            const path = buildPath(root, name);
            if (exists(path) || byFolder(path) >= 0) continue;
            bool taken;
            foreach (ref project; items)
                if (project.name.toLower == name) { taken = true; break; }
            if (taken) continue;
            mkdirRecurse(path);
            return add(path, name);
        }
    }
}

string projectsPath()
{
    return buildPath(dirName(defaultSettingsPath()), "projects.json");
}

string proDirectory()
{
    const explicit = environment.get("AURORA_LITE_PRO_DIR", "");
    if (explicit.length)
        return isAbsolute(explicit) && exists(buildPath(explicit, "projects.json")) ? explicit : "";
    if (environment.get("AURORA_LITE_STATE_DIR", "").length) return "";
    const data = environment.get("APPDATA", "");
    if (!data.length) return "";
    auto top = buildPath(data, "Aurora OpenCode");
    foreach (dir; [top, buildPath(top, "Aurora OpenCode")])
        if (exists(buildPath(dir, "projects.json"))) return dir;
    return "";
}

string projectString(in JSONValue row, string key)
{
    if (row.type == JSONType.object)
        if (auto v = key in row.object)
            if (v.type == JSONType.string) return v.str;
    return "";
}

Projects readProjects(string path, bool fromPro = false)
{
    Projects projects;
    if (!path.length || !exists(path)) return projects;
    const doc = parseJSON(readPublishedText(path));
    enforce(doc.type == JSONType.object && "projects" in doc.object &&
        doc["projects"].type == JSONType.array, "Invalid project list.");
    const active = projectString(doc, "active");
    if (auto collapsed = "projectsCollapsed" in doc.object)
        projects.collapsed = collapsed.type != JSONType.false_;
    if (auto ratio = "sessionsRatio" in doc.object)
        if (ratio.type == JSONType.float_ && ratio.floating >= 0.05 && ratio.floating <= 0.6)
            projects.ratio = ratio.floating;
    if (!fromPro)
        if (auto show = "showPro" in doc.object) projects.showPro = show.type != JSONType.false_;
    foreach (ref entry; doc["projects"].array)
    {
        const name = projectString(entry, "name").strip;
        const folder = projectString(entry, "path");
        const id = projectString(entry, "id");
        if (!name.length || !id.length || folder.indexOf('\0') >= 0 ||
            (folder.length && !isAbsolute(folder)) || (fromPro && !folder.length)) continue;
        if (fromPro)
        {
            const local = projects.add(folder, name, id, name == consoleProjectName);
            if (id == active) projects.active = local;
        }
        else
        {
            projects.items ~= Project(id, name, folder, projectString(entry, "source"),
                name == consoleProjectName);
            if (id == active) projects.active = id;
        }
    }
    if (projects.items.length && !projects.active.length) projects.active = projects.items[0].id;
    return projects;
}

void saveProjects(in Projects projects)
{
    JSONValue doc;
    JSONValue[] records;
    foreach (ref project; projects.items)
    {
        JSONValue record;
        record["name"] = project.name;
        record["path"] = project.path;
        record["id"] = project.id;
        if (project.source.length) record["source"] = project.source;
        records ~= record;
    }
    doc["projects"] = records;
    doc["active"] = projects.active;
    doc["sessionsRatio"] = projects.ratio;
    doc["projectsCollapsed"] = projects.collapsed;
    doc["showPro"] = projects.showPro;
    const path = projectsPath();
    if (!exists(dirName(path))) mkdirRecurse(dirName(path));
    publishFile(path, doc.toString(), true);
}

/// One-time transfer of names, folders, order and layout only. Do not copy
/// Pro's settings, manager jobs, thread bodies or tool permissions.
Projects initialProjects(in LiteSettings settings, bool hasLocalWork)
{
    Projects result;
    const source = proDirectory();
    if (source.length)
        try result = readProjects(buildPath(source, "projects.json"), true);
        catch (Exception) {}
    if (settings.workspace.length || hasLocalWork)
        result.active = result.add(settings.workspace);
    foreach (folder; settings.recentWorkspaces.splitLines)
        if (folder.length && isAbsolute(folder)) result.add(folder);
    if (!result.active.length)
    {
        if (environment.get("AURORA_LITE_STATE_DIR", "").length)
            result.active = result.add("", "Local chats");
        else result.active = result.newSandbox();
    }
    return result;
}
