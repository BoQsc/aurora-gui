module aurorahost.components;

import aurorahost.component : ComponentContext, ComponentRegistry;
import aurorahost.design_kit : createBadge, createCard, createDivider, createStat;
import aurorahost.inspector_ui : createInspector;
import aurorahost.notepad_ui : createNotepad;
import aurorahost.ui_module : ModuleWidget;
import std.exception : enforce;
import std.json : JSONType, JSONValue;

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
    registry.register("host.inspector",
        delegate(ComponentContext context, JSONValue props)
        {
            return createInspector(context, props);
        });
    registry.register("host.module",
        delegate(ComponentContext context, JSONValue props)
        {
            string path;
            if (props.type == JSONType.object)
                if (auto found = "path" in props.object)
                    if ((*found).type == JSONType.string)
                        path = (*found).str;
            enforce(path.length > 0, "host.module requires props.path");
            return new ModuleWidget(path, context.assetBase, context.color,
                context.dispatchAction, "", context.window);
        });
}
