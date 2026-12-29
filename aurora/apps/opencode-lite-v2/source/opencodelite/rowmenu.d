module opencodelite.rowmenu;

import aurorahost.ui_module_abi;
import aurorahost.module_ui : ListCursor, fitText, moduleCString, text;

enum deleteKey = 15, renameKey = 53; // Aurora event.Key, checked by compact_contracts.

/// The rail and transcript have separate DLLs but share the same small
/// in-window context menu. All pointer bounds come from the painted page.
mixin template RowMenu(int menuHit, int preferred)
{
    private struct MenuEntry
    {
        string label, action, copy;
        string key() const { return action.length ? action : label; }
    }

    private __gshared MenuEntry[] menu;
    private __gshared bool menuOpen, menuKeys;
    private __gshared int menuX, menuY, menuPage;
    private __gshared ListCursor menuCursor;

    private void showMenu(int x, int y)
    {
        menuX = x;
        menuY = y;
        menuCursor = ListCursor.init;
        menuKeys = false;
        menuOpen = menu.length != 0;
    }

    private void drawMenu(CanvasApi* canvas, int width, int height)
    {
        import std.algorithm.comparison : clamp;
        if (!menuOpen) return;
        hits = null;
        enum step = 26;
        const count = cast(int)menu.length;
        menuPage = clamp((height - 8) / step, 1, count);
        menuCursor.reveal(count, menuPage);
        const h = menuPage * step + 8;
        const w = min(width, preferred);
        const x = clamp(menuX, 0, width - w);
        const y = clamp(menuY, 0, max(0, height - h));
        canvas.roundedRect(canvas.context, x, y, w, h, 9,
            color("$panelRaised", 0xff151b25), color("$border", 0xff3a3a45), 1);
        foreach (i; 0 .. menuPage)
        {
            const index = i + menuCursor.first;
            const entry = menu[index];
            const top = y + 4 + i * step;
            if (menuKeys ? index == menuCursor.current : hover.kind == menuHit && hover.data == entry.key)
                canvas.fillRect(canvas.context, x + 4, top, w - 8, step,
                    color("$buttonHover", 0xff303345));
            text(canvas, x + 10, top, w - 20, step, fitText(canvas, entry.label, w - 20, 13),
                color("$text", 0xffe8ecf4), 13, ModuleAlignment.left);
            addHit(menuHit, x + 4, top, w - 8, step, entry.key);
        }
        if (count > menuPage)
        {
            const thumb = max(10, (h - 8) * menuPage / count);
            const top = y + 4 + (h - 8 - thumb) * menuCursor.first / (count - menuPage);
            canvas.fillRect(canvas.context, x + w - 4, top, 2, thumb, color("$muted", 0xff999999));
        }
    }

    private void chooseMenuEntry(MenuEntry entry)
    {
        menuOpen = false;
        menu = null;
        if (entry.action.length) menuAction(entry.action);
        else if (entry.copy.length && host !is null && host.copyText !is null)
            host.copyText(cast(void*) host.context, moduleCString(entry.copy));
    }

    private int menuInput(int kind, int x, int y, int button, int wheel, int key)
    {
        const count = cast(int)menu.length;
        if (kind == ModuleInputKind.keyDown || kind == ModuleInputKind.wheel)
        {
            if (kind == ModuleInputKind.wheel)
            {
                menuCursor.current = wheel > 0 ? menuCursor.first - 1 : menuCursor.first + menuPage;
                menuCursor.reveal(count, menuPage);
                menuKeys = false;
            }
            else if (key == ModuleKey.escape) menuOpen = false;
            else if (key == ModuleKey.enter && menuKeys) chooseMenuEntry(menu[menuCursor.current]);
            else
            {
                if (!menuKeys && key == ModuleKey.down) menuCursor.current = -1;
                if (!menuKeys && key == ModuleKey.up) menuCursor.current = count;
                if (menuCursor.navigate(key, count, menuPage)) menuKeys = true;
            }
        }
        if (kind == ModuleInputKind.pointerDown)
        {
            menuOpen = false;
            if (button == 1)
                foreach (ref hit; hits)
                    if (hit.kind == menuHit && hit.contains(x, y))
                        foreach (entry; menu)
                            if (entry.key == hit.data)
                            {
                                chooseMenuEntry(entry);
                                return 1;
                            }
        }
        return 1;
    }
}
