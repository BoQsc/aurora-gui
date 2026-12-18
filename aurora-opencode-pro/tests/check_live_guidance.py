#!/usr/bin/env python3
"""Keep project instructions complete and check the live-development rule.

AGENTS.md and AURORA.md are loaded into every prompt by the project
instructions feature, each capped at 16 KiB. This check guards the guidance
that keeps sibling Aurora Host/Lite work in one live host window.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

PRO = Path(__file__).resolve().parents[1]
REPO = PRO.parent
LIMIT = 16 * 1024


def require(path: Path, needles: list[str], errors: list[str]) -> str:
    if not path.is_file():
        errors.append(f"missing file: {path}")
        return ""
    size = path.stat().st_size
    if size > LIMIT:
        errors.append(
            f"{path.relative_to(REPO)} is {size} bytes; project instructions "
            f"are capped at {LIMIT} bytes and would be truncated")
    text = path.read_text(encoding="utf-8")
    for needle in needles:
        if needle not in text:
            errors.append(
                f"{path.relative_to(REPO)} is missing guidance: {needle!r}")
    return text


def check_links(path: Path, text: str, errors: list[str]) -> None:
    for label, target in re.findall(r"\[([^\]]+)\]\(([^)]+)\)", text):
        if "://" in target or target.startswith("#") or target.startswith("mailto:"):
            continue
        clean = target.split("#", 1)[0]
        if not clean:
            continue
        resolved = (path.parent / clean).resolve()
        if not resolved.exists():
            errors.append(
                f"{path.relative_to(REPO)} link [{label}]({target}) is broken")


def main() -> int:
    errors: list[str] = []
    agents = PRO / "AGENTS.md"
    aurora = PRO / "AURORA.md"
    doc = PRO / "docs" / "sibling-live-development.md"

    agents_text = require(agents, [
        "Sibling Aurora Host / Lite live development",
        "AURORA.md",
        "docs/sibling-live-development.md",
        "one long-lived live host window",
        "16 KiB prompt cap",
    ], errors)
    aurora_text = require(aurora, [
        "The user's desktop is shared",
        "Preflight: attach before you launch",
        "While a live host is open",
        "If no live host is running",
        "Failure signals",
        "tools/live_v2_check.py",
        "tools/run_live.py",
        "tools/live_dev.py",
        "tools/live_host.py",
        "--no-single-instance",
        "Never launch a new visible host window",
    ], errors)
    doc_text = require(doc, [
        "Why the agent was not guided",
        "Guidance added",
        "Expected live loop",
        "Aurora OpenCode Lite",
        "Aurora Host / generic host apps",
        "Agent checklist",
    ], errors)

    for label, path, text in (
            ("AGENTS.md", agents, agents_text),
            ("AURORA.md", aurora, aurora_text),
            ("docs/sibling-live-development.md", doc, doc_text)):
        if text:
            check_links(path, text, errors)

    for relative, needle in (
            ("aurora/apps/README.md", "Agent live-development rules"),
            ("aurora/apps/opencode-lite-v2/README.md",
             "Agent / automation preflight"),
            ("aurora/aurora-host/README.md", "**Agent rule.**")):
        path = REPO / relative
        if not path.is_file():
            errors.append(f"missing sibling doc: {relative}")
        elif needle not in path.read_text(encoding="utf-8"):
            errors.append(f"{relative} is missing {needle!r}")

    if errors:
        for error in errors:
            print(f"live guidance check failed: {error}", file=sys.stderr)
        return 1
    print("live guidance check passed: project instructions intact, "
          "AURORA.md loaded-size OK, live-development links resolve")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
