module aurora_ui_module_demo;

import aurorahost.ui_module_abi;

// No private runtime, workers or registered callbacks in this sample.
export extern(C) int aurora_module_retire() { return 1; }

__gshared int clickCount;
__gshared char[128] stateBuffer;
__gshared char[128] labelBuffer;

version (ModuleV2)
{
    private enum uint panelFill = 0xff2f8f5f;
    private enum uint panelBorder = 0xff6fd6a0;
    private enum string caption = "UI module v2";
}
else
{
    private enum uint panelFill = 0xff8f2f2f;
    private enum uint panelBorder = 0xffe08a8a;
    private enum string caption = "UI module v1";
}

private int putText(char[] buffer, int at, string text)
{
    foreach (character; text)
        buffer[at++] = character;
    return at;
}

private int putInt(char[] buffer, int at, int value)
{
    if (value < 0)
    {
        buffer[at++] = '-';
        value = -value;
    }
    char[12] digits;
    int count;
    do
    {
        digits[count++] = cast(char) ('0' + value % 10);
        value /= 10;
    }
    while (value > 0);
    while (count > 0)
        buffer[at++] = digits[--count];
    return at;
}

private const(char)* currentLabel()
{
    int at = putText(labelBuffer[], 0, "Clicks: ");
    at = putInt(labelBuffer[], at, clickCount);
    labelBuffer[at] = 0;
    return labelBuffer.ptr;
}

private int parseCount(const(char)* state)
{
    if (state is null)
        return 0;
    size_t index;
    while (state[index] != 0)
    {
        if (state[index] == ':')
        {
            ++index;
            int value;
            bool digits;
            while (state[index] >= '0' && state[index] <= '9')
            {
                value = value * 10 + (state[index] - '0');
                digits = true;
                ++index;
            }
            return digits ? value : 0;
        }
        ++index;
    }
    return 0;
}

export extern(C) int aurora_ui_module_version()
{
    return ModuleAbiVersion;
}

export extern(C) int aurora_ui_module_init(const(HostApi)* host)
{
    clickCount = 0;
    return 0;
}

export extern(C) void aurora_ui_module_shutdown()
{
}

export extern(C) const(char)* aurora_ui_module_state()
{
    int at = putText(stateBuffer[], 0, "{\"count\":");
    at = putInt(stateBuffer[], at, clickCount);
    stateBuffer[at++] = '}';
    stateBuffer[at] = 0;
    return stateBuffer.ptr;
}

export extern(C) void aurora_ui_module_restore(const(char)* state)
{
    clickCount = parseCount(state);
}

export extern(C) void aurora_ui_module_paint(const(CanvasApi)* canvas,
    int width, int height)
{
    if (canvas is null || canvas.roundedRect is null || canvas.text is null)
        return;
    auto context = cast(void*) canvas.context;
    canvas.roundedRect(context, 0, 0, width, height, 10,
        panelFill, panelBorder, 2);
    canvas.text(context, 14, 12, width - 28, 26, caption.ptr,
        0xffe8ecf4, 18, cast(int) ModuleAlignment.left, 0, 0);
    canvas.text(context, 14, 44, width - 28, 22, currentLabel(),
        0xffb8c8d8, 14, cast(int) ModuleAlignment.left, 0, 0);
    const buttonX = 14;
    const buttonY = height - 54;
    const buttonWidth = 140;
    const buttonHeight = 38;
    canvas.roundedRect(context, buttonX, buttonY, buttonWidth,
        buttonHeight, 7, 0xff4f8cff, 0xff6ca0ff, 1);
    canvas.text(context, buttonX, buttonY, buttonWidth, buttonHeight,
        "Click me", 0xffffffff, 15, cast(int) ModuleAlignment.center, 0, 0);
}

export extern(C) int aurora_ui_module_input(int kind, int x, int y,
    int button, int wheel, int width, int height, int key, uint modifiers)
{
    // Host MouseButton.left is 1; 0 is accepted for a simple ABI caller.
    if (kind != ModuleInputKind.pointerDown || (button != 1 && button != 0))
        return 0;
    const buttonX = 14;
    const buttonY = height - 54;
    const buttonWidth = 140;
    const buttonHeight = 38;
    if (x < buttonX || y < buttonY || x >= buttonX + buttonWidth ||
            y >= buttonY + buttonHeight)
        return 0;
    ++clickCount;
    return 1;
}
