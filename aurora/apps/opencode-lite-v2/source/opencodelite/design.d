module opencodelite.design;

import aurora : Color;
import aurorahost.component : ComponentContext;
import opencodelite.markdown : MdPalette;

/**
 * The Lite design tokens.
 *
 * The scene's `design.colors` block is authoritative; these fallbacks keep the
 * standalone/legacy default scene usable when a token is absent. Custom
 * components receive the same palette through `ComponentContext.color`.
 */
struct LitePalette
{
    Color canvas;
    Color menubar;
    Color panel;
    Color panelRaised;
    Color rail;
    Color text;
    Color muted;
    Color faint;
    Color accent;
    Color danger;
    Color success;
    Color userBubble;
    Color codeText;
    Color codeBg;
    Color codePanel;
    Color link;
    Color quote;
    Color rule;
    Color tableBorder;
    Color tableHeaderBg;
    Color white;
    Color softText;
    Color boldText;
    Color planBg;
    Color planText;
    Color planAccent;
    Color widgetAccent;
    Color widgetBg;
    Color widgetBorder;
    Color widgetText;
    Color widgetMuted;

    static LitePalette fromContext(ComponentContext context)
    {
        LitePalette palette;
        palette.canvas = token(context, "$canvas", 0x0f1117);
        palette.menubar = token(context, "$menubar", 0x0b0d12);
        palette.panel = token(context, "$panel", 0x12151d);
        palette.panelRaised = token(context, "$panelRaised", 0x151b25);
        palette.rail = token(context, "$rail", 0x10141c);
        palette.text = token(context, "$text", 0xe8ecf4);
        palette.muted = token(context, "$muted", 0x8b94a7);
        palette.faint = token(context, "$faint", 0x5f6878);
        palette.accent = token(context, "$accent", 0x4f8cff);
        palette.danger = token(context, "$danger", 0xe87e7e);
        palette.success = token(context, "$success", 0x69d2a8);
        palette.userBubble = token(context, "$userBubble", 0x171d27);
        palette.codeText = token(context, "$codeText", 0x9fe8c8);
        palette.codeBg = token(context, "$codeBg", 0x1e2a24);
        palette.codePanel = token(context, "$codePanel", 0x1a1a20);
        palette.link = token(context, "$link", 0x8b7cf6);
        palette.quote = token(context, "$quote", 0x9a9aa5);
        palette.rule = token(context, "$rule", 0x33333d);
        palette.tableBorder = token(context, "$tableBorder", 0x3a3a45);
        palette.tableHeaderBg = token(context, "$tableHeaderBg", 0x23232b);
        palette.white = token(context, "$white", 0xffffff);
        palette.softText = token(context, "$softText", 0xb8b8c4);
        palette.boldText = token(context, "$boldText", 0xf4f4f8);
        palette.planBg = token(context, "$planBg", 0x141922);
        palette.planText = token(context, "$planText", 0x92a8c4);
        palette.planAccent = token(context, "$planAccent", 0xba9ce8);
        palette.widgetAccent = token(context, "$widgetAccent", 0x69d2a8);
        palette.widgetBg = token(context, "$widgetBg", 0x151f29);
        palette.widgetBorder = token(context, "$widgetBorder", 0x2b3a48);
        palette.widgetText = token(context, "$widgetText", 0xe6edf5);
        palette.widgetMuted = token(context, "$widgetMuted", 0x7d8ea3);
        return palette;
    }

    MdPalette markdown() const
    {
        MdPalette palette;
        palette.text = text;
        palette.heading = white;
        palette.bold = boldText;
        palette.italic = softText;
        palette.codeText = codeText;
        palette.codeBg = codeBg;
        palette.panelBg = codePanel;
        palette.link = link;
        palette.quote = quote;
        palette.rule = rule;
        palette.tableBorder = tableBorder;
        palette.tableHeaderBg = tableHeaderBg;
        return palette;
    }
}

private Color token(ComponentContext context, string name, uint fallback)
{
    if (context.color !is null)
    {
        try
            return context.color(name);
        catch (Exception)
        {
        }
    }
    return Color.fromHex(fallback);
}
