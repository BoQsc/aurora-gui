module opencodelite.settings_modal;

import aurora : Canvas, Color, FileDialogMode, FileDialogOptions, FontRole,
    Point, Rect, Size, Theme, Widget, runFileDialogWindow;
import aurora.icons : IconKind;
import aurora.layout : HBox, Spacer, VBox;
import aurora.types : Insets, maxInt;
import aurora.widgets.button : Button;
import aurora.widgets.label : Label;
import aurora.widgets.popup : PopupOverlay, PopupPlacement, showPopup;
import aurora.widgets.scrollview : ScrollView;
import aurora.widgets.texteditor : TextField;
import aurorahost.component : ComponentContext, ComponentFactory;
import opencodelite.design : LitePalette;
import opencodelite.settings : LiteSettings, loadSettings, openAiBaseUrl,
    openAiModel, openCodeBaseUrl, openCodeModel, isOpenAiBaseUrl,
    isOpenCodeBaseUrl, saveSettings;
import std.json : JSONValue;
import std.path : baseName;
import std.string : split, splitLines, strip;
import std.utf : toUTF32;

private final class SecretField : TextField
{
    this(string text = "")
    {
        super(text);
    }

    protected override void onPaint(ref Canvas canvas)
    {
        super.onPaint(canvas);
        const value = textUtf8();
        if (value.length == 0)
            return;
        const palette = theme();
        canvas.fillRect(Rect(0, 0, bounds().width, bounds().height)
            .inset(2), palette.fieldBackground);
        auto characters = toUTF32(value);
        dchar[] masked;
        masked.length = characters.length;
        foreach (index; 0 .. characters.length)
            masked[index] = '•';
        canvas.drawText(Point(8, 6), masked, palette.text,
            palette.fontScale, FontRole.monospace, palette.monospaceFont);
        if (focused())
        {
            auto caret = caretRect();
            canvas.fillRect(Rect(caret.x, caret.y, 1, caret.height),
                palette.text);
        }
    }
}

ComponentFactory settingsButtonFactory()
{
    return delegate(ComponentContext context, JSONValue props)
    {
        auto palette = LitePalette.fromContext(context);
        auto button = new Button("Settings");
        button.setIcon(IconKind.settings);
        button.onClick = delegate()
        {
            auto settings = loadSettings();
            auto panel = new VBox(10, Insets(18));
            panel.layoutHints().preferredWidth = 440;
            panel.layoutHints().preferredHeight = 570;
            void section(string text)
            {
                auto heading = panel.add(new Label(text));
                heading.setScale(1);
                heading.setColor(palette.muted);
            }
            Label dirtyLabel;
            Button save;
            bool dirty;
            void markDirty()
            {
                if (dirty)
                    return;
                dirty = true;
                if (save !is null)
                {
                    save.setEnabled(true);
                    save.setAccent(true);
                }
                if (dirtyLabel !is null)
                    dirtyLabel.setText("Unsaved changes");
            }

            auto title = panel.add(new Label("Connection"));
            title.setScale(2);
            auto hint = panel.add(new Label(
                "Use any OpenAI-compatible chat endpoint. The key is stored locally."));
            hint.setScale(1);
            section("Provider");

            auto presets = panel.add(new HBox(6));
            presets.layoutHints().preferredHeight = 32;
            auto openCode = presets.add(new Button("OpenCode"));
            auto openAi = presets.add(new Button("OpenAI"));
            auto spacer = presets.add(new Spacer());
            spacer.layoutHints().flex = 1.0;

            auto baseLabel = panel.add(new Label("Base URL"));
            baseLabel.setScale(1);
            auto base = panel.add(new TextField(settings.baseUrl));
            base.layoutHints().preferredHeight = 34;

            auto modelLabel = panel.add(new Label("Model"));
            modelLabel.setScale(1);
            auto model = panel.add(new TextField(settings.model));
            model.layoutHints().preferredHeight = 34;
            openCode.onClick = delegate()
            {
                base.setText(openCodeBaseUrl);
                model.setText(openCodeModel);
                markDirty();
            };
            openAi.onClick = delegate()
            {
                base.setText(openAiBaseUrl);
                model.setText(openAiModel);
                markDirty();
            };

            section("Saved providers");
            auto profileRow = panel.add(new HBox(6));
            profileRow.layoutHints().preferredHeight = 34;
            auto profileName = profileRow.add(new TextField(""));
            profileName.setPlaceholder("Profile name");
            profileName.layoutHints().flex = 1.0;
            auto saveProfile = profileRow.add(new Button("Save current"));
            saveProfile.onClick = delegate()
            {
                const name = profileName.textUtf8().strip;
                const baseValue = base.textUtf8().strip;
                const modelValue = model.textUtf8().strip;
                if (name.length == 0 || baseValue.length == 0 ||
                    modelValue.length == 0)
                    return;
                string[] lines;
                lines ~= name ~ "|" ~ baseValue ~ "|" ~ modelValue;
                foreach (line; settings.providerProfiles.splitLines)
                {
                    const fields = line.split("|");
                    if (fields.length >= 3 && fields[0] != name)
                        lines ~= line;
                }
                string combined;
                foreach (index, line; lines)
                {
                    if (index > 0)
                        combined ~= "\n";
                    combined ~= line;
                }
                settings.providerProfiles = combined;
                profileName.setText("", false);
                markDirty();
            };
            if (settings.providerProfiles.length > 0)
            {
                auto savedRow = panel.add(new VBox(4));
                foreach (line; settings.providerProfiles.splitLines)
                {
                    const fields = line.split("|");
                    if (fields.length < 3)
                        continue;
                    auto pick = savedRow.add(new Button(fields[0]));
                    pick.onClick = delegate()
                    {
                        base.setText(fields[1]);
                        model.setText(fields[2]);
                        markDirty();
                    };
                }
            }

            section("Workspace & authentication");
            auto workspaceLabel = panel.add(new Label("Workspace"));
            workspaceLabel.setScale(1);
            auto workspaceRow = panel.add(new HBox(6));
            workspaceRow.layoutHints().preferredHeight = 34;
            auto workspace = workspaceRow.add(new TextField(settings.workspace));
            workspace.layoutHints().flex = 1.0;
            workspace.setPlaceholder("Folder for read/write tools");
            auto browse = workspaceRow.add(new Button("Browse"));
            browse.onClick = delegate()
            {
                FileDialogOptions options;
                options.selectFolders = true;
                options.title = "Choose workspace";
                options.initialPath = workspace.textUtf8();
                string path;
                if (runFileDialogWindow(context.window, options, path,
                        Theme.light()))
                {
                    workspace.setText(path, false);
                    markDirty();
                }
            };
            if (settings.recentWorkspaces.length > 0)
            {
                auto recentLabel = panel.add(new Label("Recent workspaces"));
                recentLabel.setScale(1);
                recentLabel.setColor(palette.muted);
                auto recentRow = panel.add(new HBox(6));
                recentRow.layoutHints().preferredHeight = 30;
                foreach (path; settings.recentWorkspaces.splitLines)
                {
                    const recentPath = path.strip;
                    if (recentPath.length == 0)
                        continue;
                    auto recent = recentRow.add(new Button(baseName(recentPath)));
                    recent.onClick = delegate()
                    {
                        workspace.setText(recentPath, false);
                        markDirty();
                    };
                }
            }

            auto keyLabel = panel.add(new Label("API key"));
            keyLabel.setScale(1);
            auto key = panel.add(new SecretField(""));
            key.setPlaceholder(settings.apiKey.length > 0
                ? "Key set — leave blank to keep it"
                : "Paste your API key");
            key.layoutHints().preferredHeight = 34;

            auto keyState = panel.add(new Label(settings.apiKey.length > 0
                ? "Key set" : "No key"));
            keyState.setScale(1);
            dirtyLabel = panel.add(new Label("No unsaved changes"));
            dirtyLabel.setScale(1);

            auto actions = panel.add(new HBox(8));
            actions.layoutHints().preferredHeight = 36;
            actions.add(new Spacer()).layoutHints().flex = 1.0;
            auto clear = actions.add(new Button("Clear key"));
            auto close = actions.add(new Button("Close"));
            save = actions.add(new Button("Save"));
            save.setAccent(false);
            save.setEnabled(false);
            base.onChanged = delegate() { markDirty(); };
            model.onChanged = delegate() { markDirty(); };
            workspace.onChanged = delegate() { markDirty(); };
            key.onChanged = delegate() { markDirty(); };

            PopupOverlay popup;
            void dismiss()
            {
                if (popup !is null)
                    popup.dismiss();
            }
            openCode.onClick = delegate()
            {
                base.setText(openCodeBaseUrl);
                model.setText(settings.openCodeModelName.length > 0
                    ? settings.openCodeModelName : openCodeModel);
                keyState.setText(settings.openCodeKey.length > 0
                    ? "OpenCode key is set" : "OpenCode key is not set");
            };
            openAi.onClick = delegate()
            {
                base.setText(openAiBaseUrl);
                model.setText(settings.openAiModelName.length > 0
                    ? settings.openAiModelName : openAiModel);
                keyState.setText(settings.openAiKey.length > 0
                    ? "OpenAI key is set" : "OpenAI key is not set");
            };
            clear.onClick = delegate()
            {
                settings.apiKey = "";
                settings.openCodeKey = "";
                settings.openAiKey = "";
                try
                {
                    saveSettings(settings);
                    key.setText("");
                    keyState.setText("No key");
                    context.dispatchAction("settings-changed");
                }
                catch (Exception error)
                    keyState.setText("Could not save: " ~ error.msg);
            };
            close.onClick = delegate() { dismiss(); };
            save.onClick = delegate()
            {
                const nextBase = base.textUtf8().strip;
                const nextModel = model.textUtf8().strip;
                const nextWorkspace = workspace.textUtf8().strip;
                const nextKey = key.textUtf8().strip;
                if (!(nextBase.length >= 7 &&
                        nextBase[0 .. 7] == "http://") &&
                    !(nextBase.length >= 8 &&
                        nextBase[0 .. 8] == "https://"))
                {
                    keyState.setText("Base URL must start with http:// or https://");
                    return;
                }
                if (nextModel.length == 0)
                {
                    keyState.setText("Model is required");
                    return;
                }
                settings.baseUrl = nextBase;
                settings.model = nextModel;
                settings.workspace = nextWorkspace;
                if (nextWorkspace.length > 0)
                {
                    string[] recents;
                    recents ~= nextWorkspace;
                    foreach (path; settings.recentWorkspaces.splitLines)
                    {
                        const recentPath = path.strip;
                        if (recentPath.length > 0 &&
                            recentPath != nextWorkspace &&
                            recents.length < 5)
                            recents ~= recentPath;
                    }
                    string recentValue;
                    foreach (index, path; recents)
                    {
                        if (index > 0)
                            recentValue ~= "\n";
                        recentValue ~= path;
                    }
                    settings.recentWorkspaces = recentValue;
                }
                if (isOpenCodeBaseUrl(nextBase))
                    settings.openCodeModelName = settings.model;
                else if (isOpenAiBaseUrl(nextBase))
                    settings.openAiModelName = settings.model;
                if (nextKey.length > 0)
                {
                    settings.apiKey = nextKey;
                    if (isOpenCodeBaseUrl(nextBase))
                        settings.openCodeKey = nextKey;
                    else if (isOpenAiBaseUrl(nextBase))
                        settings.openAiKey = nextKey;
                }
                try
                {
                    saveSettings(settings);
                    dirty = false;
                    save.setEnabled(false);
                    save.setAccent(false);
                    dirtyLabel.setText("Saved");
                    keyState.setText("Saved");
                    context.dispatchAction("settings-changed");
                    dismiss();
                }
                catch (Exception error)
                    keyState.setText("Could not save: " ~ error.msg);
            };

            auto scroll = new ScrollView();
            scroll.setContent(panel);
            scroll.layoutHints().preferredWidth = 440;
            scroll.layoutHints().preferredHeight = 610;
            const anchor = Rect(button.globalOrigin().x, button.globalOrigin().y,
                maxInt(1, button.bounds().width), maxInt(1, button.bounds().height));
            popup = showPopup(button, anchor, scroll,
                PopupPlacement.below, Size(460, 680));
            if (popup !is null)
                scroll.setScrollY(0);
        };
        return button;
    };
}
