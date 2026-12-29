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
        readme=(APP / "QUICKSTART.md").read_text(encoding="utf-8"))


if __name__ == "__main__":
    print(package())
