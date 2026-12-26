module presentation_contracts;

import aurora;
import auroraopencode.transcriptpresenter;
import core.time : MonoTime;
import std.algorithm : sort;
import std.stdio : writeln;

private final class Counters { int created, measured; }
private final class Row : Widget
{
    Counters counters;
    int ordinal;
    this(Counters counters, int ordinal)
    { this.counters = counters; this.ordinal = ordinal; ++counters.created; }
    protected override Size onMeasure(Size available)
    { ++counters.measured; return Size(available.width, 40 + ordinal % 5 * 10); }
}
private final class Factory
{
    Counters counters;
    int ordinal;
    this(Counters counters, int ordinal) { this.counters = counters; this.ordinal = ordinal; }
    Widget create() { return new Row(counters, ordinal); }
}

int main()
{
    auto cache = new StableRowCache!(int, int)();
    int revision = 1;
    foreach (i, id; ["a", "b", "c", "d"])
    {
        cache.begin(id);
        assert(!cache.find("shared", revision));
        cache.remember("shared", revision, cast(int) i + 1);
        cache.end();
    }
    cache.begin("a");
    assert(cache.find("shared", revision) == 1);
    cache.end();
    cache.begin("e");
    cache.end();
    cache.begin("a");
    assert(cache.find("shared", revision) == 1, "recently visited chat was evicted");
    cache.end();
    cache.begin("b");
    assert(!cache.find("shared", revision), "cache retained more than four chats");
    cache.end();

    WindowOptions options;
    options.width = 800;
    options.height = 600;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options);
    auto presenter = new TranscriptPresenter(6);
    auto view = new ScrollView(presenter);
    window.setRoot(view);
    auto counters = new Counters();
    foreach (i; 0 .. 10_000)
    {
        auto factory = new Factory(counters, i);
        presenter.add(new DeferredTranscriptRow(&factory.create));
    }
    auto driver = new UiTestDriver(window);
    foreach (_; 0 .. 3) assert(driver.paint());
    assert(counters.created < 100 && counters.measured < 200,
        "First frame materialized rows outside its viewport");
    auto retained = presenter.children().dup;
    Widget focused;
    foreach (row; retained)
        if (auto materialized = (cast(DeferredTranscriptRow) row).materialized())
        {
            focused = materialized;
            focused.setFocusable(true);
            focused.requestFocus();
            break;
        }
    assert(focused !is null && focused.focused());
    const createdBeforeProjection = counters.created;
    presenter.beginProjection();
    presenter.clearChildren();
    // Exercise the Widget-typed insertion path used by live transcript rows.
    Widget basePresenter = presenter;
    foreach (row; retained) basePresenter.add(row);
    presenter.endProjection();
    assert(presenter.children() == retained && focused.focused(),
        "Unchanged projection detached retained rows and lost focus");
    assert(driver.paint() && counters.created == createdBeforeProjection);
    writeln("PASS unchanged transcript projection preserves row identity, focus and materialized widgets");
    foreach (offset; [150_000, 300_000, 450_000, 0])
    {
        view.setScrollY(offset);
        foreach (_; 0 .. 3) assert(driver.paint());
        int materialized;
        foreach (row; presenter.children())
            if ((cast(DeferredTranscriptRow) row).materialized() !is null) ++materialized;
        assert(materialized < 100, "Scrolled history retained offscreen text widgets");
    }
    assert(counters.created < 500, "Scrolling constructed the full 10,000-row history");
    long[] samples;
    foreach (_; 0 .. 100)
    {
        const started = MonoTime.currTime;
        assert(driver.paint());
        samples ~= (MonoTime.currTime - started).total!"usecs";
    }
    samples.sort();
    writeln("PASS 10,000-row viewport construction, variable-height scrolling, eviction; created=",
        counters.created, " cached_paint_median_us=", samples[50], " p95_us=", samples[95]);
    view.setScrollY(view.maxScroll());
    foreach (_; 0 .. 3) assert(driver.paint());
    assert((cast(DeferredTranscriptRow) presenter.children()[$ - 1]).materialized() !is null,
        "Final transcript row was not materialized at the bottom");
    // Switching conversations projects another thread's rows and later reuses
    // the retained rows from the first thread. A row hidden only for
    // virtualization must not return invisible and collapse to zero height.
    {
        auto switching = new TranscriptPresenter(6);
        auto switchView = new ScrollView(switching);
        auto switchWindow = new GuiWindow(options);
        switchWindow.setRoot(switchView);
        auto switchDriver = new UiTestDriver(switchWindow);
        auto firstCounters = new Counters();
        auto firstFactories = new Factory[60];
        Widget[] firstRows;
        foreach (i; 0 .. 60)
        {
            firstFactories[i] = new Factory(firstCounters, i);
            auto row = new DeferredTranscriptRow(&firstFactories[i].create);
            firstRows ~= row;
            switching.add(row);
        }
        foreach (_; 0 .. 3) assert(switchDriver.paint());
        switchView.setScrollY(switchView.maxScroll());
        foreach (_; 0 .. 3) assert(switchDriver.paint());
        assert(!firstRows[0].visible(), "Top row was not virtual-hidden at the bottom");
        auto otherCounters = new Counters();
        auto otherFactories = new Factory[40];
        switching.beginProjection();
        switching.clearChildren();
        Widget baseSwitching = switching;
        foreach (i; 0 .. 40)
        {
            otherFactories[i] = new Factory(otherCounters, i);
            baseSwitching.add(new DeferredTranscriptRow(&otherFactories[i].create));
        }
        switching.endProjection();
        foreach (_; 0 .. 3) assert(switchDriver.paint());
        // Return to the first conversation by reusing its retained rows.
        switching.beginProjection();
        switching.clearChildren();
        foreach (row; firstRows) baseSwitching.add(row);
        switching.endProjection();
        switchView.setScrollY(0);
        foreach (_; 0 .. 3) assert(switchDriver.paint());
        assert(firstRows[0].visible() && firstRows[0].bounds().height > 0,
            "A retained row reused after a conversation switch stayed hidden and collapsed");
        switchWindow.close();
    }
    window.close();
    return 0;
}
