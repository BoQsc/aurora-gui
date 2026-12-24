"""Run the isolated multi-chat UI probe against the current source.

The probe keeps a rich visible transcript open while several background chats
stream through the real per-tick service loop, then settles their turns. It
asserts the UI-thread invariants that keep multiple active chats responsive:
background streaming must not dirty the snapshot state, and background turn
completion must not rebuild the visible transcript or add a large frame stall.
"""
from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
from pathlib import Path

PACKAGE = Path(__file__).resolve().parents[1]
REPO = PACKAGE.parent
BENCH = PACKAGE / "benchmarks"


def parse_probe(text: str) -> dict:
    report = {}
    for line in text.splitlines():
        if line.startswith(("STREAM ", "FINISH_SUMMARY ")):
            prefix = "" if line.startswith("STREAM ") else "finish_"
            for token in line.split()[1:]:
                key, _, value = token.partition("=")
                report[prefix + key] = value
        elif line.startswith("VISIBLE_REBUILDS "):
            for token in line.split()[1:]:
                key, _, value = token.partition("=")
                report[key] = value
    return report


def compile_probe(output: Path) -> None:
    dmd = shutil.which("dmd") or "dmd"
    includes = [
        str(PACKAGE / "source"),
        str(PACKAGE / "shared"),
        str(REPO / "aurora-opencode-core/source"),
        str(REPO / "vendor/aurora-d-0.4.5/source"),
    ]
    command = [dmd, "-i", "-O", "-inline", "-version=AuroraHeadless"]
    command += ["-I" + path for path in includes]
    command += [
        "-J" + str(PACKAGE / "assets"),
        str(BENCH / "multichat_ui_probe.d"),
        "user32.lib",
        "gdi32.lib",
        "shell32.lib",
        "wininet.lib",
        "winmm.lib",
        "-of=" + str(output),
    ]
    print("BUILD", output, flush=True)
    result = subprocess.run(command, cwd=BENCH, timeout=600)
    if result.returncode:
        raise SystemExit("multichat probe compilation failed")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--soak-seconds", type=float, default=0.0,
                        help="stream background chats for this many seconds")
    parser.add_argument("--background-chats", type=int, default=3)
    parser.add_argument("--background-history", type=int, default=6000)
    parser.add_argument("--visible-messages", type=int, default=240)
    parser.add_argument("--rich-scale", type=int, default=4)
    parser.add_argument("--finish-repeats", type=int, default=3)
    parser.add_argument("--work-dir", default="build/multichat_ui_perf")
    args = parser.parse_args()

    work = (PACKAGE / args.work_dir).resolve()
    work.mkdir(parents=True, exist_ok=True)
    executable = work / "multichat_ui_probe.exe"
    compile_probe(executable)

    state = work / "state"
    if state.exists():
        shutil.rmtree(state)
    stream_ms = int((args.soak_seconds if args.soak_seconds > 0 else 6.5) * 1000)
    probe_args = [
        str(state),
        str(args.background_chats),
        str(args.background_history),
        str(args.visible_messages),
        str(stream_ms),
        str(args.finish_repeats),
        str(args.rich_scale),
    ]
    print("RUN", executable, " ".join(probe_args), flush=True)
    result = subprocess.run([str(executable), *probe_args], cwd=work,
                            text=True, capture_output=True, timeout=1800)
    print(result.stdout, end="", flush=True)
    if result.stderr:
        print(result.stderr, end="", flush=True)
    if result.returncode:
        return result.returncode
    metrics = parse_probe(result.stdout)
    report = work / ("soak-report.json" if args.soak_seconds > 0 else "report.json")
    report.write_text(json.dumps(metrics, indent=2) + "\n", encoding="utf-8")
    print("REPORT", report, flush=True)

    assert metrics.get("state_dirty_end") == "false", \
        "background streaming dirtied the snapshot state"
    assert metrics.get("stream_delta") == "0", \
        "background streaming rebuilt the visible transcript"
    assert metrics.get("finish_delta") == "0", \
        "background turn completion rebuilt the visible transcript"
    finish_median = float(metrics["finish_median_ms"])
    finish_max = float(metrics["finish_max_ms"])
    assert finish_median <= 10.0, \
        f"background completion median {finish_median:.3f} ms exceeds budget"
    assert finish_max <= 50.0, \
        f"background completion max {finish_max:.3f} ms exceeds budget"
    print("PASS multi-chat UI perf: finish median=%.3f ms max=%.3f ms" %
          (finish_median, finish_max), flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
