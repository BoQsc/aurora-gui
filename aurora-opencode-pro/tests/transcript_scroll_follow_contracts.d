module transcript_scroll_follow_contracts;

import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core : OpenCodeToolCall, opencodeTheme,
    setOpencodeStateDirectoryForTesting;
import std.array : appender;
import std.conv : to;
import std.datetime : Clock;
import std.file : mkdirRecurse, read, tempDir, write;
import std.path : buildPath;
import std.stdio : writeln;
import std.string : split;

private Widget find(Widget root, string id)
{
    if (root.id() == id) return root;
    foreach (child; root.children())
        if (auto found = find(child, id)) return found;
    return null;
}

/// On-screen position of a transcript row: its column-relative bounds shifted
/// by the viewport offset. A measurement correction that only re-anchors the
/// view leaves this unchanged.
private int screenY(OpenCodeRoot root, ScrollView view, int row)
{
    return root.bubbleBoundsForTesting(row).y - view.scrollY();
}

/// A saved software-rendered frame, so the fixture can prove the reader sees a
/// stable picture and not only stable widget state.
private struct Frame
{
    int width;
    int height;
    size_t pixels;
    ubyte[] bytes;
}

private Frame loadFrame(string path)
{
    auto bytes = cast(ubyte[]) read(path);
    size_t headerEnd;
    int newlines;
    foreach (i; 0 .. bytes.length)
        if (bytes[i] == '\n' && ++newlines == 3)
        {
            headerEnd = i + 1;
            break;
        }
    assert(headerEnd > 0, "not a PPM screenshot: " ~ path);
    const tokens = (cast(string) bytes[0 .. headerEnd]).split();
    assert(tokens.length == 4 && tokens[0] == "P6", "unsupported PPM: " ~ path);
    return Frame(to!int(tokens[1]), to!int(tokens[2]), headerEnd, bytes);
}

/// Pixel equality of one region between two frames, so a scrollbar or text
/// shift inside the viewport is caught even when widget state looks right.
private bool sameRegion(Frame first, Frame second, Rect region, out string why)
{
    why = "";
    if (first.width != second.width || first.height != second.height)
    {
        why = "frame size changed";
        return false;
    }
    const left = maxInt(0, region.x);
    const top = maxInt(0, region.y);
    const right = minInt(first.width, region.right());
    const bottom = minInt(first.height, region.bottom());
    if (right - left < 8 || bottom - top < 8)
    {
        why = "region too small to compare: " ~ to!string(region);
        return false;
    }
    foreach (y; top .. bottom)
    {
        const start = first.pixels +
            (cast(size_t) y * first.width + cast(size_t) left) * 3;
        const length = cast(size_t) (right - left) * 3;
        if (first.bytes[start .. start + length] !=
            second.bytes[start .. start + length])
        {
            why = "pixels differ in row " ~ to!string(y) ~ " of " ~
                to!string(region);
            return false;
        }
    }
    return true;
}

int main()
{
    const state = buildPath(tempDir(), "aurora-transcript-scroll-" ~
        to!string(Clock.currTime.stdTime));
    mkdirRecurse(state);
    write(buildPath(state, "settings.json"),
        `{"baseUrl":"http://127.0.0.1:1/v1","apiKey":"fixture","model":"fixture","toolsEnabled":false}`);
    setOpencodeStateDirectoryForTesting(state);
    WindowOptions options;
    options.width = 1000;
    options.height = 700;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window);
    root.setExperimentalChatRedesignForTesting(true);
    window.setRoot(root);
    root.isolateClipboardForTesting(true);
    root.pauseToolContinuationForTesting();
    auto driver = new UiTestDriver(window);
    foreach (_; 0 .. 20) { root.tickTree(0.02); driver.paint(); }

    auto view = cast(ScrollView) find(root, "oc-scroll");
    assert(view !is null, "the transcript scroll view is missing");
    auto bar = view.verticalScrollbar();

    // A virtualized transcript (more rows than the materialization threshold)
    // whose row heights differ sharply from the deferred 64 px estimate, so
    // scrolling up keeps discovering rows that were never measured.
    root.newChatForTesting();
    string[] roles, bodies;
    auto longBody = appender!string();
    foreach (i; 0 .. 14)
        longBody.put("Wrapped filler line " ~ to!string(i) ~
            " that pads the transcript so it overflows the viewport.\n");
    foreach (i; 0 .. 45)
    {
        roles ~= "user";
        bodies ~= "Question " ~ to!string(i);
        roles ~= "assistant";
        bodies ~= (i % 3 == 0) ? longBody.data : "Short reply " ~ to!string(i);
    }
    root.addConversationForTesting(roles, bodies);
    root.tickTree(0.02);
    assert(driver.paint(), "the transcript fixture did not paint");
    const rows = root.messageColumnVisualCountForTesting();
    assert(rows >= 80, "the fixture must exercise the virtualized transcript path, got " ~
        to!string(rows) ~ " rows");

    // Start pinned to the newest message.
    root.scrollToForTesting(int.max);
    root.tickTree(0.02);
    assert(driver.paint(), "the transcript bottom did not paint");
    assert(view.maxScroll() > 0, "the fixture transcript is not scrollable");
    assert(root.followForTesting() && view.scrollY() == view.maxScroll(),
        "a scrolled-to-bottom transcript is not pinned to its newest content");
    const newest = rows - 1;
    assert(root.bubbleBoundsForTesting(newest).bottom() <=
        view.scrollY() + view.bounds().height,
        "the newest message is clipped at the bottom");
    // The viewport rectangle in window pixels, captured from the real frame.
    const windowSize = window.logicalClientSize();
    window.saveScreenshot("build/scroll-bottom.ppm");
    auto bottomFrame = loadFrame("build/scroll-bottom.ppm");
    const scaleX = cast(double) bottomFrame.width / windowSize.width;
    const scaleY = cast(double) bottomFrame.height / windowSize.height;
    const origin = view.globalOrigin();
    const viewportRegion = Rect(
        cast(int) (origin.x * scaleX), cast(int) (origin.y * scaleY),
        cast(int) (view.bounds().width * scaleX),
        cast(int) (view.bounds().height * scaleY));
    assert(viewportRegion.width >= view.bounds().width / 2,
        "the transcript viewport is not inside the captured frame");

    // The reader scrolls up. The layout that follows measures rows above the
    // viewport for the first time; it must settle their corrections in that one
    // layout instead of leaving the scrollbar to move again on later frames.
    root.scrollTranscriptUpForTesting(300);
    assert(!root.followForTesting(), "scrolling up did not hand auto-follow over");
    const readerOffset = view.scrollY();
    int visibleRow = -1;
    foreach (i; 0 .. rows)
    {
        const rect = root.bubbleBoundsForTesting(i);
        if (rect.height <= 0) continue;
        if (rect.y < view.scrollY() || rect.y >= view.scrollY() + view.bounds().height)
            continue;
        visibleRow = cast(int) i;
        break;
    }
    assert(visibleRow >= 0, "the scrolled-up transcript has no visible row to anchor");
    const visibleScreenY = screenY(root, view, visibleRow);

    root.tickTree(0.02);
    assert(driver.paint(), "the scrolled-up transcript did not paint");
    window.saveScreenshot("build/scroll-up-settled.ppm");
    const settledOffset = view.scrollY();
    const settledThumb = bar.thumbRect();
    assert(root.followPillShownForTesting(),
        "scrolling up did not offer the jump-to-latest pill");
    assert(screenY(root, view, visibleRow) == visibleScreenY,
        "measuring the rows above the viewport moved the visible text");
    assert(settledOffset <= readerOffset && settledOffset >= readerOffset - 64,
        "the height correction scrolled the reader from " ~
        to!string(readerOffset) ~ " to " ~ to!string(settledOffset));

    foreach (_; 0 .. 4)
    {
        root.tickTree(0.02);
        assert(driver.paint(), "a settled scrolled-up frame did not paint");
        assert(view.scrollY() == settledOffset,
            "the scrollbar kept moving after the reader stopped scrolling: " ~
            to!string(settledOffset) ~ " -> " ~ to!string(view.scrollY()));
        assert(bar.thumbRect() == settledThumb,
            "the scrollbar thumb kept moving after the reader stopped scrolling");
        assert(root.followPillShownForTesting(),
            "the jump-to-latest pill disappeared while the reader was scrolled up");
    }
    window.saveScreenshot("build/scroll-up-later.ppm");
    string regionWhy;
    // Guard the pixel comparison itself: scrolling up must visibly change the
    // frame, otherwise the equality checks below could pass without seeing the
    // transcript at all.
    assert(!sameRegion(bottomFrame, loadFrame("build/scroll-up-settled.ppm"),
        viewportRegion, regionWhy),
        "the fixture's scroll-up frame is identical to the bottom frame");
    assert(sameRegion(loadFrame("build/scroll-up-settled.ppm"),
        loadFrame("build/scroll-up-later.ppm"), viewportRegion, regionWhy),
        "the transcript or scrollbar kept moving after the reader stopped " ~
        "scrolling: " ~ regionWhy);
    writeln("Scrolling up settles the scrollbar in the frame that measures it");

    // Jump to latest: one frame must land on the newest content and stay there.
    root.clickFollowPillForTesting();
    assert(root.followForTesting(), "jump to latest did not re-engage auto-follow");
    assert(driver.paint(), "the jump-to-latest frame did not paint");
    window.saveScreenshot("build/scroll-jumped.ppm");
    assert(view.scrollY() == view.maxScroll(),
        "jump to latest stopped " ~
        to!string(view.maxScroll() - view.scrollY()) ~
        " px short of the newest content");
    assert(root.bubbleBoundsForTesting(newest).bottom() <=
        view.scrollY() + view.bounds().height,
        "jump to latest left the newest message clipped");
    foreach (_; 0 .. 4)
    {
        root.tickTree(0.02);
        assert(driver.paint(), "a pinned frame after jump to latest did not paint");
        assert(root.followForTesting(), "jump to latest lost auto-follow again");
        assert(view.scrollY() == view.maxScroll(),
            "the viewport drifted away from the newest content after jump to latest");
        assert(!root.followPillShownForTesting(),
            "the jump-to-latest pill came back while the view was pinned");
    }
    assert(sameRegion(bottomFrame, loadFrame("build/scroll-jumped.ppm"),
        viewportRegion, regionWhy),
        "jump to latest did not restore the newest content view: " ~ regionWhy);
    writeln("Jump to latest lands on the newest content in one frame");

    // An active answer must not make a scrolled-up reader drift. Record a
    // visible row, keep streaming into the reply, and prove the row stays at
    // the same screen position while auto-follow remains released.
    root.startTurnClockForTesting();
    root.beginStreamForTesting();
    auto streamBody = appender!string();
    foreach (i; 0 .. 12)
        streamBody.put("Streamed answer line " ~ to!string(i) ~
            " with enough text to wrap across the chat column.\n\n");
    root.streamContentForTesting(streamBody.data);
    root.tickTree(0.02);
    assert(driver.paint(), "the live stream fixture did not paint");
    // Drive the real wheel path through the window and scrollbar, not the
    // test-only setter: seven notches move the reader about 294 px up.
    const wheelPoint = view.localToGlobal(Point(
        view.bounds().width / 2, view.bounds().height / 2));
    foreach (_; 0 .. 7) driver.wheel(wheelPoint, 3);
    root.tickTree(0.02);
    assert(driver.paint(), "the active scrolled-up frame did not paint");
    assert(!root.followForTesting(),
        "scrolling up did not hand auto-follow over during the active turn");
    int stableRow = -1;
    foreach (i; 0 .. root.messageColumnVisualCountForTesting())
    {
        const rect = root.bubbleBoundsForTesting(i);
        if (rect.height <= 0) continue;
        if (rect.y < view.scrollY() ||
            rect.y >= view.scrollY() + view.bounds().height) continue;
        stableRow = cast(int) i;
        break;
    }
    assert(stableRow >= 0, "the active scrolled-up view has no visible row");
    const stableScreenY = screenY(root, view, stableRow);
    const stableOffset = view.scrollY();
    foreach (i; 0 .. 6)
    {
        root.streamContentForTesting("More streamed text " ~ to!string(i) ~
            " arriving below the reader.\n\n");
        root.tickTree(0.02);
        assert(driver.paint(), "a live frame while scrolled up did not paint");
        assert(!root.followForTesting(),
            "streaming re-engaged auto-follow after the reader scrolled up");
        assert(root.followPillShownForTesting(),
            "the jump-to-latest pill disappeared while the reader stayed up");
        assert(screenY(root, view, stableRow) == stableScreenY,
            "streaming moved the reader's visible row from " ~
            to!string(stableScreenY) ~ " to " ~
            to!string(screenY(root, view, stableRow)));
    }
    root.finishStreamForTesting();
    root.tickTree(0.02);
    assert(driver.paint(), "the settled scrolled-up frame did not paint");
    assert(!root.followForTesting(),
        "settling the turn re-engaged auto-follow after a scroll-up");
    assert(screenY(root, view, stableRow) == stableScreenY,
        "settling the turn moved the reader's visible row");
    assert(view.scrollY() == stableOffset,
        "settling the turn moved the reader's offset from " ~
        to!string(stableOffset) ~ " to " ~ to!string(view.scrollY()));
    writeln("An active answer streams without moving a scrolled-up reader");

    // Classic transcript default: a height change above the reader (a tool row
    // expanding) must not slide the row they are reading. The virtualized
    // presenter only corrects its own measured window; this covers the classic
    // transcript path.
    root.setExperimentalChatRedesignForTesting(false);
    root.newChatForTesting();
    auto toolOutput = appender!string();
    foreach (i; 0 .. 30)
        toolOutput.put("Expanded tool output line " ~ to!string(i) ~ "\n");
    root.appendToolMessageForTesting("read", toolOutput.data,
        `{"filePath":"anchor.txt"}`, 0, 0, "", 0);
    string[] classicRoles, classicBodies;
    foreach (i; 0 .. 30)
    {
        classicRoles ~= "user";
        classicBodies ~= "Classic question " ~ to!string(i);
        classicRoles ~= "assistant";
        classicBodies ~= "Classic answer " ~ to!string(i) ~
            " with enough text to wrap across the transcript column.";
    }
    root.addConversationForTesting(classicRoles, classicBodies);
    // Show the tool row inside its action group; the group starts collapsed.
    root.expandToolGroupsForTesting();
    root.tickTree(0.02);
    assert(driver.paint(), "the classic transcript fixture did not paint");
    root.scrollToForTesting(900);
    root.tickTree(0.02);
    assert(driver.paint(), "the classic scrolled transcript did not paint");
    assert(view.scrollY() > 0, "the classic transcript is not scrollable");
    int classicRow = -1;
    foreach (i; 0 .. root.messageColumnVisualCountForTesting())
    {
        const rect = root.bubbleBoundsForTesting(i);
        if (rect.height <= 0) continue;
        if (rect.y < view.scrollY() ||
            rect.y >= view.scrollY() + view.bounds().height) continue;
        classicRow = cast(int) i;
        break;
    }
    assert(classicRow >= 0, "the classic scrolled view has no visible row");
    const classicScreenY = screenY(root, view, classicRow);
    assert(root.firstToolBubbleCollapsedForTesting(),
        "the classic tool row should start collapsed");
    root.toggleFirstToolBubbleForTesting();
    root.tickTree(0.02);
    assert(driver.paint(), "the expanded classic tool frame did not paint");
    assert(screenY(root, view, classicRow) == classicScreenY,
        "expanding a tool above the reader moved their visible row from " ~
        to!string(classicScreenY) ~ " to " ~
        to!string(screenY(root, view, classicRow)));
    writeln("A height change above a scrolled-up reader keeps their row fixed");

    // Switching between two long conversations must not hide the first prompt:
    // a virtualized row parked off-screen at the bottom is retained in the row
    // cache, and returning to the chat must restore its visibility and height.
    root.setExperimentalChatRedesignForTesting(true);
    root.newChatForTesting();
    const firstChat = root.currentSessionForTesting();
    string[] switchRoles, switchBodies;
    foreach (i; 0 .. 70)
    {
        switchRoles ~= "user";
        switchBodies ~= "First prompt " ~ to!string(i);
        switchRoles ~= "assistant";
        switchBodies ~= "Reply " ~ to!string(i) ~
            " with enough text to wrap across the transcript column.";
    }
    root.addConversationForTesting(switchRoles, switchBodies);
    root.newChatForTesting();
    const secondChat = root.currentSessionForTesting();
    root.addConversationForTesting(switchRoles, switchBodies);
    root.tickTree(0.02);
    assert(driver.paint(), "the second long chat did not paint");
    root.selectSessionForTesting(firstChat);
    root.tickTree(0.02);
    assert(driver.paint(), "switching to the first long chat did not paint");
    root.scrollToForTesting(int.max);
    root.tickTree(0.02);
    assert(driver.paint(), "the bottom of the first long chat did not paint");
    assert(root.hiddenHistoryCountForTesting() == 0,
        "the first long chat hid messages older than a page");
    assert(root.messageColumnVisualCountForTesting() >= 120,
        "the switch fixture did not render its full long history");
    root.selectSessionForTesting(secondChat);
    root.tickTree(0.02);
    assert(driver.paint(), "switching back to the second long chat did not paint");
    root.selectSessionForTesting(firstChat);
    root.tickTree(0.02);
    assert(driver.paint(), "returning to the first long chat did not paint");
    root.scrollToForTesting(0);
    root.tickTree(0.02);
    assert(driver.paint(), "the top of the returned long chat did not paint");
    assert(root.bubbleVisibleForTesting(0) && root.bubbleHeightForTesting(0) > 0,
        "the first prompt stayed hidden after switching conversations");
    writeln("Switching conversations keeps the first prompt visible");

    // An expanded live tool row must stay expanded and auto-follow must stay
    // pinned after a mid-turn rebuild restores its collapse state. Restoring
    // state programmatically must not hold the viewport or disengage follow.
    root.setExperimentalChatRedesignForTesting(false);
    root.newChatForTesting();
    string[] liveRoles, liveBodies;
    foreach (i; 0 .. 40)
    {
        liveRoles ~= "user";
        liveBodies ~= "Live question " ~ to!string(i);
        liveRoles ~= "assistant";
        liveBodies ~= "Live answer " ~ to!string(i) ~
            " with enough text to wrap across the transcript column.";
    }
    root.addConversationForTesting(liveRoles, liveBodies);
    root.tickTree(0.02);
    assert(driver.paint(), "the live tool scroll fixture did not paint");
    root.startTurnClockForTesting();
    root.beginStreamForTesting();
    root.tickTree(0.02);
    OpenCodeToolCall liveCall = OpenCodeToolCall("live-scroll", "read",
        `{"filePath":"live.txt"}`);
    root.injectToolProgressForTesting([liveCall]);
    root.tickTree(0.02);
    assert(driver.paint(), "the live tool row fixture did not paint");
    auto liveRow = root.liveToolRowForTesting("live-scroll");
    assert(liveRow !is null && liveRow.bounds().height > 0 &&
        liveRow.visible(), "the live tool row is missing");
    root.scrollToForTesting(int.max);
    root.tickTree(0.02);
    assert(driver.paint(), "the live tool scroll fixture did not re-pin");
    const liveHeaderPoint = liveRow.localToGlobal(Point(
        liveRow.bounds().width / 2, 8));
    driver.click(liveHeaderPoint);
    root.tickTree(0.02);
    assert(driver.paint(), "expanding the live tool row did not paint");
    assert(!root.liveSearchCollapsedForTesting("live-scroll"),
        "the live tool row did not expand");
    root.scrollToForTesting(int.max);
    root.tickTree(0.02);
    assert(driver.paint(), "the expanded live tool row did not re-pin");
    assert(root.followForTesting(), "the expanded live fixture is not following");
    root.rebuildForTesting();
    root.streamContentForTesting("Streamed reply grows after the rebuild.\n\n");
    root.tickTree(0.02);
    assert(driver.paint(), "the live rebuild frame did not paint");
    assert(!root.liveSearchCollapsedForTesting("live-scroll"),
        "the rebuild collapsed the expanded live tool row");
    assert(root.followForTesting(),
        "a mid-turn rebuild with an expanded live tool row lost auto-follow");
    assert(view.scrollY() == view.maxScroll(),
        "a mid-turn rebuild with an expanded live tool row stopped at " ~
        to!string(view.scrollY()) ~ " instead of the bottom " ~
        to!string(view.maxScroll()));
    root.finishStreamForTesting();
    root.tickTree(0.02);
    assert(driver.paint(), "the settled live tool fixture did not paint");
    writeln("Expanded live tool rows stay pinned through mid-turn rebuilds");

    root.shutdownClient();
    return 0;
}
