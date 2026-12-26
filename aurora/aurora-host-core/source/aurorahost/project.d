module aurorahost.project;

import aurorahost.scene : parseScene, SceneNode, validateComponents;
import core.sys.windows.windows : MoveFileW;
import std.algorithm : canFind;
import std.exception : enforce;
import std.file : copy, exists, mkdir, mkdirRecurse, rmdirRecurse,
    thisExePath, write;
import std.json : JSONType;
import std.path : absolutePath, baseName, buildNormalizedPath, buildPath, dirName, isAbsolute,
    stripExtension;
import std.string : endsWith, replace, split, startsWith, strip, toLower;
import std.utf : toUTF16z;
import std.uuid : randomUUID;

public import aurorahost.atomic_file : publishScene = publishFile;

string portableScenePath()
{
    return stripExtension(thisExePath()) ~ ".scene.json";
}

/// Package a native scene and its declared local resources only. Never copy
/// the whole working directory (controllers, build outputs, state or secrets).
string exportScene(string source, string path, string destination)
{
    const scene = parseScene(source, path);
    validateComponents(scene);
    const target = absolutePath(destination);
    const name = baseName(target);
    enforce(name.strip.length && name != "." && name != ".." && !exists(target),
        "Choose a new export folder");
    const stage = target ~ "." ~ randomUUID().toString() ~ ".tmp";
    mkdir(stage);
    scope (failure) rmdirRecurse(stage);
    const exe = name ~ ".exe";
    const entry = name ~ ".scene.json";
    copy(thisExePath(), buildPath(stage, exe));
    write(buildPath(stage, entry), source);

    string[string] sources;
    void asset(string relative, bool besideExe = false)
    {
        enforce(relative.length && !isAbsolute(relative) && !relative.canFind(':'),
            "Export needs a project-relative asset path: " ~ relative);
        foreach (part; relative.replace("\\", "/").split("/"))
            enforce(part.length && (part == "." || (!part.endsWith(".") && !part.endsWith(" "))),
                "Export assets must be inside the project: " ~ relative);
        const key = buildNormalizedPath(relative).toLower();
        enforce(key != exe.toLower() && key != entry.toLower(),
            "Asset conflicts with the exported application");
        const input = buildNormalizedPath(besideExe ? dirName(thisExePath()) :
            scene.assetBase, relative);
        if (const previous = key in sources)
        {
            enforce(*previous == input, "Two assets map to " ~ relative);
            return;
        }
        sources[key] = input;
        const output = buildNormalizedPath(stage, relative);
        mkdirRecurse(dirName(output));
        copy(input, output);
    }

    void collect(const SceneNode node)
    {
        enforce(node.type != "surface", "A shared surface needs its producer");
        if (node.type == "image")
            asset(node.src);
        foreach (ref command; node.canvas.commands)
            if (command.src.length)
                asset(command.src);
        if (node.type == "component" && node.component == "host.module")
        {
            enforce(node.props.type == JSONType.object &&
                ("path" in node.props.object) !is null &&
                node.props["path"].type == JSONType.string,
                "host.module requires props.path");
            const relative = node.props["path"].str;
            const besideExe = relative.startsWith("@exe/");
            asset(besideExe ? relative[5 .. $] : relative, besideExe);
        }
        foreach (ref child; node.children)
            collect(child);
    }

    collect(scene.root);
    parseScene(source, buildPath(stage, entry));
    enforce(MoveFileW(toUTF16z(stage), toUTF16z(target)) != 0,
        "Cannot publish the export folder");
    return buildPath(target, exe);
}
