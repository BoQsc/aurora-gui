module aurorahost.main;

version (Windows)
    import aurorahost.crt.msvcrt_shim;

import aurorahost.dev_panel : DevPanel, DevProject, DevWorkspace;
import aurorahost.protocol : Capabilities, HostVersion,
    NodeTypes, ProtocolVersion, SchemaVersion;
import aurorahost.runtime : runHostWindow;
import aurorahost.project : exportScene, portableScenePath, publishScene;
import aurorahost.scene : createWindow, describeScene, parseScene,
    loadScene, NodeRegistry, Scene, validateComponents;
import aurora.standard.text.unicode.properties : UnicodeDataVersion;
import aurora : GuiWindow;

import std.algorithm : canFind, max;
import std.array : join;
import std.conv : to;
import std.file : exists, getcwd, mkdirRecurse, readText, timeLastModified;
import std.path : buildPath, dirName;
import std.stdio : stderr, stdout, writeln;

pragma(lib, "winmm.lib");
pragma(lib, "avrt.lib");

private extern(Windows) uint timeBeginPeriod(uint);
private extern(Windows) uint timeEndPeriod(uint);
private extern(Windows) void* GetCurrentProcess();
private extern(Windows) void* GetCurrentThread();
private extern(Windows) int SetPriorityClass(void*, uint);
private extern(Windows) int SetThreadPriority(void*, int);
private extern(Windows) void* AvSetMmThreadCharacteristicsW(wchar*, uint*);
private extern(Windows) int AvRevertMmThreadCharacteristics(void*);

private enum StarterScene = import("starter.scene.json");

private void usage()
{
    writeln("aurora-host — isolated Aurora retained-scene host");
    writeln("");
    writeln("  --version");
    writeln("  --capabilities");
    writeln("  --check <scene>");
    writeln("  --export <scene> --out <new-folder>  package a Windows scene app");
    writeln("  --app  run the matching .scene.json beside this executable");
    writeln("  --render <scene> [--out <file.ppm>]");
    writeln("  --run <scene> [--control] [--watch] [--allow-termination]");
    writeln("  --dev [scene] [--control] [--listen <port>] [--allow-termination]");
    writeln("  --run <scene> [--listen <port>]");
    writeln("  (no arguments)  run the matching scene or open the developer panel");
    writeln("  --allow-termination  disposable run: external force-kill allowed");
    writeln("  --allow-injected-input  disposable run: accept OS mouse/key injection");
}

private string optionValue(string[] args, string name, string fallback)
{
    foreach (index; 0 .. args.length - 1)
        if (args[index] == name)
            return args[index + 1];
    return fallback;
}

private int renderScene(const Scene scene, string outputPath)
{
    auto registry = new NodeRegistry();
    auto window = createWindow(scene, registry);
    registry.refreshSurfaces();
    const parent = dirName(outputPath);
    if (parent.length > 0 && parent != ".")
        mkdirRecurse(parent);
    window.saveScreenshot(outputPath);
    return 0;
}

int runCli(string[] args)
{
    timeBeginPeriod(1);
    scope(exit) timeEndPeriod(1);
    SetPriorityClass(GetCurrentProcess(), 0x80);
    SetThreadPriority(GetCurrentThread(), 2);
    wchar[] avTask = "Games"w.dup;
    uint avIndex;
    void* avHandle = AvSetMmThreadCharacteristicsW(avTask.ptr, &avIndex);
    scope(exit)
        if (avHandle !is null) AvRevertMmThreadCharacteristics(avHandle);
    // A copied runtime opens its adjacent app. A standalone host opens the editor.
    if (args.length < 2)
    {
        version (AuroraHeadless)
        {
            usage();
            return 2;
        }
        else
            args ~= exists(portableScenePath()) ? "--app" : "--dev";
    }
    if (args[1] == "--help" || args[1] == "-h")
    {
        usage();
        return 0;
    }

    try
    {
        if (args[1] == "--app")
            args = [args[0], "--run", portableScenePath()] ~ args[2 .. $];
        ushort listenPort = 0;
        foreach (index, arg; args)
        {
            if (arg == "--listen")
            {
                if (index + 1 >= args.length)
                    throw new Exception("--listen requires a port");
                listenPort = to!ushort(args[index + 1]);
            }
        }
        switch (args[1])
        {
            case "--version":
                writeln("aurora-host " ~ HostVersion);
                writeln("protocol " ~ to!string(ProtocolVersion) ~
                    " schema " ~ to!string(SchemaVersion));
                writeln("aurora-standard Unicode " ~ UnicodeDataVersion);
                return 0;

            case "--capabilities":
                writeln("capabilities: " ~ join(Capabilities, ", "));
                writeln("node types: " ~ join(NodeTypes, ", "));
                return 0;

            case "--check":
                if (args.length < 3)
                {
                    usage();
                    return 2;
                }
                writeln("scene OK: " ~ describeScene(loadScene(args[2])));
                return 0;

            case "--export":
            {
                const destination = optionValue(args, "--out", "");
                if (args.length < 3 || destination.length == 0)
                    throw new Exception("--export <scene> --out <new-folder>");
                writeln("Exported scene to ", exportScene(readText(args[2]),
                    args[2], destination));
                return 0;
            }

            case "--render":
            {
                if (args.length < 3)
                {
                    usage();
                    return 2;
                }
                const scene = loadScene(args[2]);
                const outputPath = optionValue(args, "--out", "build/scene.ppm");
                const result = renderScene(scene, outputPath);
                writeln("rendered: " ~ describeScene(scene) ~ " -> " ~ outputPath);
                return result;
            }

            case "--run":
                if (args.length < 3)
                {
                    usage();
                    return 2;
                }
            {
                const scene = loadScene(args[2]);
                auto registry = new NodeRegistry();
                auto window = createWindow(scene, registry,
                    args.canFind("--minimized"), args.canFind("--maximized"),
                    args.canFind("--no-activate"));
                return runHostWindow(window, registry, args.canFind("--control"),
                    args[2], args.canFind("--watch"), listenPort,
                    args.canFind("--allow-termination"),
                    args.canFind("--allow-injected-input"));
            }

            case "--dev":
            {
                string scenePath;
                if (args.length >= 3 && args[2].length > 0 && args[2][0] != '-')
                    scenePath = args[2];
                else
                    scenePath = buildPath(getcwd(), "aurora-scene.json");
                if (!exists(scenePath))
                    publishScene(scenePath, StarterScene, false);
                const stamp = timeLastModified(scenePath);
                const source = readText(scenePath);
                Scene scene;
                string initialError;
                try
                {
                    scene = parseScene(source, scenePath);
                    validateComponents(scene);
                }
                catch (Exception error)
                {
                    // Let the user repair a broken file without overwriting it.
                    initialError = error.msg;
                    scene = parseScene(q"SCENE
{
  "schemaVersion": 2,
  "window": { "title": "Aurora Host", "theme": "dark" },
  "root": { "type": "column", "padding": 32, "spacing": 12, "children": [
    { "type": "label", "text": "Preview paused", "fontSize": 26 },
    { "type": "label", "text": "Fix the scene source to start the preview." }
  ] }
}
SCENE", scenePath);
                }
                scene.window.width = max(scene.window.width, 1040);
                scene.window.height = max(scene.window.height, 640);
                auto registry = new NodeRegistry();
                auto workspace = new DevWorkspace();
                registry.presentRoot = &workspace.present;
                auto window = createWindow(scene, registry,
                    args.canFind("--minimized"), args.canFind("--maximized"),
                    args.canFind("--no-activate"));
                auto project = new DevProject(window, registry, scenePath,
                    StarterScene, source, stamp);
                auto panel = new DevPanel(project, source, initialError);
                registry.onAfterApply = delegate()
                {
                    workspace.attach(panel);
                };
                registry.onService = delegate(double delta)
                {
                    panel.service(delta);
                };
                workspace.attach(panel);
                return runHostWindow(window, registry, args.canFind("--control"),
                    scenePath, false, listenPort,
                    args.canFind("--allow-termination"),
                    args.canFind("--allow-injected-input"));
            }


            default:
                stderr.writeln("unknown option: " ~ args[1]);
                usage();
                return 2;
        }
    }
    catch (Exception error)
    {
        stderr.writeln("aurora-host: error: " ~ error.msg);
        return 1;
    }
}
