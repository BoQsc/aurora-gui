module opencodelite.changes;

import aurorahost.atomic_file : publishFile;
import opencodelite.workspace : checkedText, workspacePath;
import std.algorithm.comparison : min;
import std.conv : to;
import std.exception : enforce;
import std.file : exists, mkdirRecurse, remove;
import std.path : dirName;
import std.string : endsWith, indexOf, join, replace, split, splitLines, startsWith,
    strip, toLower;

private enum maxChangeBytes = 1_000_000;
private enum maxReviewBytes = 96_000;

struct FileChange
{
    string relative;
    string before, after;
    bool existed;
}

struct ChangeSet
{
    string root;
    string summary;
    string preview;
    FileChange[] files;

    private FileChange load(string relative)
    {
        enforce(relative.strip.length, "A relative file path is required.");
        const path = workspacePath(root, relative);
        foreach (ref file; files)
            enforce(workspacePath(root, file.relative).toLower != path.toLower,
                "Combine hunks for a file in one section.");
        enforce(files.length < 16, "Split the patch into at most 16 files.");
        FileChange result;
        result.relative = relative;
        result.existed = exists(path);
        if (result.existed) result.before = checkedText(path, maxChangeBytes);
        return result;
    }

    private void add(FileChange file, string review)
    {
        enforce(file.after.indexOf('\0') < 0, "Binary changes are not supported.");
        enforce(file.after.length <= maxChangeBytes,
            "The edited file would be too large to review and undo.");
        enforce(!file.existed || file.before != file.after, "No changes to " ~ file.relative);
        size_t bytes = file.before.length + file.after.length;
        foreach (ref other; files) bytes += other.before.length + other.after.length;
        enforce(bytes <= maxChangeBytes * 2, "Change too large. Split it into smaller edits.");
        enforce(preview.length + review.length <= maxReviewBytes,
            "Change too large to review. Use smaller targeted edits.");
        files ~= file;
        preview ~= (preview.length ? "\n\n" : "") ~ review;
    }

    string review() const
    {
        return summary ~ "\n" ~ root ~ "\n\n" ~ preview;
    }

    private void check(ref const FileChange file, bool undo) const
    {
        const path = workspacePath(root, file.relative);
        const present = undo || file.existed;
        enforce(exists(path) == present &&
            (!present || checkedText(path, maxChangeBytes) == (undo ? file.after : file.before)),
            "File changed since review: " ~ file.relative ~ ". Read it again before editing.");
    }

    private void apply(ref const FileChange file, bool undo) const
    {
        check(file, undo);
        const path = workspacePath(root, file.relative);
        if (undo && !file.existed)
        {
            remove(path);
            return;
        }
        if (!exists(dirName(path))) mkdirRecurse(dirName(path));
        publishFile(path, undo ? file.before : file.after, undo || file.existed);
    }

    /// Check the entire batch before touching anything. A late I/O conflict
    /// rolls back only files still matching this operation's output.
    void commit(bool undo = false) const
    {
        foreach (ref file; files) check(file, undo);
        size_t applied;
        try
        {
            foreach (ref file; files)
            {
                apply(file, undo);
                ++applied;
            }
        }
        catch (Exception error)
        {
            string[] unrecovered;
            while (applied)
            {
                ref file = files[--applied];
                try apply(file, !undo);
                catch (Exception) unrecovered ~= file.relative;
            }
            if (unrecovered.length)
                throw new Exception(error.msg ~ "\nCould not roll back: " ~ unrecovered.join(", "));
            throw error;
        }
    }
}

package string diffText(string before, string after)
{
    auto oldLines = before.split("\n");
    auto newLines = after.split("\n");
    size_t start;
    while (start < min(oldLines.length, newLines.length) &&
        oldLines[start] == newLines[start]) ++start;
    size_t oldEnd = oldLines.length, newEnd = newLines.length;
    while (oldEnd > start && newEnd > start && oldLines[oldEnd - 1] == newLines[newEnd - 1])
    {
        --oldEnd;
        --newEnd;
    }
    string[] lines = ["@@ line " ~ to!string(start + 1) ~ " @@"];
    if (start) lines ~= "  " ~ oldLines[start - 1];
    if (before.length)
        foreach (line; oldLines[start .. oldEnd]) lines ~= "- " ~ line;
    if (after.length)
        foreach (line; newLines[start .. newEnd]) lines ~= "+ " ~ line;
    if (oldEnd < oldLines.length) lines ~= "  " ~ oldLines[oldEnd];
    return lines.join("\n");
}

ChangeSet writeChange(string root, string relative, string text)
{
    auto change = ChangeSet(root);
    auto file = change.load(relative);
    file.after = text;
    change.summary = (file.existed ? "Overwrite " : "Create ") ~ relative;
    change.add(file, diffText(file.before, file.after));
    return change;
}

ChangeSet editChange(string root, string relative, string oldText, string newText, bool all)
{
    enforce(oldText.length, "old_text is required.");
    auto change = ChangeSet(root);
    auto file = change.load(relative);
    enforce(file.existed, "File not found.");
    // Providers frequently send LF even when the file is saved as CRLF.
    if (file.before.indexOf("\r\n") >= 0)
    {
        oldText = oldText.replace("\r\n", "\n").replace("\n", "\r\n");
        newText = newText.replace("\r\n", "\n").replace("\n", "\r\n");
    }
    size_t count;
    for (auto at = file.before.indexOf(oldText); at >= 0;
        at = file.before.indexOf(oldText, cast(size_t) at + oldText.length))
        ++count;
    enforce(count > 0, "old_text was not found in " ~ relative);
    enforce(count == 1 || all, "old_text matched " ~ to!string(count) ~
        " times; add more context or set replace_all.");
    enforce(newText.length <= maxChangeBytes / count, "Replacement too large.");
    file.after = file.before.replace(oldText, newText);
    change.summary = "Edit " ~ relative ~ " (" ~ to!string(count) ~
        (count == 1 ? " replacement)" : " replacements)");
    change.add(file, diffText(file.before, file.after));
    return change;
}

private string applyHunks(string before, string[] patch)
{
    const eol = before.indexOf("\r\n") >= 0 ? "\r\n" : "\n";
    auto lines = before.splitLines;
    string[] updated;
    size_t cursor;
    size_t pos;
    while (pos < patch.length)
    {
        enforce(patch[pos].startsWith("@@"), "Expected @@ before each patch hunk.");
        ++pos;
        string[] oldLines, newLines;
        bool atEnd;
        while (pos < patch.length && !patch[pos].startsWith("@@"))
        {
            const line = patch[pos++];
            if (line == "*** End of File")
            {
                atEnd = true;
                break;
            }
            enforce(line.length && (line[0] == ' ' || line[0] == '-' || line[0] == '+'),
                "Prefix patch lines with a space, - or +.");
            if (line[0] != '+') oldLines ~= line[1 .. $];
            if (line[0] != '-') newLines ~= line[1 .. $];
        }
        enforce(oldLines.length > 0 || !lines.length, "Include context for insertions.");
        size_t found = size_t.max;
        for (size_t i = cursor; i + oldLines.length <= lines.length; ++i)
        {
            if (atEnd && i + oldLines.length != lines.length) continue;
            if (lines[i .. i + oldLines.length] != oldLines) continue;
            enforce(found == size_t.max, "Ambiguous hunk. Include more context.");
            found = i;
        }
        enforce(found != size_t.max, "Patch context not found. Read the file again.");
        updated ~= lines[cursor .. found];
        updated ~= newLines;
        cursor = found + oldLines.length;
    }
    updated ~= lines[cursor .. $];
    return updated.join(eol) ~ (updated.length && before.endsWith("\n") ? eol : "");
}

/// Use Pro's contextual patch format. Only adds and updates are supported.
/// Moves and deletions must never be smuggled through as an update.
ChangeSet patchChange(string root, string patch)
{
    enforce(patch.length <= maxReviewBytes, "Split the patch into smaller changes.");
    auto lines = patch.strip.splitLines;
    enforce(lines.length >= 4 && lines[0] == "*** Begin Patch" && lines[$ - 1] == "*** End Patch",
        "Use *** Begin Patch and *** End Patch.");
    auto change = ChangeSet(root);
    size_t pos = 1;
    while (pos < lines.length - 1)
    {
        const start = pos;
        const header = lines[pos++];
        const create = header.startsWith("*** Add File:");
        enforce(create || header.startsWith("*** Update File:"),
            "Only *** Add File: and *** Update File: are supported.");
        auto file = change.load(header[header.indexOf(':') + 1 .. $].strip);
        enforce(create != file.existed, create ? "File already exists." : "File not found.");
        const first = pos;
        while (pos < lines.length - 1 &&
            (!lines[pos].startsWith("*** ") || lines[pos] == "*** End of File")) ++pos;
        enforce(pos > first, "Empty file section.");
        if (create)
        {
            string[] body;
            foreach (line; lines[first .. pos])
            {
                enforce(line.startsWith("+"), "New file lines must start with +.");
                body ~= line[1 .. $];
            }
            file.after = body.join("\n") ~ "\n";
        }
        else file.after = applyHunks(file.before, lines[first .. pos]);
        change.add(file, lines[start .. pos].join("\n"));
    }
    change.summary = "Patch " ~ (change.files.length == 1 ? change.files[0].relative :
        to!string(change.files.length) ~ " files");
    return change;
}
