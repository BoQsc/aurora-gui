module aurorahost.scene_actions;

import aurorahost.scene : NodeRegistry;
import std.exception : enforce;
import std.json : JSONType, JSONValue;
import std.format : format;

/// Local, synchronous scene interactions. No evaluation, I/O, dispatch loops
/// or access to the developer panel and its source buffer.
struct SceneAction
{
    string command;
    string node;
    string text;
    string from;
    bool value;

    void run(NodeRegistry registry) const
    {
        auto target = registry.widget(node);
        if (target is null)
            return;
        switch (command)
        {
            case "setText":
                registry.setText(node, from.length ? registry.text(from) : text, false);
                break;
            case "setVisible": registry.setVisible(node, value); break;
            case "toggleVisible": registry.setVisible(node, !target.visible()); break;
            case "setEnabled": registry.setEnabled(node, value); break;
            case "focus": target.requestFocus(); break;
            default: assert(0);
        }
    }
}

alias SceneActions = immutable(SceneAction)[][string];

private bool hasText(string type)
{
    return type == "label" || type == "button" || type == "textField" || type == "textArea";
}

SceneActions parseActions(JSONValue value, string[string] types)
{
    enforce(value.type == JSONType.object, "scene.actions must be an object");
    SceneActions actions;
    foreach (name, steps; value.object)
    {
        enforce(name.length && steps.type == JSONType.array && steps.array.length,
            "scene.actions must map names to nonempty arrays");
        SceneAction[] parsed;
        foreach (index, step; steps.array)
        {
            const where = format("scene.actions.%s[%s]", name, index);
            enforce(step.type == JSONType.object, where ~ " must be an object");
            string field(string key)
            {
                auto item = key in step.object;
                enforce(item !is null && item.type == JSONType.string,
                    where ~ "." ~ key ~ " must be a string");
                return item.str;
            }
            SceneAction action;
            action.command = field("command");
            action.node = field("node");
            enforce((action.node in types) !is null, where ~ " unknown target " ~ action.node);
            string option;
            switch (action.command)
            {
                case "setText":
                    enforce(hasText(types[action.node]), where ~ " needs a text target");
                    if ("from" in step.object)
                    {
                        option = "from";
                        action.from = field(option);
                        enforce(hasText(types.get(action.from, "")),
                            where ~ " needs a text source");
                    }
                    else
                    {
                        option = "text";
                        action.text = field(option);
                    }
                    break;
                case "setVisible":
                case "setEnabled":
                    option = action.command == "setVisible" ? "visible" : "enabled";
                    auto flag = option in step.object;
                    enforce(flag !is null && (flag.type == JSONType.true_ ||
                        flag.type == JSONType.false_), where ~ "." ~ option ~ " must be boolean");
                    action.value = flag.boolean;
                    break;
                case "focus":
                case "toggleVisible":
                    break;
                default: throw new Exception(where ~ " unknown command " ~ action.command);
            }
            foreach (key, ignored; step.object)
                enforce(key == "command" || key == "node" || (option.length && key == option),
                    where ~ " unknown field " ~ key);
            parsed ~= action;
        }
        actions[name] = parsed.idup;
    }
    return actions;
}
