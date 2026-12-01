// Pure decisions behind the expanded-reasoning layout, kept out of the window
// module so they can be exercised without one: which chunks a rebuild may keep
// and which one it has to lay out again.
//
// A live reasoning burst only appends. Rebuilding the whole accumulated block
// for every streamed fragment made each frame cost O(reasoning) and froze the
// UI thread for seconds while the reply bubble still had no text (see
// logs/emergency-1796079425.log).
module auroraopencode.thinkinglayout;

/// Where the next expanded-reasoning layout can resume: the start of the newest
/// chunk, because it is the only chunk an appended fragment can still grow.
/// A width change invalidates every chunk, and replaced text can leave the
/// newest start past the end, so both rebuild from the beginning.
size_t thinkingResumeOffset(const(size_t)[] chunkStarts, size_t textLength,
    bool resized) pure nothrow @safe @nogc
{
    if (resized || chunkStarts.length == 0) return 0;
    const resume = chunkStarts[$ - 1];
    return resume <= textLength ? resume : 0;
}

/// How many leading chunks survive a rebuild that resumes at `from`: every
/// chunk starting before it. The chunks at or after it are laid out again, and
/// the caller drops them (with their measured heights) so nothing is duplicated.
size_t thinkingPrefixChunks(const size_t[] chunkStarts, size_t from)
    pure nothrow @safe @nogc
{
    size_t keep = chunkStarts.length;
    while (keep > 0 && chunkStarts[keep - 1] >= from) --keep;
    return keep;
}

version (unittest)
{
    /// Fixed-grid model of the per-line chunking used by the bubble. Chunk ends
    /// that are not grapheme boundaries are the only difference from the real
    /// layout, and they shift a boundary by a character or two without ever
    /// leaving a gap.
    private size_t[] gridStarts(string text, size_t from, size_t chunk)
    {
        size_t[] starts;
        size_t lineStart = from;
        for (size_t i = from; i <= text.length; ++i)
        {
            if (i < text.length && text[i] != '\n') continue;
            size_t offset;
            while (offset < i - lineStart)
            {
                starts ~= lineStart + offset;
                offset += chunk;
            }
            lineStart = i + 1;
        }
        return starts;
    }
}

unittest
{
    // A live burst resumes at its newest chunk, so one streamed fragment costs
    // one chunk instead of re-shaping the whole reasoning block.
    const size_t[] live = [0, 4096, 8192];
    assert(thinkingResumeOffset(live, 9_000, false) == 8_192,
        "a live burst re-shaped its whole reasoning block");
    // A resize re-shapes every chunk; replaced text rebuilds from the start.
    assert(thinkingResumeOffset(live, 9_000, true) == 0, "a resize resumed");
    const size_t[] replaced = [0, 5_000];
    assert(thinkingResumeOffset(replaced, 3_000, false) == 0,
        "replaced text resumed past its end");
    assert(thinkingResumeOffset(size_t[].init, 100, false) == 0,
        "an empty layout resumed");
}

unittest
{
    // Only chunks starting at or after the resume point are laid out again, and
    // those are exactly the heights the caller subtracts.
    const size_t[] starts = [0, 10, 25, 40];
    assert(thinkingPrefixChunks(starts, 0) == 0, "a full rebuild kept chunks");
    assert(thinkingPrefixChunks(starts, 25) == 2, "the rebuilt chunk was kept");
    assert(thinkingPrefixChunks(starts, size_t.max) == 4, "dropped kept chunks");
}

unittest
{
    // Property: streaming a long reasoning block re-lays out only the chunks a
    // fragment added, never the accumulated block, and the assembled chunk list
    // still matches a full build exactly (no gap, no duplicate).
    enum chunkChars = 4;
    enum fragmentChars = 8;
    size_t[] chunkStarts;
    string text;
    foreach (fragment; 0 .. 8)
    {
        text ~= "abcdefgh";
        const resume = thinkingResumeOffset(chunkStarts, text.length, false);
        const keep = thinkingPrefixChunks(chunkStarts, resume);
        auto rebuilt = gridStarts(text, resume, chunkChars);
        assert(rebuilt.length <= 1 + fragmentChars / chunkChars,
            "a fragment re-laid out more chunks than it added");
        auto assembled = chunkStarts[0 .. keep] ~ rebuilt;
        assert(assembled == gridStarts(text, 0, chunkChars),
            "a resumed build did not match a full build");
        chunkStarts = assembled;
    }
}
