module benchmark_interface_text;

import aurora.canvas : Canvas;
import aurora.color : Color;
import aurora.render.drawlist : DrawList;
import aurora.render.scene : RenderScene;
import aurora.render.software : SoftwareRenderer;
import aurora.surface : Surface;
import aurora.types : DisplayScale, Rect, Size;
import core.memory : GC;
import core.time : MonoTime;
import std.file : mkdirRecurse;
import std.json : JSONValue;
import std.path : buildPath;
import std.stdio : writeln;

void resetFrame(DrawList list)
{
    version (ReuseBuffers)
        list.resetForReuse(Size(640, 200), Size(640, 200), DisplayScale.init, Color.rgb(15, 17, 23));
    else
        list.reset(Size(640, 200), Color.rgb(15, 17, 23));
}

void main(string[] args)
{
    auto list = new DrawList();
    const text = "Aurora host interface label"d;
    foreach (iteration; 0 .. 500)
    {
        resetFrame(list);
        auto canvas = Canvas(list, 640, 200);
        canvas.drawTextInRect(Rect(12, 12, 500, 28), text, Color.rgb(232, 236, 244), 1);
    }
    foreach (sample; 0 .. 5)
    {
        const allocated = GC.allocatedInCurrentThread();
        const started = MonoTime.currTime;
        enum iterations = 10000;
        foreach (iteration; 0 .. iterations)
        {
            resetFrame(list);
            auto canvas = Canvas(list, 640, 200);
            canvas.drawTextInRect(Rect(12, 12, 500, 28), text, Color.rgb(232, 236, 244), 1);
        }
        JSONValue[string] result;
        result["sample"] = JSONValue(sample);
        result["iterations"] = JSONValue(iterations);
        result["micros"] = JSONValue((MonoTime.currTime - started).total!"usecs");
        result["allocatedBytes"] = JSONValue(cast(long)(GC.allocatedInCurrentThread() - allocated));
        writeln(JSONValue(result).toString());
    }
    if (args.length > 1)
    {
        mkdirRecurse(args[1]);
        foreach (dpi; [96u, 120u])
        {
            auto scale = DisplayScale.fromDpi(dpi);
            auto logical = Size(640, 200);
            auto physical = scale.logicalToPhysical(logical);
            list.reset(logical, physical, scale, Color.rgb(15, 17, 23));
            auto canvas = Canvas(list, 640, 200);
            canvas.drawTextInRect(Rect(12, 12, 500, 28), text, Color.rgb(232, 236, 244), 1);
            canvas.drawTextInRect(Rect(12, 50, 80, 28), text, Color.rgb(232, 236, 244), 1);
            canvas.drawTextInRect(Rect(12, 90, 50, 28), ""d, Color.rgb(232, 236, 244), 1);
            canvas.drawTextInRect(Rect(12, 130, 300, 28), "abc \u05D0\u05D1\u05D2"d, Color.rgb(232, 236, 244), 1);
            auto scene = new RenderScene();
            scene.reset(list, 1, physical);
            auto surface = new Surface(physical.width, physical.height);
            SoftwareRenderer.renderSceneInto(scene, surface);
            import std.conv : to;
            surface.savePpm(buildPath(args[1], "text-" ~ to!string(dpi) ~ ".ppm"));
        }
    }
}
