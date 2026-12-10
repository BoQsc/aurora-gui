#!/usr/bin/env python3
"""Reject black/stale drag paths in Aurora host applications."""
from __future__ import annotations

import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
AURORA = ROOT.parents[1]
WIN32 = AURORA / "aurora-d" / "source" / "aurora" / "platform" / "win32.d"
APP_SOURCE = ROOT / "source"


def main() -> int:
    errors = []
    win32 = WIN32.read_text(encoding="utf-8")
    if "WM_NCLBUTTONDOWN, HTCAPTION" in win32:
        errors.append("win32 modal move loop is present")
    for path in APP_SOURCE.rglob("*.d"):
        text = path.read_text(encoding="utf-8")
        if "beginSystemMove" in text:
            errors.append(f"{path.name}: app calls beginSystemMove")
    if errors:
        for error in errors:
            print(f"drag standards failed: {error}", file=sys.stderr)
        return 1
    print("drag standards passed: owner-driven move, no OS modal move loop")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
