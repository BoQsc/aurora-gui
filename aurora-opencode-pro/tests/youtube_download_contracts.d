module youtube_download_contracts;

import auroraopencode.core : OpenCodeToolCall, Settings, loadSettings,
    saveSettings, setOpencodeStateDirectoryForTesting;
import auroraopencode.planmode : planBlocksTool;
import auroraopencode.tools : builtinToolDefinitions, executeTool,
    nativeOnlyToolDefinitions, toolSteeringPrompt;
import auroraopencode.toolscheduler : parallelTool;
import auroraopencode.youtubedownload : setYoutubeDownloadSetting,
    youtubeDownloadExecute, youtubeDownloadVideoId;
import std.array : join;
import std.exception : collectException;
import std.file : exists, mkdirRecurse, readText, rmdirRecurse, tempDir, write;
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

private string playerJson()
{
    return `{"playabilityStatus":{"status":"OK"},"videoDetails":` ~
        `{"title":"Test Video: A/B","author":"Test Channel"},"streamingData":` ~
        `{"adaptiveFormats":[` ~
        `{"itag":137,"mimeType":"video/mp4; codecs=\"avc1.640028\"",` ~
        `"qualityLabel":"1080p","height":1080,"bitrate":5000000,` ~
        `"contentLength":"80000000","url":"https://streams.example/v137"},` ~
        `{"itag":248,"mimeType":"video/webm; codecs=\"vp9\"",` ~
        `"qualityLabel":"1080p","height":1080,"bitrate":3000000,` ~
        `"contentLength":"60000000","url":"https://streams.example/v248"},` ~
        `{"itag":401,"mimeType":"video/mp4; codecs=\"av01.0.12M.08\"",` ~
        `"qualityLabel":"2160p","height":2160,"bitrate":12000000,` ~
        `"contentLength":"240000000","url":"https://streams.example/v401"},` ~
        `{"itag":136,"mimeType":"video/mp4; codecs=\"avc1.4d401f\"",` ~
        `"qualityLabel":"720p","height":720,"bitrate":2500000,` ~
        `"contentLength":"20000000","url":"https://streams.example/v136"},` ~
        `{"itag":140,"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"",` ~
        `"bitrate":128000,"contentLength":"1300000",` ~
        `"url":"https://streams.example/a140"},` ~
        `{"itag":251,"mimeType":"audio/webm; codecs=\"opus\"",` ~
        `"bitrate":160000,"contentLength":"1600000",` ~
        `"url":"https://streams.example/a251"}]}}}`;
}

int main()
{
    const dir = buildPath(tempDir(),
        "aurora-youtube-download-test-" ~ randomUUID().toString());
    const state = buildPath(dir, "state");
    mkdirRecurse(state);
    scope (exit) collectException(rmdirRecurse(dir));
    setOpencodeStateDirectoryForTesting(state);

    // Settings: default on, round-trips through settings.json, and an older
    // file without the field keeps the default.
    Settings defaults;
    assert(defaults.youtubeDownload, "youtubeDownload must default to on");
    assert(loadSettings().youtubeDownload,
        "missing settings.json must keep youtubeDownload on");
    Settings changed;
    changed.youtubeDownload = false;
    saveSettings(changed);
    assert(!loadSettings().youtubeDownload,
        "youtubeDownload=false must persist");
    changed.youtubeDownload = true;
    saveSettings(changed);
    assert(loadSettings().youtubeDownload,
        "youtubeDownload=true must persist");
    write(buildPath(state, "settings.json"), `{"settingsVersion":8}`);
    assert(loadSettings().youtubeDownload,
        "an existing settings file without youtubeDownload must default on");

    // Enabled by default: advertised in both toolsets and the steering prompt,
    // and classified as a file-writing (not parallel, not Plan-mode) tool.
    setYoutubeDownloadSetting(true);
    assert(hasTool("youtube_download", false),
        "builtin toolset must include youtube_download by default");
    assert(hasTool("youtube_download", true),
        "native toolset must include youtube_download by default");
    assert(toolSteeringPrompt(true).indexOf("youtube_download") >= 0,
        "steering prompt must advertise youtube_download by default");
    auto probeCall = OpenCodeToolCall("probe-ytd", "youtube_download", `{}`);
    assert(!parallelTool(probeCall),
        "youtube_download writes a file and must not be parallel-safe");
    assert(planBlocksTool("youtube_download", `{}`),
        "youtube_download must be blocked in Plan mode");

    // Disabled in Settings: removed from both toolsets, prompt and execution.
    setYoutubeDownloadSetting(false);
    assert(!hasTool("youtube_download", false),
        "Settings off must hide youtube_download from the builtin toolset");
    assert(!hasTool("youtube_download", true),
        "Settings off must hide youtube_download from the native toolset");
    assert(toolSteeringPrompt(true).indexOf("youtube_download") < 0,
        "Settings off must remove youtube_download from the steering prompt");
    auto disabled = executeTool(OpenCodeToolCall("call_disabled",
        "youtube_download", `{"url":"0d8YnuSfUos"}`), dir);
    assert(disabled.failed && disabled.output.indexOf("disabled in Settings") >= 0,
        "a disabled call must fail deterministically: " ~ disabled.output);
    setYoutubeDownloadSetting(true);
    assert(toolSteeringPrompt(true).indexOf("youtube_download") >= 0,
        "turning the switch back on must restore the prompt mention");

    // Input validation is deterministic before any network work.
    auto missing = youtubeDownloadExecute(`{}`, dir, null);
    assert(missing[1] && missing[0].indexOf("url") >= 0,
        "missing url must be rejected: " ~ missing[0]);
    auto lowQuality = youtubeDownloadExecute(
        `{"url":"0d8YnuSfUos","quality":"720p"}`, dir, null);
    assert(lowQuality[1] && lowQuality[0].indexOf("1080p") >= 0,
        "quality below 1080p must be rejected: " ~ lowQuality[0]);
    auto badUrl = youtubeDownloadExecute(
        `{"url":"https://example.com/not-youtube"}`, dir, null);
    assert(badUrl[1] && badUrl[0].indexOf("invalid YouTube URL") >= 0,
        "non-YouTube URL must be rejected: " ~ badUrl[0]);
    assert(youtubeDownloadVideoId(
        "https://www.youtube.com/watch?v=0d8YnuSfUos") == "0d8YnuSfUos");
    assert(youtubeDownloadVideoId(
        "https://youtu.be/0d8YnuSfUos?si=abc") == "0d8YnuSfUos");
    assert(youtubeDownloadVideoId("0d8YnuSfUos") == "0d8YnuSfUos");
    assert(youtubeDownloadVideoId("https://example.com/watch?v=x") == "");

    // Fake process runner: serves the watch page, the Innertube player JSON,
    // the stream downloads, and ffmpeg (probe + merge).
    string[] downloadedUrls;
    string[] streamTempPaths;
    string[] ffmpegMergeArgs;
    string capturedPlayerRequest;
    string[] lastFfmpegArgs;
    auto runner = delegate(string[] argv, string workdir, int timeout)
    {
        if (argv[0] == "ffmpeg")
        {
            lastFfmpegArgs = argv.dup;
            if (indexOf(argv[$ - 1], "-version") >= 0 || (argv.length > 1 && argv[1] == "-version"))
                return tuple("ffmpeg version 9.0.2-test", false);
            ffmpegMergeArgs = argv.dup;
            write(argv[$ - 1], "merged-video-bytes");
            return tuple("", false);
        }
        const url = argv[$ - 1];
        const outPath = findFlagValue(argv, "--output");
        assert(outPath.length > 0, "curl call must carry --output");
        if (indexOf(url, "youtube.com/watch?v=0d8YnuSfUos") >= 0)
            write(outPath, `{"INNERTUBE_API_KEY":"TEST_KEY"}`);
        else if (indexOf(url, "youtubei/v1/player?key=TEST_KEY") >= 0)
        {
            foreach (arg; argv)
                if (arg.length > 1 && arg[0] == '@')
                    capturedPlayerRequest = readText(arg[1 .. $]);
            write(outPath, playerJson());
        }
        else if (indexOf(url, "streams.example/") >= 0)
        {
            downloadedUrls ~= url;
            streamTempPaths ~= outPath;
            write(outPath, "stream-bytes:" ~ url);
        }
        else return tuple("curl: (22) HTTP 404", true);
        return tuple("\r\nAURORA_YTD_HTTP\r\n200\r\n", false);
    };

    // Default 1080p: best MP4/AVC1 video at <=1080p + best audio, merged.
    auto result1080 = youtubeDownloadExecute(
        `{"url":"https://www.youtube.com/watch?v=0d8YnuSfUos"}`, dir, runner);
    assert(!result1080[1], "1080p download failed: " ~ result1080[0]);
    assert(capturedPlayerRequest.indexOf("ANDROID") >= 0 &&
        capturedPlayerRequest.indexOf("0d8YnuSfUos") >= 0,
        "player request must use the Android Innertube client: " ~
        capturedPlayerRequest);
    const expected1080 = buildPath(dir, "Test Video AB.mp4");
    assert(exists(expected1080), "default destination was not created: " ~
        expected1080);
    assert(readText(expected1080) == "merged-video-bytes",
        "merged output mismatch");
    assert(result1080[0].indexOf("Title: Test Video: A/B") >= 0, result1080[0]);
    assert(result1080[0].indexOf("Selected: 1080p") >= 0, result1080[0]);
    assert(result1080[0].indexOf("video itag 137") >= 0, result1080[0]);
    assert(result1080[0].indexOf("audio itag 140") >= 0, result1080[0]);
    assert(result1080[0].indexOf("container mp4") >= 0, result1080[0]);
    assert(downloadedUrls.length == 2 &&
        downloadedUrls[0] == "https://streams.example/v137" &&
        downloadedUrls[1] == "https://streams.example/a140",
        "must download itag 137 + itag 140, got: " ~ downloadedUrls.join(", "));
    assert(ffmpegMergeArgs.length > 0,
        "ffmpeg merge must have been invoked");
    bool sawCopy, sawFaststart;
    foreach (i, arg; ffmpegMergeArgs)
    {
        if (arg == "copy") sawCopy = true;
        if (arg == "+faststart") sawFaststart = true;
    }
    assert(sawCopy && sawFaststart,
        "ffmpeg merge must use -c copy and faststart for mp4");
    assert(ffmpegMergeArgs[$ - 1] == expected1080,
        "ffmpeg output path mismatch");
    foreach (tempPath; streamTempPaths)
        assert(!exists(tempPath), "temporary stream must be removed: " ~ tempPath);

    // 2160p with explicit filePath: best available height is chosen (itag 401).
    downloadedUrls = null;
    auto result2160 = youtubeDownloadExecute(
        `{"url":"0d8YnuSfUos","quality":"2160p","filePath":"clips/four-k.mp4"}`,
        dir, runner);
    assert(!result2160[1], "2160p download failed: " ~ result2160[0]);
    const expected2160 = buildPath(dir, "clips", "four-k.mp4");
    assert(exists(expected2160), "explicit filePath was not created: " ~
        expected2160);
    assert(result2160[0].indexOf("video itag 401") >= 0, result2160[0]);
    assert(downloadedUrls.length == 2 &&
        downloadedUrls[0] == "https://streams.example/v401",
        "2160p must download itag 401, got: " ~ downloadedUrls.join(", "));

    // Existing destination is never overwritten.
    write(buildPath(dir, "exists.mp4"), "keep-me");
    auto existing = youtubeDownloadExecute(
        `{"url":"0d8YnuSfUos","filePath":"exists.mp4"}`, dir, runner);
    assert(existing[1] && existing[0].indexOf("already exists") >= 0,
        "existing destination must be refused: " ~ existing[0]);
    assert(readText(buildPath(dir, "exists.mp4")) == "keep-me",
        "existing destination must not be overwritten");

    // Missing ffmpeg fails early with a clear message.
    auto noFfmpeg = delegate(string[] argv, string workdir, int timeout)
    {
        if (argv[0] == "ffmpeg") return tuple("ffmpeg: program not found", true);
        const url = argv[$ - 1];
        const outPath = findFlagValue(argv, "--output");
        if (indexOf(url, "youtube.com/watch?v=0d8YnuSfUos") >= 0)
            write(outPath, `{"INNERTUBE_API_KEY":"TEST_KEY"}`);
        else if (indexOf(url, "youtubei/v1/player?key=TEST_KEY") >= 0)
            write(outPath, playerJson());
        else return tuple("curl: (22) HTTP 404", true);
        return tuple("\r\nAURORA_YTD_HTTP\r\n200\r\n", false);
    };
    auto missingFfmpeg = youtubeDownloadExecute(
        `{"url":"0d8YnuSfUos","filePath":"no-ffmpeg.mp4"}`, dir, noFfmpeg);
    assert(missingFfmpeg[1] && missingFfmpeg[0].indexOf("ffmpeg is required") >= 0,
        "missing ffmpeg must fail with a clear message: " ~ missingFfmpeg[0]);
    assert(!exists(buildPath(dir, "no-ffmpeg.mp4")),
        "missing ffmpeg must not create the destination");

    // Protected streams: direct curl download refused with 403 -> yt-dlp
    // chunked fallback is used when the yt-dlp module is installed.
    string[] ytDlpDownloadArgs;
    bool triedYtDlpVersion;
    auto fallbackRunner = delegate(string[] argv, string workdir, int timeout)
    {
        if (argv[0] == "ffmpeg")
            return tuple("ffmpeg version 9.0.2-test", false);
        if (argv[0] == "yt-dlp")
            return tuple("yt-dlp: program not found", true);
        if (argv[0] == "python" && argv.length > 2 && argv[1] == "-m" &&
            argv[2] == "yt_dlp")
        {
            if (argv.length > 3 && argv[$ - 1] == "--version")
            {
                triedYtDlpVersion = true;
                return tuple("2026.08.19", false);
            }
            ytDlpDownloadArgs = argv.dup;
            const outPath = findFlagValue(argv, "-o");
            assert(outPath.length > 0, "yt-dlp call must carry -o");
            write(outPath, "ytdlp-fallback-bytes");
            return tuple("[download] Download completed", false);
        }
        const url = argv[$ - 1];
        const outPath = findFlagValue(argv, "--output");
        if (indexOf(url, "youtube.com/watch?v=") >= 0)
            write(outPath, `{"INNERTUBE_API_KEY":"TEST_KEY"}`);
        else if (indexOf(url, "youtubei/v1/player?key=TEST_KEY") >= 0)
            write(outPath, playerJson());
        else if (indexOf(url, "streams.example/") >= 0)
            return tuple("curl: (22) The requested URL returned error: 403", true);
        else return tuple("curl: (22) HTTP 404", true);
        return tuple("\r\nAURORA_YTD_HTTP\r\n200\r\n", false);
    };
    auto fallbackResult = youtubeDownloadExecute(
        `{"url":"H4T-l9Lu8s8","quality":"1080p","filePath":"protected/out.mp4"}`,
        dir, fallbackRunner);
    assert(!fallbackResult[1],
        "protected stream fallback failed: " ~ fallbackResult[0]);
    assert(triedYtDlpVersion, "yt-dlp availability must be probed on fallback");
    const fallbackPath = buildPath(dir, "protected", "out.mp4");
    assert(exists(fallbackPath), "yt-dlp fallback destination not created");
    assert(readText(fallbackPath) == "ytdlp-fallback-bytes",
        "yt-dlp fallback output mismatch");
    assert(fallbackResult[0].indexOf("yt-dlp") >= 0,
        "report must mention the yt-dlp fallback: " ~ fallbackResult[0]);
    assert(ytDlpDownloadArgs.length > 0 &&
        ytDlpDownloadArgs.join(" ").indexOf("--http-chunk-size 1M") >= 0,
        "yt-dlp fallback must use --http-chunk-size 1M: " ~
        ytDlpDownloadArgs.join(" "));
    bool sawHeightSelector;
    foreach (i, arg; ytDlpDownloadArgs)
        if (arg == "-f" && i + 1 < ytDlpDownloadArgs.length &&
            ytDlpDownloadArgs[i + 1].indexOf("height<=1080") >= 0)
            sawHeightSelector = true;
    assert(sawHeightSelector,
        "yt-dlp format selector must respect the requested height");

    // Without yt-dlp the protected stream still fails with a clear message.
    auto noYtDlp = delegate(string[] argv, string workdir, int timeout)
    {
        if (argv[0] == "ffmpeg") return tuple("ffmpeg version 9.0.2-test", false);
        bool isYtDlpArg;
        if (argv[0] == "yt-dlp") isYtDlpArg = true;
        foreach (arg; argv) if (arg == "yt_dlp") isYtDlpArg = true;
        if (isYtDlpArg) return tuple(argv[0] ~ ": not found", true);
        const url = argv[$ - 1];
        const outPath = findFlagValue(argv, "--output");
        if (indexOf(url, "youtube.com/watch?v=") >= 0)
            write(outPath, `{"INNERTUBE_API_KEY":"TEST_KEY"}`);
        else if (indexOf(url, "youtubei/v1/player?key=TEST_KEY") >= 0)
            write(outPath, playerJson());
        else if (indexOf(url, "streams.example/") >= 0)
            return tuple("curl: (22) The requested URL returned error: 403", true);
        else return tuple("curl: (22) HTTP 404", true);
        return tuple("\r\nAURORA_YTD_HTTP\r\n200\r\n", false);
    };
    auto noFallback = youtubeDownloadExecute(
        `{"url":"0d8YnuSfUos","filePath":"protected/nope.mp4"}`, dir, noYtDlp);
    assert(noFallback[1] && noFallback[0].indexOf("403") >= 0 &&
        noFallback[0].indexOf("yt-dlp") >= 0,
        "missing yt-dlp must surface both the 403 and the unavailable fallback: " ~
        noFallback[0]);
    assert(!exists(buildPath(dir, "protected", "nope.mp4")),
        "missing yt-dlp fallback must not create the destination");

    setYoutubeDownloadSetting(true);
    writeln("PASS youtube_download: settings toggle, prompt, Plan/parallel " ~
        "classification, validation, 1080p/2160p selection, ffmpeg merge, " ~
        "destination safety, missing-ffmpeg error and yt-dlp fallback");
    return 0;
}
