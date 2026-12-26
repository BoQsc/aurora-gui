module aurorahost.protocol;

/**
 * Generated from protocol/aurora-host.api.json.
 * Do not edit manually; run tools/generate_reference.py.
 */

enum HostVersion = "2.2.0";
enum ProtocolVersion = 11;
enum SchemaVersion = 2;

immutable string[] Capabilities = [
    "window",
    "scene",
    "canvas",
    "image",
    "surface",
    "label",
    "button",
    "row",
    "column",
    "spacer",
    "headless-render",
    "control-stdin",
    "text-editor",
    "text-field",
    "text-selection",
    "editor-view",
    "editor-styles",
    "editor-font-zoom",
    "editor-events",
    "assets",
    "pointer-events",
    "key-events",
    "frame-events",
    "shared-surface",
    "surface-diagnostics",
    "surface-dpi",
    "surface-input-reserve",
    "surface-stale-policy",
    "menu",
    "dynamic-menu",
    "tabs",
    "separator",
    "popup-menu",
    "context-menu",
    "ui-test-driver",
    "tooltips",
    "scene-icon",
    "live-icon-control",
    "design-tokens",
    "style-presets",
    "host-components",
    "ui-modules",
    "scene-actions",
    "portable-scene",
];

immutable string[] NodeTypes = [
    "column",
    "row",
    "label",
    "button",
    "menu",
    "tabs",
    "separator",
    "titleBar",
    "component",
    "textArea",
    "textField",
    "canvas",
    "image",
    "surface",
    "spacer",
];

enum MaxSceneDepth = 16;
enum MaxSceneNodes = 256;
enum MaxCanvasCommands = 4096;
enum MaxSurfacePixels = 4000000;
enum MaxInputEvents = 4096;

enum SurfaceMagic = "AURSFACE";
enum SurfaceVersion = 2;
enum SurfaceHeaderSize = 80;
enum SurfaceInputEventSize = 24;
enum SurfaceInputReserve = 8;
enum SurfaceBufferCount = 2;
