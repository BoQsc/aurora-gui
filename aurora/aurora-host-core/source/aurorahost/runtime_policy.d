module aurorahost.runtime_policy;

import std.datetime : SysTime;
import aurorahost.file_watch : FileWatch;
import std.file : readText, timeLastModified;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath;
import std.process : environment;

struct RuntimePolicy
{
    bool protectHost = true;
    bool allowInjectedInput = false;
    bool clampGeometry = true;
}

interface RuntimePolicyModule
{
    RuntimePolicy current();
    bool reload();
}

final class FileRuntimePolicy : RuntimePolicyModule
{
    private string _path;
    private RuntimePolicy _policy;
    private FileWatch _watch;

    this(string path = "")
    {
        _path = path.length ? path : defaultPolicyPath();
        reload();
    }

    RuntimePolicy current() { return _policy; }

    bool reload()
    {
        SysTime stamp;
        try
        {
            stamp = timeLastModified(_path);
            const parsed = parseJSON(readText(_path));
            RuntimePolicy next;
            if (auto value = "protectHost" in parsed.object)
                next.protectHost = value.get!bool;
            if (auto value = "allowInjectedInput" in parsed.object)
                next.allowInjectedInput = value.get!bool;
            if (auto value = "clampGeometry" in parsed.object)
                next.clampGeometry = value.get!bool;
            _policy = next;
            _watch.accept(stamp);
            return true;
        }
        catch (Exception)
        {
            _watch.reject(stamp);
            return false;
        }
    }

    bool changed()
    {
        SysTime stamp;
        return _watch.changed(_path, stamp, 500);
    }

    private static string defaultPolicyPath()
    {
        auto root = environment.get("LOCALAPPDATA", "");
        if (root.length == 0)
            root = ".";
        return buildPath(root, "AuroraHost", "runtime-policy.json");
    }
}
