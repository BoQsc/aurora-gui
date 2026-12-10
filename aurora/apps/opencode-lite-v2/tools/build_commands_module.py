#!/usr/bin/env python3
"""Build the reloadable Lite commands button/palette module."""
from __future__ import annotations

import argparse
import os
import pathlib
import subprocess
import sys

APP = pathlib.Path(__file__).resolve().parents[1]
AURORA = APP.parents[1]
CORE = AURORA / "aurora-host-core"
SOURCE = APP / "source" / "commands_module.d"
SHIM = CORE / "source" / "aurorahost" / "crt" / "msvcrt_shim.d"
LIBS = [
    "kernel32.lib", "advapi32.lib", "user32.lib", "gdi32.lib", "ole32.lib",
    "shell32.lib", "winmm.lib", "avrt.lib", "msvcrt.lib", "oldnames.lib",
]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", default=str(APP / "build" / "commands.dll"))
    args = parser.parse_args()
    output = pathlib.Path(args.out)
    if not output.is_absolute():
        output = APP / output
    output.parent.mkdir(parents=True, exist_ok=True)
    temp = output.with_name(output.stem + ".tmp" + output.suffix)
    if temp.exists():
        temp.unlink()
    command = [
        os.environ.get("DC", "dmd"), "-shared", "-i",
        f"-I{APP / 'source'}", f"-I{CORE / 'source'}",
        "-mscrtlib=msvcrt", f"-of={temp}", str(SOURCE), str(SHIM),
    ] + LIBS
    completed = subprocess.run(command, cwd=str(APP), capture_output=True,
                               text=True, timeout=300)
    if completed.returncode != 0:
        if temp.exists():
            temp.unlink()
        print(completed.stdout, end="", file=sys.stderr)
        print(completed.stderr, end="", file=sys.stderr)
        return completed.returncode
    if not temp.is_file():
        print(f"commands module build produced no file: {temp}",
              file=sys.stderr)
        return 1
    os.replace(temp, output)
    print(f"commands module: {output} ({output.stat().st_size} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
