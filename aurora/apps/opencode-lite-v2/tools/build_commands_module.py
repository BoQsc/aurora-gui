#!/usr/bin/env python3
"""Build the reloadable Lite commands button/palette module."""
from __future__ import annotations

from pathlib import Path
import sys

APP = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(APP.parents[1] / "aurora-host/tools"))
from build_ui_module import main


if __name__ == "__main__":
    raise SystemExit(main(APP / "source/commands_module.d",
                          APP / "build/commands.dll"))
