#!/usr/bin/env python3
"""Launch Lite with the live controller plugin and all UI-module sidecars."""
from __future__ import annotations

import argparse
import pathlib
import subprocess
import sys

APP = pathlib.Path(__file__).resolve().parents[1]
HOST = APP / "build" / "aurora-opencode-lite-v2-host.exe"
PLUGIN = APP / "build" / "opencode-lite-v2-controller.dll"
SCENE = APP / "assets" / "lite.scene.json"
MODULES = ["conversation.dll", "sessions.dll", "commands.dll", "settings.dll"]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scene", default=str(SCENE))
    parser.add_argument("--state-dir", default="")
    parser.add_argument("--control-port", default="8792")
    parser.add_argument("args", nargs=argparse.REMAINDER)
    options = parser.parse_args()
    for path in [HOST, PLUGIN, *[APP / "build" / name for name in MODULES]]:
        if not path.is_file():
            print(f"missing live artifact: {path}", file=sys.stderr)
            return 1
    command = [
        str(HOST), "--scene", options.scene,
        "--plugin", str(PLUGIN),
        "--instance-group", "lite-live",
        "--control-port", options.control_port,
        "--allow-termination",
    ]
    if options.state_dir:
        command += ["--state-dir", options.state_dir]
    command += options.args
    return subprocess.call(command, cwd=str(APP))


if __name__ == "__main__":
    raise SystemExit(main())