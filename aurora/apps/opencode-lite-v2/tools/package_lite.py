"""Package just the built embedded app, UI modules and notices."""
from pathlib import Path
import sys

APP = Path(__file__).resolve().parents[1]
BUILD = APP / "build"
sys.path.insert(0, str(APP.parents[1] / "aurora-host/tools"))
from package_host import package_native_app


def package():
    return package_native_app(
        BUILD / "Aurora-OpenCode-Lite-windows-x64.zip",
        BUILD / "aurora-opencode-lite-v2-standalone.exe",
        [BUILD / (name + ".dll") for name in ("conversation", "sessions", "commands", "settings")],
        name="Aurora OpenCode Lite", version="2.0.0",
        readme="""# Aurora OpenCode Lite

Extract this folder and open `Aurora OpenCode Lite.exe` on Windows x64.
Keep the four module DLLs beside it. The scene and controller are embedded.

Choose Settings to configure your provider, model and key. Use Details to
test the connection. Enter sends and Shift+Enter adds a line. During a reply,
Enter queues one follow-up. Stop returns the queued text to the composer.

The app stores settings, including API keys, and history in
`%APPDATA%/AuroraOpenCodeLiteV2` by default. Choose a separate folder with
`--state-dir` to isolate a project. Keep that folder private. Workspace tools
are optional. Review any proposed write or command before approving it.
""")


if __name__ == "__main__":
    print(package())
