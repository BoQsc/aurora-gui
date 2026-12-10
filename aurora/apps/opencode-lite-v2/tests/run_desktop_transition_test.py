#!/usr/bin/env python3
"""W6/W7 desktop-pixel regression; run separately from minimized CI tests."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import subprocess
import sys
import zlib

from PIL import Image, ImageChops

APP = Path(__file__).resolve().parents[1]


def changed_fraction(first: Image.Image, reference: Image.Image) -> float:
    channels = ImageChops.difference(first, reference).split()
    maximum = ImageChops.lighter(ImageChops.lighter(channels[0], channels[1]), channels[2])
    # Ignore tiny rasterizer rounding differences, but never background strips,
    # clipped controls, white/black frames or scaled content.
    histogram = maximum.histogram()
    return sum(histogram[9:]) / (first.width * first.height)


def check_recording(folder: Path) -> list[str]:
    report = json.loads((folder / "recording.json").read_text(encoding="utf-8"))
    if any(frame.get("motionId") for frame in report["trace"]["frames"]):
        # W16 admits only fresh, unscaled layout poses. Static recordings keep
        # the previous strict checker; animation does not waive pixel checks.
        from run_w16_transition_test import check
        return check(folder)
    failures = []
    occluded = [s for s in report["samples"] if not s.get("uncovered", True)]
    if occluded:
        failures.append(f"Desktop fixture was occluded in {len(occluded)} samples; recording is not valid acceptance evidence")
    if report["renderer"] != "Vulkan":
        failures.append("W1: desktop recording did not use Vulkan")
    actions = [t["action"] for t in report["transitions"]]
    if not actions or actions != ["maximize", "restore"] * (len(actions) // 2):
        failures.append("W8: recording must contain complete maximize/restore pairs")
    if report["transitions"][-1]["target"] != report["before"]:
        failures.append("W8: restore did not return to exact prior bounds")
    for transition in report["transitions"]:
        target = transition["target"]
        x, y, width, height = target
        samples = [s for s in report["samples"]
            if transition["beginNs"] <= s["beginNs"] <= transition["endNs"] + 200_000_000
            and s["boundsBefore"] == target and s["boundsAfter"] == target]
        if not samples:
            failures.append(f"{transition['action']}: no desktop samples at committed bounds")
            continue
        reference = Image.open(folder / f"desktop-{samples[-1]['image']:03d}.png").convert("RGB")
        box = (x, y, x + width, y + height)
        reference = reference.crop(box)
        candidates = [reference]
        prepared = folder / f"prepared-{width}x{height}.ppm"
        if prepared.is_file():
            source = Image.open(prepared).convert("RGB")
            if source.size != (width, height):
                failures.append(f"W6: prepared pixels are {source.size}, expected {(width, height)}")
            else:
                candidates.append(source)
        regions = {"frame": (0, 0, width, height),
                   "top": (0, 0, width, 34),
                   "left": (0, 0, 16, height),
                   "right": (width - 16, 0, width, height),
                   "bottom": (0, height - 32, width, height)}
        for index in dict.fromkeys(s["image"] for s in samples):
            image = Image.open(folder / f"desktop-{index:03d}.png").convert("RGB").crop(box)
            candidate = min(candidates, key=lambda source: changed_fraction(image, source))
            changes = {name: changed_fraction(image.crop(region), candidate.crop(region))
                       for name, region in regions.items()}
            print(f"{transition['action']} desktop-{index:03d}: " +
                  ", ".join(f"{name}={value:.2%}" for name, value in changes.items()))
            for name, value in changes.items():
                if value > 0.02:
                    failures.append(f"W6/W7: {transition['action']} desktop-{index:03d} "
                                    f"{name} differs from settled target by {value:.2%}")
    video = folder / "desktop-lossless.mkv"
    if video.is_file():
        failures.extend(check_video(folder, report))
    return failures


def check_video(folder: Path, report: dict) -> list[str]:
    """Check every decoded Desktop Duplication frame, including GDI sample gaps."""
    states_by_box = {}
    for transition in report["transitions"]:
        x, y, width, height = transition["target"]
        sample = next(s for s in reversed(report["samples"])
                      if s["boundsAfter"] == transition["target"]
                      and s["endNs"] <= transition["endNs"] + 200_000_000)
        box = (x, y, x + width, y + height)
        reference = Image.open(folder / f"desktop-{sample['image']:03d}.png").convert("RGB").crop(box)
        candidates = [reference]
        prepared = folder / f"prepared-{width}x{height}.ppm"
        if prepared.is_file():
            source = Image.open(prepared).convert("RGB")
            if source.size == reference.size:
                candidates.append(source)
        if transition["action"] == "restore":
            initial = Image.open(folder / "desktop-000.png").convert("RGB").crop(box)
            candidates.append(initial)
        if box in states_by_box:
            states_by_box[box][2].extend(candidates)
        else:
            states_by_box[box] = (transition["action"], box, candidates)
    states = list(states_by_box.values())
    desktop_width, desktop_height = report["desktop"]
    frame_bytes = desktop_width * desktop_height * 3
    decoder = subprocess.Popen(["ffmpeg", "-v", "error", "-i", str(folder / "desktop-lossless.mkv"),
        "-f", "rawvideo", "-pix_fmt", "rgb24", "-fps_mode", "passthrough", "pipe:1"], stdout=subprocess.PIPE,
        stderr=subprocess.PIPE)
    failures, seen, sequence = [], set(), []
    timestamps = json.loads(subprocess.check_output(["ffprobe", "-v", "error",
        "-select_streams", "v:0", "-show_entries", "frame=best_effort_timestamp_time",
        "-of", "json", str(folder / "desktop-lossless.mkv")]))["frames"]
    pts = [float(frame["best_effort_timestamp_time"]) for frame in timestamps]
    gaps = [b - a for a, b in zip(pts, pts[1:])]
    rate = report["video"]["captureRate"]
    max_gap = max(gaps, default=0)
    print(f"Video cadence: {rate} Hz, maximum frame interval {max_gap * 1000:.3f} ms")
    if max_gap > 1.5 / rate:
        failures.append(f"Desktop recording has missing samples: maximum interval {max_gap * 1000:.3f} ms")
    index = 0
    try:
        while True:
            raw = bytearray()
            while len(raw) < frame_bytes:
                block = decoder.stdout.read(frame_bytes - len(raw))
                if not block:
                    break
                raw.extend(block)
            if not raw:
                break
            if len(raw) != frame_bytes:
                raise RuntimeError("truncated Desktop Duplication video frame")
            desktop = Image.frombytes("RGB", (desktop_width, desktop_height), bytes(raw))
            matches = []
            for action, box, candidates in states:
                image = desktop.crop(box)
                header = (0, 0, 300, 32)
                if changed_fraction(image.crop(header), candidates[0].crop(header)) < 0.02:
                    matches.append((action, image, candidates))
            if len(matches) != 1:
                failures.append(f"W7/W9: video frame {index}: no unique exact window rectangle")
            else:
                action, image, candidates = matches[0]
                if not sequence or sequence[-1]["state"] != action:
                    sequence.append(dict(frame=index, state=action))
                digest = (action, zlib.crc32(image.tobytes()))
                if digest not in seen:
                    seen.add(digest)
                    candidate = min(candidates, key=lambda source: changed_fraction(image, source))
                    w, h = image.size
                    regions = dict(frame=(0, 0, w, h), top=(0, 0, w, 34),
                                   left=(0, 0, 16, h), right=(w - 16, 0, w, h),
                                   bottom=(0, h - 32, w, h))
                    changes = {name: changed_fraction(image.crop(rect), candidate.crop(rect))
                               for name, rect in regions.items()}
                    print(f"video frame {index} {action}: " + ", ".join(
                          f"{name}={value:.2%}" for name, value in changes.items()))
                    if any(value > 0.02 for value in changes.values()):
                        failures.append(f"W6/W7: video frame {index} {action}: {changes}")
                        image.save(folder / f"video-failure-{index:04d}.png")
            index += 1
        if decoder.wait(timeout=10) != 0:
            raise RuntimeError(decoder.stderr.read().decode(errors="replace"))
        if index < 2:
            failures.append("Desktop Duplication video contains fewer than two frames")
        expected = ["restore"] + [t["action"] for t in report["transitions"]]
        if [item["state"] for item in sequence] != expected:
            failures.append(f"W8: video does not show both complete transitions: {sequence}")
        print("Video transition sequence:", sequence)
        print(f"Checked all {index} video frames at {rate} Hz capture sampling; "
              f"{len(seen)} distinct window images")
        return failures
    finally:
        if decoder.poll() is None:
            decoder.terminate()
            decoder.wait(timeout=10)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--recording", type=Path)
    parser.add_argument("--out", type=Path, default=APP / "build/desktop-transition")
    parser.add_argument("--host", type=Path)
    args = parser.parse_args()
    if args.recording is None:
        command = [sys.executable, "-B", str(APP / "tools/record_window_transition.py"),
                   "--layout-references", "--out", str(args.out)]
        if args.host:
            command += ["--host", str(args.host)]
        subprocess.run(command, check=True)
    failures = check_recording(args.recording or args.out)
    if failures:
        print("\n".join(failures), file=sys.stderr)
        return 1
    print("W6/W7 recorded desktop pixels passed; recording covers this display/run only")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
