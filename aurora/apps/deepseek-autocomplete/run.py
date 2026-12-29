#!/usr/bin/env python3
"""Launch this application on the shared Aurora host."""
from pathlib import Path
import sys

PROJECT = Path(__file__).resolve().parent
sys.path.insert(0, str(PROJECT.parents[1] / "aurora-host/tools"))
from live_scene_app import main

if __name__ == "__main__":
    raise SystemExit(main(PROJECT))
