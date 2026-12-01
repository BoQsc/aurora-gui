module opencodelite.commandpalette;

import aurora : Rect, Size, Widget;
import aurora.icons : IconKind;
import aurora.layout : VBox;
import aurora.types : Insets;
import aurora.widgets.button : Button;
import aurora.widgets.listview : ListItem, ListView;
import aurora.widgets.popup : PopupOverlay, PopupPlacement, showPopup;
import aurora.widgets.texteditor : TextField;
import aurorahost.component : ComponentContext, ComponentFactory;
import std.json : JSONValue;
import std.string : indexOf, strip, toLower;

ComponentFactory commandPaletteFactory()
{
    return delegate(ComponentContext context, JSONValue props)
    {
        auto button = new Button("Commands");
        button.onClick = delegate()
        {
            auto panel = new VBox(8, Insets(10));
            panel.layoutHints().preferredWidth = 360;
            panel.layoutHints().preferredHeight = 320;

            auto search = panel.add(new TextField(""));
            search.setPlaceholder("Search commands");
            search.layoutHints().preferredHeight = 34;

            auto list = panel.add(new ListView());
            list.layoutHints().preferredHeight = 240;
            list.setActivateOnSingleClick(true);

            const labels = [
                "New chat",
                "Focus message composer",
                "Focus session search",
                "Import conversation...",
                "Export transcript",
                "Connection settings",
                "Set or change workspace",
                "Copy workspace path",
                "Open workspace folder",
                "Test connection",
                "Refresh models",
                "Copy transcript",
                "Toggle Thinking",
                "Toggle Tools",
                "Toggle Writes",
                "Toggle Plan",
                "Retry last prompt",
                "Stop response",
                "Clear search",
                "Clear empty chats",
                "Clear all conversations",
                "Help",
                "About Aurora OpenCode Lite"
            ];
            const actions = [
                "session-new",
                "focus-composer",
                "focus-search",
                "import",
                "export",
                "settings-open",
                "settings-open",
                "copy-workspace",
                "open-workspace",
                "test-connection",
                "refresh-models",
                "copy-transcript",
                "toggle-thinking",
                "toggle-tools",
                "toggle-writes",
                "toggle-plan",
                "retry",
                "stop",
                "clear-search",
                "clear-empty-chats",
                "clear-all-chats",
                "help",
                "about"
            ];

            PopupOverlay popup;
            void dismiss()
            {
                if (popup !is null)
                    popup.dismiss();
            }

            string[] visibleActions;
            void rebuild(string query)
            {
                const needle = query.strip.toLower;
                ListItem[] items;
                visibleActions.length = 0;
                foreach (index, label; labels)
                {
                    if (needle.length > 0 &&
                        label.toLower.indexOf(needle) < 0)
                        continue;
                    items ~= ListItem(label, IconKind.none, "");
                    visibleActions ~= actions[index];
                }
                list.setItems(items);
                list.setSelectedIndex(items.length > 0 ? 0 : -1, false, false);
            }

            search.onChanged = delegate() { rebuild(search.textUtf8()); };
            search.onSubmitted = delegate()
            {
                if (visibleActions.length > 0)
                {
                    context.dispatchAction(visibleActions[0]);
                    dismiss();
                }
            };
            list.onActivated = delegate(int index)
            {
                if (index < 0 || index >= cast(int) visibleActions.length)
                    return;
                context.dispatchAction(visibleActions[cast(size_t) index]);
                dismiss();
            };
            rebuild("");

            const origin = button.globalOrigin();
            popup = showPopup(button,
                Rect(origin.x, origin.y, button.bounds().width,
                    button.bounds().height),
                panel, PopupPlacement.below, Size(380, 340));
        };
        return button;
    };
}
