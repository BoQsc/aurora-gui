module auroraopencode.dictation;

/**
 * Voice dictation: WASAPI shared-mode microphone capture plus one-shot
 * transcription through the OpenCode Go gateway with MiMo Flash.
 *
 * The capture side uses the modern Windows Core Audio stack (WASAPI) with
 * locally declared COM vtables (druntime ships no WASAPI bindings), mirroring
 * the sibling recorder's loopback implementation. Capture runs on a worker
 * thread in the device's mix format; the clip is converted to a compact
 * 16 kHz mono 16-bit PCM WAV before being sent as an `input_audio` part to a
 * `/chat/completions` request. No MME, no ffmpeg, no external process.
 */

import core.stdc.string : memcpy;
import core.time : MonoTime;
import std.base64 : Base64;
import std.conv : to;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : indexOf, lastIndexOf, strip, toLower;
import auroraopencode.core : isLoopbackApiBaseUrl, isOpenCodeApiBaseUrl;
import auroraopencode.httptransport : AsyncHttpRequest;

version (Windows)
{
    import core.atomic : MemoryOrder, atomicLoad, atomicStore;
    import core.sync.mutex : Mutex;
    import core.thread : Thread, dur;
    import core.sys.windows.windows;
    import core.sys.windows.com : CoCreateInstance, CoInitializeEx,
        CoUninitialize;
    import core.sys.windows.objbase : CoTaskMemFree;

    pragma(lib, "ole32");
}

/// OpenAI-compatible endpoint target parsed from a provider base URL.
private struct HttpTarget
{
    string host;
    ushort port;
    string path;
    bool secure;
}

private HttpTarget parseTarget(string baseUrl, string suffix) pure @safe
{
    string url = baseUrl.strip;
    while (url.length > 0 && url[$ - 1] == '/') url = url[0 .. $ - 1];
    bool secure = true;
    if (startsWithAscii(url, "https://")) url = url[8 .. $];
    else if (startsWithAscii(url, "http://"))
    {
        url = url[7 .. $];
        secure = false;
    }
    const slash = url.indexOf('/');
    const hostPort = slash < 0 ? url : url[0 .. cast(size_t) slash];
    const pathPart = slash < 0 ? "" : url[cast(size_t) slash .. $];
    string host = hostPort;
    ushort port = secure ? 443 : 80;
    const colon = hostPort.indexOf(':');
    if (colon >= 0 && hostPort.lastIndexOf(':') == colon)
    {
        host = hostPort[0 .. cast(size_t) colon];
        const portText = hostPort[cast(size_t) colon + 1 .. $];
        if (portText.length > 0)
        {
            try port = to!ushort(portText);
            catch (Exception) {}
        }
    }
    string path = pathPart;
    if (path.length > 0 && path[$ - 1] == '/') path = path[0 .. $ - 1];
    return HttpTarget(host, port, path ~ suffix, secure);
}

private bool startsWithAscii(string value, string prefix) pure nothrow @safe
{
    return value.length >= prefix.length && value[0 .. prefix.length] == prefix;
}

private void writeAscii(ubyte[] target, size_t offset, string text) pure nothrow @safe
{
    foreach (i, c; text) target[offset + i] = cast(ubyte) c;
}

private void writeU16(ubyte[] target, size_t offset, ushort value) pure nothrow @safe
{
    target[offset] = cast(ubyte) (value & 0xFF);
    target[offset + 1] = cast(ubyte) ((value >> 8) & 0xFF);
}

private void writeU32(ubyte[] target, size_t offset, uint value) pure nothrow @safe
{
    target[offset] = cast(ubyte) (value & 0xFF);
    target[offset + 1] = cast(ubyte) ((value >> 8) & 0xFF);
    target[offset + 2] = cast(ubyte) ((value >> 16) & 0xFF);
    target[offset + 3] = cast(ubyte) ((value >> 24) & 0xFF);
}

/// Wrap 16-bit PCM samples in a standard 44-byte RIFF/WAVE header.
public ubyte[] wavFromPcm16(const(short)[] samples, uint sampleRate,
    ushort channels = 1) pure nothrow @safe
{
    const size_t dataBytes = samples.length * short.sizeof;
    ubyte[] wav = new ubyte[44 + dataBytes];
    writeAscii(wav, 0, "RIFF");
    writeU32(wav, 4, cast(uint) (36 + dataBytes));
    writeAscii(wav, 8, "WAVE");
    writeAscii(wav, 12, "fmt ");
    writeU32(wav, 16, 16);
    writeU16(wav, 20, 1); // WAVE_FORMAT_PCM
    writeU16(wav, 22, channels);
    writeU32(wav, 24, sampleRate);
    writeU32(wav, 28, sampleRate * channels * 2);
    writeU16(wav, 32, cast(ushort) (channels * 2));
    writeU16(wav, 34, 16);
    writeAscii(wav, 36, "data");
    writeU32(wav, 40, cast(uint) dataBytes);
    foreach (i, sample; samples)
    {
        const value = cast(ushort) sample;
        wav[44 + i * 2] = cast(ubyte) (value & 0xFF);
        wav[44 + i * 2 + 1] = cast(ubyte) ((value >> 8) & 0xFF);
    }
    return wav;
}

private short floatToShort(float value) pure nothrow @safe
{
    if (!(value == value)) return 0; // NaN
    if (value > 1.0f) value = 1.0f;
    if (value < -1.0f) value = -1.0f;
    return cast(short) (value * 32767.0f);
}

/// Downmix captured device frames to mono and resample to 16 kHz PCM16.
/// Supports IEEE float (32-bit) and integer PCM (16/24/32-bit) samples.
public short[] captureToMono16k(const(ubyte)[] raw, uint sourceRate,
    ushort channels, ushort bitsPerSample, bool isFloat) pure nothrow
{
    if (sourceRate == 0 || channels == 0 || bitsPerSample == 0) return null;
    const bytesPerSample = cast(size_t) bitsPerSample / 8;
    if (bytesPerSample == 0) return null;
    const frameSize = bytesPerSample * channels;
    const frames = raw.length / frameSize;
    if (frames == 0) return null;

    float[] mono = new float[frames];
    foreach (f; 0 .. frames)
    {
        float sum = 0;
        foreach (c; 0 .. channels)
        {
            const offset = f * frameSize + c * bytesPerSample;
            float sample;
            if (isFloat && bitsPerSample == 32)
            {
                float value;
                memcpy(&value, raw.ptr + offset, 4);
                sample = value;
            }
            else if (!isFloat && bitsPerSample == 16)
            {
                short value;
                memcpy(&value, raw.ptr + offset, 2);
                sample = value / 32768.0f;
            }
            else if (!isFloat && bitsPerSample == 24)
            {
                int value = cast(int) raw[offset] |
                    (cast(int) raw[offset + 1] << 8) |
                    (cast(int) raw[offset + 2] << 16);
                if (value & 0x800000) value |= ~0xFFFFFF;
                sample = value / 8388608.0f;
            }
            else if (!isFloat && bitsPerSample == 32)
            {
                int value;
                memcpy(&value, raw.ptr + offset, 4);
                sample = value / 2147483648.0f;
            }
            else
                return null;
            sum += sample;
        }
        mono[f] = sum / channels;
    }

    enum uint targetRate = 16_000;
    if (sourceRate == targetRate)
    {
        auto output = new short[frames];
        foreach (i, value; mono) output[i] = floatToShort(value);
        return output;
    }

    const double step = cast(double) sourceRate / targetRate;
    const size_t outCount = cast(size_t) (cast(double) (frames - 1) / step) + 1;
    auto output = new short[outCount];
    if (sourceRate > targetRate)
    {
        // Box-average each target period to keep basic anti-aliasing before
        // thinning 44.1/48 kHz speech down to 16 kHz.
        foreach (o; 0 .. outCount)
        {
            const double start = o * step;
            const double end = (o + 1) * step;
            size_t a = cast(size_t) start;
            if (a >= frames) break;
            size_t b = cast(size_t) end + ((end - cast(size_t) end) > 0 ? 1 : 0);
            if (b > frames) b = frames;
            if (b <= a) b = a + 1;
            double sum = 0;
            foreach (j; a .. b) sum += mono[j];
            output[o] = floatToShort(cast(float) (sum / (b - a)));
        }
    }
    else
    {
        foreach (o; 0 .. outCount)
        {
            const double position = o * step;
            const size_t i0 = cast(size_t) position;
            const size_t i1 = i0 + 1 < frames ? i0 + 1 : frames - 1;
            const float fraction = cast(float) (position - i0);
            const float value = mono[i0] * (1.0f - fraction) + mono[i1] * fraction;
            output[o] = floatToShort(value);
        }
    }
    return output;
}

/**
 * Build the OpenAI-compatible chat-completions body for one dictation clip.
 *
 * The clip travels as an `input_audio` part (base64 WAV) beside a short text
 * instruction. Temperature 0 and a strict "transcribe only" system message
 * keep the reply to the spoken words.
 */
public string dictationRequestBody(string model, const(ubyte)[] wavData,
    string context = "")
{
    JSONValue root;
    root["model"] = model;
    root["temperature"] = 0;
    root["stream"] = false;

    JSONValue messages = JSONValue(string[].init);
    JSONValue systemMessage;
    systemMessage["role"] = "system";
    systemMessage["content"] =
        "You transcribe microphone audio attached to this message as an " ~
        "input_audio part. Return only the exact spoken words as plain text, " ~
        "with ordinary punctuation. Never answer the user, never apologize " ~
        "or explain, and never mention audio files, attachments, or your " ~
        "abilities. If the clip contains no recognizable speech, return nothing.";
    messages.array ~= systemMessage;

    JSONValue userMessage;
    userMessage["role"] = "user";
    JSONValue parts = JSONValue(string[].init);

    JSONValue textPart;
    textPart["type"] = "text";
    textPart["text"] = context.length > 0
        ? "Transcribe the attached input_audio recording verbatim. Text " ~
            "already typed in the input: " ~ context
        : "Transcribe the attached input_audio recording verbatim.";
    parts.array ~= textPart;

    JSONValue audioPart;
    audioPart["type"] = "input_audio";
    JSONValue audio;
    audio["data"] = Base64.encode(wavData);
    audio["format"] = "wav";
    audioPart["input_audio"] = audio;
    parts.array ~= audioPart;

    userMessage["content"] = parts;
    messages.array ~= userMessage;
    root["messages"] = messages;
    return root.toString();
}

private bool containsAny(string haystack, const(string)[] needles) pure nothrow @safe
{
    foreach (needle; needles)
        if (haystack.indexOf(needle) >= 0) return true;
    return false;
}

/// True when the model's text talks *about* the audio (a refusal, a request
/// to upload a file, or an explanation that it cannot hear it) instead of
/// being a transcript. Such prose must never be inserted into the prompt.
public bool looksLikeDictationRefusal(string text) @safe
{
    const lower = toLower(text.strip);
    if (lower.length == 0) return false;
    // Refusals are short prose; a long dictated passage is a transcript.
    if (lower.length > 600) return false;
    if (containsAny(lower, ["text-based question", "text based question"]))
        return true;
    const asksForUpload = containsAny(lower, [
        "please upload", "please attach", "upload the audio",
        "upload an audio", "attach the audio", "attach an audio"]);
    const offersTranscription = containsAny(lower, [
        "transcrib", "for you", "i'll try", "i will try"]);
    if (asksForUpload && offersTranscription) return true;
    if (containsAny(lower, ["no audio", "no recording", "no speech"]) &&
        containsAny(lower, ["attach", "upload", "message", "provide",
            "transcrib"]))
        return true;
    const unable = containsAny(lower, [
        "i can't", "i cannot", "i can’t", "i can not", "i'm unable",
        "i am unable", "i'm not able", "i am not able", "unable to",
        "i don't see", "i do not see", "i don't have", "i do not have",
        "i didn't receive", "i did not receive", "didn't receive",
        "did not receive"]);
    if (!unable) return false;
    return containsAny(lower, ["transcrib", "audio", "recording",
        "voice message", "sound file", "the clip", "speech"]);
}

/// Extract the transcript from a chat-completions response body.
///
/// `requireAudioUsage` demands positive `usage.prompt_tokens_details.audio_tokens`
/// when the provider reports that object (OpenCode Go does), so a text-only
/// model that received no audio is rejected even if it replies with prose.
public string parseDictationResponse(string responseJson,
    bool requireAudioUsage = false)
{
    JSONValue root;
    try root = parseJSON(responseJson);
    catch (Exception)
        throw new Exception("The transcription service returned an unreadable response.");
    if (root.type != JSONType.object)
        throw new Exception("The transcription service returned an unexpected response.");
    auto obj = root.object;
    if (auto error = "error" in obj)
    {
        if (error.type == JSONType.object)
        {
            auto details = error.object;
            if (auto message = "message" in details)
                if (message.type == JSONType.string)
                    throw new Exception("Transcription failed: " ~ message.str);
        }
        throw new Exception("Transcription failed.");
    }
    bool hasAudioDetails;
    bool audioProcessed;
    if (auto usage = "usage" in obj)
    {
        if (usage.type == JSONType.object)
        {
            auto usageObj = usage.object;
            if (auto details = "prompt_tokens_details" in usageObj)
            {
                if (details.type == JSONType.object)
                {
                    hasAudioDetails = true;
                    if (auto audio = "audio_tokens" in details.object)
                    {
                        if (audio.type == JSONType.integer)
                            audioProcessed = audio.integer > 0;
                        else if (audio.type == JSONType.uinteger)
                            audioProcessed = audio.uinteger > 0;
                    }
                }
            }
        }
    }
    if (auto choices = "choices" in obj)
    {
        if (choices.type == JSONType.array && choices.array.length > 0)
        {
            auto first = choices.array[0];
            if (first.type == JSONType.object)
            {
                auto firstObj = first.object;
                if (auto message = "message" in firstObj)
                {
                    if (message.type == JSONType.object)
                    {
                        auto messageObj = message.object;
                        string contentText;
                        if (auto content = "content" in messageObj)
                        {
                            if (content.type == JSONType.string)
                                contentText = content.str.strip();
                            else if (content.type == JSONType.array)
                            {
                                string combined;
                                foreach (part; content.array)
                                {
                                    if (part.type != JSONType.object) continue;
                                    auto partObj = part.object;
                                    if (auto partText = "text" in partObj)
                                        if (partText.type == JSONType.string)
                                            combined ~= partText.str;
                                }
                                contentText = combined.strip();
                            }
                        }
                        // MiMo-V2.6-Flash is a reasoning model: with a strict
                        // transcription prompt it can leave `content` null and
                        // return the transcript in the reasoning channel.
                        string reasoningText;
                        foreach (key; ["reasoning_content", "reasoning"])
                        {
                            auto reasoning = key in messageObj;
                            if (reasoning !is null &&
                                reasoning.type == JSONType.string)
                            {
                                reasoningText = reasoning.str.strip();
                                if (reasoningText.length > 0) break;
                            }
                        }
                        // Prose about not being able to hear or transcribe the
                        // audio is a refusal, never a transcript to insert.
                        string text;
                        if (contentText.length > 0 &&
                            !looksLikeDictationRefusal(contentText))
                            text = contentText;
                        else if (reasoningText.length > 0 &&
                            !looksLikeDictationRefusal(reasoningText))
                            text = reasoningText;
                        else if (contentText.length > 0 ||
                            reasoningText.length > 0)
                            throw new Exception("The model answered instead " ~
                                "of transcribing the audio; nothing was inserted.");
                        if (text.length == 0)
                            throw new Exception("The transcription response contained no text.");
                        if (requireAudioUsage && hasAudioDetails &&
                            !audioProcessed)
                            throw new Exception("The audio clip did not reach " ~
                                "the model at the configured endpoint; nothing was inserted.");
                        return text;
                    }
                }
            }
        }
    }
    throw new Exception("The transcription response contained no text.");
}

private immutable string openCodeUserAgent = "aurora-opencode/0.66.9";

/**
 * Send one WAV clip to `{baseUrl}/chat/completions` and return the transcript.
 *
 * Runs synchronously on the caller's worker thread. Throws with a readable
 * message on network failure, a non-2xx response, or an empty transcript.
 */
public string transcribeAudio(string baseUrl, string apiKey, string model,
    const(ubyte)[] wavData, string context = "")
{
    if (wavData.length == 0) throw new Exception("No audio was recorded.");
    if (baseUrl.strip.length == 0) throw new Exception("No provider is configured.");
    const target = parseTarget(baseUrl, "/chat/completions");
    const body = dictationRequestBody(model, wavData, context);

    string headers = "User-Agent: " ~ openCodeUserAgent ~ "\r\n";
    if (apiKey.length > 0)
        headers ~= "Authorization: Bearer " ~ apiKey ~ "\r\n";
    if (isOpenCodeApiBaseUrl(baseUrl))
        headers ~= "x-opencode-session: dictation\r\n";
    headers ~= "Content-Type: application/json\r\n" ~
        "Accept: application/json\r\n";

    auto http = new AsyncHttpRequest(target.host, target.port, target.path,
        target.secure, isLoopbackApiBaseUrl(baseUrl));
    try
    {
        const status = http.send(headers, body);
        ubyte[] response;
        ubyte[8192] buffer;
        while (true)
        {
            const n = http.read(buffer);
            if (n == 0) break;
            response ~= buffer[0 .. n];
        }
        const text = cast(string) response;
        if (status < 200 || status >= 300)
        {
            string detail = text.strip;
            if (detail.length > 400) detail = detail[0 .. 400] ~ "…";
            throw new Exception("The transcription request failed (HTTP " ~
                to!string(status) ~ ")" ~ (detail.length ? ": " ~ detail : "."));
        }
        return parseDictationResponse(text, isOpenCodeApiBaseUrl(baseUrl));
    }
    finally
    {
        http.finish();
    }
}

version (Windows)
{
    private enum uint CLSCTX_ALL_VALUE = 23;
    private enum int COINIT_MULTITHREADED_VALUE = 0;
    private enum uint AUDCLNT_SHAREMODE_SHARED = 0;
    private enum uint AUDCLNT_BUFFERFLAGS_SILENT = 0x2;
    private enum uint WAVE_FORMAT_IEEE_FLOAT = 3;
    private enum uint WAVE_FORMAT_EXTENSIBLE = 0xFFFE;

    private enum uint eCapture = 1;
    private enum uint eConsole = 0;

    private struct WAVEFORMATEX
    {
        ushort wFormatTag;
        ushort nChannels;
        uint nSamplesPerSec;
        uint nAvgBytesPerSec;
        ushort nBlockAlign;
        ushort wBitsPerSample;
        ushort cbSize;
    }

    private GUID makeGuid(uint data1, ushort data2, ushort data3,
        ubyte[8] data4) pure nothrow @safe
    {
        GUID guid;
        guid.Data1 = data1;
        guid.Data2 = data2;
        guid.Data3 = data3;
        guid.Data4[0] = data4[0];
        guid.Data4[1] = data4[1];
        guid.Data4[2] = data4[2];
        guid.Data4[3] = data4[3];
        guid.Data4[4] = data4[4];
        guid.Data4[5] = data4[5];
        guid.Data4[6] = data4[6];
        guid.Data4[7] = data4[7];
        return guid;
    }

    // IID_IMMDeviceEnumerator  {A95664D2-9614-4F35-A746-DE8DB63617E6}
    // IID_IAudioClient           {1CB9AD4C-DBFA-4c32-B178-C2F568A703B2}
    // CLSID_MMDeviceEnumerator   {BCDE0395-E52F-467C-8E3D-C4579291692E}
    // IID_IAudioCaptureClient    {C8ADBD64-E71E-48A0-A4DE-185C395CD317}
    private __gshared GUID iidDeviceEnumerator = makeGuid(0xA95664D2, 0x9614,
        0x4F35, [0xA7, 0x46, 0xDE, 0x8D, 0xB6, 0x36, 0x17, 0xE6]);
    private __gshared GUID iidAudioClient = makeGuid(0x1CB9AD4C, 0xDBFA, 0x4C32,
        [0xB1, 0x78, 0xC2, 0xF5, 0x68, 0xA7, 0x03, 0xB2]);
    private __gshared GUID clsidMMDeviceEnumerator = makeGuid(0xBCDE0395,
        0xE52F, 0x467C, [0x8E, 0x3D, 0xC4, 0x57, 0x92, 0x91, 0x69, 0x2E]);
    private __gshared GUID iidCaptureClient = makeGuid(0xC8ADBD64, 0xE71E,
        0x48A0, [0xA4, 0xDE, 0x18, 0x5C, 0x39, 0x5C, 0xD3, 0x17]);

    private alias QueryInterfaceFn = extern(Windows) HRESULT function(
        void* self, const(GUID)* iid, void** result);
    private alias ReleaseFn = extern(Windows) uint function(void* self);
    private alias GetDefaultAudioEndpointFn = extern(Windows) HRESULT function(
        void* self, uint dataFlow, uint role, void** device);
    private alias ActivateFn = extern(Windows) HRESULT function(void* self,
        const(GUID)* iid, uint clsctx, void* activationParams, void** result);
    private alias InitializeFn = extern(Windows) HRESULT function(void* self,
        uint shareMode, uint streamFlags, long bufferDuration, long periodicity,
        const(WAVEFORMATEX)* format, const(GUID)* sessionGuid);
    private alias GetMixFormatFn = extern(Windows) HRESULT function(
        void* self, WAVEFORMATEX** format);
    private alias GetServiceFn = extern(Windows) HRESULT function(void* self,
        const(GUID)* iid, void** result);
    private alias StartFn = extern(Windows) HRESULT function(void* self);
    private alias StopFn = extern(Windows) HRESULT function(void* self);
    private alias GetBufferFn = extern(Windows) HRESULT function(void* self,
        ubyte** data, uint* frames, uint* flags, ulong* devicePosition,
        ulong* qpcPosition);
    private alias ReleaseBufferFn = extern(Windows) HRESULT function(
        void* self, uint frames);

    private void* vtableEntry(void* object, size_t index) nothrow
    {
        return (cast(void**) *cast(void***) object)[index];
    }

    private uint comRelease(void* object)
    {
        if (object is null) return 0;
        return (cast(ReleaseFn) vtableEntry(object, 2))(object);
    }

    /// Reference-time units per second (100 ns ticks).
    private enum long refTimesPerSecond = 10_000_000;

    private struct CaptureFormat
    {
        uint sampleRate;
        ushort channels;
        ushort bitsPerSample;
        bool isFloat;

        bool valid() const pure nothrow @safe
        {
            return sampleRate > 0 && channels > 0 &&
                (bitsPerSample == 16 || bitsPerSample == 24 || bitsPerSample == 32);
        }
    }

    /**
     * Captures the default microphone through WASAPI shared mode.
     *
     * Every COM call for the device happens on this class's own thread. The
     * device mix format is captured as-is (Windows' modern audio engine keeps
     * device quality); `toWav` then converts it to a 16 kHz mono PCM16 WAV.
     */
    public final class MicrophoneCapture
    {
        private Thread _thread;
        private Mutex _lock;
        private shared bool _stop;
        private bool _ready;
        private bool _failed;
        private string _error;
        private ubyte[] _raw;
        private CaptureFormat _format;
        private long _startedTicks;
        private enum uint maxCaptureSeconds = 120;

        this()
        {
            _lock = new Mutex();
        }

        /// Begin capturing; false when the microphone could not be opened.
        bool start()
        {
            _thread = new Thread({ runLoop(); });
            _thread.isDaemon = true;
            _thread.start();
            foreach (_; 0 .. 300)
            {
                synchronized (_lock)
                {
                    if (_failed || _ready) break;
                }
                Thread.sleep(dur!"msecs"(10));
            }
            bool ok;
            synchronized (_lock) ok = _ready && !_failed;
            if (!ok) requestStop();
            return ok;
        }

        string errorText()
        {
            synchronized (_lock) return _error;
        }

        /// Ask the capture thread to stop; it finishes its current packet.
        void requestStop()
        {
            atomicStore!(MemoryOrder.rel)(_stop, true);
        }

        /// Stop and wait for the device to be released.
        void shutdown()
        {
            requestStop();
            if (_thread !is null) _thread.join();
            _thread = null;
        }

        /// True once the clip reached the safety cap and should be stopped.
        bool durationExceeded()
        {
            long started;
            synchronized (_lock) started = _startedTicks;
            if (started == 0) return false;
            return (MonoTime.currTime.ticks - started) >
                cast(long) maxCaptureSeconds * MonoTime.ticksPerSecond;
        }

        /// Captured audio converted to a 16 kHz mono 16-bit PCM WAV.
        ubyte[] toWav()
        {
            ubyte[] raw;
            CaptureFormat format;
            synchronized (_lock)
            {
                raw = _raw;
                format = _format;
            }
            if (!format.valid() || raw.length == 0) return null;
            auto samples = captureToMono16k(raw, format.sampleRate,
                format.channels, format.bitsPerSample, format.isFloat);
            if (samples.length == 0) return null;
            return wavFromPcm16(samples, 16_000, 1);
        }

        private void fail(string message)
        {
            synchronized (_lock)
            {
                _failed = true;
                _error = message;
            }
        }

        private void append(const(ubyte)[] data)
        {
            synchronized (_lock) _raw ~= data;
        }

        private bool atomicLoadStop()
        {
            return atomicLoad!(MemoryOrder.acq)(_stop);
        }

        private void runLoop()
        {
            if (CoInitializeEx(null, COINIT_MULTITHREADED_VALUE) < 0)
            {
                fail("Windows audio (WASAPI) could not be initialized.");
                return;
            }
            scope (exit) CoUninitialize();

            void* enumerator;
            if (CoCreateInstance(&clsidMMDeviceEnumerator, null,
                    CLSCTX_ALL_VALUE, &iidDeviceEnumerator, &enumerator) < 0 ||
                enumerator is null)
            {
                fail("The Windows audio device list is unavailable.");
                return;
            }
            scope (exit) comRelease(enumerator);

            void* endpoint;
            {
                auto get = cast(GetDefaultAudioEndpointFn) vtableEntry(enumerator, 4);
                if (get(enumerator, eCapture, eConsole, &endpoint) < 0 ||
                    endpoint is null)
                {
                    fail("No microphone is available.");
                    return;
                }
            }
            scope (exit) comRelease(endpoint);

            void* client;
            {
                auto activate = cast(ActivateFn) vtableEntry(endpoint, 3);
                if (activate(endpoint, &iidAudioClient, CLSCTX_ALL_VALUE, null,
                        &client) < 0 || client is null)
                {
                    fail("The microphone does not support capture.");
                    return;
                }
            }
            scope (exit) comRelease(client);

            WAVEFORMATEX* mixFormat;
            const formatHr = (cast(GetMixFormatFn) vtableEntry(client, 8))(client,
                &mixFormat);
            if (formatHr < 0 || mixFormat is null)
            {
                fail("The microphone format could not be read.");
                return;
            }
            scope (exit) CoTaskMemFree(mixFormat);

            CaptureFormat format;
            format.sampleRate = mixFormat.nSamplesPerSec;
            format.channels = mixFormat.nChannels;
            format.bitsPerSample = mixFormat.wBitsPerSample;

            uint subTag;
            bool isFloat;
            if (mixFormat.wFormatTag == WAVE_FORMAT_IEEE_FLOAT)
            {
                isFloat = true;
            }
            else if (mixFormat.wFormatTag == WAVE_FORMAT_EXTENSIBLE &&
                mixFormat.cbSize >= 22)
            {
                memcpy(&subTag, (cast(const(ubyte)*) mixFormat) + 24,
                    uint.sizeof);
                isFloat = subTag == WAVE_FORMAT_IEEE_FLOAT;
            }
            format.isFloat = isFloat;
            if (!format.valid())
            {
                fail("The microphone's audio format is not supported.");
                return;
            }

            const long bufferDuration = refTimesPerSecond / 5; // 200 ms
            auto initialize = cast(InitializeFn) vtableEntry(client, 3);
            const initHr = initialize(client, AUDCLNT_SHAREMODE_SHARED,
                0, bufferDuration, 0, mixFormat, null);
            if (initHr < 0)
            {
                fail("The microphone could not be opened for recording.");
                return;
            }

            void* capture;
            const serviceHr = (cast(GetServiceFn) vtableEntry(client, 14))(client,
                &iidCaptureClient, &capture);
            if (serviceHr < 0 || capture is null)
            {
                fail("Microphone capture is not supported by this device.");
                return;
            }
            scope (exit) comRelease(capture);

            const startHr = (cast(StartFn) vtableEntry(client, 10))(client);
            if (startHr < 0)
            {
                fail("Microphone capture could not start.");
                return;
            }
            scope (exit)
            {
                (cast(StopFn) vtableEntry(client, 11))(client);
            }

            const long started = MonoTime.currTime.ticks;
            synchronized (_lock)
            {
                _format = format;
                _startedTicks = started;
                _ready = true;
            }

            while (!atomicLoadStop())
            {
                drain(capture, format);
                if (MonoTime.currTime.ticks - started >
                    cast(long) maxCaptureSeconds * MonoTime.ticksPerSecond)
                    break;
                Thread.sleep(dur!"msecs"(10));
            }
            drain(capture, format); // keep the tail that is still buffered
        }

        /// Read every available packet from the capture client.
        private void drain(void* capture, const ref CaptureFormat format)
        {
            auto getNext = cast(GetBufferFn) vtableEntry(capture, 3);
            auto releaseBuffer = cast(ReleaseBufferFn) vtableEntry(capture, 4);
            const size_t blockAlign = cast(size_t) format.channels *
                (cast(size_t) format.bitsPerSample / 8);
            if (blockAlign == 0) return;
            foreach (_; 0 .. 64)
            {
                ubyte* data;
                uint frames;
                uint flags;
                if (getNext(capture, &data, &frames, &flags, null, null) < 0)
                    return;
                if (frames == 0) return;
                const size_t bytes = cast(size_t) frames * blockAlign;
                if ((flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0 || data is null)
                {
                    ubyte[] zeros = new ubyte[bytes];
                    append(zeros);
                }
                else
                {
                    append(data[0 .. bytes]);
                }
                releaseBuffer(capture, frames);
            }
        }
    }
}
else
{
    /// Non-Windows stand-in so the module still compiles elsewhere.
    public final class MicrophoneCapture
    {
        bool start() { return false; }
        string errorText() { return "Dictation capture is only available on Windows."; }
        void requestStop() {}
        void shutdown() {}
        bool durationExceeded() { return false; }
        ubyte[] toWav() { return null; }
    }
}

unittest
{
    import std.algorithm : canFind;

    // WAV header: RIFF/WAVE, PCM, mono 16-bit, sizes track the samples.
    auto wav = wavFromPcm16([short(0), short(1), short(-1)], 16_000, 1);
    assert(wav.length == 44 + 6);
    assert(cast(string) wav[0 .. 4] == "RIFF");
    assert(cast(string) wav[8 .. 12] == "WAVE");
    assert(cast(string) wav[36 .. 40] == "data");
    assert(wav[20] == 1 && wav[22] == 1 && wav[34] == 16);
    assert(wav[24] == 0x80 && wav[25] == 0x3E); // 16000 little-endian
    assert(wav[40] == 6);

    // 48 kHz stereo float32: one second becomes 16000 mono samples.
    ubyte[] raw = new ubyte[48_000 * 2 * 4];
    short[] mono = captureToMono16k(raw, 48_000, 2, 32, true);
    assert(mono.length == 16_000);

    // A full-scale positive 16-bit mono clip downmixes and keeps sign.
    ubyte[] pcm = new ubyte[4];
    pcm[0] = 0xFF; pcm[1] = 0x7F; // +32767
    pcm[2] = 0x00; pcm[3] = 0x80; // -32768
    auto flat = captureToMono16k(pcm, 16_000, 1, 16, false);
    assert(flat.length == 2);
    assert(flat[0] > 32000 && flat[1] < -32000);

    // Request body carries the audio as an input_audio part and the model id.
    const body = dictationRequestBody("mimo-v2.6-flash", wav);
    auto parsed = parseJSON(body);
    assert(parsed["model"].str == "mimo-v2.6-flash");
    assert(parsed["temperature"].integer == 0);
    auto messages = parsed["messages"].array;
    assert(messages.length == 2);
    auto parts = messages[1]["content"].array;
    bool sawAudio;
    foreach (part; parts)
        if (part["type"].str == "input_audio")
        {
            assert(part["input_audio"]["format"].str == "wav");
            assert(part["input_audio"]["data"].str.length > 0);
            sawAudio = true;
        }
    assert(sawAudio);

    // Response parsing handles the normal shape, content parts, and errors.
    assert(parseDictationResponse(
        `{"choices":[{"message":{"content":" hello world "}}]}`) == "hello world");
    assert(parseDictationResponse(
        `{"choices":[{"message":{"content":[{"type":"text","text":"a"},{"type":"text","text":"b"}]}}]}`) == "ab");
    // MiMo-V2.6-Flash can return content:null and put the transcript in
    // reasoning_content (observed live from OpenCode Go); empty content also
    // falls back to the reasoning channel.
    assert(parseDictationResponse(
        `{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":null,"reasoning_content":" The quick brown fox. "}}]}`) == "The quick brown fox.");
    assert(parseDictationResponse(
        `{"choices":[{"message":{"content":"","reasoning":"fallback text"}}]}`) == "fallback text");
    bool threw;
    try parseDictationResponse(`{"error":{"message":"bad key"}}`);
    catch (Exception e) { threw = e.msg.canFind("bad key"); }
    assert(threw);

    // Refusals / meta replies about the audio are never transcripts.
    assert(looksLikeDictationRefusal(
        "I'm sorry, but I can't transcribe audio files. If you have a text-based question or need help with something else, feel free to ask!"));
    assert(looksLikeDictationRefusal(
        "I don't see an audio recording attached to your message. Please upload the audio file, and I'll transcribe it for you."));
    assert(looksLikeDictationRefusal("I can't access the attached audio."));
    assert(!looksLikeDictationRefusal(
        "The quick brown fox jumps over the lazy dog."));
    assert(!looksLikeDictationRefusal(
        "Remind me to upload the audio file tomorrow."));
    assert(!looksLikeDictationRefusal("I can't make it to the meeting tomorrow."));

    bool refusalThrew;
    try parseDictationResponse(
        `{"choices":[{"message":{"content":"I'm sorry, but I can't transcribe audio files."}}]}`);
    catch (Exception e) { refusalThrew = e.msg.canFind("answered instead"); }
    assert(refusalThrew);

    // A clean transcript in the reasoning channel is still accepted when
    // content carries a prose refusal.
    assert(parseDictationResponse(
        `{"choices":[{"message":{"content":"I can't access the attached audio.","reasoning_content":"Hello there."}}]}`) == "Hello there.");

    // OpenCode Go reports audio_tokens; a missing/zero count means the clip
    // never reached the model even if some text came back.
    bool audioThrew;
    try parseDictationResponse(
        `{"usage":{"prompt_tokens_details":{"cached_tokens":0}},"choices":[{"message":{"content":null,"reasoning_content":"hello"}}]}`, true);
    catch (Exception e) { audioThrew = e.msg.canFind("did not reach"); }
    assert(audioThrew);
    assert(parseDictationResponse(
        `{"usage":{"prompt_tokens_details":{"audio_tokens":9}},"choices":[{"message":{"content":null,"reasoning_content":"hello"}}]}`, true) == "hello");
}
