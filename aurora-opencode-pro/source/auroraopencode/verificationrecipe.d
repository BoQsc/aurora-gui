module auroraopencode.verificationrecipe;

import auroraopencode.core : OpenCodeToolDef, ChatImageAttachment;
import auroraopencode.attachments : attachmentImageForInlineData;
import auroraopencode.checkout : canonicalPath, checkoutIdentity, checkoutOwnsPath;
import aurora.image : loadImage, encodePng;
import std.algorithm : canFind, sort;
import std.conv : to;
import std.digest : toHexString;
import std.digest.sha : SHA256, sha256Of;
import std.exception : enforce;
import std.file : readText, read, exists, isDir, isFile, isSymlink, getSize, dirEntries, SpanMode, tempDir, mkdirRecurse, timeLastModified;
import std.stdio : File;
import std.path : baseName;
import core.time : MonoTime;
import std.json : JSONValue, JSONType, parseJSON;
import std.path : absolutePath, buildPath;
import std.string : startsWith, endsWith, toLower, indexOf;
import auroraopencode.nativeassertions : validateNativeAssertions,runNativeAssertions;

struct VerificationRun
{
    string output;
    bool failed;
    bool detached;
    string check;
}

struct RecipeResult
{
    string output;
    string check;
    string workspace;
    bool passed;
    ChatImageAttachment[] images;
}

enum verificationInputMaxBytes = 8UL * 1024 * 1024 * 1024;

OpenCodeToolDef verificationToolDefinition()
{
    auto definition = OpenCodeToolDef("verify",
        "Run final checks once and record their result against the actual inputs. Provide inputs and steps inline " ~
        "for one-off checks; recipe is an optional saved JSON path for reusable checks. " ~
        "Run the selected checker by program name without a preliminary executable inventory; commands resolve through PATH. " ~
        "Example: {\"inputs\":[\"handoff.zip\",\"model.glb\"],\"steps\":[{\"kind\":\"tests\",\"command\":{\"program\":\"python\",\"args\":[\"-B\",\"-c\",\"import zipfile; z=zipfile.ZipFile('handoff.zip'); assert z.testzip() is None\"]}}]}. " ~
        "For artifact checks use {kind:artifacts,assertions:[{type:text_contains,path:notes.txt,expected:literal}]}. " ~
        "Native types: text_equals/text_contains/text_not_contains, json_equals/csv_equals (RFC 6901 pointer), sha256, files_equal (otherPath), " ~
        "sqlite_rows (one read-only SELECT, optional bound parameters, expected row arrays; use hex() for BLOBs). " ~
        "Every inspected file, including SQLite WAL/journal files, must be covered by inputs. SQLite reads an isolated snapshot. " ~
        "Artifact assertions establish file/data facts, not program execution, compile, render or interaction evidence. Keep required behavioral checks. " ~
        "Commands must exit nonzero on failed checks. Use compile/tests/interaction for relevant commands; prepare supplies no evidence. " ~
        "Render steps use reference, actual and referenceSource for independent pixel comparison. " ~
        "Inputs (up to 8 GiB, streamed) are hashed before and after; don't omit checked artifacts or put generated outputs in inputs. " ~
        "Paths resolve from the task workspace. An incorrect earlier ad hoc inline check can be reconciled with " ~
        "passing corrected checks and check_revisions; named tests and saved recipes remain strict.",
        `{"type":"object","properties":{"check_revisions":{"type":"array","minItems":1,"maxItems":8,"description":"Only when correcting your earlier ad hoc inline check: explain its wrong expectation/comparison and rerun behavioral checks covering every original input. Original failure and reason remain logged.","items":{"type":"object","properties":{"failed_call_id":{"type":"string"},"reason":{"type":"string","minLength":32,"maxLength":2000}},"required":["failed_call_id","reason"]}},"recipe":{"type":"string","description":"Optional saved recipe path; use instead of inline inputs/steps"},"no_change_needed":{"type":"boolean","description":"Behavioral checks establish the current requested outcome already holds; compilation alone is insufficient"},"inputs":{"type":"array","items":{"type":"string"},"minItems":1,"maxItems":64,"description":"Actual deliverables and relevant source/checker paths"},"steps":{"type":"array","minItems":1,"maxItems":16,"items":{"type":"object"},"description":"Sequential {kind,command:{program,args,workdir,timeout}} or render steps"}},"anyOf":[{"required":["recipe"]},{"required":["inputs","steps"]}]}`);

    auto schema=parseJSON(definition.parametersJson);
    schema["properties"]["steps"]["description"]="Sequential command, render, or native artifacts assertion steps. Artifact assertions do not replace behavioral execution.";
    auto item=JSONValue.emptyObject;
    item["type"]="object";
    item["properties"]=parseJSON(`{"kind":{"type":"string","enum":["compile","tests","render","interaction","prepare","artifacts"]},"assertions":{"type":"array","minItems":1,"items":{"type":"object","properties":{"type":{"type":"string","enum":["text_equals","text_contains","text_not_contains","json_equals","csv_equals","sha256","files_equal","sqlite_rows"]},"path":{"type":"string"},"expected":{},"pointer":{"type":"string"},"delimiter":{"type":"string"},"otherPath":{"type":"string"},"query":{"type":"string"},"parameters":{"type":"array"}},"required":["type","path"],"additionalProperties":false}}}`);
    item["properties"]["command"]=parseJSON(`{"type":"object","properties":{"program":{"type":"string"},"args":{"type":"array","items":{"type":"string"}},"workdir":{"type":"string"},"timeout":{"type":"integer"}},"required":["program"]}`);
    foreach(field;["reference","actual","referenceSource"])item["properties"][field]=parseJSON(`{"type":"string"}`);
    foreach(field;["channelTolerance","maxDifferentPixels"])item["properties"][field]=parseJSON(`{"type":"integer"}`);
    schema["properties"]["check_revisions"]["description"]="Explicit corrections to agent-authored inline checks; retain original inputs and native assertion targets. Artifact-only corrections cannot waive behavioral checks. Saved recipes and named tests remain strict.";
    schema["properties"]["steps"]["items"]=item;
    schema["properties"]["delivery"]=parseJSON(`{"type":"object","description":"Optional delivery assessment in the same call: summary, coverage:[{request_id,outcome,evidence}], review:{assessment,evidence,findings}, remaining:[]. Same validation as task complete. Use $check for this check's receipt; cite existing native observation IDs for other evidence. Failed assessment leaves valid check evidence intact."}`);
    definition.parametersJson=schema.toString();
    return definition;
}

/// A single command shares the tracked-input recipe engine.
public JSONValue checkedRunRecipe(JSONValue command)
{
    enforce(command.type == JSONType.object, "Checked run requires an object.");
    const kind = command["check"].str;
    enforce(["compile", "tests", "interaction"].canFind(kind), "Unknown run check kind.");
    enforce(!("background" in command.object) || command["background"].type != JSONType.true_,
        "Checked runs must finish in the foreground.");
    const declaredInputs = "inputs" in command.object;
    enforce(declaredInputs !is null && declaredInputs.type == JSONType.array && declaredInputs.array.length,
        "Checked run requires inputs naming the actual deliverables and checker files. Supply inputs with check, or omit check for an ordinary run.");
    auto inputs = *declaredInputs;
    auto fields = command.object.dup;
    fields.remove("inputs"); fields.remove("check"); fields.remove("no_change_needed");
    JSONValue step; step["kind"] = kind; step["command"] = JSONValue(fields);
    JSONValue recipe; recipe["inputs"] = inputs; recipe["steps"] = [step];
    if (auto value = "no_change_needed" in command.object)
    {
        enforce(value.type == JSONType.true_ || value.type == JSONType.false_, "no_change_needed must be boolean.");
        recipe["no_change_needed"] = *value;
    }
    return recipe;
}

private string fingerprint(string workspace, JSONValue inputs, bool delegate() cancelled)
{
    enforce(inputs.type == JSONType.array && inputs.array.length > 0 && inputs.array.length <= 64,
        "Recipe inputs must name 1..64 source files/directories.");
    string[] paths;
    ulong bytes;
    size_t entries;
    void add(string path, size_t depth)
    {
        enforce(cancelled is null || !cancelled(), "Verification cancelled.");
        enforce(++entries <= 20_000 && depth <= 64 && !isSymlink(path), "Verification inputs exceed the traversal bound or include a link.");
        const inputCheckout = checkoutIdentity(path);
        const taskCheckout = checkoutIdentity(workspace);
        enforce(checkoutOwnsPath(workspace, path),
            "Verification input " ~ path ~ " belongs to checkout " ~ inputCheckout ~
            ", but the task checkout is " ~ taskCheckout ~
            ". Move the input into the task checkout or run verify from its checkout.");
        if (isDir(path))
        {
            foreach (entry; dirEntries(path, SpanMode.shallow))
            {
                enforce(paths.length < 20_000, "Too many verification input files.");
                add(entry.name, depth + 1);
            }
        }
        else
        {
            enforce(isFile(path), "Missing verification input: " ~ path);
            const size = getSize(path);
            enforce(size <= verificationInputMaxBytes - bytes, "Verification inputs exceed 8 GiB.");
            bytes += size;
            paths ~= canonicalPath(path);
        }
    }
    foreach (input; inputs.array)
    {
        enforce(input.type == JSONType.string, "Verification input must be a path.");
        add(absolutePath(input.str, workspace), 0);
    }
    paths.sort();
    SHA256 hash;
    auto buffer = new ubyte[64 * 1024];
    ulong readBytes;
    foreach (path; paths)
    {
        enforce(cancelled is null || !cancelled(), "Verification cancelled.");
        hash.put(cast(const(ubyte)[]) path);
        hash.put(cast(const(ubyte)[]) "\0");
        const size = getSize(path);
        const modified = timeLastModified(path);
        auto input = File(path, "rb");
        scope(exit) input.close();
        ulong consumed;
        while (!input.eof())
        {
            enforce(cancelled is null || !cancelled(), "Verification cancelled.");
            const chunk = input.rawRead(buffer);
            enforce(chunk.length <= verificationInputMaxBytes - readBytes, "Verification inputs exceed 8 GiB.");
            consumed += chunk.length;
            readBytes += chunk.length;
            hash.put(chunk);
        }
        enforce(consumed == size && getSize(path) == size && timeLastModified(path) == modified,
            "Verification input changed while hashing: " ~ path);
    }
    return hash.finish().toHexString().idup;
}

private bool outputLocked(string path)
{
    if (!exists(path)) return false;
    try { auto handle = File(path, "r+b"); handle.close(); return false; }
    catch (Exception) { return true; }
}

private string commandDirectory(JSONValue command, string workspace)
{
    if (auto value = "workdir" in command.object)
        if (value.type == JSONType.string) return absolutePath(value.str, workspace);
    return workspace;
}

private struct RecipeOutputs
{
    string[string] replacements;
    string directory;
    JSONValue adapt(JSONValue original, string workspace)
    {
        auto command = parseJSON(original.toString());
        const workdir = commandDirectory(command, workspace);
        string resolve(string path) { return canonicalPath(absolutePath(path, workdir)); }
        auto program = command["program"].str;
        const sourceProgram = resolve(program);
        if (auto mapped = sourceProgram in replacements) command["program"] = *mapped;
        import std.path : stripExtension;
        const compiler = stripExtension(baseName(program)).toLower();
        if (!("args" in command.object)) return command;
        auto args = command["args"].array;
        bool isolated;
        foreach (i, ref arg; args)
        {
            auto text = arg.str;
            const output = (compiler == "dmd" || compiler == "ldc2" || compiler == "gdc") && text.startsWith("-of=");
            if (output)
            {
                const target = resolve(text[4 .. $]);
                if (outputLocked(target))
                {
                    if (!directory.length)
                    {
                        directory = buildPath(tempDir(), "aurora-verify-" ~ to!string(MonoTime.currTime.ticks));
                        mkdirRecurse(directory);
                    }
                    auto replacement = buildPath(directory, to!string(replacements.length) ~ "-" ~ baseName(target));
                    replacements[target] = replacement;
                    arg = "-of=" ~ replacement;
                    isolated = true;
                }
            }
            else if (replacements.length && !text.startsWith("-") && text.indexOf("://") < 0)
            {
                const path = resolve(text);
                if (auto mapped = path in replacements) arg = *mapped;
            }
        }
        if (isolated)
            foreach (ref arg; args)
                if (arg.str.startsWith("-od="))
                {
                    const objects = buildPath(directory, "objects");
                    mkdirRecurse(objects);
                    arg = "-od=" ~ objects;
                }
        command["args"] = args;
        return command;
    }
}

RecipeResult runVerificationRecipe(string arguments, string workspace,
    VerificationRun delegate(JSONValue) run,
    bool delegate() cancelled = null, void delegate(string) progress = null)
{
    RecipeResult result;
    result.workspace = workspace;
    JSONValue report;
    report["steps"] = JSONValue.emptyArray;
    RecipeOutputs outputs;
    JSONValue activeStep;
    try
    {
        const args = parseJSON(arguments);
        enforce(args.type == JSONType.object, "Verification requires an object.");
        string path, text;
        if (auto saved = "recipe" in args.object)
        {
            enforce(saved.type == JSONType.string && !("inputs" in args.object) && !("steps" in args.object),
                "Use a saved recipe or inline inputs/steps, not both.");
            path = absolutePath(saved.str, workspace);
            const recipeCheckout = checkoutIdentity(path);
            const taskCheckout = checkoutIdentity(workspace);
            enforce(checkoutOwnsPath(workspace, path),
                "Recipe " ~ path ~ " belongs to checkout " ~ recipeCheckout ~
                ", but the task checkout is " ~ taskCheckout ~
                ". Run verify from the recipe's checkout or move the recipe into the task checkout.");
            enforce(getSize(path) <= 64 * 1024, "Recipe exceeds 64 KiB.");
            text = readText(path);
        }
        else text = args.toString();
        enforce(text.length <= 64 * 1024, "Recipe exceeds 64 KiB.");
        const recipeHash = sha256Of(text).toHexString().idup;
        const recipe = parseJSON(text);
        auto noChange = "no_change_needed" in args.object;
        if (noChange is null) noChange = "no_change_needed" in recipe.object;
        if (noChange !is null)
            enforce(noChange.type == JSONType.true_ || noChange.type == JSONType.false_, "no_change_needed must be boolean.");
        const inputs = recipe["inputs"];
        const before = fingerprint(workspace, inputs, cancelled);
        const steps = recipe["steps"];
        enforce(steps.type == JSONType.array && steps.array.length > 0 && steps.array.length <= 16,
            "Recipe requires 1..16 steps.");
        string[string] references;
        foreach (step; steps.array)
        {
            const kind = step["kind"].str;
            enforce(["compile", "tests", "render", "interaction", "prepare", "artifacts"].canFind(kind), "Unknown verification kind.");
            if(kind!="artifacts")enforce(!("assertions" in step.object),"Native assertions must use kind artifacts.");
            if(kind=="artifacts")
            {
                enforce(!("command" in step.object),"Native artifact assertions cannot contain a command.");
                validateNativeAssertions(step["assertions"],workspace,inputs);
            }
            else if (kind == "render")
            {
                const reference = absolutePath(step["reference"].str, workspace);
                enforce(step["referenceSource"].str.length > 0, "Reference provenance is required.");
                enforce(getSize(reference) <= 32 * 1024 * 1024, "Reference exceeds 32 MiB.");
                references[reference] = sha256Of(cast(const(ubyte)[]) read(reference)).toHexString().idup;
            }
            else
            {
                const command = step["command"];
                enforce(command.type == JSONType.object && command["program"].str.length > 0,
                    "Command requires a program.");
                if (auto commandArguments = "args" in command.object)
                {
                    enforce(commandArguments.type == JSONType.array, "Command args must be an array.");
                    foreach (argument; commandArguments.array)
                        enforce(argument.type == JSONType.string, "Every command argument must be a string.");
                }
            }
        }
        report["recipe"] = path.length ? path : "inline";
        report["inputs"] = inputs;
        report["workspace"] = workspace;
        report["recipeSha256"] = recipeHash;
        report["inputsSha256"] = before;
        string[] kinds;
        foreach (index, step; steps.array)
        {
            activeStep = step;
            enforce(cancelled is null || !cancelled(), "Verification cancelled.");
            const kind = step["kind"].str;
            enforce(["compile", "tests", "render", "interaction", "prepare", "artifacts"].canFind(kind), "Unknown verification kind.");
            if (progress !is null) progress("Verification " ~ to!string(index + 1) ~ "/" ~
                to!string(steps.array.length) ~ ": " ~ kind);
            JSONValue row;
            row["kind"] = kind;
            if(kind=="artifacts")
            {
                const observed=runNativeAssertions(step["assertions"],workspace,inputs,cancelled);
                row["assertions"]=observed["assertions"];
                row["passed"]=observed["passed"];
                row["evidenceLevel"]="artifact_assertions";
                report["steps"].array~=row;
                enforce(observed["passed"].type==JSONType.true_,"Native artifact assertion failed.");
            }
            else if (kind == "render")
            {
                const reference = absolutePath(step["reference"].str, workspace);
                const actual = absolutePath(step["actual"].str, workspace);
                enforce(sha256Of(cast(const(ubyte)[]) read(reference)).toHexString() == references[reference],
                    "Reference changed during verification.");
                enforce(canonicalPath(reference) != canonicalPath(actual), "Reference and actual image must be different files.");
                enforce(step["referenceSource"].str.length > 0,
                    "Render comparison requires the independent reference's provenance.");
                enforce(getSize(reference) <= 32 * 1024 * 1024 && getSize(actual) <= 32 * 1024 * 1024,
                    "Verification images exceed 32 MiB.");
                auto expected = loadImage(reference);
                auto got = loadImage(actual);
                enforce(got.width == expected.width && got.height == expected.height,
                    "Render viewport/dimensions differ from the reference.");
                enforce(cast(ulong) got.width * got.height <= 16_000_000, "Verification image is too large.");
                ulong mismatched;
                const first = expected.pixels;
                const second = got.pixels;
                long tolerance, allowed;
                if (auto value = "channelTolerance" in step.object) tolerance = value.integer;
                if (auto value = "maxDifferentPixels" in step.object) allowed = value.integer;
                enforce(tolerance >= 0 && tolerance <= 8 && allowed >= 0 &&
                    allowed <= cast(long) got.width * got.height / 50,
                    "Render tolerance must be 0..8 channel values and at most 2% different pixels.");
                foreach (pixel; 0 .. cast(size_t) got.width * got.height)
                {
                    bool different;
                    foreach (channel; 0 .. 4)
                    {
                        const delta = cast(int) first[pixel * 4 + channel] - second[pixel * 4 + channel];
                        if (delta < -tolerance || delta > tolerance) different = true;
                    }
                    if (different) ++mismatched;
                }
                row["reference"] = reference; row["actual"] = actual;
                row["width"] = got.width; row["height"] = got.height;
                row["channelTolerance"] = tolerance; row["maxDifferentPixels"] = allowed;
                row["referenceSource"] = step["referenceSource"].str;
                row["referenceSha256"] = sha256Of(cast(const(ubyte)[]) read(reference)).toHexString().idup;
                row["actualSha256"] = sha256Of(cast(const(ubyte)[]) read(actual)).toHexString().idup;
                row["mismatchedPixels"] = cast(long) mismatched;
                row["passed"] = mismatched <= allowed;
                report["steps"].array ~= row;
                if (mismatched > cast(ulong) allowed)
                {
                    result.images = [
                        attachmentImageForInlineData("image/png", "Independent reference", encodePng(expected), true),
                        attachmentImageForInlineData("image/png", "Actual render", encodePng(got), true)];
                }
                enforce(mismatched <= cast(ulong) allowed, "Rendering differs from the independent reference.");
            }
            else
            {
                auto command = outputs.adapt(step["command"], workspace);
                row["requestedCommand"] = step["command"];
                enforce(command.type == JSONType.object, "Step command must contain a program and argument list.");
                command["background"] = false;
                if (!("timeout" in command.object)) command["timeout"] = 120_000;
                const outcome = run(command);
                row["command"] = command;
                row["output"] = outcome.output;
                row["passed"] = !outcome.failed && !outcome.detached;
                report["steps"].array ~= row;
                enforce(!outcome.detached, "Verification command detached; inspect its process before claiming success.");
                enforce(!outcome.failed, "Verification step failed.");
                if (kind == "compile")
                    enforce(outcome.check.endsWith(" compile") || outcome.check.endsWith(" build") ||
                        outcome.check == "cargo check", "Compile evidence requires a recognized compiler/build targeting the task checkout.");
            }
            if (kind != "prepare" && !kinds.canFind(kind)) kinds ~= kind;
        }
        foreach(step;steps.array)
            if(step["kind"].str=="artifacts")validateNativeAssertions(step["assertions"],workspace,inputs);
        enforce((!path.length || readText(path) == text) && fingerprint(workspace, inputs, cancelled) == before,
            "Source inputs or recipe changed during verification; results are stale.");
        foreach (reference, hash; references)
            enforce(sha256Of(cast(const(ubyte)[]) read(reference)).toHexString() == hash,
                "Reference changed during verification; results are stale.");
        enforce(kinds.length > 0, "Preparation alone supplies no verification evidence.");
        if (noChange !is null && noChange.type == JSONType.true_)
        {
            enforce(kinds.canFind("tests") || kinds.canFind("interaction"),
                "An unchanged result needs behavioral tests or interaction evidence, not compilation alone.");
            report["noChangeNeeded"] = true;
        }
        result.passed = true;
        result.check = "verify:";
        foreach (i, kind; kinds) result.check ~= (i ? "," : "") ~ kind;
        report["passed"] = true;
    }
    catch (Exception error)
    {
        report["passed"] = false;
        report["error"] = error.msg;
        if (activeStep.type == JSONType.object) report["failedStep"] = activeStep;
    }
    if (outputs.replacements.length)
    {
        JSONValue isolated;
        foreach (original, effective; outputs.replacements) isolated[original] = effective;
        report["isolatedBuildOutputs"] = isolated;
        report["isolationReason"] = "The original build output is in use or unwritable; verification used a separate artifact and preserved the running application.";
    }
    result.output = report.toPrettyString();
    return result;
}

public string verificationInputsFingerprint(string workspace, JSONValue inputs)
{
    return fingerprint(workspace, inputs, null);
}


public string verificationInputsSignature(string workspace, JSONValue inputs)
{
    string[string] inventories;
    return verificationInputsSignature(workspace, inputs, inventories);
}

public string verificationInputsSignature(string workspace, JSONValue inputs, ref string[string] inventories)
{
    enforce(inputs.type == JSONType.array && inputs.array.length > 0 && inputs.array.length <= 64, "Invalid recipe inputs.");
    string[] components;
    foreach (input; inputs.array)
    {
        enforce(input.type == JSONType.string, "Invalid input path.");
        const path = canonicalPath(absolutePath(input.str, workspace));
        enforce(checkoutOwnsPath(workspace, path), "Input leaves checkout.");
        string signature;
        if (auto cached = path in inventories) signature = *cached;
        else
        {
            string[] states;
            size_t entries;
            ulong bytes;
            void fileState(string current, ulong size, long modified)
            {
                enforce(++entries <= 20_000, "Input inventory exceeds bound.");
                bytes += size; enforce(bytes <= verificationInputMaxBytes, "Inputs exceed bound.");
                states ~= current ~ " " ~ to!string(size) ~ " " ~ to!string(modified);
            }
            void directoryState(string current, size_t depth)
            {
                enforce(++entries <= 20_000 && depth <= 64, "Invalid input inventory.");
                states ~= "dir " ~ current;
                foreach (entry; dirEntries(current, SpanMode.shallow))
                {
                    enforce(!entry.isSymlink, "Input inventory contains a link.");
                    if (entry.isDir) directoryState(entry.name, depth + 1);
                    else { enforce(entry.isFile, "Invalid input file."); fileState(entry.name, entry.size, entry.timeLastModified.stdTime); }
                }
            }
            enforce(!isSymlink(path), "Input inventory contains a link.");
            if (isDir(path)) directoryState(path, 0);
            else { enforce(isFile(path), "Missing input."); fileState(path, getSize(path), timeLastModified(path).stdTime); }
            states.sort();
            SHA256 hash;
            foreach (state; states) { hash.put(cast(const(ubyte)[]) state); hash.put(cast(const(ubyte)[]) "\0"); }
            signature = hash.finish().toHexString().idup;
            inventories[path] = signature;
        }
        components ~= path ~ " " ~ signature;
    }
    components.sort();
    SHA256 result;
    foreach (component; components) { result.put(cast(const(ubyte)[]) component); result.put(cast(const(ubyte)[]) "\0"); }
    return result.finish().toHexString().idup;
}
