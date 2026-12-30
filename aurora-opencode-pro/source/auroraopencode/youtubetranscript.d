module auroraopencode.youtubetranscript;

// Optional `youtube_transcript` tool: fetch a public YouTube video's caption
// track and return readable transcript text. It uses only the D standard
// library and the existing system-curl process path (the same approach as
// `webfetch`/`websearch`), so no third-party package or API key is required.
//
// Flow: GET the watch page -> read its public INNERTUBE_API_KEY -> POST the
// Innertube player request as the Android client to list caption tracks ->
// GET the selected track's timedtext XML -> format snippets.
//
// The Settings checkbox mirrors into `youtubeTranscriptEnabledBySetting`; when
// off, the tool is absent from both toolsets and from the system prompt.

import auroraopencode.core : OpenCodeToolDef;
import std.algorithm : canFind, sort;
import std.array : Appender, appender, join;
import std.conv : to;
import std.file : exists, read, remove, tempDir, write;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildNormalizedPath, buildPath;
import std.regex : matchFirst, regex;
import std.string : indexOf, lastIndexOf, replace, splitLines, strip, toLower;
import std.typecons : Tuple, tuple;
import std.uuid : randomUUID;

/// Settings gate. Defaults to on; the Settings dialog owns the switch.
public __gshared bool youtubeTranscriptEnabledBySetting = true;

public bool youtubeTranscriptEnabled()
{
    return youtubeTranscriptEnabledBySetting;
}

public void setYoutubeTranscriptSetting(bool value)
{
    youtubeTranscriptEnabledBySetting = value;
}

/// Injection point for the curl process runner, matching the shared
/// `runProcess` shape used by `webfetch`/`websearch`.
public alias YoutubeHttpRunner = Tuple!(string, bool) delegate(string[], string, int);

/// Tool definitions to append to a toolset. Returns an empty array when the
/// tool is disabled in Settings, so registration needs no conditional in the
/// caller (mirrors `experimentalWebSearchTools`).
public OpenCodeToolDef[] youtubeTranscriptTools()
{
    if (!youtubeTranscriptEnabled()) return null;
    return [
        OpenCodeToolDef(
            "youtube_transcript",
            "Fetch a public YouTube video's captions/transcript and return the readable " ~
            "text with title, channel, language and timing metadata. Give a full YouTube " ~
            "URL or an 11-character video ID; set `lang` for another caption language " ~
            "(default en) or `timestamps` true for `[m:ss]` lines. Uses YouTube's " ~
            "public Innertube captions flow through the system curl; no API key or " ~
            "third-party package is needed. Auto-generated captions may contain " ~
            "recognition errors. Can be turned off in Settings.",
            `{"type":"object","properties":{"url":{"type":"string","description":"YouTube video URL or 11-character video ID"},"lang":{"type":"string","description":"Caption language code such as en or lt (default en)"},"timestamps":{"type":"boolean","description":"Return timestamped caption chunks instead of readable paragraphs (default false)"},"timeout":{"type":"integer","description":"Timeout per HTTP request in milliseconds (default 30000)"}},"required":["url"]}`
        ),
    ];
}

/// Extract an 11-character YouTube video ID from a URL or bare ID. Returns an
/// empty string when the input is not a recognizable YouTube reference.
public string youtubeTranscriptVideoId(string raw)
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

private struct TranscriptSnippet
{
    double start;
    string text;
}

private struct TranscriptChunk
{
    double start;
    string text;
}

private struct HttpResponse
{
    string body;
    bool failed;
    string error;
}

/// Execute a `youtube_transcript` call. Returns `(output, failed)`. Network
/// access goes through the injected curl runner so tests can supply fixtures.
public Tuple!(string, bool) youtubeTranscriptExecute(string args,
    string workspace, YoutubeHttpRunner runner)
{
    if (!youtubeTranscriptEnabled())
        return tuple("Error: the youtube_transcript tool is disabled in Settings.",
            true);
    JSONValue value;
    try value = parseJSON(args);
    catch (Exception) value = JSONValue.init;

    string rawUrl;
    string lang = "en";
    bool timestamps;
    int timeoutMs = 30_000;
    if (value.type == JSONType.object)
    {
        if (auto field = "url" in value.object)
            if (field.type == JSONType.string) rawUrl = field.str;
        if (rawUrl.length == 0)
            if (auto field = "video_id" in value.object)
                if (field.type == JSONType.string) rawUrl = field.str;
        if (auto field = "lang" in value.object)
            if (field.type == JSONType.string) lang = strip(field.str);
        if (auto field = "timestamps" in value.object)
            timestamps = field.type == JSONType.true_;
        if (auto field = "timeout" in value.object)
            if (field.type == JSONType.integer) timeoutMs = cast(int) field.integer;
    }
    rawUrl = strip(rawUrl);
    if (rawUrl.length == 0)
        return tuple("Error: youtube_transcript requires a non-empty `url` " ~
            "argument (YouTube URL or 11-character video ID).", true);
    const videoId = youtubeTranscriptVideoId(rawUrl);
    if (videoId.length == 0)
        return tuple("Error: invalid YouTube URL or video ID: " ~ rawUrl, true);
    if (lang.length == 0) lang = "en";
    if (timeoutMs <= 0) timeoutMs = 30_000;
    if (timeoutMs > 120_000) timeoutMs = 120_000;

    // 1. Watch page -> public Innertube API key.
    const watchUrl = "https://www.youtube.com/watch?v=" ~ videoId;
    auto watch = curlRequest(watchUrl, workspace, runner, timeoutMs);
    if (watch.failed)
        return tuple("Error: could not load the YouTube watch page: " ~
            watch.error, true);
    auto keyMatch = matchFirst(watch.body,
        regex(`"INNERTUBE_API_KEY"\s*:\s*"([A-Za-z0-9_-]+)"`));
    if (keyMatch.length == 0)
        return tuple("Error: could not find INNERTUBE_API_KEY on the " ~
            "YouTube watch page.", true);
    const apiKey = keyMatch[1].idup;

    // 2. Innertube player -> caption track list.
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
        workspace, runner, timeoutMs, playerRequest.toString());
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

    JSONValue[] tracks;
    if (auto captions = "captions" in player.object)
        if (captions.type == JSONType.object)
            if (auto renderer = "playerCaptionsTracklistRenderer" in captions.object)
                if (renderer.type == JSONType.object)
                    if (auto list = "captionTracks" in renderer.object)
                        if (list.type == JSONType.array) tracks = list.array;
    if (tracks.length == 0)
        return tuple("Error: this video has no captions/transcript available.",
            true);

    // Prefer manually created captions over auto-generated ones.
    JSONValue track;
    bool trackFound;
    foreach (wantManual; [true, false])
    {
        foreach (candidate; tracks)
        {
            if (candidate.type != JSONType.object) continue;
            string code = trackString(candidate, "languageCode");
            const manual = trackString(candidate, "kind") != "asr";
            if (manual != wantManual) continue;
            if (!languageMatches(code, lang)) continue;
            track = candidate;
            trackFound = true;
            break;
        }
        if (trackFound) break;
    }
    if (!trackFound)
    {
        string[] available;
        foreach (candidate; tracks)
        {
            if (candidate.type != JSONType.object) continue;
            const code = trackString(candidate, "languageCode");
            if (code.length && !available.canFind(code)) available ~= code;
        }
        available.sort();
        return tuple("Error: no caption track for language '" ~ lang ~ "'." ~
            (available.length ? " Available: " ~ available.join(", ") : ""),
            true);
    }

    const languageCode = trackString(track, "languageCode");
    const generated = trackString(track, "kind") == "asr";
    string baseUrl = trackString(track, "baseUrl");
    if (baseUrl.length == 0)
        return tuple("Error: the selected caption track has no baseUrl.", true);
    baseUrl = replace(baseUrl, "&fmt=srv3", "");
    if (indexOf(baseUrl, "&exp=xpe") >= 0)
        return tuple("Error: this caption track requires a PoToken (exp=xpe), " ~
            "which this tool cannot provide.", true);

    // 3. Caption track XML.
    auto captionResponse = curlRequest(baseUrl, workspace, runner, timeoutMs);
    if (captionResponse.failed)
        return tuple("Error: could not download the captions: " ~
            captionResponse.error, true);
    if (strip(captionResponse.body).length == 0)
        return tuple("Error: the caption response was empty.", true);
    auto snippets = parseCaptionXml(captionResponse.body);
    if (snippets.length == 0)
        return tuple("Error: the caption response contained no transcript text.",
            true);

    TranscriptChunk[] chunks;
    foreach (snippet; snippets)
    {
        // Strip non-speech annotations such as [laughter] / [Music] and
        // normalize whitespace.
        auto clean = normalizeSpaces(stripBracketed(snippet.text));
        if (clean.length) chunks ~= TranscriptChunk(snippet.start, clean);
    }
    if (chunks.length == 0)
        return tuple("Error: the captions contained no spoken text.", true);

    string title;
    string channel;
    if (auto details = "videoDetails" in player.object)
        if (details.type == JSONType.object)
        {
            if (auto field = "title" in details.object)
                if (field.type == JSONType.string) title = field.str;
            if (auto field = "author" in details.object)
                if (field.type == JSONType.string) channel = field.str;
        }

    const plainText = buildPlainText(chunks);
    string body;
    if (timestamps)
    {
        auto lines = appender!string();
        foreach (chunk; chunks)
        {
            if (lines.data.length) lines.put("\n");
            lines.put("[" ~ timestampText(chunk.start) ~ "] " ~ chunk.text);
        }
        body = lines.data;
    }
    else body = plainText;

    auto report = appender!string();
    report.put("Title: " ~ (title.length ? title : "(unknown)") ~ "\n");
    report.put("Channel: " ~ (channel.length ? channel : "(unknown)") ~ "\n");
    report.put("Video ID: " ~ videoId ~ "\n");
    report.put("Language: " ~ languageCode ~ (generated ? " (auto-generated)" : " (manual)") ~ "\n");
    report.put(format("Segments: %d | Words: %d | Span: %s - %s\n",
        chunks.length, countWords(plainText), timestampText(chunks[0].start),
        timestampText(chunks[$ - 1].start)));
    report.put("\n");
    report.put(body);
    return tuple(report.data, false);
}

private string trackString(JSONValue track, string key)
{
    if (track.type != JSONType.object) return "";
    if (auto field = key in track.object)
        if (field.type == JSONType.string) return field.str;
    return "";
}

private bool languageMatches(string code, string wanted)
{
    code = toLower(code);
    wanted = toLower(wanted);
    if (code == wanted) return true;
    return code.length > wanted.length + 1 &&
        code[0 .. wanted.length] == wanted &&
        code[wanted.length] == '-';
}

private HttpResponse curlRequest(string url, string workspace,
    YoutubeHttpRunner runner, int timeoutMs, string jsonBody = "")
{
    if (runner is null)
        return HttpResponse("", true, "no HTTP runner is available");

    const bodyPath = tempFile(".body");
    string requestPath;
    scope (exit)
    {
        removeQuietly(bodyPath);
        if (requestPath.length) removeQuietly(requestPath);
    }
    if (jsonBody.length)
    {
        requestPath = tempFile(".json");
        try write(requestPath, jsonBody);
        catch (Exception error)
            return HttpResponse("", true,
                "could not stage the request body: " ~ error.msg);
    }

    enum marker = "\nAURORA_YTT_HTTP\n";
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
    {
        argv ~= ["-H", "Content-Type: application/json",
            "--data-binary", "@" ~ requestPath];
    }
    argv ~= ["--output", bodyPath, "--write-out",
        marker ~ "%{http_code}\n", "--", url];

    auto outcome = runner(argv, workspace, timeoutMs + 10_000);
    // curl/runProcess returns CRLF on Windows; normalize before matching the
    // LF-only write-out marker (mirrors webfetch's diagnostic parsing).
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

    // Keep the known Windows schannel close_notify workaround from webfetch,
    // but never promote timeouts or ordinary transport errors to content.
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

private string tempFile(string suffix)
{
    return buildNormalizedPath(buildPath(cast(string) tempDir(),
        "aurora-ytt-" ~ randomUUID().toString() ~ suffix));
}

private void removeQuietly(string path)
{
    try if (exists(path)) remove(path);
    catch (Exception) {}
}

/// Parse the timedtext XML returned for a caption track: collects each
/// `<text start="...">...</text>` element's start time and decoded text.
private TranscriptSnippet[] parseCaptionXml(string xml)
{
    TranscriptSnippet[] result;
    size_t cursor;
    while (cursor < xml.length)
    {
        const open = indexOf(xml, "<text", cursor);
        if (open < 0) break;
        const openEnd = indexOf(xml, ">", open + 5);
        if (openEnd < 0) break;
        const close = indexOf(xml, "</text>", openEnd + 1);
        if (close < 0) break;
        const attrs = xml[open + 5 .. openEnd];
        const content = xml[openEnd + 1 .. close];
        cursor = close + 7;

        double start;
        const startValue = attributeValue(attrs, "start");
        if (startValue.length)
            try start = to!double(startValue);
            catch (Exception) {}
        result ~= TranscriptSnippet(start,
            decodeXmlEntities(stripTags(content)));
    }
    return result;
}

private string attributeValue(string attrs, string name)
{
    size_t cursor;
    while (cursor < attrs.length)
    {
        const found = indexOf(attrs, name, cursor);
        if (found < 0) return "";
        if (found > 0 && !isSpace(attrs[found - 1]))
        {
            cursor = found + name.length;
            continue;
        }
        auto at = found + name.length;
        while (at < attrs.length && isSpace(attrs[at])) ++at;
        if (at >= attrs.length || attrs[at] != '=')
        {
            cursor = found + name.length;
            continue;
        }
        ++at;
        while (at < attrs.length && isSpace(attrs[at])) ++at;
        if (at >= attrs.length) return "";
        const quote = attrs[at];
        if (quote == '"' || quote == '\'')
        {
            const end = indexOf(attrs, quote == '"' ? "\"" : "'", at + 1);
            if (end < 0) return "";
            return attrs[at + 1 .. end];
        }
        auto end = at;
        while (end < attrs.length && !isSpace(attrs[end])) ++end;
        return attrs[at .. end];
    }
    return "";
}

private string stripTags(string text)
{
    auto result = appender!string();
    bool inTag;
    foreach (char c; text)
    {
        if (c == '<') { inTag = true; continue; }
        if (c == '>') { inTag = false; continue; }
        if (!inTag) result.put(c);
    }
    return result.data;
}

private string decodeXmlEntities(string text)
{
    if (indexOf(text, "&") < 0) return text;
    auto result = appender!string();
    size_t at;
    while (at < text.length)
    {
        if (text[at] != '&')
        {
            result.put(text[at++]);
            continue;
        }
        const end = indexOf(text, ";", at + 1);
        if (end < 0)
        {
            result.put(text[at++]);
            continue;
        }
        const entity = text[at + 1 .. end];
        string named;
        if (entity == "amp") named = "&";
        else if (entity == "lt") named = "<";
        else if (entity == "gt") named = ">";
        else if (entity == "quot") named = "\"";
        else if (entity == "apos") named = "'";
        if (named.length)
        {
            result.put(named);
            at = end + 1;
            continue;
        }
        if (entity.length > 1 && entity[0] == '#')
        {
            uint code;
            bool valid = true;
            size_t digit = 1;
            uint base = 10;
            if (entity.length > 2 && (entity[1] == 'x' || entity[1] == 'X'))
            {
                digit = 2;
                base = 16;
            }
            if (digit >= entity.length) valid = false;
            foreach (char c; entity[digit .. $])
            {
                uint value;
                if (c >= '0' && c <= '9') value = c - '0';
                else if (base == 16 && c >= 'a' && c <= 'f') value = c - 'a' + 10;
                else if (base == 16 && c >= 'A' && c <= 'F') value = c - 'A' + 10;
                else { valid = false; break; }
                code = code * base + value;
                if (code > 0x10FFFF) { valid = false; break; }
            }
            if (valid && code > 0)
            {
                putUtf8(result, code);
                at = end + 1;
                continue;
            }
        }
        result.put(text[at++]);
    }
    return result.data;
}

private void putUtf8(ref Appender!string result, uint code)
{
    if (code < 0x80)
        result.put(cast(char) code);
    else if (code < 0x800)
    {
        result.put(cast(char)(0xC0 | (code >> 6)));
        result.put(cast(char)(0x80 | (code & 0x3F)));
    }
    else if (code < 0x10000)
    {
        result.put(cast(char)(0xE0 | (code >> 12)));
        result.put(cast(char)(0x80 | ((code >> 6) & 0x3F)));
        result.put(cast(char)(0x80 | (code & 0x3F)));
    }
    else
    {
        result.put(cast(char)(0xF0 | (code >> 18)));
        result.put(cast(char)(0x80 | ((code >> 12) & 0x3F)));
        result.put(cast(char)(0x80 | ((code >> 6) & 0x3F)));
        result.put(cast(char)(0x80 | (code & 0x3F)));
    }
}

private string stripBracketed(string text)
{
    auto result = appender!string();
    bool inBracket;
    foreach (char c; text)
    {
        if (c == '[') { inBracket = true; continue; }
        if (c == ']') { inBracket = false; continue; }
        if (!inBracket) result.put(c);
    }
    return result.data;
}

private bool isSpace(char c)
{
    return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v';
}

private string normalizeSpaces(string text)
{
    auto result = appender!string();
    bool pendingSpace;
    foreach (char c; text)
    {
        if (isSpace(c))
        {
            if (result.data.length) pendingSpace = true;
            continue;
        }
        if (pendingSpace)
        {
            result.put(' ');
            pendingSpace = false;
        }
        result.put(c);
    }
    return result.data;
}

private string timestampText(double seconds)
{
    long total = seconds < 0 ? 0 : cast(long) seconds;
    const hours = total / 3600;
    const minutes = (total % 3600) / 60;
    const secs = total % 60;
    if (hours > 0) return format("%d:%02d:%02d", hours, minutes, secs);
    return format("%d:%02d", minutes, secs);
}

private size_t countWords(string text)
{
    size_t count;
    bool inWord;
    foreach (char c; text)
    {
        const wordChar = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
            (c >= '0' && c <= '9') || c == '\'';
        if (wordChar && !inWord) { ++count; inWord = true; }
        else if (!wordChar) inWord = false;
    }
    return count;
}

/// Join caption chunks into readable paragraphs: with spaces between chunks,
/// sentence boundaries after . ! ? followed by whitespace, and paragraphs
/// flushed at about 550 characters (the same shape as the standalone script).
private string buildPlainText(const(TranscriptChunk)[] chunks)
{
    string joined;
    foreach (chunk; chunks)
    {
        if (joined.length == 0) joined = chunk.text;
        else if (joined[$ - 1] == ' ' ||
            (joined[$ - 1] == '-' && !(joined.length >= 2 && joined[$ - 2] == ' ')))
            joined ~= chunk.text;
        else joined ~= " " ~ chunk.text;
    }

    string[] sentences;
    size_t start;
    size_t at;
    while (at < joined.length)
    {
        const c = joined[at];
        if ((c == '.' || c == '!' || c == '?') && at + 1 < joined.length &&
            isSpace(joined[at + 1]))
        {
            const sentence = strip(joined[start .. at + 1]);
            if (sentence.length) sentences ~= sentence;
            auto next = at + 1;
            while (next < joined.length && isSpace(joined[next])) ++next;
            start = next;
            at = next;
            continue;
        }
        ++at;
    }
    if (start < joined.length)
    {
        const sentence = strip(joined[start .. $]);
        if (sentence.length) sentences ~= sentence;
    }

    auto result = appender!string();
    string current;
    foreach (sentence; sentences)
    {
        current = current.length ? current ~ " " ~ sentence : sentence;
        if (current.length >= 550)
        {
            if (result.data.length) result.put("\n\n");
            result.put(current);
            current = "";
        }
    }
    if (current.length)
    {
        if (result.data.length) result.put("\n\n");
        result.put(current);
    }
    return result.data;
}
