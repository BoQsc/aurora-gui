module auroraopencode.utf8text;

import std.array : appender;
import std.utf : validate;

/// Length of the longest prefix of `text` not exceeding `limit` bytes that
/// ends on a complete UTF-8 code point. Truncating at this boundary cannot
/// leave invalid UTF-8 in text that is later displayed or persisted.
public size_t utf8SafeCut(const(char)[] text, size_t limit)
{
    if (limit >= text.length) return text.length;
    size_t cut = limit;
    while (cut > 0 && (cast(ubyte) text[cut] & 0xC0) == 0x80) --cut;
    return cut;
}

/// Return valid UTF-8, replacing invalid byte sequences with U+FFFD.
public string sanitizeUtf8(const(char)[] input)
{
    try
    {
        validate(input);
        return input.idup;
    }
    catch (Exception) {}
    auto output = appender!string();
    size_t i;
    while (i < input.length)
    {
        const ubyte lead = cast(ubyte) input[i];
        if (lead < 0x80)
        {
            output.put(cast(char) lead);
            ++i;
            continue;
        }
        size_t need;
        if (lead >= 0xC2 && lead <= 0xDF) need = 2;
        else if (lead >= 0xE0 && lead <= 0xEF) need = 3;
        else if (lead >= 0xF0 && lead <= 0xF4) need = 4;
        else
        {
            output.put("\uFFFD");
            ++i;
            continue;
        }
        bool valid = i + need <= input.length;
        if (valid)
        {
            const ubyte second = cast(ubyte) input[i + 1];
            if (need == 3)
            {
                if (lead == 0xE0 && second < 0xA0) valid = false;
                else if (lead == 0xED && second > 0x9F) valid = false;
            }
            else if (need == 4)
            {
                if (lead == 0xF0 && second < 0x90) valid = false;
                else if (lead == 0xF4 && second > 0x8F) valid = false;
            }
            if (valid)
                foreach (k; 1 .. need)
                {
                    if ((cast(ubyte) input[i + k] & 0xC0) != 0x80)
                    {
                        valid = false;
                        break;
                    }
                }
        }
        if (valid)
        {
            output.put(input[i .. i + need]);
            i += need;
        }
        else
        {
            output.put("\uFFFD");
            ++i;
            while (i < input.length && (cast(ubyte) input[i] & 0xC0) == 0x80) ++i;
        }
    }
    return output.data;
}
