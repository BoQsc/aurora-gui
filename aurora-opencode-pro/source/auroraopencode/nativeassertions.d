module auroraopencode.nativeassertions;

import auroraopencode.checkout : canonicalPath,checkoutOwnsPath;
import auroraopencode.nativeio : NativeCancel,checkNativeCancellation,rejectNativeLinks;
import auroraopencode.structureddata : readStructuredValue,structuredDataLimit;
import auroraopencode.assertionsqlite : assertSqliteRows,validateNativeSqliteRuntime;
import std.algorithm : canFind;
import std.conv : to;
import std.digest : toHexString;
import std.digest.sha : SHA256;
import std.exception : enforce;
import std.file : exists,isFile,isDir,getSize,timeLastModified;
import std.json : JSONValue,JSONType;
import std.path : absolutePath,dirSeparator;
import std.stdio : File;
import std.string : startsWith,toLower,indexOf;
import std.math : isFinite;

private string requiredString(JSONValue value,string key)
{
    auto field=key in value.object;
    enforce(field !is null && field.type==JSONType.string,key~" must be a string.");
    return field.str;
}
private string optionalString(JSONValue value,string key,string fallback="")
{
    return key in value.object ? requiredString(value,key) : fallback;
}

/// Stable failed-check identity. No IO: deleted inputs must not erase a failure.
string nativeAssertionIdentity(JSONValue spec,string workspace,bool expectation=true)
{
    auto value=JSONValue(spec.object.dup);
    foreach(key;["path","otherPath"])
        if(auto field=key in value.object) value[key]=canonicalPath(absolutePath(field.str,workspace));
    const type=requiredString(value,"type");
    if(type=="json_equals" || type=="csv_equals") value["pointer"]=optionalString(value,"pointer");
    if(type=="csv_equals")value["delimiter"]=optionalString(value,"delimiter",",");
    if(type=="sqlite_rows" && !("parameters" in value.object))value["parameters"]=JSONValue.emptyArray;
    if(type=="sha256" && "expected" in value.object)value["expected"]=value["expected"].str.toLower;
    if(!expectation)
    {
        // Explicit ad hoc corrections may repair a mistaken selector/query as
        // well as an expected value. Keep each checked file and assertion type.
        JSONValue target;target["type"]=type;target["path"]=value["path"];
        if(type=="files_equal")target["otherPath"]=value["otherPath"];
        return "native-assertion-target\n"~target.toString();
    }
    return "native-assertion\n"~value.toString();
}

private string[] pathsFor(JSONValue spec,string workspace)
{
    const path=canonicalPath(absolutePath(requiredString(spec,"path"),workspace));
    string[] paths=[path];
    if(requiredString(spec,"type")=="files_equal")paths~=canonicalPath(absolutePath(requiredString(spec,"otherPath"),workspace));
    if(requiredString(spec,"type")=="sqlite_rows")
        foreach(suffix;["-wal","-journal"])if(exists(path~suffix))paths~=path~suffix;
    return paths;
}

/// Every byte inspected by an assertion must belong to the original hash scope.
void validateNativeAssertions(JSONValue assertions,string workspace,JSONValue inputs)
{
    enforce(assertions.type==JSONType.array && assertions.array.length,"artifacts requires non-empty assertions.");
    bool sqliteAvailable;
    foreach(spec;assertions.array)
    {
        enforce(spec.type==JSONType.object,"Each assertion must be an object.");
        const type=requiredString(spec,"type");
        enforce(["text_equals","text_contains","text_not_contains","json_equals","csv_equals","sha256","files_equal","sqlite_rows"].canFind(type),"Unknown native assertion type: "~type);
        foreach(key,_;spec.object)
        {
            const allowed=key=="type" || key=="path" || (key=="expected" && type!="files_equal") ||
                (key=="otherPath" && type=="files_equal") ||
                (key=="pointer" && (type=="json_equals" || type=="csv_equals")) ||
                (key=="delimiter" && type=="csv_equals") || ((key=="query" || key=="parameters") && type=="sqlite_rows");
            enforce(allowed,"Unsupported assertion field: "~key);
        }
        enforce(requiredString(spec,"path").length,"Assertion path must not be empty.");
        if(type!="files_equal")enforce("expected" in spec.object,"Assertion requires an explicit expected value.");
        if(type.startsWith("text_") || type=="sha256")
        {
            const expected=requiredString(spec,"expected");
            if(type=="text_contains" || type=="text_not_contains")enforce(expected.length,"A contains assertion requires a non-empty literal.");
            if(type=="sha256")
            {
                enforce(expected.length==64,"Expected SHA-256 must have 64 hexadecimal digits.");
                foreach(ch;expected.toLower)enforce((ch>='0' && ch<='9') || (ch>='a' && ch<='f'),"Invalid SHA-256.");
            }
        }
        if(type=="json_equals" || type=="csv_equals")
        {
            const pointer=optionalString(spec,"pointer");enforce(!pointer.length || pointer[0]=='/',"Use an RFC 6901 pointer.");
            if(type=="csv_equals")enforce(optionalString(spec,"delimiter",",").length==1,"CSV delimiter must be one character.");
        }
        if(type=="sqlite_rows")
        {
            if(!sqliteAvailable){validateNativeSqliteRuntime();sqliteAvailable=true;}
            enforce(requiredString(spec,"query").length,"SQLite assertion requires a query.");
            enforce(spec["expected"].type==JSONType.array,"SQLite expected value must be an array of rows.");
            foreach(row;spec["expected"].array)enforce(row.type==JSONType.array,"SQLite expected rows must be arrays.");
            if(auto params="parameters" in spec.object)enforce(params.type==JSONType.array,"SQLite parameters must be an array.");
        }
        rejectNativeLinks(absolutePath(requiredString(spec,"path"),workspace));
        if(type=="files_equal")rejectNativeLinks(absolutePath(requiredString(spec,"otherPath"),workspace));
        const paths=pathsFor(spec,workspace);
        if(type=="json_equals" || type=="csv_equals")
            enforce(getSize(paths[0])<=structuredDataLimit,"Structured data file exceeds the existing 16 MiB parser limit.");
        if(type=="files_equal")enforce(paths[0]!=paths[1],"Byte comparison requires two different files.");
        foreach(path;paths)
        {
            rejectNativeLinks(path);
            enforce(isFile(path) && checkoutOwnsPath(workspace,path),"Assertion file must be in the task checkout: "~path);
            bool covered;
            foreach(input;inputs.array)
            {
                const base=canonicalPath(absolutePath(input.str,workspace));
                if(path==base || (isDir(base) && path.startsWith(base~dirSeparator)))covered=true;
            }
            enforce(covered,"Assertion reads an untracked input; include it in inputs: "~path);
        }
    }
}

private bool equalValues(JSONValue a,JSONValue b)
{
    if(a.type!=b.type)
    {
        if(a.type==JSONType.integer && b.type==JSONType.uinteger)return a.integer>=0 && cast(ulong)a.integer==b.uinteger;
        if(a.type==JSONType.uinteger && b.type==JSONType.integer)return b.integer>=0 && a.uinteger==cast(ulong)b.integer;
        return false;
    }
    if(a.type==JSONType.array)
    {
        if(a.array.length!=b.array.length)return false;
        foreach(i,value;a.array)if(!equalValues(value,b.array[i]))return false;
        return true;
    }
    if(a.type==JSONType.object)
    {
        if(a.object.length!=b.object.length)return false;
        foreach(key,value;a.object){auto other=key in b.object;if(other is null || !equalValues(value,*other))return false;}
        return true;
    }
    if(a.type==JSONType.float_)return isFinite(a.floating) && isFinite(b.floating) && a.floating==b.floating;
    return a==b;
}

private bool textMatch(string path,string literal,bool contains,NativeCancel cancelled)
{
    auto file=File(path,"rb");ubyte[64*1024] buffer;size_t position;
    const originalSize=getSize(path);ulong consumed;
    size_t[] prefix;
    if(contains)
    {
        prefix.length=literal.length;
        foreach(i;1..literal.length){auto j=prefix[i-1];while(j && literal[i]!=literal[j])j=prefix[j-1];if(literal[i]==literal[j])++j;prefix[i]=j;}
    }
    while(!file.eof())
    {
        checkNativeCancellation(cancelled);const bytes=file.rawRead(buffer[]);
        enforce(bytes.length<=originalSize-consumed,"Artifact grew during assertion.");consumed+=bytes.length;
        foreach(ch;bytes)
        {
            if(contains)
            {
                while(position && ch!=cast(ubyte)literal[position])position=prefix[position-1];
                if(ch==cast(ubyte)literal[position])++position;
                if(position==literal.length)return true;
            }
            else {if(position>=literal.length || ch!=cast(ubyte)literal[position])return false;++position;}
        }
    }
    return !contains && position==literal.length;
}

private string digest(string path,NativeCancel cancelled)
{
    auto file=File(path,"rb");ubyte[64*1024] buffer;SHA256 hash;
    const originalSize=getSize(path);ulong consumed;
    while(!file.eof()){checkNativeCancellation(cancelled);auto bytes=file.rawRead(buffer[]);enforce(bytes.length<=originalSize-consumed,"Artifact grew during assertion.");consumed+=bytes.length;hash.put(bytes);}
    enforce(consumed==originalSize,"Artifact changed during assertion.");
    return hash.finish().toHexString().idup.toLower;
}

private bool equalFiles(string first,string second,NativeCancel cancelled)
{
    if(getSize(first)!=getSize(second))return false;
    auto a=File(first,"rb"),b=File(second,"rb");ubyte[64*1024] one,two;
    const originalSize=getSize(first);ulong consumed;
    while(!a.eof()){checkNativeCancellation(cancelled);auto bytes=a.rawRead(one[]);enforce(bytes.length<=originalSize-consumed,"Artifact grew during byte comparison.");consumed+=bytes.length;if(bytes!=b.rawRead(two[]))return false;}
    return b.eof();
}

/// Executes actual checks; no caller-supplied booleans, scripts, or fabricated output.
JSONValue runNativeAssertions(JSONValue assertions,string workspace,JSONValue inputs,NativeCancel cancelled)
{
    validateNativeAssertions(assertions,workspace,inputs);
    JSONValue result;result["assertions"]=JSONValue.emptyArray;result["passed"]=true;
    foreach(spec;assertions.array)
    {
        JSONValue row;row["assertion"]=spec;
        try
        {
            checkNativeCancellation(cancelled);
            const type=spec["type"].str,path=pathsFor(spec,workspace)[0];bool passed;
            switch(type)
            {
                case "text_equals":passed=textMatch(path,spec["expected"].str,false,cancelled);break;
                case "text_contains":passed=textMatch(path,spec["expected"].str,true,cancelled);break;
                case "text_not_contains":passed=!textMatch(path,spec["expected"].str,true,cancelled);break;
                case "sha256":row["actualSha256"]=digest(path,cancelled);passed=row["actualSha256"].str==spec["expected"].str.toLower;break;
                case "files_equal":passed=equalFiles(path,pathsFor(spec,workspace)[1],cancelled);break;
                case "json_equals":case "csv_equals":
                    auto actual=readStructuredValue(path,type=="json_equals"?"json":"csv",optionalString(spec,"pointer"),optionalString(spec,"delimiter",","),cancelled);
                    if(actual.toString().length<=2048)row["actual"]=actual;
                    passed=equalValues(actual,spec["expected"]);break;
                case "sqlite_rows":
                    auto params="parameters" in spec.object;
                    row["observed"]=assertSqliteRows(path,spec["query"].str,params is null?JSONValue.emptyArray:*params,spec["expected"],cancelled);
                    passed=true;break;
                default:assert(0);
            }
            row["passed"]=passed;
            if(!passed)row["error"]="Actual artifact does not match the declared expectation.";
        }
        catch(Exception error){row["passed"]=false;row["error"]=error.msg;}
        result["assertions"].array~=row;
        if(row["passed"].type!=JSONType.true_){result["passed"]=false;break;}
    }
    return result;
}
