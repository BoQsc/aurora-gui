module aurorahost.components;

import aurorahost.component : ComponentContext, ComponentRegistry;
import aurorahost.design_kit : createBadge, createCard, createDivider, createStat;
import aurorahost.notepad_ui : createNotepad;
import std.json : JSONValue;

/** Application components bundled with the host. */
void registerBuiltinComponents(ComponentRegistry registry)
{
    registry.register("notepad.win10",
        delegate(ComponentContext context, JSONValue props)
        {
            return createNotepad(context, props);
        });
    registry.register("host.card",
        delegate(ComponentContext context, JSONValue props)
        {
            return createCard(context, props);
        });
    registry.register("host.badge",
        delegate(ComponentContext context, JSONValue props)
        {
            return createBadge(context, props);
        });
    registry.register("host.stat",
        delegate(ComponentContext context, JSONValue props)
        {
            return createStat(context, props);
        });
    registry.register("host.divider",
        delegate(ComponentContext context, JSONValue props)
        {
            return createDivider(context, props);
        });
}
