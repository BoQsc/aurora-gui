module storage_budget_contracts;

import auroraopencode.storagehealth;
import auroraopencode.symbolarchive;
import std.file : mkdirRecurse,read,remove,write,exists,tempDir,dirEntries,SpanMode;
import std.path : buildPath;
import std.stdio : writeln;
import std.uuid : randomUUID;
import std.algorithm : canFind;

int main()
{
    assert(!assessStorage(25*storageGiB,0).message.length);
    assert(assessStorage(19*storageGiB,0).message.canFind("Storage warning"));
    assert(assessStorage(4*storageGiB,0).critical);
    assert(!assessStorage(5*storageGiB,0).critical);
    assert(assessStorage(25*storageGiB,storageGiB).message.canFind("warning budget"));
    assert(!optionalStorageFits(4*storageGiB,1));
    assert(!optionalStorageFits(6*storageGiB,2*storageGiB));
    assert(optionalStorageFits(6*storageGiB,storageGiB));
    const root=buildPath(tempDir(),"aurora-symbol-budget-"~randomUUID().toString());mkdirRecurse(root);
    const source=buildPath(root,"current.pdb"),pool=buildPath(root,"pool");write(source,"original immutable build symbols");
    const first=buildPath(root,"profile-one","old.pdb"),second=buildPath(root,"profile-two","old.pdb");
    assert(archiveSharedSymbols(source,first,pool,256));
    assert(archiveSharedSymbols(source,second,pool,256));
    size_t objects;foreach(e;dirEntries(pool,"*.pdb",SpanMode.shallow))++objects;
    assert(objects==1,"Disposable profiles copied another symbol pool object");
    version(Windows)
    {
        import core.sys.windows.windows;
        import std.utf : toUTF16z;
        auto handle=CreateFileW(toUTF16z(first),0,FILE_SHARE_READ|FILE_SHARE_WRITE|FILE_SHARE_DELETE,null,OPEN_EXISTING,0,null);
        assert(handle!=INVALID_HANDLE_VALUE);scope(exit)CloseHandle(handle);
        BY_HANDLE_FILE_INFORMATION info;assert(GetFileInformationByHandle(handle,&info));
        assert(info.nNumberOfLinks>=3,"Profiles allocated separate physical PDB copies");
    }
    write(source,"new compiler output replaces the old symbols");
    assert(cast(string)read(first)=="original immutable build symbols","Rebuild overwrote archived symbols");
    assert(!archiveSharedSymbols(source,buildPath(root,"oversized","copy.pdb"),pool,1));
    assert(!exists(buildPath(root,"oversized","copy.pdb")),"Symbol budget was bypassed");
    assert(archiveSharedSymbols(source,buildPath(root,"new-build","copy.pdb"),pool,64));
    assert(cast(string)read(second)=="original immutable build symbols","Pool retention destroyed profile crash evidence");
    writeln("PASS storage warnings, critical reserve, allocation admission, physical symbol deduplication, immutable crash history and cache budget");
    return 0;
}
