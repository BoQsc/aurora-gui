module auroraopencode.symbolarchive;

import auroraopencode.storagehealth : availableStorageBytes,optionalStorageFits,symbolCacheBudgetBytes;
import std.algorithm : sort;
import std.digest : toHexString;
import std.digest.sha : sha256Of;
import std.file : copy,dirEntries,exists,getSize,isSymlink,mkdirRecurse,read,remove,rename,SpanMode,timeLastModified,write;
import std.path : baseName,buildPath,dirName;
import std.uuid : randomUUID;

/// One immutable symbol object per build, shared by disposable app profiles.
/// Profile archives remain independent directory entries, so pruning the pool
/// never removes a profile's crash evidence or aliases the compiler's live PDB.
bool archiveSharedSymbols(string source,string archive,string pool,
    ulong budget=symbolCacheBudgetBytes)
{
    if(exists(archive))return true;
    const size=getSize(source);
    if(size>budget || !optionalStorageFits(availableStorageBytes(pool),size))return false;
    if(exists(pool) && isSymlink(pool))throw new Exception("Symbol pool redirects storage");
    mkdirRecurse(pool);mkdirRecurse(dirName(archive));
    auto bytes=read(source);
    const objectName=sha256Of(bytes).toHexString().idup~".pdb";
    const object=buildPath(pool,objectName);
    if(!exists(object))
    {
        string[] older;ulong total;
        foreach(entry;dirEntries(pool,"*.pdb",SpanMode.shallow))
        {
            const name=baseName(entry.name);
            if(name.length!=68 || !entry.isFile || isSymlink(entry.name))continue;
            bool digest=true;foreach(c;name[0..64])digest=digest && ((c>='0'&&c<='9')||(c>='A'&&c<='F')||(c>='a'&&c<='f'));
            if(!digest)continue;
            total+=entry.size;older~=entry.name;
        }
        older.sort!((a,b)=>timeLastModified(a)<timeLastModified(b));
        foreach(path;older)
        {
            if(total<=budget-size)break;
            const retired=getSize(path);remove(path);total-=retired;
        }
        if(total>budget-size)return false;
        const temporary=object~"."~randomUUID().toString()~".tmp";
        scope(exit)if(exists(temporary))remove(temporary);
        write(temporary,bytes);
        try rename(temporary,object);
        catch(Exception error){if(!exists(object))throw error;}
    }
    version(Windows)
    {
        import core.sys.windows.windows : CreateHardLinkW;
        import std.utf : toUTF16z;
        if(CreateHardLinkW(toUTF16z(archive),toUTF16z(object),null))return true;
    }
    else version(Posix)
    {
        import core.sys.posix.unistd : link;
        import std.string : toStringz;
        if(link(object.toStringz,archive.toStringz)==0)return true;
    }
    // Cross-volume archives still retain evidence, subject to the same reserve.
    if(!optionalStorageFits(availableStorageBytes(dirName(archive)),size))return false;
    copy(object,archive);return true;
}
