module auroraopencode.storagehealth;

import std.format : format;
import std.file : exists, getSize, isDir;
import std.path : dirName;

enum ulong storageGiB = 1024UL * 1024 * 1024;
enum ulong storageWarningFreeBytes = 20 * storageGiB;
enum ulong storageReserveBytes = 5 * storageGiB;
enum ulong recoveryJournalWarningBytes = 512UL * 1024 * 1024;
enum ulong symbolCacheBudgetBytes = 256UL * 1024 * 1024;

struct StorageHealth
{
    bool measured, critical;
    ulong availableBytes, journalBytes;
    string message;
}

StorageHealth assessStorage(ulong availableBytes, ulong journalBytes)
{
    StorageHealth result;
    result.measured=true;result.availableBytes=availableBytes;result.journalBytes=journalBytes;
    result.critical=availableBytes<storageReserveBytes;
    if(availableBytes<storageWarningFreeBytes)
        result.message=format("%s: %.1f GiB free; warning below 20 GiB, reserve 5 GiB.",
            result.critical?"Storage critical":"Storage warning",cast(double)availableBytes/storageGiB);
    if(journalBytes>recoveryJournalWarningBytes)
        result.message~=(result.message.length?"  ":"")~format(
            "Recovery journal %.1f GiB exceeds its 512 MiB warning budget; chat history is retained.",
            cast(double)journalBytes/storageGiB);
    return result;
}

ulong availableStorageBytes(string path)
{
    while(!exists(path))
    {
        const parent=dirName(path);
        if(parent==path)throw new Exception("Storage volume could not be located");
        path=parent;
    }
    if(!isDir(path))path=dirName(path);
    version(Windows)
    {
        import core.sys.windows.windows : GetDiskFreeSpaceExW, ULARGE_INTEGER;
        import std.utf : toUTF16z;
        ULARGE_INTEGER available,total,free;
        if(!GetDiskFreeSpaceExW(toUTF16z(path),&available,&total,&free))
            throw new Exception("Storage free-space measurement failed");
        return available.QuadPart;
    }
    else version(Posix)
    {
        import core.sys.posix.sys.statvfs : statvfs,statvfs_t;
        import std.string : toStringz;
        statvfs_t info;
        if(statvfs(path.toStringz,&info)!=0)throw new Exception("Storage free-space measurement failed");
        return cast(ulong)info.f_bavail*info.f_frsize;
    }
    else throw new Exception("Storage free-space measurement is unavailable");
}

StorageHealth inspectStorage(string directory,string journal)
{
    try return assessStorage(availableStorageBytes(directory),exists(journal)?getSize(journal):0);
    catch(Exception error)
    {
        StorageHealth result;result.message="Storage monitoring unavailable: "~error.msg;return result;
    }
}

/// Optional generated files yield to the drive reserve; conversation writes do
/// not acquire a new admission gate.
bool optionalStorageFits(ulong availableBytes,ulong plannedBytes)
{
    return availableBytes>=storageReserveBytes && plannedBytes<=availableBytes-storageReserveBytes;
}
