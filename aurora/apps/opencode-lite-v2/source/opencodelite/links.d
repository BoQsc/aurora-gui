module opencodelite.links;

import aurorahost.atomic_file : publishFile, readPublishedText;
import aurorahost.text_preview : previewText;
import opencodelite.projects : Projects, projectsPath, projectString, proDirectory;
import opencodelite.store : SessionStore;
import std.datetime : SysTime;
import std.exception : enforce;
import std.file : exists, getSize, timeLastModified;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath, dirName;
import std.string : CaseSensitive, indexOf, strip;

struct ThreadTitle
{
    string id, project, title, stamp;
}

/// Match an opaque Pro thread ID, never a caller-provided file path.
bool threadId(string value)
{
    if (!value.length || value.length > 128) return false;
    foreach (ch; value)
        if (!(ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' ||
            ch >= '0' && ch <= '9' || ch == '-' || ch == '_')) return false;
    return true;
}

string titleCache()
{
    return buildPath(dirName(projectsPath()), "pro-titles.json");
}

/// Only the controller decodes Pro's potentially large index, on a worker.
/// The rail shares a compact local projection. Never read a thread body here.
ThreadTitle[] refreshTitles(string source, string cache)
{
    if (!source.length || !exists(source)) return null;
    enforce(getSize(source) <= 128 * 1024 * 1024, "Pro index exceeds 128 MB.");
    const revision = timeLastModified(source).stdTime;
    if (exists(cache))
    {
        try
        {
            long existing;
            auto entries = loadTitles(cache, existing);
            if (existing == revision) return entries;
        }
        catch (Exception) { } // Recreate a partial or obsolete cache.
    }
    const index = parseJSON(readPublishedText(source));
    enforce(index.type == JSONType.object && "sessions" in index.object &&
        index["sessions"].type == JSONType.array, "Invalid Pro chat index.");
    ThreadTitle[] entries;
    JSONValue[] compact;
    bool[string] known;
    foreach (ref row; index["sessions"].array)
    {
        const id = projectString(row, "id");
        const project = projectString(row, "project");
        if (!threadId(id) || id in known || !project.length) continue;
        if (auto archived = "archived" in row.object)
            if (archived.type == JSONType.true_) continue;
        known[id] = true;
        auto title = previewText(projectString(row, "title").strip, 160);
        if (!title.length) title = "Untitled Pro chat";
        string stamp;
        if (auto at = "updatedAt" in row.object)
            if (at.type == JSONType.integer && at.integer > 0 && at.integer < 253402300800L)
                stamp = SysTime.fromUnixTime(at.integer).toString();
        entries ~= ThreadTitle(id, project, title, stamp);
        compact ~= JSONValue([id, project, title, stamp]);
    }
    enforce(timeLastModified(source).stdTime == revision, "Pro's chat list changed. Refresh again.");
    JSONValue saved;
    saved["revision"] = revision;
    saved["titles"] = compact;
    publishFile(cache, saved.toString(), true);
    return entries;
}

ThreadTitle[] loadTitles(string cache, out long revision)
{
    if (!exists(cache)) return null;
    const saved = parseJSON(readPublishedText(cache));
    revision = saved["revision"].integer;
    ThreadTitle[] entries;
    foreach (ref row; saved["titles"].array)
        if (row.type == JSONType.array && row.array.length == 4 && threadId(row[0].str))
            entries ~= ThreadTitle(row[0].str, row[1].str, row[2].str, row[3].str);
    return entries;
}

ThreadTitle[] visibleTitles(in ThreadTitle[] titles, const ref Projects projects,
    const ref SessionStore store)
{
    if (!projects.showPro || store.archiveView || !titles.length) return null;
    bool[string] allowed, copied;
    foreach (ref project; projects.items)
        if (project.source.length && (!store.projectOnly || project.id == projects.active))
            allowed[project.source] = true;
    foreach (ref session; store.sessions)
        if (session.proSource.length) copied[session.proSource] = true;
    ThreadTitle[] result;
    foreach (ref title; titles)
        if (title.project in allowed && !(title.id in copied) &&
            (!store.search.length || title.title.indexOf(store.search, CaseSensitive.no) >= 0))
            result ~= title;
    return result;
}

ThreadTitle[] railTitles(const ref SessionStore store)
{
    if (store.archiveView || !exists(titleCache()) || !proDirectory().length) return null;
    try
    {
        import opencodelite.projects : readProjects;
        const projects = readProjects(projectsPath());
        if (!projects.showPro) return null;
        long revision;
        return visibleTitles(loadTitles(titleCache(), revision), projects, store);
    }
    catch (Exception) { return null; } // A missing Pro list never blocks local chats.
}
