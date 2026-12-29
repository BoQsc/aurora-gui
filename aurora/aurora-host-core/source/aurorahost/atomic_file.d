module aurorahost.atomic_file;

import core.sys.windows.windows : CloseHandle, CreateFileW, FILE_ATTRIBUTE_NORMAL,
    FILE_SHARE_DELETE, FILE_SHARE_READ, FILE_SHARE_WRITE, GENERIC_READ, GetFileSizeEx,
    GetLastError, INVALID_HANDLE_VALUE, LARGE_INTEGER, MOVEFILE_REPLACE_EXISTING,
    MoveFileExW, MoveFileW, OPEN_EXISTING, ReadFile, ERROR_ACCESS_DENIED,
    ERROR_SHARING_VIOLATION, CREATE_NEW, GENERIC_WRITE, WriteFile;
import core.thread : Thread;
import core.time : msecs;
import std.exception : enforce;
import std.file : FileException, exists, remove, write;
import std.utf : toUTF16z, validate;
import std.uuid : randomUUID;

/// Read the revision opened here while allowing a writer to publish the next
/// one. Windows requires delete sharing even for an atomic replacement.
immutable(ubyte)[] readPublishedBytes(string path)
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
    import std.array : uninitializedArray;
    auto data = uninitializedArray!(ubyte[])(cast(size_t) size.QuadPart);
    uint count;
    if (data.length && !ReadFile(file, data.ptr, cast(uint) data.length, &count, null))
        throw new FileException(path);
    if (count != data.length) throw new FileException(path, "Incomplete document");
    return cast(immutable(ubyte)[]) data;
}

string readPublishedText(string path)
{
    const data = cast(string) readPublishedBytes(path);
    validate(data);
    return data;
}

/// Publish a complete document with one same-directory rename. Each writer
/// owns its staging file. Create-only mode also checks at the point of commit.
void publishFile(string path, string source, bool replaceExisting)
{
    const temp = path ~ "." ~ randomUUID().toString() ~ ".tmp";
    scope (failure) if (exists(temp)) remove(temp);
    write(temp, source);
    publishStaged(path, temp, replaceExisting);
}

/// Publish pre-encoded text fragments without allocating another copy of a
/// large document. Combine small pieces to avoid one syscall per JSON field.
void publishParts(string path, scope const(string)[] parts)
{
    const temp = path ~ "." ~ randomUUID().toString() ~ ".tmp";
    auto file = CreateFileW(toUTF16z(temp), GENERIC_WRITE, 0, null,
        CREATE_NEW, FILE_ATTRIBUTE_NORMAL, null);
    if (file == INVALID_HANDLE_VALUE) throw new FileException(temp);
    scope (failure) if (exists(temp)) remove(temp);
    {
        scope (exit) CloseHandle(file);
        void send(const(char)[] data)
        {
            if (!data.length) return;
            uint written;
            if (data.length > uint.max ||
                !WriteFile(file, data.ptr, cast(uint) data.length, &written, null) ||
                written != data.length)
                throw new FileException(temp, "Incomplete document write");
        }
        char[32768] buffer = void;
        size_t used;
        foreach (part; parts)
        {
            if (part.length > buffer.length - used)
            {
                send(buffer[0 .. used]);
                used = 0;
            }
            if (part.length >= buffer.length) send(part);
            else
            {
                buffer[used .. used + part.length] = part[];
                used += part.length;
            }
        }
        send(buffer[0 .. used]);
    }
    publishStaged(path, temp, true);
}

private void publishStaged(string path, string temp, bool replaceExisting)
{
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
