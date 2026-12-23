module workspace_orientation_contracts;

// Contract for the bounded workspace-orientation prompt section: a parent or
// monorepo workspace lists its actual layout and where nested AGENTS.md /
// AURORA.md guidance files live, without applying nested rules automatically;
// empty workspaces add nothing; caps and signatures hold.

import auroraopencode.projectinstructions : projectInstructionsSection;
import auroraopencode.systemprompt : SystemPromptContext, renderSystemPrompt;
import auroraopencode.workspaceorientation : workspaceOrientationFolderLimit,
    workspaceOrientationGuidanceLimit, workspaceOrientationSection,
    workspaceOrientationSignature, workspaceOrientationText;
import std.conv : to;
import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
import std.path : buildPath;
import std.stdio : writeln;
import std.string : indexOf;
import std.uuid : randomUUID;

private void require(bool condition, string message)
{
    if (!condition) throw new Exception(message);
}

private size_t countOf(string text, string needle)
{
    size_t count;
    size_t from;
    while (true)
    {
        const at = text.indexOf(needle, from);
        if (at < 0) return count;
        ++count;
        from = at + needle.length;
    }
}

int main()
{
    const root = buildPath(tempDir(), "aurora-orientation-" ~ randomUUID().toString());
    void cleanup()
    {
        try { rmdirRecurse(root); }
        catch (Exception) {}
    }
    scope (exit) cleanup();
    mkdirRecurse(root);

    // 1. Parent/monorepo workspace: guidance lives in subprojects. The
    //    orientation lists the real layout and guidance locations, but never
    //    turns nested rule text into prompt rules.
    const monorepo = buildPath(root, "monorepo");
    mkdirRecurse(buildPath(monorepo, "app"));
    mkdirRecurse(buildPath(monorepo, "lib", "child"));
    mkdirRecurse(buildPath(monorepo, "lib2", "a", "deeper"));
    mkdirRecurse(buildPath(monorepo, "plain"));
    write(buildPath(monorepo, "app", "AGENTS.md"),
        "- Live host must not be closed during development.\n");
    write(buildPath(monorepo, "app", "AURORA.md"), "- Read the app docs first.\n");
    write(buildPath(monorepo, "lib", "child", "AGENTS.md"), "- Child rule.\n");
    write(buildPath(monorepo, "lib2", "a", "deeper", "AGENTS.md"),
        "- Too deep rule.\n");
    // Hidden and generated folders are skipped entirely.
    mkdirRecurse(buildPath(monorepo, "node_modules", "pkg"));
    mkdirRecurse(buildPath(monorepo, ".git"));
    mkdirRecurse(buildPath(monorepo, "build"));
    write(buildPath(monorepo, "node_modules", "pkg", "AGENTS.md"),
        "- Vendor rule.\n");
    write(buildPath(monorepo, "build", "AGENTS.md"), "- Generated rule.\n");

    const text = workspaceOrientationText(monorepo);
    require(text.indexOf("Top-level folders: app, lib, lib2, plain") >= 0,
        "top-level folders missing or unsorted: " ~ text);
    require(text.indexOf("node_modules") < 0 && text.indexOf(".git") < 0 &&
        text.indexOf("build") < 0,
        "ignored folders leaked into orientation: " ~ text);
    require(text.indexOf("- app/AGENTS.md") >= 0, "app AGENTS.md not listed");
    require(text.indexOf("- app/AURORA.md") >= 0, "app AURORA.md not listed");
    require(text.indexOf("- lib/child/AGENTS.md") >= 0,
        "depth-2 guidance not listed");
    require(text.indexOf("lib2/a/deeper/AGENTS.md") < 0,
        "depth-3 guidance must stay out of the bounded listing");
    require(text.indexOf("Live host must not be closed") < 0 &&
        text.indexOf("Child rule") < 0 && text.indexOf("Vendor rule") < 0 &&
        text.indexOf("Generated rule") < 0,
        "nested rule text leaked into the orientation body");

    SystemPromptContext ctx;
    ctx.workspace = monorepo;
    ctx.platformName = "win32";
    const prompt = renderSystemPrompt(ctx);
    require(prompt.indexOf("# Workspace orientation") >= 0,
        "prompt is missing the workspace-orientation section");
    require(prompt.indexOf("- app/AGENTS.md") >= 0,
        "prompt is missing the nested guidance path");
    require(prompt.indexOf("Live host must not be closed") < 0,
        "nested guidance must not be applied automatically");
    require(projectInstructionsSection(monorepo) == "",
        "root-only instructions must stay absent for a nested workspace");
    require(prompt.indexOf("# Project instructions") < 0,
        "nested guidance must not create a root project-instructions section");
    require(prompt.indexOf("# Workspace orientation") <
        prompt.indexOf("# Environment"),
        "orientation must precede the dynamic environment tail");

    // 2. Empty project: no orientation at all, so the stock prompt is unchanged.
    const empty = buildPath(root, "empty");
    mkdirRecurse(empty);
    require(workspaceOrientationText(empty) == "",
        "an empty workspace must yield no orientation body");
    require(workspaceOrientationSection(empty) == "",
        "an empty workspace must yield no orientation section");
    SystemPromptContext emptyCtx;
    emptyCtx.workspace = empty;
    require(renderSystemPrompt(emptyCtx).indexOf("# Workspace orientation") < 0,
        "an empty workspace must not add an orientation section");

    // 3. Signature tracks nested guidance edits so the cached prompt refreshes
    //    even though the root project-instruction signature is unchanged.
    const before = workspaceOrientationSignature(monorepo);
    write(buildPath(monorepo, "app", "AGENTS.md"),
        "- Live host must not be closed during development. Updated rule line.\n");
    const after = workspaceOrientationSignature(monorepo);
    require(before != after,
        "editing nested guidance must change the orientation signature");

    // 4. Bounds hold for many folders and many guidance files.
    const manyFolders = buildPath(root, "many-folders");
    mkdirRecurse(manyFolders);
    foreach (index; 0 .. workspaceOrientationFolderLimit + 3)
        mkdirRecurse(buildPath(manyFolders, "d" ~ formatIndex(index)));
    const folderText = workspaceOrientationText(manyFolders);
    require(folderText.indexOf("(+3 more)") >= 0,
        "folder cap marker missing: " ~ folderText);

    const manyGuidance = buildPath(root, "many-guidance");
    mkdirRecurse(manyGuidance);
    foreach (index; 0 .. workspaceOrientationGuidanceLimit + 2)
    {
        const folder = buildPath(manyGuidance, "g" ~ formatIndex(index));
        mkdirRecurse(folder);
        write(buildPath(folder, "AGENTS.md"), "- rule " ~ to!string(index) ~ "\n");
    }
    const guidanceText = workspaceOrientationText(manyGuidance);
    require(guidanceText.indexOf("more guidance files exist but were not listed") >= 0,
        "guidance cap marker missing");
    require(countOf(guidanceText, "\n- g") == workspaceOrientationGuidanceLimit,
        "guidance listing exceeded its cap: " ~ guidanceText);

    writeln("PASS workspace orientation lists bounded layout and nested guidance paths without applying nested rules");
    return 0;
}

// Minimal decimal filename formatter without pulling extra formatting state.
private string formatIndex(size_t value)
{
    if (value < 10) return "0" ~ to!string(value);
    return to!string(value);
}
