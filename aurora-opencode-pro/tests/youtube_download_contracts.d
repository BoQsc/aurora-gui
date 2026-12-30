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
import std.conv : to;
import std.exception : collectException;
import std.file : exists, mkdirRecurse, readText, rmdirRecurse, tempDir, write;
import std.path : buildPath;
import std.stdio : writeln;
import std.string : indexOf, replace;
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

private string visionosPlayerJson()
{
    return `{"playabilityStatus":{"status":"OK"},"videoDetails":` ~
        `{"title":"Test Video: A/B","author":"Test Channel"},"streamingData":` ~
        `{"adaptiveFormats":[` ~
        `{"itag":136,"mimeType":"video/mp4; codecs=\"avc1.4d401f\"",` ~
        `"qualityLabel":"720p","height":720,"bitrate":2500000,` ~
        `"contentLength":"2500000","url":"https://vision.example/v136"},` ~
        `{"itag":140,"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"",` ~
        `"bitrate":128000,"contentLength":"1200000",` ~
        `"url":"https://vision.example/a140"}]}}}`;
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

    // Protected streams: direct curl download refused with 403 -> native
    // VISIONOS player request (with the watch page's visitor data) and 1 MiB
    // ranged chunks are used; no third-party downloader is involved.
    bool sawVisionosPlayerRequest;
    bool sawVisionosHeaders;
    string[] chunkRangeArgs;
    string[] fallbackFfmpegArgs;
    auto nativeRunner = delegate(string[] argv, string workdir, int timeout)
    {
        if (argv[0] == "ffmpeg")
        {
            if (indexOf(argv[$ - 1], "-version") >= 0 ||
                (argv.length > 1 && argv[1] == "-version"))
                return tuple("ffmpeg version 9.0.2-test", false);
            fallbackFfmpegArgs = argv.dup;
            write(argv[$ - 1], "native-fallback-merged");
            return tuple("", false);
        }
        const url = argv[$ - 1];
        const outPath = findFlagValue(argv, "--output");
        if (indexOf(url, "youtube.com/watch?v=") >= 0)
        {
            assert(outPath.length > 0, "watch page curl needs --output");
            write(outPath,
                `{"INNERTUBE_API_KEY":"TEST_KEY","VISITOR_DATA":"TEST_VISITOR"}`);
            return tuple("\r\nAURORA_YTD_HTTP\r\n200\r\n", false);
        }
        if (indexOf(url, "youtubei/v1/player?key=TEST_KEY") >= 0)
        {
            string requestBody;
            foreach (i, arg; argv)
                if (arg.length > 1 && arg[0] == '@')
                    requestBody = readText(arg[1 .. $]);
            if (requestBody.indexOf("VISIONOS") >= 0)
            {
                sawVisionosPlayerRequest = true;
                const joined = argv.join("\n");
                if (joined.indexOf("X-YouTube-Client-Name: 101") >= 0 &&
                    joined.indexOf("X-YouTube-Client-Version: 1.02") >= 0 &&
                    joined.indexOf("X-Goog-Visitor-Id: TEST_VISITOR") >= 0 &&
                    requestBody.indexOf("playbackContext") >= 0)
                    sawVisionosHeaders = true;
                write(outPath, visionosPlayerJson());
                return tuple("\r\nAURORA_YTD_HTTP\r\n200\r\n", false);
            }
            write(outPath, playerJson());
            return tuple("\r\nAURORA_YTD_HTTP\r\n200\r\n", false);
        }
        if (indexOf(url, "streams.example/") >= 0)
            return tuple("curl: (22) The requested URL returned error: 403", true);
        if (indexOf(url, "vision.example/") >= 0)
        {
            const range = findFlagValue(argv, "-r");
            chunkRangeArgs ~= url ~ " " ~ range;
            const dash = range.indexOf("-");
            assert(dash > 0, "chunk request must carry -r start-end");
            const start = to!long(range[0 .. dash]);
            const end = to!long(range[dash + 1 .. $]);
            assert(outPath.length > 0, "chunk curl needs --output");
            const size = cast(size_t)(end - start + 1);
            auto bytes = new char[size];
            bytes[] = 'x';
            write(outPath, bytes);
            return tuple("\r\nAURORA_YTD_HTTP\r\n206\r\n", false);
        }
        return tuple("curl: (22) HTTP 404", true);
    };
    auto fallbackResult = youtubeDownloadExecute(
        `{"url":"H4T-l9Lu8s8","quality":"1080p","filePath":"protected/out.mp4"}`,
        dir, nativeRunner);
    assert(!fallbackResult[1],
        "protected stream native fallback failed: " ~ fallbackResult[0]);
    assert(sawVisionosPlayerRequest,
        "a VISIONOS player request must be made after the direct 403");
    assert(sawVisionosHeaders,
        "VISIONOS player request must carry client/visitor headers and playbackContext");
    assert(fallbackResult[0].indexOf("VISIONOS") >= 0,
        "report must mention the native VISIONOS fallback: " ~ fallbackResult[0]);
    const fallbackPath = buildPath(dir, "protected", "out.mp4");
    assert(exists(fallbackPath), "native fallback destination not created");
    assert(readText(fallbackPath) == "native-fallback-merged",
        "native fallback output mismatch");
    bool sawFirstChunk, sawSecondChunk;
    foreach (entry; chunkRangeArgs)
    {
        if (entry == "https://vision.example/v136 0-1048575") sawFirstChunk = true;
        if (entry == "https://vision.example/v136 1048576-2097151") sawSecondChunk = true;
    }
    assert(sawFirstChunk && sawSecondChunk,
        "native fallback must download the video in 1 MiB ranged chunks");
    assert(fallbackFfmpegArgs.length > 0,
        "native fallback must still merge with ffmpeg");

    // A transient gated VISIONOS response (chunked ranges return 403) is
    // retried with a refreshed watch page and player response.
    size_t visionosAttempts;
    size_t watchRequests;
    string[] retryFfmpegArgs;
    auto flakyRunner = delegate(string[] argv, string workdir, int timeout)
    {
        if (argv[0] == "ffmpeg")
        {
            if (indexOf(argv[$ - 1], "-version") >= 0 ||
                (argv.length > 1 && argv[1] == "-version"))
                return tuple("ffmpeg version 9.0.2-test", false);
            retryFfmpegArgs = argv.dup;
            write(argv[$ - 1], "retried-native-merged");
            return tuple("", false);
        }
        const url = argv[$ - 1];
        const outPath = findFlagValue(argv, "--output");
        if (indexOf(url, "youtube.com/watch?v=") >= 0)
        {
            ++watchRequests;
            write(outPath,
                `{"INNERTUBE_API_KEY":"TEST_KEY","VISITOR_DATA":"VISITOR_` ~
                to!string(watchRequests) ~ `"}`);
            return tuple("\r\nAURORA_YTD_HTTP\r\n200\r\n", false);
        }
        if (indexOf(url, "youtubei/v1/player?key=TEST_KEY") >= 0)
        {
            string requestBody;
            foreach (i, arg; argv)
                if (arg.length > 1 && arg[0] == '@')
                    requestBody = readText(arg[1 .. $]);
            if (requestBody.indexOf("VISIONOS") >= 0)
            {
                ++visionosAttempts;
                if (visionosAttempts == 1)
                    write(outPath, visionosPlayerJson().replace(
                        "vision.example", "gated.example"));
                else
                    write(outPath, visionosPlayerJson());
                return tuple("\r\nAURORA_YTD_HTTP\r\n200\r\n", false);
            }
            write(outPath, playerJson());
            return tuple("\r\nAURORA_YTD_HTTP\r\n200\r\n", false);
        }
        if (indexOf(url, "streams.example/") >= 0)
            return tuple("curl: (22) The requested URL returned error: 403", true);
        if (indexOf(url, "gated.example/") >= 0)
            return tuple("curl: (22) The requested URL returned error: 403", true);
        if (indexOf(url, "vision.example/") >= 0)
        {
            const range = findFlagValue(argv, "-r");
            const dash = range.indexOf("-");
            const start = to!long(range[0 .. dash]);
            const end = to!long(range[dash + 1 .. $]);
            const size = cast(size_t)(end - start + 1);
            auto bytes = new char[size];
            bytes[] = 'y';
            write(outPath, bytes);
            return tuple("\r\nAURORA_YTD_HTTP\r\n206\r\n", false);
        }
        return tuple("curl: (22) HTTP 404", true);
    };
    auto retryResult = youtubeDownloadExecute(
        `{"url":"H4T-l9Lu8s8","quality":"1080p","filePath":"protected/retry.mp4"}`,
        dir, flakyRunner);
    assert(!retryResult[1],
        "native fallback must retry a gated VISIONOS response: " ~ retryResult[0]);
    assert(visionosAttempts == 2,
        "a gated VISIONOS response must be retried once: " ~
        to!string(visionosAttempts));
    assert(watchRequests >= 2,
        "the retry must fetch a fresh watch page/visitor data: " ~
        to!string(watchRequests));
    const retryPath = buildPath(dir, "protected", "retry.mp4");
    assert(exists(retryPath) && readText(retryPath) == "retried-native-merged",
        "retried native fallback output mismatch");
    assert(retryFfmpegArgs.length > 0,
        "retried fallback must merge with ffmpeg");

    // If the VISIONOS retry is refused too, the error names both failures and
    // leaves no destination behind.
    auto failingNative = delegate(string[] argv, string workdir, int timeout)
    {
        if (argv[0] == "ffmpeg") return tuple("ffmpeg version 9.0.2-test", false);
        const url = argv[$ - 1];
        const outPath = findFlagValue(argv, "--output");
        if (indexOf(url, "youtube.com/watch?v=") >= 0)
        {
            write(outPath,
                `{"INNERTUBE_API_KEY":"TEST_KEY","VISITOR_DATA":"TEST_VISITOR"}`);
            return tuple("\r\nAURORA_YTD_HTTP\r\n200\r\n", false);
        }
        else if (indexOf(url, "youtubei/v1/player?key=TEST_KEY") >= 0)
        {
            string requestBody;
            foreach (i, arg; argv)
                if (arg.length > 1 && arg[0] == '@')
                    requestBody = readText(arg[1 .. $]);
            if (requestBody.indexOf("VISIONOS") >= 0)
                return tuple("curl: (22) The requested URL returned error: 429", true);
            write(outPath, playerJson());
            return tuple("\r\nAURORA_YTD_HTTP\r\n200\r\n", false);
        }
        else if (indexOf(url, "streams.example/") >= 0)
            return tuple("curl: (22) The requested URL returned error: 403", true);
        return tuple("curl: (22) HTTP 404", true);
    };
    auto noFallback = youtubeDownloadExecute(
        `{"url":"0d8YnuSfUos","filePath":"protected/nope.mp4"}`, dir, failingNative);
    assert(noFallback[1] && noFallback[0].indexOf("403") >= 0 &&
        noFallback[0].indexOf("native fallback failed") >= 0 &&
        noFallback[0].indexOf("429") >= 0,
        "failed native fallback must surface both the 403 and the retry failure: " ~
        noFallback[0]);
    assert(!exists(buildPath(dir, "protected", "nope.mp4")),
        "failed native fallback must not create the destination");

    setYoutubeDownloadSetting(true);
    writeln("PASS youtube_download: settings toggle, prompt, Plan/parallel " ~
        "classification, validation, 1080p/2160p selection, ffmpeg merge, " ~
        "destination safety, missing-ffmpeg error, native VISIONOS fallback " ~
        "and gated-response retry");
    return 0;
}
