module aurorahost.atomic_file;

import core.sys.windows.windows : CloseHandle, CreateFileW, FILE_ATTRIBUTE_NORMAL,
    FILE_SHARE_DELETE, FILE_SHARE_READ, FILE_SHARE_WRITE, GENERIC_READ, GetFileSizeEx,
    GetLastError, INVALID_HANDLE_VALUE, LARGE_INTEGER, MOVEFILE_REPLACE_EXISTING,
    MoveFileExW, MoveFileW, OPEN_EXISTING, ReadFile, ERROR_ACCESS_DENIED,
    ERROR_SHARING_VIOLATION;
import core.thread : Thread;
import core.time : msecs;
import std.exception : enforce;
import std.file : FileException, exists, remove, write;
import std.utf : toUTF16z, validate;
import std.uuid : randomUUID;

/// Read the revision opened here while allowing a writer to publish the next
/// one. Windows requires delete sharing even for an atomic replacement.
string readPublishedText(string path)
{
    auto file = CreateFileW(toUTF16z(path), GENERIC_READ,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null,
        OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
    if (file == INVALID_HANDLE_VALUE) throw new FileException(path);
    scope (exit) CloseHandle(file);
    LARGE_INTEGER size;
    if (!GetFileSizeEx(file, &size)) throw new FileException(path);
    if (size.QuadPart < 0 || size.QuadPart > uint.max)
        throw new FileException(path, "Invalid document size");
    auto data = new char[cast(size_t) size.QuadPart];
    uint count;
    if (data.length && !ReadFile(file, data.ptr, cast(uint) data.length, &count, null))
        throw new FileException(path);
    if (count != data.length) throw new FileException(path, "Incomplete document");
    validate(data);
    return cast(string) data;
}

/// Publish a complete document with one same-directory rename. Each writer
/// owns its staging file. Create-only mode also checks at the point of commit.
void publishFile(string path, string source, bool replaceExisting)
{
    const temp = path ~ "." ~ randomUUID().toString() ~ ".tmp";
    scope (failure) if (exists(temp)) remove(temp);
    write(temp, source);
    if (!replaceExisting)
    {
        enforce(MoveFileW(toUTF16z(temp), toUTF16z(path)) != 0,
            "Cannot create file. Choose an unused path.");
        return;
    }
    // Other readers may omit FILE_SHARE_DELETE. Retry a transient conflict
    // without throwing across a private runtime on every failed attempt.
    const from = toUTF16z(temp);
    const to = toUTF16z(path);
    foreach (attempt; 0 .. 3)
    {
        if (MoveFileExW(from, to, MOVEFILE_REPLACE_EXISTING)) return;
        const code = GetLastError();
        if (attempt == 2 || (code != ERROR_SHARING_VIOLATION && code != ERROR_ACCESS_DENIED))
            throw new FileException(path, code);
        Thread.sleep(1.msecs);
    }
}
