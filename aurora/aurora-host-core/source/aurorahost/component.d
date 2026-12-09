module aurorahost.component;

import aurora : Color, GuiWindow, RgbaImage, Theme, Widget;
import std.json : JSONValue;

/**
 * Services exposed to an application component.
 *
 * Components receive only the window, asset root, and action channel. They do
 * not reach into the scene parser or registry, so an application-specific
 * control can be added without teaching the scene engine a new node type.
 *
 * The active theme and design token/metric lookups are provided so a custom
 * component can follow the same semantic palette as the rest of the scene
 * instead of hard-coding colors and spacing.
 */
struct ComponentContext
{
    GuiWindow window;
    string assetBase;
    void delegate(string action) dispatchAction;
    RgbaImage icon;
    Theme theme;
    /** Resolve a `$token` or theme role to a color; throws when unknown. */
    Color delegate(string value) color;
    /** Resolve a named design metric; -1 when the metric is absent. */
    int delegate(string value) metric;
}

alias ComponentFactory = Widget delegate(ComponentContext context,
    JSONValue props);

/** Named component factories shared by all scene instances in a host. */
final class ComponentRegistry
{
    private ComponentFactory[string] _factories;

    void register(string name, ComponentFactory factory)
    {
        if (name.length == 0)
            throw new Exception("component name must not be empty");
        if (factory is null)
            throw new Exception("component factory must not be null");
        if (name in _factories)
            throw new Exception("duplicate component: " ~ name);
        _factories[name] = factory;
    }

    bool has(string name) const
    {
        return (name in _factories) !is null;
    }

    Widget create(string name, ComponentContext context, JSONValue props)
    {
        auto factory = name in _factories;
        if (factory is null)
            throw new Exception("unknown component: " ~ name);
        auto widget = (*factory)(context, props);
        if (widget is null)
            throw new Exception("component returned no widget: " ~ name);
        return widget;
    }
}
