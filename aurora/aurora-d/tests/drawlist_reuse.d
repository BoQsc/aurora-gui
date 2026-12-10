module tests.drawlist_reuse;

import aurora.canvas : Canvas;
import aurora.color : Color;
import aurora.image : RgbaImage;
import aurora.render.drawlist : DrawList;
import aurora.render.software : SoftwareRenderer;
import aurora.surface : Surface;
import aurora.types : DisplayScale, Rect, Size;
import std.stdio : writeln;

private void paintFrame(DrawList list, int frame, RgbaImage image, ubyte[] rgb)
{
    auto clip = Rect(0, 0, list.logicalViewport.width, list.logicalViewport.height);
    foreach (i; 0 .. 1 + frame % 16)
        list.addSolidRect(Rect(3 + i * 7, 4 + i * 3, 18, 12),
            Color.rgba(cast(ubyte)(frame * 13), cast(ubyte)(i * 17), 180, 190), clip);
    if (frame % 3 == 0)
        list.addRgbImage(Rect(12, 12, 22, 18), 2, 2, rgb, clip, false);
    if (frame % 2 == 0)
        list.addRgbaImage(Rect(45, 12, 22, 18), image, image.bounds(),
            Color.rgb(255, 255, 255), clip, false);
    auto canvas = Canvas(list, clip.width, clip.height);
    canvas.drawTextInRect(Rect(3, 62, 150, 25), "Aurora abc \u05D0\u05D1\u05D2"d,
        Color.rgb(240, 240, 240), 1);
    canvas.drawTextInRect(Rect(3, 88, 42, 25), "A long interface label"d,
        Color.rgb(240, 240, 240), 1);
}

void main()
{
    auto reused = new DrawList();
    // Public reset keeps borrowed geometry snapshots intact. Reuse is an
    // explicit lifetime boundary reserved for the owning frame builder.
    reused.reset(Size(100, 100), Color.rgb(0, 0, 0));
    reused.addSolidRect(Rect(2, 3, 20, 10), Color.rgb(255, 0, 0), Rect(0, 0, 100, 100));
    auto borrowed = reused.vertices;
    auto snapshot = borrowed.dup;
    reused.reset(Size(100, 100), Color.rgb(0, 0, 0));
    reused.addSolidRect(Rect(10, 20, 2, 3), Color.rgb(0, 255, 0), Rect(0, 0, 100, 100));
    assert(borrowed == snapshot, "reset changed a borrowed geometry snapshot");

    // Identical frames must reuse capacity after warming up.
    auto ownedVertices = reused.vertices.ptr;
    auto ownedIndices = reused.indices.ptr;
    foreach (_; 0 .. 100)
    {
        reused.resetForReuse(Size(100, 100), Size(100, 100), DisplayScale.init, Color.rgb(0, 0, 0));
        reused.addSolidRect(Rect(5, 6, 8, 9), Color.rgb(0, 0, 255), Rect(0, 0, 100, 100));
        assert(reused.vertices.ptr == ownedVertices && reused.indices.ptr == ownedIndices,
            "same-size frame discarded reusable geometry storage");
    }

    auto reference = new DrawList();
    auto image = new RgbaImage(2, 2, [255, 0, 0, 255, 0, 255, 0, 128,
        0, 0, 255, 255, 255, 255, 255, 0]);
    ubyte[] rgb = [255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255];
    // Grow/shrink/empty image streams, change geometry, clips, and DPI, and
    // compare actual rendered pixels against fresh frame storage each time.
    foreach (dpi; [96u, 120u, 144u])
    foreach (frame; 0 .. 24)
    {
        auto scale = DisplayScale.fromDpi(dpi);
        auto logical = Size(160 + (frame % 3) * 16, 120 + (frame % 2) * 16);
        auto physical = scale.logicalToPhysical(logical);
        auto background = Color.rgb(15, 17, 23);
        reference.reset(logical, physical, scale, background);
        reused.resetForReuse(logical, physical, scale, background);
        paintFrame(reference, frame, image, rgb);
        paintFrame(reused, frame, image, rgb);
        auto expected = new Surface(physical.width, physical.height);
        auto actual = new Surface(physical.width, physical.height);
        SoftwareRenderer.renderInto(reference, expected);
        SoftwareRenderer.renderInto(reused, actual);
        assert(actual.pixels() == expected.pixels(), "reused frame produced stale or different pixels");
    }
    writeln("draw-list reuse: borrowed snapshots preserved; 72 mixed frames pixel-identical at 100/125/150% DPI");
}
