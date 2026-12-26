module text_render_profile;

// Compare output on the same host, with the same installed fonts and renderer
// settings. Hash visible geometry and coverage, never font object identities,
// addresses or struct padding. The first run also reports allocation churn.
import aurora.font : FontFace, FontRole;
import aurora.text.atlas : FontSystem;
import aurora.text.layout : TextLayoutOptions;
import core.memory : GC;
import std.stdio : writeln;
import std.array : replicate;

private struct Fingerprint
{
    ulong value = 14695981039346656037UL;
    void include(T)(T field)
    {
        static if (is(T == FontFace))
            include(field.path);
        else static if (is(T == struct))
            foreach (part; field.tupleof) include(part);
        else static if (is(T : U[], U))
        {
            include(field.length);
            foreach (part; field) include(part);
        }
        else
            foreach (b; (cast(const(ubyte)*) &field)[0 .. T.sizeof])
                value = (value ^ b) * 1099511628211UL;
    }
}

int main()
{
    auto initial = GC.allocatedInCurrentThread;
    auto fonts = new FontSystem();
    auto detached = FontSystem.sharedInstance();
    writeln("font_system_bytes=", GC.allocatedInCurrentThread - initial);
    assert(detached.uiCollection.length == fonts.uiCollection.length);
    auto text = ["office fi ffi AVATAR"d, "X\n\noffice fi ffi AVATAR"d,
        "abc אבג 123 مرحبا"d, "한국어 日本語 αβγ 👩‍💻"d, "A\u0301 a\tb\tc\r\n"d,
        "A short line with punctuation, italic type and spaces. "d.replicate(5)];
    ulong expected;
    foreach (pass; 0 .. 2)
    {
        Fingerprint check;
        size_t layouts;
        foreach (role; [FontRole.ui, FontRole.monospace])
        foreach (size; [13, 17])
        foreach (width; [0, 100, 440])
        foreach (sample; text)
        foreach (feature; 0 .. 3)
        {
            TextLayoutOptions options;
            options.role = role;
            options.pixelSize = size;
            options.maxWidth = width;
            options.wrap = feature != 0;
            options.enableKerning = feature != 2;
            options.enableLigatures = feature != 2;
            options.tabSpaces = feature + 2;
            auto layout = fonts.textEngine.layout(sample, options);
            check.include(layout.glyphs);
            check.include(layout.lines);
            check.include(layout.runs);
            check.include(layout.visualClusters);
            check.include(layout.carets);
            ++layouts;
        }
        if (!pass) expected = check.value;
        assert(check.value == expected, "Layout changed after cache reuse");
        writeln("layouts=", layouts, " geometry=", check.value);
    }
    Fingerprint raster;
    auto before = GC.allocatedInCurrentThread;
    foreach (face; [fonts.uiFace, fonts.monospaceFace])
    foreach (size; [12, 14, 17])
    foreach (ch; '!' .. '~' + 1)
    {
        auto bitmap = face.rasterizeGlyph(face.glyphIndex(cast(dchar) ch), size, 4, 0.25, true);
        raster.include(bitmap);
    }
    writeln("bitmaps=564 coverage=", raster.value,
        " raster_bytes=", GC.allocatedInCurrentThread - before);
    return 0;
}
