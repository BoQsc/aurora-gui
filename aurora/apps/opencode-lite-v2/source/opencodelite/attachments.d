module opencodelite.attachments;

import opencodelite.messages : Attachment;
import opencodelite.settings : defaultSettingsPath;
import aurorahost.atomic_file : publishFile;
import std.base64 : Base64;
import std.conv : to;
import std.digest.sha : sha256Of;
import std.digest : toHexString;
import std.exception : enforce;
import std.file : exists, getSize, isFile, mkdirRecurse, read;
import std.json : JSONValue;
import std.path : baseName, buildPath, dirName;
import std.string : indexOf, startsWith;
import std.utf : validate;

private enum maxTextBytes = 96_000;
enum maxImageBytes = 5 * 1024 * 1024;
enum maxAttachmentBytes = 8 * 1024 * 1024;
enum maxAttachments = 6;

private string folder()
{
    return buildPath(dirName(defaultSettingsPath()), "attachments");
}

private string kind(const(ubyte)[] data)
{
    const bytes = cast(string) data;
    if (bytes.startsWith("\x89PNG\r\n\x1a\n")) return "image/png";
    if (bytes.startsWith("\xff\xd8\xff")) return "image/jpeg";
    if (bytes.startsWith("GIF87a") || bytes.startsWith("GIF89a")) return "image/gif";
    if (bytes.startsWith("RIFF") && data.length >= 12 && bytes[8 .. 12] == "WEBP")
        return "image/webp";
    enforce(data.length <= maxTextBytes && bytes.indexOf('\0') < 0,
        "Choose a PNG, JPEG, GIF, WebP or UTF-8 file up to 96 KB.");
    try validate(bytes);
    catch (Exception) { throw new Exception("Choose a supported image or UTF-8 text file."); }
    return "text/plain";
}

/// Copy a bounded immutable snapshot, not an absolute path that might point
/// to different content when a queued prompt is finally sent or retried.
Attachment attachFile(string path, in Attachment[] existing = null, bool imageOnly = false)
{
    enforce(existing.length < maxAttachments, "Up to six attachments per message.");
    enforce(exists(path) && isFile(path), "Choose a file to attach.");
    const expected = getSize(path);
    enforce(expected && expected <= maxImageBytes, "Choose a non-empty file up to 5 MB.");
    auto bytes = cast(ubyte[]) read(path, maxImageBytes + 1);
    enforce(bytes.length == expected, "The file size changed. Try again.");
    return snapshot(baseName(path), bytes, existing, imageOnly);
}

Attachment attachReference(string text, in Attachment[] existing)
{
    enforce(text.length, "Empty chats cannot be attached.");
    enforce(text.length <= maxTextBytes, "This chat is over 96 KB. Attach a shorter excerpt.");
    return snapshot("Chat reference.md", cast(const(ubyte)[])text, existing, false);
}

private Attachment snapshot(string name, const(ubyte)[] bytes,
    in Attachment[] existing, bool imageOnly)
{
    enforce(existing.length < maxAttachments, "Up to six attachments per message.");
    enforce(bytes.length && bytes.length <= maxImageBytes, "Attachments must be 5 MB or less.");
    ulong size = bytes.length;
    foreach (ref file; existing) size += file.bytes;
    enforce(size <= maxAttachmentBytes, "Attachments exceed 8 MB.");
    const mime = kind(bytes);
    enforce(!imageOnly || mime.startsWith("image/"), "Choose a supported image.");
    const id = toHexString(sha256Of(bytes)).idup;
    foreach (ref file; existing)
        enforce(file.id != id, "That file is already attached.");
    const dir = folder();
    if (!exists(dir)) mkdirRecurse(dir);
    const target = buildPath(dir, id ~ ".blob");
    if (!exists(target)) publishFile(target, cast(string) bytes, true);
    return Attachment(id, name, mime, cast(int) bytes.length);
}

/// Only the window reads the system clipboard. A controller (including an
/// out-of-process one) can resolve a snapshot ID but cannot request a paste.
string saveScreenshot(const(ubyte)[] bytes)
{
    enforce(bytes.length <= maxImageBytes, "Clipboard image exceeds 5 MB.");
    enforce(kind(bytes) == "image/png", "Clipboard image is not PNG.");
    return snapshot("Clipboard.png", bytes, null, true).id;
}

private string blobPath(string id)
{
    enforce(id.length == 64, "Invalid attachment ID.");
    foreach (ch; id)
        enforce((ch >= '0' && ch <= '9') || (ch >= 'A' && ch <= 'F'), "Invalid attachment ID.");
    return buildPath(folder(), id ~ ".blob");
}

Attachment attachScreenshot(string id, in Attachment[] existing)
{
    auto file = attachFile(blobPath(id), existing, true);
    enforce(file.mime == "image/png" && file.id == id, "Clipboard image changed.");
    file.name = "Clipboard.png";
    return file;
}

private ubyte[] load(in Attachment file)
{
    const path = blobPath(file.id);
    enforce(exists(path) && file.bytes > 0 && file.bytes <= maxImageBytes &&
        getSize(path) == file.bytes, "Attachment missing: " ~ file.name);
    auto bytes = cast(ubyte[]) read(path, maxImageBytes + 1);
    enforce(toHexString(sha256Of(bytes)) == file.id && kind(bytes) == file.mime,
        "Attachment changed: " ~ file.name);
    return bytes;
}

JSONValue attachedContent(string prompt, in Attachment[] files, bool includeImages)
{
    JSONValue[] images;
    enforce(files.length <= maxAttachments, "Up to six attachments per message.");
    long bytes;
    foreach (ref file; files)
    {
        bytes += file.bytes;
        enforce(file.bytes > 0 && bytes <= maxAttachmentBytes, "Invalid attachment size.");
        if (file.mime == "text/plain")
        {
            try
                prompt ~= "\n\n--- Attached file: " ~ file.name ~ " ---\n" ~
                    cast(string) load(file) ~ "\n--- End of file ---";
            catch (Exception problem)
            {
                if (includeImages) throw problem;
                prompt ~= "\n[Earlier attachment unavailable: " ~ file.name ~ "]";
            }
        }
        else if (includeImages)
        {
            JSONValue image, url;
            url["url"] = "data:" ~ file.mime ~ ";base64," ~ Base64.encode(load(file));
            image["type"] = "image_url";
            image["image_url"] = url;
            images ~= image;
            prompt ~= "\n[Image " ~ to!string(images.length) ~ ": " ~ file.name ~ "]";
        }
        else prompt ~= "\n[Earlier image: " ~ file.name ~ "]";
    }
    if (!images.length) return JSONValue(prompt);
    JSONValue text;
    text["type"] = "text";
    text["text"] = prompt;
    return JSONValue([text] ~ images);
}
