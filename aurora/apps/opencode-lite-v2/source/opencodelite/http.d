module opencodelite.http;

import core.atomic : atomicLoad, atomicStore;
import core.sys.windows.winhttp;
import core.sys.windows.windows : DWORD, ERROR_HANDLE_EOF, GetLastError;
import aurorahost.text_preview : utf8Prefix;
import opencodelite.settings : ProviderUrl, parseProviderUrl, isCommandCodeBaseUrl, sessionHeader;
public import opencodelite.settings : validApiKey;
import std.algorithm.searching : startsWith;
import std.conv : to;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : indexOf, replace, strip, stripRight;
import std.utf : toUTF16z;

/// Thread-safe cancellation shared by the UI thread and the stream worker.
final class Cancellation
{
    private shared bool _requested;

    void cancel() @safe nothrow
    {
        atomicStore(_requested, true);
    }

    bool requested() @safe nothrow const
    {
        return atomicLoad(_requested);
    }
}

struct SseResult
{
    uint status;
    int events;
    bool canceled;
    bool complete;
    string error;
}

struct ModelsResult
{
    string[] models;
    string error;
    int[string] limits;
}

string providerAgent(string base)
{
    return isCommandCodeBaseUrl(base)
        ? "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " ~
          "(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36 AuroraOpenCodeLite/2"
        : "AuroraOpenCodeLite/2";
}

alias SseEvent = void delegate(string data);

// Never forward a key, a request body or a session id to a redirect target.
private bool pinEndpoint(HINTERNET request)
{
    DWORD policy = WINHTTP_OPTION_REDIRECT_POLICY_NEVER;
    return WinHttpSetOption(request, WINHTTP_OPTION_REDIRECT_POLICY,
        &policy, policy.sizeof) != 0;
}

string providerError(string message, string key)
{
    if (key.length) message = message.replace(key, "[redacted]");
    return utf8Prefix(message, 1000);
}

private string winError(string operation)
{
    return operation ~ " failed (Win32 error " ~ to!string(GetLastError) ~ ")";
}

/// Fetch an OpenAI-compatible `/models` catalog. This is intentionally a
/// short-lived synchronous request: the controller process can block briefly
/// without freezing the host window.
ModelsResult fetchModels(string baseUrl, string apiKey, string sessionId = "aurora-lite-catalog")
{
    ModelsResult result;
    ProviderUrl target;
    if (!parseProviderUrl(baseUrl.stripRight("/") ~ "/models", target))
    {
        result.error = "Check your provider URL and port in Settings.";
        return result;
    }

    HINTERNET session;
    HINTERNET connect;
    HINTERNET request;
    scope (exit)
    {
        if (request !is null) WinHttpCloseHandle(request);
        if (connect !is null) WinHttpCloseHandle(connect);
        if (session !is null) WinHttpCloseHandle(session);
    }

    session = WinHttpOpen(toUTF16z(providerAgent(baseUrl)),
        WINHTTP_ACCESS_TYPE_DEFAULT_PROXY, WINHTTP_NO_PROXY_NAME,
        WINHTTP_NO_PROXY_BYPASS, 0);
    if (session is null)
    {
        result.error = winError("WinHttpOpen");
        return result;
    }
    WinHttpSetTimeouts(session, 3000, 3000, 3000, 5000);
    connect = WinHttpConnect(session, toUTF16z(target.host), target.port, 0);
    if (connect is null)
    {
        result.error = winError("WinHttpConnect");
        return result;
    }
    request = WinHttpOpenRequest(connect, toUTF16z("GET"),
        toUTF16z(target.path), null, null, null,
        target.secure ? WINHTTP_FLAG_SECURE : 0);
    if (request is null)
    {
        result.error = winError("WinHttpOpenRequest");
        return result;
    }
    if (!pinEndpoint(request) || !validApiKey(apiKey))
    {
        result.error = "Check your provider URL and API key.";
        return result;
    }
    string headers = "Accept: application/json\r\n" ~ sessionHeader(baseUrl, sessionId);
    if (apiKey.length > 0)
        headers ~= "Authorization: Bearer " ~ apiKey ~ "\r\n";
    if (!WinHttpSendRequest(request, toUTF16z(headers), cast(DWORD) -1,
            null, 0, 0, 0))
    {
        result.error = winError("WinHttpSendRequest");
        return result;
    }
    if (!WinHttpReceiveResponse(request, null))
    {
        result.error = winError("WinHttpReceiveResponse");
        return result;
    }

    DWORD status;
    DWORD statusSize = DWORD.sizeof;
    if (!WinHttpQueryHeaders(request,
            WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
            null, &status, &statusSize, null))
    {
        result.error = winError("WinHttpQueryHeaders");
        return result;
    }
    string body;
    while (body.length < 2_000_000)
    {
        ubyte[4096] buffer;
        DWORD read;
        if (!WinHttpReadData(request, buffer.ptr,
                cast(DWORD) buffer.length, &read) || read == 0)
            break;
        body ~= cast(string) buffer[0 .. read];
    }
    if (status < 200 || status >= 300)
    {
        result.error = "HTTP status " ~ to!string(status) ~
            (body.length > 0 ? ": " ~ utf8Prefix(providerError(body, apiKey), 400).strip : "");
        return result;
    }
    try
    {
        const document = parseJSON(body);
        if (auto data = "data" in document.object)
            if (data.type == JSONType.array)
                foreach (entry; data.array)
                {
                    if (entry.type != JSONType.object)
                        continue;
                    string name;
                    foreach (key; ["id", "name"])
                        if (auto value = key in entry.object)
                            if (value.type == JSONType.string && value.str.strip.length)
                            {
                                name = value.str.strip;
                                break;
                            }
                    if (!name.length || name in result.limits) continue;
                    result.models ~= name;
                    result.limits[name] = 0;
                    foreach (key; ["context_length", "context_window", "max_context_length"])
                        if (auto value = key in entry.object)
                            if (value.type == JSONType.integer && value.integer >= 512 &&
                                value.integer <= int.max)
                            {
                                result.limits[name] = cast(int) value.integer;
                                break;
                            }
                }
        if (result.models.length == 0)
            result.error = "Provider returned no models";
    }
    catch (Exception error)
        result.error = "Could not parse model list: " ~ error.msg;
    return result;
}

/// Perform one blocking SSE POST. Cancellation is checked between events.
SseResult streamSse(string url, string headers, string body,
    SseEvent onEvent, Cancellation cancellation = null)
{
    SseResult result;
    if (cancellation is null)
        cancellation = new Cancellation();
    if (cancellation.requested)
    {
        result.canceled = true;
        return result;
    }
    ProviderUrl target;
    if (!parseProviderUrl(url, target))
    {
        result.error = "Check your provider URL and port in Settings.";
        return result;
    }

    HINTERNET session;
    HINTERNET connect;
    HINTERNET request;
    scope (exit)
    {
        if (request !is null) WinHttpCloseHandle(request);
        if (connect !is null) WinHttpCloseHandle(connect);
        if (session !is null) WinHttpCloseHandle(session);
    }

    const agent = toUTF16z("AuroraOpenCodeLiteV2/0.1");
    session = WinHttpOpen(agent, WINHTTP_ACCESS_TYPE_DEFAULT_PROXY,
        WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
    if (session is null)
    {
        result.error = winError("WinHttpOpen");
        return result;
    }
    WinHttpSetTimeouts(session, 5000, 5000, 5000, 30000);

    const host = toUTF16z(target.host);
    connect = WinHttpConnect(session, host, target.port, 0);
    if (connect is null)
    {
        result.error = winError("WinHttpConnect");
        return result;
    }

    const path = toUTF16z(target.path);
    request = WinHttpOpenRequest(connect, toUTF16z("POST"), path,
        null, null, null, target.secure ? WINHTTP_FLAG_SECURE : 0);
    if (request is null)
    {
        result.error = winError("WinHttpOpenRequest");
        return result;
    }

    if (!pinEndpoint(request))
    {
        result.error = winError("WinHttpSetOption");
        return result;
    }
    const headerText = toUTF16z(headers);
    if (!WinHttpSendRequest(request, headerText, cast(DWORD) -1,
            body.length == 0 ? null : cast(void*) body.ptr,
            cast(DWORD) body.length, cast(DWORD) body.length, 0))
    {
        result.error = winError("WinHttpSendRequest");
        return result;
    }
    if (!WinHttpReceiveResponse(request, null))
    {
        result.error = winError("WinHttpReceiveResponse");
        return result;
    }

    DWORD status;
    DWORD statusSize = DWORD.sizeof;
    if (!WinHttpQueryHeaders(request,
            WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
            null, &status, &statusSize, null))
    {
        result.error = winError("WinHttpQueryHeaders");
        return result;
    }
    result.status = status;
    if (status < 200 || status >= 300)
    {
        string detail;
        for (size_t total; total < 4096;)
        {
            ubyte[1024] buffer;
            DWORD read;
            if (!WinHttpReadData(request, buffer.ptr,
                    cast(DWORD) buffer.length, &read) || read == 0)
                break;
            detail ~= cast(string) buffer[0 .. read];
            total += read;
        }
        detail = detail.strip;
        if (detail.length > 600)
            detail = utf8Prefix(detail, 600);
        result.error = "HTTP status " ~ to!string(status)
            ~ (detail.length > 0 ? ": " ~ detail : "");
        return result;
    }

    string pending;
    bool modeDecided;
    bool jsonMode;
    string jsonBody;
    size_t totalBytes;
    while (!result.complete && !cancellation.requested)
    {
        ubyte[4096] buffer;
        // A synchronous full-buffer read can hold a short SSE delta until
        // the next chunk or connection close. Consume only available bytes.
        DWORD available, read;
        if (!WinHttpQueryDataAvailable(request, &available))
        {
            if (GetLastError != ERROR_HANDLE_EOF)
                result.error = winError("WinHttpQueryDataAvailable");
            break;
        }
        if (!available || cancellation.requested) break;
        if (available > buffer.length) available = cast(DWORD) buffer.length;
        if (!WinHttpReadData(request, buffer.ptr, available, &read))
        {
            if (GetLastError == ERROR_HANDLE_EOF)
                break;
            result.error = winError("WinHttpReadData");
            break;
        }
        if (read == 0)
            break;
        totalBytes += read;
        if (totalBytes > 32_000_000)
        {
            result.error = "Response exceeds 32 MB.";
            return result;
        }
        const chunk = cast(string) buffer[0 .. read];
        if (jsonMode)
        {
            jsonBody ~= chunk;
            if (jsonBody.length > 8_000_000)
            {
                result.error = "Response exceeds 8 MB";
                return result;
            }
            continue;
        }
        pending ~= chunk;
        if (pending.length > 8_000_000)
        {
            result.error = "Stream event exceeds 8 MB";
            return result;
        }
        if (!modeDecided)
        {
            size_t lead;
            while (lead < pending.length &&
                (pending[lead] == ' ' || pending[lead] == '\r' ||
                 pending[lead] == '\n' || pending[lead] == '\t'))
                ++lead;
            if (lead == pending.length)
                continue;
            if (pending[lead] == '{' || pending[lead] == '[')
            {
                jsonMode = true;
                modeDecided = true;
                jsonBody = pending;
                pending = "";
                continue;
            }
            modeDecided = true;
        }

        size_t lineStart;
        while (true)
        {
            const lineEnd = pending.indexOf('\n', lineStart);
            if (lineEnd < 0)
                break;
            auto line = pending[lineStart .. lineEnd];
            if (line.length != 0 && line[$ - 1] == '\r')
                line = line[0 .. $ - 1];
            lineStart = lineEnd + 1;
            if (!line.startsWith("data:"))
                continue;
            const data = line[5 .. $].strip;
            if (data == "[DONE]")
            {
                result.complete = true;
                break;
            }
            if (data.length == 0)
                continue;
            ++result.events;
            if (onEvent !is null)
                onEvent(data);
            if (cancellation.requested)
            {
                result.canceled = true;
                break;
            }
        }
        if (lineStart != 0)
            pending = pending[lineStart .. $];
    }
    if (!cancellation.requested && !result.error.length && !result.complete)
    {
        // A JSON completion has the same choice envelope as SSE, with a
        // message instead of delta. Decode it once in the session parser.
        if (jsonMode)
        {
            ++result.events;
            if (onEvent !is null) onEvent(jsonBody);
            result.complete = true;
        }
        else if (pending.startsWith("data:"))
        {
            const tail = pending[5 .. $].strip;
            if (tail == "[DONE]") result.complete = true;
            else if (tail.length)
            {
                ++result.events;
                if (onEvent !is null) onEvent(tail);
            }
        }
    }
    if (cancellation.requested)
        result.canceled = true;
    return result;
}
