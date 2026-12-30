module youtube_transcript_contracts;

import auroraopencode.core : OpenCodeToolCall, Settings, loadSettings,
    saveSettings, setOpencodeStateDirectoryForTesting;
import auroraopencode.planmode : planBlocksTool;
import auroraopencode.tools : builtinToolDefinitions, executeTool,
    nativeOnlyToolDefinitions, toolSteeringPrompt;
import auroraopencode.toolscheduler : parallelTool;
import auroraopencode.youtubetranscript : setYoutubeTranscriptSetting,
    youtubeTranscriptExecute, youtubeTranscriptVideoId;
import std.exception : collectException;
import std.file : mkdirRecurse, readText, rmdirRecurse, tempDir, write;
import std.path : buildPath;
import std.stdio : writeln;
import std.string : indexOf;
import std.typecons : Tuple, tuple;
import std.uuid : randomUUID;

private bool hasTool(string wanted, bool nativeOnly)
{
    auto defs = nativeOnly ? nativeOnlyToolDefinitions() : builtinToolDefinitions();
    foreach (tool; defs)
        if (tool.name == wanted) return true;
    return false;
}

private string findFlagValue(string[] argv, string flag)
{
    foreach (i; 0 .. argv.length - 1)
        if (argv[i] == flag) return argv[i + 1];
    return "";
}

int main()
{
    const dir = buildPath(tempDir(),
        "aurora-youtube-transcript-test-" ~ randomUUID().toString());
    const state = buildPath(dir, "state");
    mkdirRecurse(state);
    scope (exit) collectException(rmdirRecurse(dir));
    setOpencodeStateDirectoryForTesting(state);

    // Settings: default on, round-trips through settings.json, and an older
    // file without the field keeps the default.
    Settings defaults;
    assert(defaults.youtubeTranscript, "youtubeTranscript must default to on");
    assert(loadSettings().youtubeTranscript,
        "missing settings.json must keep youtubeTranscript on");
    Settings changed;
    changed.youtubeTranscript = false;
    saveSettings(changed);
    assert(!loadSettings().youtubeTranscript,
        "youtubeTranscript=false must persist");
    changed.youtubeTranscript = true;
    saveSettings(changed);
    assert(loadSettings().youtubeTranscript,
        "youtubeTranscript=true must persist");
    write(buildPath(state, "settings.json"), `{"settingsVersion":8}`);
    assert(loadSettings().youtubeTranscript,
        "an existing settings file without youtubeTranscript must default on");

    // Enabled by default: advertised in both toolsets and the steering prompt.
    setYoutubeTranscriptSetting(true);
    assert(hasTool("youtube_transcript", false),
        "builtin toolset must include youtube_transcript by default");
    assert(hasTool("youtube_transcript", true),
        "native toolset must include youtube_transcript by default");
    assert(toolSteeringPrompt(true).indexOf("youtube_transcript") >= 0,
        "steering prompt must advertise youtube_transcript by default");
    auto probeCall = OpenCodeToolCall("probe-ytt", "youtube_transcript", `{}`);
    assert(parallelTool(probeCall),
        "youtube_transcript is read-only network I/O and must be parallel-safe");
    assert(!planBlocksTool("youtube_transcript", `{}`),
        "youtube_transcript must stay available in Plan mode");

    // Disabled in Settings: removed from both toolsets, prompt and execution.
    setYoutubeTranscriptSetting(false);
    assert(!hasTool("youtube_transcript", false),
        "Settings off must hide youtube_transcript from the builtin toolset");
    assert(!hasTool("youtube_transcript", true),
        "Settings off must hide youtube_transcript from the native toolset");
    assert(toolSteeringPrompt(true).indexOf("youtube_transcript") < 0,
        "Settings off must remove youtube_transcript from the steering prompt");
    auto disabled = executeTool(OpenCodeToolCall("call_disabled",
        "youtube_transcript", `{"url":"0d8YnuSfUos"}`), dir);
    assert(disabled.failed && disabled.output.indexOf("disabled in Settings") >= 0,
        "a disabled call must fail deterministically: " ~ disabled.output);
    setYoutubeTranscriptSetting(true);
    assert(toolSteeringPrompt(true).indexOf("youtube_transcript") >= 0,
        "turning the switch back on must restore the prompt mention");

    // Input validation is deterministic before any network work.
    auto missing = executeTool(OpenCodeToolCall("call_missing",
        "youtube_transcript", `{}`), dir);
    assert(missing.failed && missing.output.indexOf("url") >= 0,
        "missing url must be rejected: " ~ missing.output);
    assert(youtubeTranscriptVideoId(
        "https://www.youtube.com/watch?v=0d8YnuSfUos") == "0d8YnuSfUos");
    assert(youtubeTranscriptVideoId(
        "https://youtu.be/0d8YnuSfUos?si=abc") == "0d8YnuSfUos");
    assert(youtubeTranscriptVideoId(
        "https://www.youtube.com/shorts/0d8YnuSfUos") == "0d8YnuSfUos");
    assert(youtubeTranscriptVideoId("0d8YnuSfUos") == "0d8YnuSfUos");
    assert(youtubeTranscriptVideoId("https://example.com/watch?v=x") == "");
    assert(youtubeTranscriptVideoId("not a video") == "");

    // Fake network: watch page -> innertube player -> caption XML.
    string capturedCaptionUrl;
    bool sawPlayerPost;
    string capturedPlayerRequest;
    auto runner = delegate(string[] argv, string workdir, int timeout)
    {
        const url = argv[$ - 1];
        const outPath = findFlagValue(argv, "--output");
        string body;
        if (indexOf(url, "youtube.com/watch?v=0d8YnuSfUos") >= 0)
            body = `{"INNERTUBE_API_KEY":"TEST_KEY"}`;
        else if (indexOf(url, "youtubei/v1/player?key=TEST_KEY") >= 0)
        {
            sawPlayerPost = true;
            foreach (arg; argv)
                if (arg.length > 1 && arg[0] == '@')
                    capturedPlayerRequest = readText(arg[1 .. $]);
            body = `{"playabilityStatus":{"status":"OK"},"videoDetails":` ~
                `{"title":"Test Video","author":"Test Channel"},"captions":` ~
                `{"playerCaptionsTracklistRenderer":{"captionTracks":[` ~
                `{"languageCode":"lt","kind":"asr","baseUrl":"https://captions.example/lt"},` ~
                `{"languageCode":"en","kind":"asr","baseUrl":"https://captions.example/en?x=1&fmt=srv3"}]}}}`;
        }
        else if (indexOf(url, "captions.example/en") >= 0)
        {
            capturedCaptionUrl = url;
            body = `<?xml version="1.0" encoding="utf-8" ?><transcript>` ~
                `<text start="0" dur="2">Hello &amp; welcome.</text>` ~
                `<text start="2" dur="2">[laughter] Next sentence &lt;tag&gt;.</text>` ~
                `<text start="5" dur="1">Another line!</text></transcript>`;
        }
        else return tuple("curl: (22) HTTP 404", true);
        write(outPath, body);
        // Windows runProcess/curl output uses CRLF; the parser must still
        // recognize the HTTP 200 status marker (regression for "no HTTP status").
        return tuple("\r\nAURORA_YTT_HTTP\r\n200\r\n", false);
    };

    auto plain = youtubeTranscriptExecute(
        `{"url":"https://www.youtube.com/watch?v=0d8YnuSfUos"}`, dir, runner);
    assert(!plain[1], "plain transcript fetch failed: " ~ plain[0]);
    assert(sawPlayerPost, "the Innertube player request was not made");
    assert(capturedPlayerRequest.indexOf("ANDROID") >= 0 &&
        capturedPlayerRequest.indexOf("20.10.38") >= 0 &&
        capturedPlayerRequest.indexOf("0d8YnuSfUos") >= 0,
        "player request must use the Android Innertube client: " ~
        capturedPlayerRequest);
    assert(capturedCaptionUrl == "https://captions.example/en?x=1",
        "fmt=srv3 must be stripped from the caption baseUrl: " ~
        capturedCaptionUrl);
    assert(plain[0].indexOf("Title: Test Video") >= 0, plain[0]);
    assert(plain[0].indexOf("Channel: Test Channel") >= 0, plain[0]);
    assert(plain[0].indexOf("Language: en (auto-generated)") >= 0, plain[0]);
    assert(plain[0].indexOf("Segments: 3") >= 0, plain[0]);
    assert(plain[0].indexOf(
        "Hello & welcome. Next sentence <tag>. Another line!") >= 0,
        "plain transcript text mismatch: " ~ plain[0]);
    assert(plain[0].indexOf("[laughter]") < 0,
        "non-speech annotations must be stripped: " ~ plain[0]);

    auto stamped = youtubeTranscriptExecute(
        `{"url":"0d8YnuSfUos","timestamps":true}`, dir, runner);
    assert(!stamped[1], "timestamped transcript fetch failed: " ~ stamped[0]);
    assert(stamped[0].indexOf("[0:00] Hello & welcome.") >= 0, stamped[0]);
    assert(stamped[0].indexOf("[0:02] Next sentence <tag>.") >= 0, stamped[0]);
    assert(stamped[0].indexOf("[0:05] Another line!") >= 0, stamped[0]);

    auto missingLang = youtubeTranscriptExecute(
        `{"url":"0d8YnuSfUos","lang":"fr"}`, dir, runner);
    assert(missingLang[1] && missingLang[0].indexOf("no caption track") >= 0 &&
        missingLang[0].indexOf("Available: en, lt") >= 0,
        "missing language must list available tracks: " ~ missingLang[0]);

    setYoutubeTranscriptSetting(true);
    writeln("PASS youtube_transcript: settings toggle, prompt, validation, " ~
        "Innertube flow, XML parsing and timestamp formatting");
    return 0;
}
