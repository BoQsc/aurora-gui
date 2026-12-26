module opencodelite.http;

import core.atomic : atomicLoad, atomicStore;
import core.sys.windows.winhttp;
import core.sys.windows.windows : DWORD, ERROR_HANDLE_EOF, GetLastError;
import std.algorithm.searching : startsWith;
import std.conv : to;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : indexOf, lastIndexOf, strip, stripRight, toLower;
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
    string error;
}

struct ModelsResult
{
    string[] models;
    string error;
}

alias SseEvent = void delegate(string data);

private struct ParsedUrl
{
    bool secure;
    string host;
    ushort port;
    string path;
}

private ParsedUrl parseUrl(string url)
{
    const schemeEnd = url.indexOf("://");
    if (schemeEnd < 0)
        throw new Exception("URL is missing a scheme: " ~ url);
    const scheme = url[0 .. schemeEnd].toLower;
    const rest = url[schemeEnd + 3 .. $];
    const slash = rest.indexOf('/');
    const authority = slash < 0 ? rest : rest[0 .. slash];
    if (authority.length == 0 || authority.indexOf('@') >= 0)
        throw new Exception("unsupported URL authority: " ~ url);

    ParsedUrl parsed;
    parsed.secure = scheme == "https";
    if (scheme != "http" && scheme != "https")
        throw new Exception("unsupported URL scheme: " ~ scheme);

    const colon = authority.lastIndexOf(':');
    if (colon >= 0)
    {
        parsed.host = authority[0 .. colon];
        parsed.port = to!ushort(authority[colon + 1 .. $]);
    }
    else
    {
        parsed.host = authority;
        parsed.port = parsed.secure ? 443 : 80;
    }
    parsed.path = slash < 0 ? "/" : rest[slash .. $];
    if (parsed.host.length == 0)
        throw new Exception("URL is missing a host: " ~ url);
    return parsed;
}

private string winError(string operation)
{
    return operation ~ " failed (Win32 error " ~ to!string(GetLastError) ~ ")";
}

/// Fetch an OpenAI-compatible `/models` catalog. This is intentionally a
/// short-lived synchronous request: the controller process can block briefly
/// without freezing the host window.
ModelsResult fetchModels(string baseUrl, string apiKey)
{
    ModelsResult result;
    ParsedUrl target;
    try
        target = parseUrl(baseUrl.stripRight("/") ~ "/models");
    catch (Exception error)
    {
        result.error = error.msg;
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

    session = WinHttpOpen(toUTF16z("AuroraOpenCodeLiteV2/0.1"),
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
    string headers = "Accept: application/json\r\n";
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
            (body.length > 0 ? ": " ~ body[0 ..
                (body.length > 400 ? 400 : body.length)].strip : "");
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
                    if (auto value = "id" in entry.object)
                        if (value.type == JSONType.string)
                            result.models ~= value.str;
                    if (auto value = "name" in entry.object)
                        if (value.type == JSONType.string &&
                            result.models.length == 0)
                            result.models ~= value.str;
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
    ParsedUrl target;
    try
        target = parseUrl(url);
    catch (Exception error)
    {
        result.error = error.msg;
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
            detail = detail[0 .. 600];
        result.error = "HTTP status " ~ to!string(status)
            ~ (detail.length > 0 ? ": " ~ detail : "");
        return result;
    }

    string pending;
    bool done;
    bool modeDecided;
    bool jsonMode;
    string jsonBody;
    while (!done && !cancellation.requested)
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
        const chunk = cast(string) buffer[0 .. read];
        if (jsonMode)
        {
            jsonBody ~= chunk;
            if (jsonBody.length > 8_000_000)
                break;
            continue;
        }
        pending ~= chunk;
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
                done = true;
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
                done = true;
                break;
            }
        }
        if (lineStart != 0)
            pending = pending[lineStart .. $];
    }
    if (jsonMode && jsonBody.length > 0 && !cancellation.requested)
    {
        try
        {
            const document = parseJSON(jsonBody);
            JSONValue synthetic;
            if (document.type == JSONType.object)
            {
                if (auto errorField = "error" in document.object)
                    synthetic["error"] = *errorField;
                else
                {
                    JSONValue delta;
                    if (auto choicesValue = "choices" in document.object)
                        if (choicesValue.type == JSONType.array &&
                            choicesValue.array.length > 0 &&
                            choicesValue.array[0].type == JSONType.object)
                        {
                            if (auto message = "message" in
                                choicesValue.array[0].object)
                                if (message.type == JSONType.object)
                                {
                                    if (auto value = "content" in
                                        message.object)
                                        if (value.type == JSONType.string)
                                            delta["content"] = value.str;
                                    string reasoningText;
                                    if (auto value = "reasoning_content" in
                                        message.object)
                                        if (value.type == JSONType.string)
                                            reasoningText = value.str;
                                    if (reasoningText.length == 0)
                                        if (auto aliasValue = "reasoning" in
                                            message.object)
                                            if (aliasValue.type ==
                                                JSONType.string)
                                                reasoningText = aliasValue.str;
                                    if (reasoningText.length > 0)
                                        delta["reasoning_content"] =
                                            reasoningText;
                                    if (auto value = "tool_calls" in
                                        message.object)
                                        if (value.type == JSONType.array)
                                        {
                                            JSONValue[] calls;
                                            foreach (i, item; value.array)
                                            {
                                                if (item.type !=
                                                    JSONType.object)
                                                    continue;
                                                JSONValue call = item;
                                                if (("index" in call.object)
                                                        is null)
                                                    call["index"] =
                                                        JSONValue(cast(long) i);
                                                calls ~= call;
                                            }
                                            delta["tool_calls"] =
                                                JSONValue(calls);
                                        }
                                }
                        }
                    JSONValue choice;
                    choice["delta"] = delta;
                    JSONValue[] choices;
                    choices ~= choice;
                    synthetic["choices"] = JSONValue(choices);
                    if (auto usage = "usage" in document.object)
                        synthetic["usage"] = *usage;
                }
            }
            ++result.events;
            if (onEvent !is null)
                onEvent(synthetic.toString());
        }
        catch (Exception error)
        {
            result.error = "Could not parse response: " ~ error.msg;
        }
    }
    if (cancellation.requested)
        result.canceled = true;
    return result;
}
