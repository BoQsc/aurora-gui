module opencodelite.checkpoints;

import aurorahost.atomic_file : readPublishedText, publishFile;
import opencodelite.changes : ChangeSet, FileChange, diffText;
import opencodelite.settings : defaultSettingsPath, sameWorkspace;
import opencodelite.workspace : workspacePath;
import std.conv : to;
import std.datetime : Clock;
import std.digest : toHexString;
import std.digest.sha : sha256Of;
import std.exception : enforce;
import std.file : exists, getSize, mkdirRecurse, remove;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath, dirName;
import std.string : toLower;

struct Checkpoint
{
    string label;
    size_t position;
}

private struct RecordedEdit
{
    FileChange file;
    bool reverse;
}

/// Marks index an opt-in journal of Lite's approved text edits in one
/// workspace. No directory scan, shell output, or unrelated files are saved.
struct Checkpoints
{
    string root;
    Checkpoint[] marks;
    private RecordedEdit[] _edits;
    private string _path;
    private enum maxBytes = 8 * 1024 * 1024;
    private enum keep = 5;

    static Checkpoints open(string folder)
    {
        Checkpoints result;
        result.root = folder;
        if (!folder.length) return result;
        const id = toHexString(sha256Of(folder.toLower));
        result._path = buildPath(dirName(defaultSettingsPath()), "checkpoints", id ~ ".json");
        if (!exists(result._path)) return result;
        enforce(getSize(result._path) <= maxBytes, "Checkpoint file is too large.");
        const doc = parseJSON(readPublishedText(result._path));
        enforce(sameWorkspace(doc["root"].str, folder), "This checkpoint belongs to a different project.");
        foreach (ref row; doc["edits"].array)
        {
            enforce(row.type == JSONType.array && row.array.length == 5, "Invalid checkpoint record.");
            result._edits ~= RecordedEdit(FileChange(row[0].str, row[1].str, row[2].str,
                row[3].boolean), row[4].boolean);
        }
        foreach (ref row; doc["marks"].array)
        {
            enforce(row.type == JSONType.array && row.array.length == 2 &&
                row[1].integer >= 0 && row[1].integer <= result._edits.length &&
                result.marks.length < keep, "Invalid checkpoint.");
            result.marks ~= Checkpoint(row[0].str, cast(size_t)row[1].integer);
        }
        return result;
    }

    private void save()
    {
        JSONValue doc;
        JSONValue[] edits, entries;
        foreach (ref item; _edits)
        {
            auto f = item.file;
            edits ~= JSONValue([JSONValue(f.relative), JSONValue(f.before), JSONValue(f.after),
                JSONValue(f.existed), JSONValue(item.reverse)]);
        }
        foreach (ref mark; marks)
            entries ~= JSONValue([JSONValue(mark.label), JSONValue(cast(long)mark.position)]);
        doc["root"] = root;
        doc["marks"] = entries;
        doc["edits"] = edits;
        const data = doc.toString();
        enforce(data.length <= maxBytes, "Checkpoint history is full. Clear it to start a new one.");
        if (!exists(dirName(_path))) mkdirRecurse(dirName(_path));
        publishFile(_path, data, true);
    }

    void mark(string title)
    {
        enforce(_path.length, "Choose a project folder first.");
        auto next = this;
        next.marks = marks.dup;
        // A second click without any edits updates the current label.
        if (marks.length && marks[$ - 1].position == _edits.length)
            --next.marks.length;
        if (next.marks.length == keep)
        {
            next.marks = next.marks[1 .. $];
            const base = next.marks[0].position;
            next._edits = next._edits[base .. $];
            foreach (ref point; next.marks) point.position -= base;
        }
        const stamp = Clock.currTime().toString();
        next.marks ~= Checkpoint(stamp[0 .. 17] ~ " · " ~ title, next._edits.length);
        next.save();
        this = next;
    }

    void record(in ChangeSet edit, bool reverse = false)
    {
        if (!marks.length || !edit.files.length || !sameWorkspace(edit.root, root)) return;
        auto next = this;
        foreach (ref file; edit.files) next._edits ~= RecordedEdit(file, reverse);
        next.save();
        this = next;
    }

    /// Collapse successive edits of the same file. A discontinuity means an
    /// intervening external edit, which must never be overwritten by restore.
    ChangeSet review(size_t index)
    {
        enforce(index < marks.length, "Checkpoint is no longer available.");
        ChangeSet result;
        result.root = root;
        result.summary = "Return to " ~ marks[index].label;
        FileChange[string] merged;
        bool[string] present;
        string[] order;
        foreach (ref edit; _edits[marks[index].position .. $])
        {
            const f = edit.file;
            const key = workspacePath(root, f.relative).toLower;
            const before = edit.reverse ? f.after : f.before;
            const after = edit.reverse ? f.before : f.after;
            const existed = edit.reverse || f.existed;
            if (auto old = key in merged)
            {
                enforce(present[key] == existed && old.after == before,
                    "An external edit interrupted the changes to " ~ f.relative);
                old.after = after;
            }
            else
            {
                order ~= key;
                merged[key] = FileChange(f.relative, before, after, existed);
            }
            present[key] = !edit.reverse || f.existed;
        }
        foreach (key; order)
        {
            auto change = merged[key];
            if (!present[key] && !change.existed) continue;
            enforce(present[key], "An undo removed " ~ change.relative ~ " after this checkpoint.");
            if (change.existed && change.before == change.after) continue;
            result.files ~= change;
            result.preview ~= (change.existed ? "Restore " : "Remove new file ") ~ change.relative ~
                "\n" ~ diffText(change.after, change.before) ~ "\n\n";
            enforce(result.preview.length <= 384_000, "Restore is too large to review at once.");
        }
        enforce(result.files.length, "No Lite file changes since this checkpoint.");
        return result;
    }

    void restore(size_t index, in ChangeSet reviewed)
    {
        auto actual = review(index);
        enforce(actual == reviewed, "Checkpoint changed. Review it again.");
        actual.commit(true);
        auto next = this;
        next._edits = _edits[0 .. marks[index].position];
        next.marks = marks[0 .. index + 1];
        try next.save();
        catch (Exception problem)
        {
            actual.commit();
            throw problem;
        }
        this = next;
    }

    void clear()
    {
        if (_path.length && exists(_path)) remove(_path);
        marks = null;
        _edits = null;
    }
}
