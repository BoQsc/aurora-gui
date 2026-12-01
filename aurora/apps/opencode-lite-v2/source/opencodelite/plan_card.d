module opencodelite.plan_card;

import aurora : Point, Rect, Size, Widget;
import aurora.canvas : Canvas;
import aurora.color : Color;
import aurora.layout : VBox;
import aurora.types : Insets;
import aurora.widgets.button : Button;
import aurora.widgets.label : Label;
import aurora.widgets.popup : PopupOverlay, PopupPlacement, showPopup;
import aurorahost.component : ComponentContext, ComponentFactory;
import std.json : JSONValue;

final class PlanPanel : VBox
{
    this()
    {
        super(6, Insets(10));
    }

    protected override void onPaint(ref Canvas canvas)
    {
        canvas.fillRoundedRect(
            Rect(0, 0, bounds().width, bounds().height), 9,
            Color.rgba(20, 25, 34, 255));
        super.onPaint(canvas);
    }
}

final class PlanCardHost : Widget
{
    private ComponentContext _context;
    private bool _shown;

    private int _designWidth;

    this(ComponentContext context, int designWidth = 0)
    {
        _context = context;
        _designWidth = designWidth;
    }

    override void onTick(double)
    {
        if (_shown || bounds().width <= 0 || bounds().height <= 0)
            return;
        _shown = true;
        auto panel = new PlanPanel();
        panel.layoutHints().preferredWidth = 320;
        panel.layoutHints().preferredHeight = 258;
        auto title = panel.add(new Label("PLAN · Review workspace"));
        title.setScale(1);
        auto line1 = panel.add(new Label(
            "Inspect workspace; plan the next changes."));
        line1.setScale(1);
        auto line2 = panel.add(new Label("In progress · 1/4 steps"));
        line2.setScale(1);
        auto step1 = panel.add(new Label("[x] Capture workspace state"));
        step1.setScale(1);
        step1.setColor(Color.rgba(146, 168, 196, 255));
        auto step2 = panel.add(new Label("[x] Apply planned changes"));
        step2.setScale(1);
        step2.setColor(Color.rgba(146, 168, 196, 255));
        auto step3 = panel.add(new Label("[ ] Verify visible result"));
        step3.setScale(1);
        step3.setColor(Color.rgba(186, 156, 232, 255));
        PopupOverlay popup;
        auto open = panel.add(new Button("Open details"));
        open.onClick = delegate()
        {
            _context.dispatchAction("plan-open");
            if (popup !is null) popup.dismiss();
        };
        auto start = panel.add(new Button("Start"));
        start.onClick = delegate()
        {
            _context.dispatchAction("plan-start");
            if (popup !is null) popup.dismiss();
        };
        popup = showPopup(this, Rect(0, 0, 1, 1), panel,
            PopupPlacement.below, Size(340, 300));

    }
}

ComponentFactory planCardFactory()
{
    return delegate(ComponentContext context, JSONValue props)
    {
        int designWidth;
        if (auto value = "designWidth" in props.object)
            designWidth = cast(int) value.integer;
        return new PlanCardHost(context, designWidth);
    };
}
