module auroraopencode.youtubedownload;

// Optional `youtube_download` tool: download a public YouTube video at 1080p
// or higher. It uses the same public Innertube player flow as
// `youtube_transcript` to locate adaptive streams, downloads the selected
// video-only and audio-only streams through system curl, and merges them
// with ffmpeg (`-c copy`, no re-encode).
//
// The whole feature lives in this module plus the wiring lines marked
// `youtube_download`: in tools.d, appui.d, systemprompt.d and core.d.
// To remove it, delete this file and those lines. To disable it at runtime,
// turn off the "YouTube download tool" checkbox in Settings.

import auroraopencode.core : OpenCodeToolDef;
import std.array : Appender, appender, join, split;
import std.conv : to;
import std.file : exists, getSize, mkdirRecurse, read, remove, tempDir, write;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildNormalizedPath, buildPath, dirName, extension, isAbsolute;
import std.regex : matchFirst, regex;
import std.string : indexOf, lastIndexOf, replace, splitLines, startsWith, strip, toLower;
import std.typecons : Tuple, tuple;
import std.uuid : randomUUID;

/// Settings gate. Defaults to on; the Settings dialog owns the switch.
public __gshared bool youtubeDownloadEnabledBySetting = true;

public bool youtubeDownloadEnabled()
{
    return youtubeDownloadEnabledBySetting;
}

public void setYoutubeDownloadSetting(bool value)
{
    youtubeDownloadEnabledBySetting = value;
}

/// Injection point for the process runner (curl and ffmpeg), matching the
/// shared `runProcess` shape used by `webfetch`/`youtube_transcript`.
public alias YoutubeDownloadRunner = Tuple!(string, bool) delegate(string[], string, int);

/// Tool definitions to append to a toolset. Returns an empty array when the
/// tool is disabled in Settings, so registration needs no conditional in the
/// caller (mirrors `youtubeTranscriptTools`).
public OpenCodeToolDef[] youtubeDownloadTools()
{
    if (!youtubeDownloadEnabled()) return null;
    return [
        OpenCodeToolDef(
            "youtube_download",
            "Download a public YouTube video at 1080p or higher (quality " ~
            "1080p, 1440p, 2160p or best) to a workspace file. Uses YouTube's " ~
            "public Innertube flow to select the best adaptive video and audio " ~
            "streams and merges them with ffmpeg (-c copy, no re-encode), so " ~
            "`ffmpeg` must be on PATH. Give a full YouTube URL or an 11-character " ~
            "video ID. Returns the saved file path and selected stream metadata. " ~
            "When a protected video refuses the direct stream request, it " ~
            "falls back to yt-dlp (`python -m yt_dlp`) with chunked HTTP when " ~
            "installed. Respect YouTube's terms of service and copyright; " ~
            "download only content you are allowed to save. Can be turned off " ~
            "in Settings.",
            `{"type":"object","properties":{"url":{"type":"string","description":"YouTube video URL or 11-character video ID"},"quality":{"type":"string","description":"Target maximum height: 1080p (default), 1440p, 2160p or best. The best stream at or below this height is chosen."},"filePath":{"type":"string","description":"Destination file path (relative to workspace or absolute). Default: sanitized video title in the workspace with .mp4 or .mkv."},"timeout":{"type":"integer","description":"Timeout per HTTP request in milliseconds (default 600000, max 3600000)"}},"required":["url"]}`
        ),
    ];
}

/// Extract an 11-character YouTube video ID from a URL or bare ID. Returns an
/// empty string when the input is not a recognizable YouTube reference.
public string youtubeDownloadVideoId(string raw)
{
    raw = strip(raw);
    if (raw.length == 11 && isVideoId(raw)) return raw;
    const lowered = toLower(raw);
    if (indexOf(lowered, "youtube.com") < 0 && indexOf(lowered, "youtu.be") < 0)
        return "";
    auto found = matchFirst(raw,
        regex(`(?:v=|youtu\.be/|shorts/|embed/)([A-Za-z0-9_-]{11})`));
    if (found.length == 0) return "";
    return found[1].idup;
}

private bool isVideoId(string value)
{
    foreach (char c; value)
        if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
            (c >= '0' && c <= '9') || c == '_' || c == '-')) return false;
    return true;
}

private struct StreamChoice
{
    int itag;
    string mimeType;
    string qualityLabel;
    long height;
    long bitrate;
    long contentLength;
    string url;
}

private struct HttpResponse
{
    string body;
    bool failed;
    string error;
}

/// Execute a `youtube_download` call. Returns `(output, failed)`.
public Tuple!(string, bool) youtubeDownloadExecute(string args, string workspace,
    YoutubeDownloadRunner runner)
{
    if (!youtubeDownloadEnabled())
        return tuple("Error: the youtube_download tool is disabled in Settings.",
            true);
    JSONValue value;
    try value = parseJSON(args);
    catch (Exception) value = JSONValue.init;

    string rawUrl;
    string qualityText = "1080p";
    string fileArg;
    int timeoutMs = 600_000;
    if (value.type == JSONType.object)
    {
        if (auto field = "url" in value.object)
            if (field.type == JSONType.string) rawUrl = field.str;
        if (rawUrl.length == 0)
            if (auto field = "video_id" in value.object)
                if (field.type == JSONType.string) rawUrl = field.str;
        if (auto field = "quality" in value.object)
            if (field.type == JSONType.string) qualityText = field.str;
        if (auto field = "filePath" in value.object)
            if (field.type == JSONType.string) fileArg = strip(field.str);
        if (auto field = "timeout" in value.object)
            if (field.type == JSONType.integer) timeoutMs = cast(int) field.integer;
    }
    rawUrl = strip(rawUrl);
    if (rawUrl.length == 0)
        return tuple("Error: youtube_download requires a non-empty `url` " ~
            "argument (YouTube URL or 11-character video ID).", true);
    const videoId = youtubeDownloadVideoId(rawUrl);
    if (videoId.length == 0)
        return tuple("Error: invalid YouTube URL or video ID: " ~ rawUrl, true);
    int targetHeight;
    if (!parseQuality(qualityText, targetHeight))
        return tuple("Error: quality must be 1080p, 1440p, 2160p or best " ~
            "(1080p or higher).", true);
    if (timeoutMs < 10_000) timeoutMs = 10_000;
    if (timeoutMs > 3_600_000) timeoutMs = 3_600_000;
    if (runner is null)
        return tuple("Error: no process runner is available for youtube_download.",
            true);

    const metaTimeout = timeoutMs < 60_000 ? timeoutMs : 60_000;

    // 1. Watch page -> public Innertube API key.
    const watchUrl = "https://www.youtube.com/watch?v=" ~ videoId;
    auto watch = curlRequest(watchUrl, workspace, runner, metaTimeout);
    if (watch.failed)
        return tuple("Error: could not load the YouTube watch page: " ~
            watch.error, true);
    auto keyMatch = matchFirst(watch.body,
        regex(`"INNERTUBE_API_KEY"\s*:\s*"([A-Za-z0-9_-]+)"`));
    if (keyMatch.length == 0)
        return tuple("Error: could not find INNERTUBE_API_KEY on the " ~
            "YouTube watch page.", true);
    const apiKey = keyMatch[1].idup;

    // 2. Innertube player -> streamingData adaptive formats.
    JSONValue playerClient;
    playerClient["clientName"] = "ANDROID";
    playerClient["clientVersion"] = "20.10.38";
    JSONValue playerContext;
    playerContext["client"] = playerClient;
    JSONValue playerRequest;
    playerRequest["context"] = playerContext;
    playerRequest["videoId"] = videoId;
    auto playerResponse = curlRequest(
        "https://www.youtube.com/youtubei/v1/player?key=" ~ apiKey,
        workspace, runner, metaTimeout, playerRequest.toString());
    if (playerResponse.failed)
        return tuple("Error: YouTube player request failed: " ~
            playerResponse.error, true);
    JSONValue player;
    try player = parseJSON(playerResponse.body);
    catch (Exception)
        return tuple("Error: could not parse the YouTube player response JSON.",
            true);
    if (player.type != JSONType.object)
        return tuple("Error: unexpected YouTube player response shape.", true);

    string playability;
    string playabilityReason;
    if (auto status = "playabilityStatus" in player.object)
        if (status.type == JSONType.object)
        {
            if (auto state = "status" in status.object)
                if (state.type == JSONType.string) playability = state.str;
            if (auto reason = "reason" in status.object)
                if (reason.type == JSONType.string) playabilityReason = reason.str;
        }
    if (playability.length && playability != "OK")
        return tuple("Error: YouTube video is not playable (" ~ playability ~
            (playabilityReason.length ? ": " ~ playabilityReason : "") ~ ").",
            true);

    string title;
    string channel;
    bool isLive;
    JSONValue details;
    if (auto detailsField = "videoDetails" in player.object)
        if (detailsField.type == JSONType.object)
        {
            details = *detailsField;
            if (auto field = "title" in details.object)
                if (field.type == JSONType.string) title = field.str;
            if (auto field = "author" in details.object)
                if (field.type == JSONType.string) channel = field.str;
            if (auto field = "isLiveContent" in details.object)
                isLive = field.type == JSONType.true_;
        }

    JSONValue[] adaptive;
    if (auto streaming = "streamingData" in player.object)
        if (streaming.type == JSONType.object)
            if (auto list = "adaptiveFormats" in streaming.object)
                if (list.type == JSONType.array) adaptive = list.array;
    if (adaptive.length == 0)
        return tuple(isLive ?
            "Error: live streams are not supported by youtube_download." :
            "Error: this video has no downloadable adaptive streams for a " ~
            "1080p+ download (it may be DRM-protected or unavailable).", true);

    auto streams = parseStreams(adaptive);
    if (streams.length == 0)
        return tuple("Error: the player response has no direct stream URLs " ~
            "(YouTube may be requiring signature deciphering or a PO token " ~
            "for this video).", true);

    StreamChoice video;
    StreamChoice audio;
    if (!chooseVideo(streams, targetHeight, video))
        return tuple("Error: no downloadable video stream was found for this " ~
            "video.", true);
    if (!chooseAudio(streams, audio))
        return tuple("Error: no downloadable audio stream was found for this " ~
            "video.", true);

    // 3. ffmpeg must exist before downloading tens/hundreds of megabytes.
    auto ffmpegProbe = runner(["ffmpeg", "-version"], workspace, 30_000);
    if (ffmpegProbe[1])
    {
        string detail = strip(ffmpegProbe[0]);
        auto newline = indexOf(detail, "\n");
        if (newline >= 0) detail = detail[0 .. newline];
        return tuple("Error: ffmpeg is required to merge the separate 1080p+ " ~
            "video and audio streams, but it could not be started." ~
            (detail.length ? " (" ~ detail ~ ")" : "") ~
            " Install ffmpeg and make sure `ffmpeg` is on PATH.", true);
    }

    const container = containerFor(video, audio);
    if (fileArg.length == 0)
    {
        auto base = sanitizeFileName(title);
        if (base.length == 0) base = "youtube-" ~ videoId;
        fileArg = base ~ "." ~ container;
    }
    const destPath = resolveOutputPath(workspace, fileArg);
    if (exists(destPath))
        return tuple("Error: destination already exists; nothing was " ~
            "overwritten: " ~ destPath, true);
    try mkdirRecurse(dirName(destPath));
    catch (Exception error)
        return tuple("Error: could not create the destination folder: " ~
            error.msg, true);

    const videoTemp = tempStreamPath(".video");
    const audioTemp = tempStreamPath(".audio");
    scope (exit)
    {
        removeQuietly(videoTemp);
        removeQuietly(audioTemp);
    }

    // 4. Download the adaptive video and audio streams separately. Some
    // protected videos refuse the direct googlevideo request (HTTP 403); in
    // that case fall back to yt-dlp's chunked HTTP download when available.
    string transferError;
    string directFailure;
    if (!downloadStreamToFile(video.url, videoTemp, workspace, runner,
        timeoutMs, transferError))
        directFailure = "video stream (itag " ~ to!string(video.itag) ~
            "): " ~ transferError;
    else if (!downloadStreamToFile(audio.url, audioTemp, workspace, runner,
        timeoutMs, transferError))
        directFailure = "audio stream (itag " ~ to!string(audio.itag) ~
            "): " ~ transferError;

    bool usedFallback;
    if (directFailure.length)
    {
        string fallbackDetail;
        usedFallback = ytDlpFallback(videoId, targetHeight, container,
            destPath, workspace, runner, timeoutMs, fallbackDetail);
        if (!usedFallback)
            return tuple("Error: direct stream download failed (" ~
                directFailure ~ "); yt-dlp fallback unavailable or failed: " ~
                fallbackDetail, true);
    }
    else
    {
        // 5. Merge into the destination with ffmpeg without re-encoding.
        string[] ffmpegArgs = ["ffmpeg", "-y", "-hide_banner", "-loglevel",
            "error", "-i", videoTemp, "-i", audioTemp, "-c", "copy"];
        if (isMp4Path(destPath)) ffmpegArgs ~= ["-movflags", "+faststart"];
        ffmpegArgs ~= destPath;
        const mergeTimeout = timeoutMs < 300_000 ? 300_000 : timeoutMs;
        auto merged = runner(ffmpegArgs, workspace, mergeTimeout);
        if (merged[1] || !exists(destPath) || getSize(destPath) == 0)
        {
            const failure = strip(merged[0]);
            removeQuietly(destPath);
            return tuple("Error: ffmpeg could not merge the downloaded streams " ~
                "into " ~ destPath ~
                (failure.length ? ": " ~ tailText(failure, 1500) : "."), true);
        }
    }

    // 6. Report the saved file and selected stream metadata.
    const selectedLabel = video.qualityLabel.length ?
        video.qualityLabel : format("%dp", video.height);
    auto report = appender!string();
    report.put(usedFallback ?
        "Downloaded YouTube video (yt-dlp chunked fallback): " :
        "Downloaded YouTube video: ");
    report.put(destPath ~ "\n");
    report.put("Title: " ~ (title.length ? title : "(unknown)") ~ "\n");
    report.put("Channel: " ~ (channel.length ? channel : "(unknown)") ~ "\n");
    report.put("Video ID: " ~ videoId ~ "\n");
    report.put("Requested quality: " ~ qualityText ~
        (targetHeight >= 100_000 ? " (best available)" : "") ~ "\n");
    if (usedFallback)
        report.put("Note: the direct stream request was refused; yt-dlp " ~
            "downloaded with --http-chunk-size 1M and merged with ffmpeg.\n");
    else
        report.put(format("Selected: %s | video itag %d %s | audio itag %d %s | container %s\n",
            selectedLabel, video.itag, video.mimeType, audio.itag, audio.mimeType,
            container));
    if (video.contentLength > 0 || audio.contentLength > 0)
        report.put(format("Stream sizes: video ~%d bytes, audio ~%d bytes\n",
            video.contentLength, audio.contentLength));
    report.put(format("Saved file: %d bytes (merged with ffmpeg -c copy).\n",
        getSize(destPath)));
    return tuple(report.data, false);
}

private string ytDlpFormatSelector(int targetHeight, string container)
{
    const limit = targetHeight >= 100_000 ? "" : format("[height<=%d]", targetHeight);
    if (container == "mp4")
        return format("bestvideo%s[ext=mp4]+bestaudio[ext=m4a]/bestvideo%s+bestaudio/best%s/best",
            limit, limit, limit);
    return format("bestvideo%s+bestaudio/best%s/best", limit, limit);
}

private bool findYtDlp(string workspace, YoutubeDownloadRunner runner,
    out string[] baseArgv)
{
    string[][] candidates;
    candidates ~= ["yt-dlp"];
    candidates ~= ["python", "-m", "yt_dlp"];
    candidates ~= ["py", "-m", "yt_dlp"];
    candidates ~= ["python3", "-m", "yt_dlp"];
    foreach (candidate; candidates)
    {
        auto probe = runner(candidate ~ ["--version"], workspace, 30_000);
        if (!probe[1])
        {
            baseArgv = candidate;
            return true;
        }
    }
    return false;
}

private bool ytDlpFallback(string videoId, int targetHeight, string container,
    string destPath, string workspace, YoutubeDownloadRunner runner,
    int timeoutMs, out string detail)
{
    detail = "";
    string[] baseArgv;
    if (!findYtDlp(workspace, runner, baseArgv))
    {
        detail = "yt-dlp is not available (tried `yt-dlp`, `python -m yt_dlp`, " ~
            "`py -m yt_dlp`).";
        return false;
    }
    string[] argv = baseArgv ~ [
        "--no-playlist", "--no-update", "--no-warnings", "--no-progress",
        "--socket-timeout", "30",
        "--http-chunk-size", "1M",
        "-f", ytDlpFormatSelector(targetHeight, container),
        "--merge-output-format", container,
        "-o", destPath,
        "https://www.youtube.com/watch?v=" ~ videoId
    ];
    const runTimeout = timeoutMs < 600_000 ? 600_000 : timeoutMs;
    auto result = runner(argv, workspace, runTimeout);
    if (result[1])
    {
        detail = "yt-dlp failed: " ~ tailText(strip(result[0]), 1500);
        return false;
    }
    if (!exists(destPath) || getSize(destPath) == 0)
    {
        detail = "yt-dlp finished but did not create " ~ destPath;
        return false;
    }
    return true;
}

private bool parseQuality(string raw, out int targetHeight)
{
    auto value = toLower(strip(raw));
    if (value.length == 0) { targetHeight = 1080; return true; }
    if (value == "best" || value == "max")
    {
        targetHeight = 100_000;
        return true;
    }
    if (value.length > 1 && value[$ - 1] == 'p') value = value[0 .. $ - 1];
    try targetHeight = to!int(value);
    catch (Exception) return false;
    return targetHeight >= 1080 && targetHeight <= 100_000;
}

private string fieldString(JSONValue obj, string key)
{
    if (obj.type != JSONType.object) return "";
    if (auto field = key in obj.object)
        if (field.type == JSONType.string) return field.str;
    return "";
}

private long fieldLong(JSONValue obj, string key)
{
    if (obj.type != JSONType.object) return 0;
    if (auto field = key in obj.object)
    {
        if (field.type == JSONType.integer) return field.integer;
        if (field.type == JSONType.uinteger) return cast(long) field.uinteger;
        if (field.type == JSONType.string)
            try return to!long(strip(field.str));
            catch (Exception) {}
    }
    return 0;
}

private long leadingDigits(string text)
{
    long value;
    bool any;
    foreach (char c; text)
    {
        if (c >= '0' && c <= '9')
        {
            value = value * 10 + (c - '0');
            any = true;
        }
        else break;
    }
    return any ? value : 0;
}

private StreamChoice[] parseStreams(JSONValue[] entries)
{
    StreamChoice[] streams;
    foreach (entry; entries)
    {
        if (entry.type != JSONType.object) continue;
        const url = fieldString(entry, "url");
        if (url.length == 0) continue; // cipher/signatureCipher: needs JS deciphering
        if (!(url.startsWith("https://") || url.startsWith("http://"))) continue;
        StreamChoice stream;
        stream.url = url;
        stream.mimeType = fieldString(entry, "mimeType");
        stream.qualityLabel = fieldString(entry, "qualityLabel");
        stream.itag = cast(int) fieldLong(entry, "itag");
        stream.height = fieldLong(entry, "height");
        stream.bitrate = fieldLong(entry, "bitrate");
        stream.contentLength = fieldLong(entry, "contentLength");
        if (stream.height <= 0) stream.height = leadingDigits(stream.qualityLabel);
        streams ~= stream;
    }
    return streams;
}

private int videoRank(const StreamChoice stream)
{
    if (stream.mimeType.startsWith("video/mp4") &&
        indexOf(stream.mimeType, "avc1") >= 0) return 3;
    if (stream.mimeType.startsWith("video/mp4")) return 2;
    return 1;
}

private bool betterVideo(const StreamChoice a, const StreamChoice b)
{
    if (a.height != b.height) return a.height > b.height;
    const rankA = videoRank(a);
    const rankB = videoRank(b);
    if (rankA != rankB) return rankA > rankB;
    return a.bitrate > b.bitrate;
}

private bool chooseVideo(const(StreamChoice)[] streams, int targetHeight,
    out StreamChoice chosen)
{
    StreamChoice[] candidates;
    foreach (stream; streams)
        if (stream.mimeType.startsWith("video/") && stream.height > 0 &&
            stream.height <= targetHeight)
            candidates ~= stream;
    if (candidates.length == 0)
        foreach (stream; streams)
            if (stream.mimeType.startsWith("video/") && stream.height > 0)
                candidates ~= stream;
    if (candidates.length == 0)
        foreach (stream; streams)
            if (stream.mimeType.startsWith("video/")) candidates ~= stream;
    if (candidates.length == 0) return false;
    chosen = candidates[0];
    foreach (stream; candidates[1 .. $])
        if (betterVideo(stream, chosen)) chosen = stream;
    return true;
}

private int audioRank(const StreamChoice stream)
{
    return stream.mimeType.startsWith("audio/mp4") ? 2 : 1;
}

private bool betterAudio(const StreamChoice a, const StreamChoice b)
{
    const rankA = audioRank(a);
    const rankB = audioRank(b);
    if (rankA != rankB) return rankA > rankB;
    return a.bitrate > b.bitrate;
}

private bool chooseAudio(const(StreamChoice)[] streams, out StreamChoice chosen)
{
    StreamChoice[] candidates;
    foreach (stream; streams)
        if (stream.mimeType.startsWith("audio/")) candidates ~= stream;
    if (candidates.length == 0) return false;
    chosen = candidates[0];
    foreach (stream; candidates[1 .. $])
        if (betterAudio(stream, chosen)) chosen = stream;
    return true;
}

private string containerFor(const StreamChoice video,
    const StreamChoice audio)
{
    if (video.mimeType.startsWith("video/mp4") &&
        audio.mimeType.startsWith("audio/mp4")) return "mp4";
    return "mkv";
}

private bool isMp4Path(string path)
{
    const ext = toLower(extension(path));
    return ext == ".mp4" || ext == ".m4v" || ext == ".mov";
}

private string resolveOutputPath(string workspace, string filePath)
{
    if (isAbsolute(filePath)) return buildNormalizedPath(filePath);
    return buildNormalizedPath(buildPath(workspace, filePath));
}

private string sanitizeFileName(string title)
{
    auto result = appender!string();
    foreach (char c; title)
    {
        if (c < 0x20 || c == 0x7F) continue;
        if (c == '<' || c == '>' || c == ':' || c == '"' || c == '/' ||
            c == '\\' || c == '|' || c == '?' || c == '*') continue;
        result.put(c);
    }
    auto cleaned = strip(result.data);
    if (cleaned.length > 120)
    {
        size_t cut = 120;
        while (cut > 0 && (cleaned[cut] & 0xC0) == 0x80) --cut;
        cleaned = strip(cleaned[0 .. cut]);
    }
    return cleaned;
}

private string tailText(string text, size_t limit)
{
    if (text.length <= limit) return text;
    size_t start = text.length - limit;
    while (start < text.length && (text[start] & 0xC0) == 0x80) ++start;
    return "..." ~ text[start .. $];
}

private string tempStreamPath(string suffix)
{
    return buildNormalizedPath(buildPath(cast(string) tempDir(),
        "aurora-ytdl-" ~ randomUUID().toString() ~ suffix));
}

private void removeQuietly(string path)
{
    try if (exists(path)) remove(path);
    catch (Exception) {}
}

private HttpResponse curlRequest(string url, string workspace,
    YoutubeDownloadRunner runner, int timeoutMs, string jsonBody = "")
{
    if (runner is null)
        return HttpResponse("", true, "no HTTP runner is available");

    const bodyPath = tempFilePath(".body");
    string requestPath;
    scope (exit)
    {
        removeQuietly(bodyPath);
        if (requestPath.length) removeQuietly(requestPath);
    }
    if (jsonBody.length)
    {
        requestPath = tempFilePath(".json");
        try write(requestPath, jsonBody);
        catch (Exception error)
            return HttpResponse("", true,
                "could not stage the request body: " ~ error.msg);
    }

    enum marker = "\nAURORA_YTD_HTTP\n";
    version (Windows)
        auto argv = ["curl.exe"];
    else
        auto argv = ["curl"];
    argv ~= ["-sS", "-L", "--max-time",
        to!string((timeoutMs + 999) / 1000), "-A",
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " ~
        "(KHTML, like Gecko) Chrome/124.0 Safari/537.36",
        "-H", "Accept-Language: en-US,en;q=0.9"];
    if (jsonBody.length)
        argv ~= ["-H", "Content-Type: application/json",
            "--data-binary", "@" ~ requestPath];
    argv ~= ["--output", bodyPath, "--write-out",
        marker ~ "%{http_code}\n", "--", url];

    auto outcome = runner(argv, workspace, timeoutMs + 10_000);
    string output = outcome[0].replace("\r\n", "\n");
    bool runnerFailed = outcome[1];
    int httpStatus;
    const markerPos = lastIndexOf(output, marker);
    if (markerPos >= 0)
    {
        const fields = output[markerPos + marker.length .. $].splitLines();
        if (fields.length > 0)
            try httpStatus = to!int(strip(fields[0]));
            catch (Exception) {}
        output = output[0 .. markerPos];
    }

    string body;
    if (exists(bodyPath))
    {
        try body = cast(string) read(bodyPath);
        catch (Exception error)
            return HttpResponse("", true,
                "could not read the HTTP response body: " ~ error.msg);
    }

    const detail = toLower(output);
    if (runnerFailed && !(body.length && httpStatus >= 200 && httpStatus < 300 &&
        indexOf(detail, "close_notify") >= 0))
    {
        string message = strip(output);
        if (!message.length) message = "curl request failed";
        return HttpResponse("", true, message);
    }
    if (httpStatus < 200 || httpStatus >= 300)
    {
        string message = httpStatus ? "HTTP " ~ to!string(httpStatus) :
            "no HTTP status (transport failed)";
        if (strip(output).length) message ~= ": " ~ strip(output);
        return HttpResponse("", true, message);
    }
    return HttpResponse(body, false, "");
}

private string tempFilePath(string suffix)
{
    return buildNormalizedPath(buildPath(cast(string) tempDir(),
        "aurora-ytdl-" ~ randomUUID().toString() ~ suffix));
}

private bool downloadStreamToFile(string url, string targetPath,
    string workspace, YoutubeDownloadRunner runner, int timeoutMs,
    out string error)
{
    error = "";
    if (runner is null)
    {
        error = "no HTTP runner is available";
        return false;
    }
    enum marker = "\nAURORA_YTD_HTTP\n";
    version (Windows)
        auto argv = ["curl.exe"];
    else
        auto argv = ["curl"];
    argv ~= ["-sS", "-L", "--fail", "--max-time",
        to!string((timeoutMs + 999) / 1000), "-A",
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " ~
        "(KHTML, like Gecko) Chrome/124.0 Safari/537.36",
        "-H", "Accept-Language: en-US,en;q=0.9",
        "--output", targetPath, "--write-out",
        marker ~ "%{http_code}\n", "--", url];

    auto outcome = runner(argv, workspace, timeoutMs + 10_000);
    string output = outcome[0].replace("\r\n", "\n");
    bool runnerFailed = outcome[1];
    int httpStatus;
    const markerPos = lastIndexOf(output, marker);
    if (markerPos >= 0)
    {
        const fields = output[markerPos + marker.length .. $].splitLines();
        if (fields.length > 0)
            try httpStatus = to!int(strip(fields[0]));
            catch (Exception) {}
        output = output[0 .. markerPos];
    }

    const hasBody = exists(targetPath) && getSize(targetPath) > 0;
    const detail = toLower(output);
    if (runnerFailed && !(hasBody && httpStatus >= 200 && httpStatus < 300 &&
        indexOf(detail, "close_notify") >= 0))
    {
        error = strip(output);
        if (!error.length) error = "curl download failed";
        removeQuietly(targetPath);
        return false;
    }
    if (httpStatus < 200 || httpStatus >= 300)
    {
        error = httpStatus ? "HTTP " ~ to!string(httpStatus) :
            "no HTTP status (transport failed)";
        if (strip(output).length) error ~= ": " ~ strip(output);
        removeQuietly(targetPath);
        return false;
    }
    if (!hasBody)
    {
        error = "stream download produced an empty file";
        removeQuietly(targetPath);
        return false;
    }
    return true;
}
