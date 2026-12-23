#!/usr/bin/env python3
"""Verify control key down/up injection reaches text fields and text areas."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import shutil
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from host_session import Host
from live_scene_app import build_host


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", type=Path)
    args = parser.parse_args()
    host_path = args.host.resolve() if args.host else build_host()
    if not host_path.is_file():
        print(f"keyboard injection failed: missing host executable {host_path}",
              file=sys.stderr)
        return 1
    scene = {
        "schemaVersion": 2,
        "window": {"title": "Keyboard Injection Test", "width": 640,
                   "height": 480, "theme": "dark"},
        "root": {
            "id": "root",
            "type": "column",
            "spacing": 6,
            "padding": 12,
            "children": [
                {"id": "field", "type": "textField", "text": "", "height": 34,
                 "placeholder": "Field", "submitAction": "field-submit"},
                {"id": "notes", "type": "textArea", "text": "", "height": 80,
                 "placeholder": "Notes"},
            ],
        },
    }
    temp = Path(tempfile.mkdtemp(prefix="aurora-key-injection-"))
    host = None
    try:
        scene_path = temp / "scene.json"
        scene_path.write_text(json.dumps(scene, indent=2) + "\n",
                              encoding="utf-8")
        host = Host(scene_path, host_path, watch=False, minimized=True,
                    disposable=True)
        status = host.request("status")
        assert status["renderer"] == "Vulkan", status
        tree = {node["id"]: node for node in host.request("tree")["nodes"]
                if node.get("id")}
        assert tree["field"]["type"] == "textField", tree.get("field")
        assert tree["notes"]["type"] == "textArea", tree.get("notes")
        for node in ("field", "notes"):
            for kind in ("down", "up"):
                response = host.request("key", node=node, kind=kind,
                                        key="enter")
                assert response.get("ok") is True, (node, kind, response)
        assert host.request("status")["renderer"] == "Vulkan"
        print("PASS keyboard injection: key down/up accepted by textField and "
              "textArea with the host running")
        return 0
    finally:
        if host is not None:
            try:
                host.close()
            except Exception:
                pass
        shutil.rmtree(temp, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
