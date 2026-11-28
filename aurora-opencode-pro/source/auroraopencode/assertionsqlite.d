module auroraopencode.assertionsqlite;

import auroraopencode.nativeio : NativeCancel,checkNativeCancellation;
import std.algorithm : canFind;
import std.conv : to;
import std.exception : enforce,collectException;
import std.file : exists,getSize,mkdirRecurse,rmdirRecurse,tempDir,timeLastModified;
import std.json : JSONValue,JSONType;
import std.math : isFinite;
import std.path : absolutePath,buildNormalizedPath,buildPath,dirSeparator;
import std.stdio : File;
import std.string : fromStringz,strip,toLower,toStringz,indexOf,startsWith;
import std.uuid : randomUUID;

private alias Db=void*;
private alias Stmt=void*;
private alias Authorizer=extern(C) int function(void*,int,const(char)*,const(char)*,const(char)*,const(char)*);
private alias Progress=extern(C) int function(void*);

/// Load the OS SQLite implementation; never install or execute a helper script.
private struct Sqlite
{
    void* library;
    extern(C) int function(const(char)*,Db*,int,const(char)*) open;
    extern(C) int function(Db) close;
    extern(C) const(char)* function(Db) error;
    extern(C) int function(Db,const(char)*,int,Stmt*,const(char)**) prepare;
    extern(C) int function(Stmt) readonly;
    extern(C) int function(Stmt) step;
    extern(C) int function(Stmt) finalize;
    extern(C) int function(Stmt) columns;
    extern(C) int function(Stmt,int) columnType;
    extern(C) long function(Stmt,int) columnInt;
    extern(C) double function(Stmt,int) columnReal;
    extern(C) const(char)* function(Stmt,int) columnText;
    extern(C) const(void)* function(Stmt,int) columnBlob;
    extern(C) int function(Stmt,int) columnBytes;
    extern(C) int function(Stmt) parameters;
    extern(C) int function(Stmt,int) bindNull;
    extern(C) int function(Stmt,int,long) bindInt;
    extern(C) int function(Stmt,int,double) bindReal;
    extern(C) int function(Stmt,int,const(char)*,int,void*) bindText;
    extern(C) int function(Db,Authorizer,void*) authorize;
    extern(C) void function(Db,int,Progress,void*) progress;

    void load()
    {
        version(Windows)
        {
            import core.sys.windows.windows : LoadLibraryExW,GetProcAddress,FreeLibrary;
            import std.utf : toUTF16z;
            library=cast(void*)LoadLibraryExW("winsqlite3.dll".toUTF16z,null,0x00000800); // system directory only
        }
        else
        {
            import core.sys.posix.dlfcn : dlopen,RTLD_NOW,RTLD_LOCAL;
            version(OSX) library=dlopen("/usr/lib/libsqlite3.dylib",RTLD_NOW|RTLD_LOCAL);
            else library=dlopen("libsqlite3.so.0",RTLD_NOW|RTLD_LOCAL);
        }
        enforce(library !is null,"Native SQLite runtime unavailable; use an existing command check instead.");
        void* symbol(string name)
        {
            version(Windows) { import core.sys.windows.windows : GetProcAddress,HMODULE; return cast(void*)GetProcAddress(cast(HMODULE)library,name.toStringz); }
            else { import core.sys.posix.dlfcn : dlsym; return dlsym(library,name.toStringz); }
        }
        foreach(pair; ["open:sqlite3_open_v2","close:sqlite3_close","error:sqlite3_errmsg","prepare:sqlite3_prepare_v2",
            "readonly:sqlite3_stmt_readonly","step:sqlite3_step","finalize:sqlite3_finalize","columns:sqlite3_column_count",
            "columnType:sqlite3_column_type","columnInt:sqlite3_column_int64","columnReal:sqlite3_column_double",
            "columnText:sqlite3_column_text","columnBlob:sqlite3_column_blob","columnBytes:sqlite3_column_bytes",
            "parameters:sqlite3_bind_parameter_count","bindNull:sqlite3_bind_null","bindInt:sqlite3_bind_int64",
            "bindReal:sqlite3_bind_double","bindText:sqlite3_bind_text","authorize:sqlite3_set_authorizer","progress:sqlite3_progress_handler"])
        {
            import std.string : split;
            const parts=pair.split(":");
            // Each API has its own C signature; resolve without a static linker dependency.
            resolveSymbol: switch(parts[0])
            {
                static foreach(field; ["open","close","error","prepare","readonly","step","finalize","columns",
                    "columnType","columnInt","columnReal","columnText","columnBlob","columnBytes","parameters",
                    "bindNull","bindInt","bindReal","bindText","authorize","progress"])
                {
                    case field: mixin(field~" = cast(typeof("~field~")) symbol(parts[1]); enforce("~field~" !is null, \"SQLite API unavailable: \"~parts[1]);"); break resolveSymbol;
                }
                default: assert(0);
            }
        }
    }
    void unload()
    {
        if(library is null)return;
        version(Windows) { import core.sys.windows.windows : FreeLibrary,HMODULE; FreeLibrary(cast(HMODULE)library); }
        else { import core.sys.posix.dlfcn : dlclose; dlclose(library); }
        library=null;
    }
}

// Only SELECT/read operations and pure built-in functions are permitted.
// stmt_readonly alone also accepts ATTACH and transaction control:
// https://sqlite.org/c3ref/stmt_readonly.html
private extern(C) int selectOnly(void*,int action,const(char)*,const(char)* functionName,const(char)*,const(char)*) nothrow
{
    if(action==20 || action==21 || action==33)return 0; // READ, SELECT, RECURSIVE
    if(action==31 && functionName !is null)
    {
        try
        {
            const name=fromStringz(functionName).toLower;
            if(["count","sum","total","avg","min","max","length","octet_length","lower","upper","coalesce","ifnull","nullif",
                "abs","round","typeof","quote","hex","substr","substring","trim","ltrim","rtrim","replace","instr","unicode","char",
                "like","glob","json","json_valid","json_extract","json_type","json_array_length","json_quote","json_group_array",
                "json_group_object","group_concat","string_agg"].canFind(name))return 0;
        }
        catch(Throwable) {}
    }
    return 1; // SQLITE_DENY
}

private struct Cancellation { NativeCancel cancelled; }
/// Missing runtime is an unavailable tool capability, not a false data assertion.
void validateNativeSqliteRuntime()
{
    Sqlite api;scope(exit)api.unload();api.load();
}

private extern(C) int onProgress(void* context) nothrow
{
    try { auto state=cast(Cancellation*)context; return state.cancelled !is null && state.cancelled() ? 1 : 0; }
    catch(Throwable) { return 1; }
}

private void copySnapshot(string source,string target,NativeCancel cancelled)
{
    const size=getSize(source);const modified=timeLastModified(source);
    auto input=File(source,"rb"),output=File(target,"wb");
    ubyte[64*1024] buffer;ulong copied;
    while(!input.eof()) { checkNativeCancellation(cancelled); auto bytes=input.rawRead(buffer[]);enforce(bytes.length<=size-copied,"SQLite input grew while copying.");output.rawWrite(bytes);copied+=bytes.length; }
    enforce(copied==size && getSize(source)==size && timeLastModified(source)==modified,"SQLite input changed while copying its snapshot.");
}

/// Compare every row, in query order, without executing SQL on the user's files.
/// WAL/journal bytes are copied too; the recipe must track those inputs.
JSONValue assertSqliteRows(string path,string query,JSONValue parameters,JSONValue expected,NativeCancel cancelled)
{
    enforce(query.length && query.indexOf('\0')<0,"SQLite query must be non-empty and contain no NUL.");
    enforce(parameters.type==JSONType.array && expected.type==JSONType.array,"SQLite parameters and expected rows must be arrays.");
    const parent=buildNormalizedPath(absolutePath(tempDir()));
    const directory=buildPath(parent,"aurora-verify-sqlite-"~randomUUID().toString());
    mkdirRecurse(directory);
    scope(exit)
    {
        // This is a private, freshly generated child of the intended temp root.
        enforce(buildNormalizedPath(absolutePath(directory)).startsWith(parent~dirSeparator),"Unexpected SQLite snapshot cleanup path.");
        rmdirRecurse(directory);
    }
    const snapshot=buildPath(directory,"snapshot.sqlite");
    copySnapshot(path,snapshot,cancelled);
    foreach(suffix; ["-wal","-journal"]) if(exists(path~suffix))copySnapshot(path~suffix,snapshot~suffix,cancelled);
    Sqlite api;scope(exit)api.unload();api.load();
    Db db;const opened=api.open(snapshot.toStringz,&db,2,null);
    scope(exit)if(db !is null)api.close(db);
    enforce(opened==0,"Could not open SQLite snapshot.");
    enforce(api.authorize(db,&selectOnly,null)==0,"Could not enable SQLite read-only query authorizer.");
    Cancellation state=Cancellation(cancelled);api.progress(db,1000,&onProgress,&state);
    Stmt statement;scope(exit)if(statement !is null)api.finalize(statement);
    const(char)* tail;
    enforce(api.prepare(db,query.toStringz,-1,&statement,&tail)==0,"SQLite query rejected: "~fromStringz(api.error(db)).idup);
    enforce(statement !is null && api.readonly(statement)!=0 && fromStringz(tail).strip.length==0,
        "SQLite assertion requires exactly one read-only SELECT statement.");
    enforce(api.parameters(statement)==parameters.array.length,"SQLite parameter count mismatch.");
    foreach(index,value;parameters.array)
    {
        int status;
        final switch(value.type)
        {
            case JSONType.null_:status=api.bindNull(statement,cast(int)index+1);break;
            case JSONType.integer:status=api.bindInt(statement,cast(int)index+1,value.integer);break;
            case JSONType.uinteger:enforce(value.uinteger<=long.max,"SQLite integer parameter overflows int64.");status=api.bindInt(statement,cast(int)index+1,cast(long)value.uinteger);break;
            case JSONType.float_:enforce(isFinite(value.floating),"Non-finite SQLite parameter.");status=api.bindReal(statement,cast(int)index+1,value.floating);break;
            case JSONType.string:status=api.bindText(statement,cast(int)index+1,value.str.toStringz,cast(int)value.str.length,cast(void*)-1);break;
            case JSONType.true_:case JSONType.false_:status=api.bindInt(statement,cast(int)index+1,value.type==JSONType.true_?1:0);break;
            case JSONType.array:case JSONType.object:throw new Exception("SQLite parameters must be scalar JSON values.");
        }
        enforce(status==0,"SQLite parameter binding failed.");
    }
    size_t rowIndex;const columns=api.columns(statement);
    while(true)
    {
        checkNativeCancellation(cancelled);
        const status=api.step(statement);
        if(status==101)break;
        enforce(status==100,"SQLite query failed: "~fromStringz(api.error(db)).idup);
        enforce(rowIndex<expected.array.length,"SQLite query returned more rows than expected.");
        const row=expected.array[rowIndex];enforce(row.type==JSONType.array && row.array.length==columns,"SQLite column count mismatch.");
        foreach(column,want;row.array)
        {
            bool matches;const type=api.columnType(statement,cast(int)column);
            if(type==5)matches=want.type==JSONType.null_;
            else if(type==1)matches=want.type==JSONType.integer ? api.columnInt(statement,cast(int)column)==want.integer :
                want.type==JSONType.uinteger && want.uinteger<=long.max && api.columnInt(statement,cast(int)column)==want.uinteger;
            else if(type==2)matches=want.type==JSONType.float_ && isFinite(want.floating) && api.columnReal(statement,cast(int)column)==want.floating;
            else if(type==3 && want.type==JSONType.string)
            {
                const length=api.columnBytes(statement,cast(int)column);
                matches=length==want.str.length && api.columnText(statement,cast(int)column)[0..length]==want.str;
            }
            // BLOB comparisons use SQL hex(column), keeping types explicit.
            enforce(matches,"SQLite value/type mismatch at row "~to!string(rowIndex)~", column "~to!string(column)~".");
        }
        ++rowIndex;
    }
    enforce(rowIndex==expected.array.length,"SQLite query returned fewer rows than expected.");
    JSONValue result;result["rows"]=rowIndex;result["columns"]=columns;return result;
}
