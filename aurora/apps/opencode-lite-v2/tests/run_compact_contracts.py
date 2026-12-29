"""Run the small D contracts without a window or network access."""
import os
from pathlib import Path
import subprocess
import tempfile
import time

APP = Path(__file__).resolve().parents[1]


def main():
    with tempfile.TemporaryDirectory(prefix="lite-contracts-") as directory:
        root = Path(directory)
        exe = root / "checks.exe"
        subprocess.run([os.environ.get("DC", "dmd"), "-i", "-Isource", "-version=AuroraHeadless",
                        "-I../../aurora-host-core/source", "-I../../aurora-d/source",
                        "-of=" + str(exe),
                        "-od=" + str(root), "tests/compact_contracts.d", "winhttp.lib",
                        "user32.lib", "gdi32.lib"],
                       cwd=APP, check=True, timeout=90)
        (root / "project").mkdir()
        junction = root / "project" / "junction"
        subprocess.run(["cmd.exe", "/d", "/c", "mklink", "/J", str(junction), str(root)],
                       check=True, stdout=subprocess.DEVNULL)
        try:
            subprocess.run([str(exe), str(root)], cwd=APP, check=True, timeout=25)
        finally:
            junction.rmdir()
            # Windows may retain the image mapping briefly after process exit.
            deadline = time.monotonic() + 3
            while True:
                try:
                    exe.unlink(missing_ok=True)
                    break
                except PermissionError:
                    if time.monotonic() >= deadline:
                        raise
                    time.sleep(.05)


if __name__ == "__main__":
    main()
