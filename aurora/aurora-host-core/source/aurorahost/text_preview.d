module aurorahost.text_preview;

/// Limit plain text by Unicode code points without splitting UTF-8.
/// For a pixel budget use fitText in aurorahost.module_ui.
string previewText(string text, size_t limit, string suffix = "…")
{
    import std.utf : stride;
    size_t i;
    for (size_t n; n < limit && i < text.length; ++n)
        i += stride(text, i);
    return i == text.length ? text : text[0 .. i] ~ suffix;
}

/// Clip a byte budget without emitting partial Unicode scalars.
string utf8Prefix(string text, size_t bytes)
{
    if (bytes >= text.length) return text;
    while (bytes && (text[bytes] & 0xC0) == 0x80) --bytes;
    return text[0 .. bytes];
}

string utf8Suffix(string text, size_t bytes)
{
    if (bytes >= text.length) return text;
    auto first = text.length - bytes;
    while (first < text.length && (text[first] & 0xC0) == 0x80) ++first;
    return text[first .. $];
}
