module opencodelite.workspace;

import aurorahost.atomic_file : readPublishedText;
import aurorahost.text_preview : previewText, utf8Prefix, utf8Suffix;
import core.sys.windows.windows : GetFileAttributesW, FILE_ATTRIBUTE_REPARSE_POINT,
    INVALID_FILE_ATTRIBUTES;
import std.algorithm.comparison : min;
import std.conv : to;
import std.exception : enforce;
import std.file : SpanMode, dirEntries, exists, getSize, isDir, isFile;
import std.path : absolutePath, baseName, buildNormalizedPath, buildPath, isAbsolute, relativePath;
import std.string : indexOf, join, replace, split, splitLines, startsWith, strip, toLower;
import std.utf : toUTF16z;

bool workspaceReady(string root)
{
    try return root.length && isAbsolute(root) && exists(root) && isDir(root);
    catch (Exception) return false;
}

private bool redirect(string path)
{
    const attr = GetFileAttributesW(toUTF16z(path));
    return attr != INVALID_FILE_ATTRIBUTES && (attr & FILE_ATTRIBUTE_REPARSE_POINT) != 0;
}

/// Each prefix must remain inside the selected project, including on Windows
/// where a junction, alternate data stream or drive-relative name can escape
/// a purely lexical prefix check.
string workspacePath(string root, string relative)
{
    enforce(workspaceReady(root), root.length ? "Workspace not found: " ~ root :
        "Set a workspace before using file tools.");
    const rejected = "Path rejected: must stay inside the workspace.";
    enforce(!isAbsolute(relative) && !relative.startsWith("/") && !relative.startsWith("\\") &&
        relative.indexOf(':') < 0 && relative.indexOf('\0') < 0, rejected);
    auto path = buildNormalizedPath(absolutePath(root));
    foreach (part; relative.replace("\\", "/").split("/"))
    {
        if (!part.length || part == ".") continue;
        enforce(part[$ - 1] != '.' && part[$ - 1] != ' ' &&
            part.indexOf('*') < 0 && part.indexOf('?') < 0, rejected);
        const device = part.split(".")[0].strip.toLower;
        enforce(device != "con" && device != "aux" && device != "prn" && device != "nul" &&
            device != "conin$" && device != "conout$" &&
            !(device.length == 4 && (device.startsWith("com") || device.startsWith("lpt")) &&
              device[3] >= '0' && device[3] <= '9'), rejected);
        path = buildPath(path, part);
        enforce(!redirect(path), "Path rejected: links and junctions are not followed.");
    }
    return path;
}

string checkedText(string path, ulong limit)
{
    enforce(exists(path) && isFile(path), "File not found.");
    enforce(getSize(path) <= limit, "File too large for this operation.");
    const text = readPublishedText(path);
    enforce(text.indexOf('\0') < 0, "Binary files are not supported here.");
    return text;
}

string readWorkspaceFile(string path, int startLine, int lineCount)
{
    const content = checkedText(path, 8_000_000);
    if (startLine <= 1 && lineCount <= 0 && content.length <= 64000)
        return content;
    if (startLine < 1) startLine = 1;
    if (lineCount < 1) lineCount = 1000;
    string result;
    int number;
    foreach (line; content.splitLines)
    {
        if (++number < startLine) continue;
        if (number - startLine >= lineCount || result.length + line.length > 64000)
        {
            if (!result.length)
                return utf8Prefix(line, 64000) ~ "\n[truncated long line]";
            return result ~ "[more from line " ~ to!string(number) ~ "]";
        }
        result ~= line ~ "\n";
    }
    return result.length ? result : "[end of file]";
}

/// Bounded, cancellable traversal. An explicitly requested ignored directory
/// can still be inspected, but a repository-wide scan skips generated trees.
string scanWorkspace(string root, string path, string query, bool search,
    scope bool delegate() cancelled, string include = "")
{
    import std.path : globMatch;
    import std.string : CaseSensitive;
    enforce(exists(path), "Path not found.");
    enforce(!search || query.length, "Query is required.");
    enforce(include.length <= 128 && include.indexOf('/') < 0 && include.indexOf('\\') < 0,
        "Use a file name pattern in include and a directory in path.");
    const pattern = include.toLower;
    string[] results;
    size_t visited, bytes;
    const maxRows = search ? 100 : 200;
    bool limited;

    bool visit(string file)
    {
        if (cancelled()) return false;
        if (++visited > 16000 || bytes >= 48_000_000)
        {
            limited = true;
            return false;
        }
        if (pattern.length && !globMatch(baseName(file).toLower, pattern)) return true;
        const relative = relativePath(file, root);
        if (!search)
            results ~= relative;
        else
        {
            if (getSize(file) > 8_000_000) return true;
            const data = checkedText(file, 8_000_000);
            bytes += data.length;
            size_t number;
            foreach (line; data.splitLines)
            {
                ++number;
                if (number % 512 == 0 && cancelled()) return false;
                const at = line.indexOf(query, CaseSensitive.no);
                if (at < 0) continue;
                const start = at - utf8Suffix(line[0 .. at], 120).length;
                results ~= relative ~ ":" ~ to!string(number) ~ ": " ~ (start ? "…" : "") ~
                    previewText(line[start .. $].strip, 350);
                if (results.length == maxRows || cancelled()) break;
            }
        }
        limited = results.length >= maxRows;
        return !limited;
    }

    if (isFile(path))
        visit(path);
    else
    {
        auto pending = [path];
        for (size_t i; i < pending.length && !limited && !cancelled(); ++i)
        {
            try
            {
                foreach (entry; dirEntries(pending[i], SpanMode.shallow, false))
                {
                    if (cancelled()) return "Stopped";
                    if (redirect(entry.name)) continue;
                    if (entry.isDir)
                    {
                        const leaf = baseName(entry.name).toLower;
                        if (leaf == ".git" || leaf == ".dub" || leaf == "node_modules" ||
                            leaf == "__pycache__" || leaf == ".svn") continue;
                        if (pending.length >= 4000) { limited = true; break; }
                        pending ~= entry.name;
                    }
                    else if (entry.isFile)
                    {
                        try { if (!visit(entry.name)) break; }
                        catch (Exception) {} // Skip inaccessible or non-text files.
                    }
                }
            }
            catch (Exception error)
            {
                if (i == 0) throw error;
            }
        }
    }
    if (limited) results ~= "[scan limit reached; narrow the path or query]";
    return results.length ? results.join("\n") : search ? "No matches." : "No files.";
}
