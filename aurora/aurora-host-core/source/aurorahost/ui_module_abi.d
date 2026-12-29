module aurorahost.ui_module_abi;

/**
 * Stable C ABI for an in-process Aurora UI module.
 *
 * The host owns the window, input, fonts, and renderer. A module draws through
 * callbacks and keeps no host objects. The module can be replaced while the
 * window stays open; the host exports/imports a small JSON state string so the
 * new generation resumes the same logical state.
 *
 * This module intentionally has no imports so a module DLL can compile against
 * it without linking host code.
 */

enum ModuleAbiVersion = 3;

/// Values accepted by both CanvasApi text callbacks. Hosts predating
/// the bold role display it using the regular UI font.
enum ModuleFontRole : int { ui = 0, monospace = 1, bold = 2 }

enum ModuleInputKind
{
    pointerMove = 1,
    pointerDown = 2,
    pointerUp = 3,
    wheel = 4,
    keyDown = 5,
    keyUp = 6,
}

/** Stable subset of Aurora key codes for module input. */
enum ModuleKey
{
    unknown = 0,
    backspace = 1,
    tab = 2,
    enter = 3,
    escape = 4,
    space = 5,
    pageUp = 6,
    pageDown = 7,
    end = 8,
    home = 9,
    left = 10,
    up = 11,
    right = 12,
    down = 13,
}

enum ModuleModifier : uint
{
    none = 0,
    shift = 1u << 0,
    control = 1u << 1,
    alt = 1u << 2,
}

enum ModuleAlignment
{
    left = 0,
    center = 1,
    right = 2,
}

struct HostApi
{
    void* context;
    extern(C) void function(void* context, const(char)* message) log;
    extern(C) int function(void* context, const(char)* text) copyText;
    extern(C) uint function(void* context, const(char)* token) color;
    extern(C) void function(void* context, const(char)* action) dispatch;
    extern(C) int function(void* context, const(char)* modulePath, int width,
        int height, const(char)* state) popupOpen;
    extern(C) void function(void* context) popupClose;
    extern(C) int function(void* context, const(char)* target) openPath;
    extern(C) int function(void* context, const(char)* initial, char* output,
        int capacity) chooseFolder;
    extern(C) void function(void* context, int cursor) setCursor;
}

struct CanvasApi
{
    void* context;
    extern(C) void function(void* context, int x, int y, int width, int height,
        uint argb) fillRect;
    extern(C) void function(void* context, int x, int y, int width, int height,
        int radius, uint fillArgb, uint borderArgb, int borderWidth)
        roundedRect;
    extern(C) void function(void* context, int x, int y, int width, int height,
        const(char)* utf8, uint argb, int pixelSize, int alignment,
        int wrap, int fontRole) text;
    extern(C) void function(void* context, const(char)* utf8, int pixelSize,
        int maxWidth, int wrap, int fontRole, int* outWidth,
        int* outHeight) measureText;
}

alias ModuleVersion = extern(C) int function();
alias ModuleInit = extern(C) int function(const(HostApi)* host);
alias ModuleShutdown = extern(C) void function();
alias ModulePaint = extern(C) void function(const(CanvasApi)* canvas,
    int width, int height);
alias ModuleTick = extern(C) int function(double deltaSeconds);
alias ModuleInput = extern(C) int function(int kind, int x, int y, int button,
    int wheel, int width, int height, int key, uint modifiers);
alias ModuleState = extern(C) const(char)* function();
alias ModuleRestore = extern(C) void function(const(char)* state);
