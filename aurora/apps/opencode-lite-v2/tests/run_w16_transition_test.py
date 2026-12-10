#!/usr/bin/env python3
"""W16: inspect actual desktop frames against freshly replayed layout geometry.

References are generated after recording, outside the measured transition.
Only translation/reflow references are admitted: no reference is ever scaled
to fit a captured window. Font/heading pixels must retain their exact size.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import subprocess
import sys
import zlib

from PIL import Image, ImageChops
from run_desktop_transition_test import changed_fraction

APP = Path(__file__).resolve().parents[1]


def trace_checks(report: dict) -> list[str]:
    errors = []
    frames, resizes = report["trace"]["frames"], report["trace"]["resizes"]
    if report["renderer"] != "Vulkan":
        errors.append("W1: renderer is not Vulkan")
    if len(resizes) != len(report["transitions"]):
        errors.append("W2: each transition must commit exactly one native size")
    for resize in resizes:
        after = [f for f in frames if f["micros"] >= resize["micros"]]
        first = after[0]
        if first.get("stage") == "visible-commit" and first["queuedMicros"] > resize["micros"]:
            errors.append("W16: prepared GPU image was not queued before the bounds commit")
        if first["micros"] - resize["micros"] >= 1000:
            errors.append("W3: resize-to-visible-commit gap is not below 1 ms")
        target = resize["width"], resize["height"]
        physical = resize["framebufferWidth"], resize["framebufferHeight"]
        motion = [f for f in after if f.get("motionId") == first.get("motionId")]
        settled = next((i for i, f in enumerate(motion) if f["motionProgress"] == 1), len(motion) - 1)
        active = motion[:settled + 1]
        intervals = [b["micros"] - a["micros"] for a, b in zip(active, active[1:])]
        # W16: no long pause between the bounds commit and live motion, or
        # during motion. Allow two refreshes, with a 60 Hz frame-time floor.
        budget_us = max(1_000_000 / 60, 2_000_000 / report["video"]["captureRate"])
        if intervals and max(intervals) > budget_us:
            errors.append(f"W16: live motion stalls for {max(intervals)} us at {target}")
        if intervals:
            print(f"motion {target}: start={intervals[0]} us, maximum active interval={max(intervals)} us")
        if not first.get("motionId") or first.get("motionProgress") != 0:
            errors.append(f"W16: no first-frame motion start at {target}")
        progress = [f["motionProgress"] for f in motion]
        if progress != sorted(progress) or progress[-1] != 1:
            errors.append(f"W16: motion does not settle monotonically at {target}: {progress}")
        interior = {f["sceneRevision"] for f in motion if 0 < f["motionProgress"] < 1}
        if len(interior) < 3:
            errors.append(f"W16: fewer than three freshly generated interior frames at {target}")
        for frame in motion:
            if frame["presentation"] != "Vulkan":
                errors.append("W1: live motion fell back from Vulkan")
            if (frame["width"], frame["height"]) != target:
                errors.append("W5: native window changed size during content motion")
            if (frame["sourceWidth"], frame["sourceHeight"]) != physical or not frame["exact"]:
                errors.append("W4/W6: a frame has the wrong client pixel viewport")
            if frame["backingWidth"] < physical[0] or frame["backingHeight"] < physical[1]:
                errors.append("W7: backing surface does not cover the committed bounds")
            if not (0 < frame["layoutWidth"] <= target[0] and 0 < frame["layoutHeight"] <= target[1]):
                errors.append("W16: live layout extends outside the committed viewport")
        print(f"trace {target}: {len(motion)} frames, {len(interior)} fresh interior generations, "
              f"gap={first['micros'] - resize['micros']} us")
    if report["before"] != report["transitions"][-1]["target"]:
        errors.append("W8: restore did not return to exact original bounds")
    return errors


def load_references(folder: Path, report: dict) -> dict:
    groups = {}
    for entry in report.get("references", []):
        image = Image.open(folder / entry["path"]).convert("RGB")
        sx, sy = image.width / entry["width"], image.height / entry["height"]
        # This real fixture's empty-conversation heading is a stable glyph
        # anchor. Its pixels verify crispness independently of trace assertions.
        roi = ((0, round(34 * sy), image.width, round(140 * sy))
               if report.get("glyphAnchor") == "workspace" else
               (round(304 * sx), round(320 * sy), image.width, round((entry["height"] - 185) * sy)))
        bright = image.crop(roi).convert("L").point(lambda value: 255 if value > 185 else 0)
        box = bright.getbbox()
        if not box:
            raise RuntimeError(f"missing visible heading anchor in {entry['path']}")
        box = (roi[0] + box[0] - 3, roi[1] + box[1] - 3,
               roi[0] + box[2] + 3, roi[1] + box[3] + 3)
        groups.setdefault(image.size, []).append(dict(entry=entry, image=image,
            heading=box, glyphs=image.crop(box)))
    return groups


def caption_error(image: Image.Image, reference: Image.Image, entry: dict) -> float:
    # This fixture uses the default 46-logical-pixel caption buttons and a
    # 34-pixel bar. Check the stable minimize/close glyphs independently: a
    # small missing button can disappear inside a whole-window error budget.
    # The middle glyph legitimately differs between maximize and restore.
    sx, sy = image.width / entry["width"], image.height / entry["height"]
    errors = []
    for left, right in [(138, 92), (46, 0)]:
        box = (round(image.width - left * sx), 0,
               round(image.width - right * sx), round(34 * sy))
        actual = image.crop(box).convert("L").point(lambda value: 255 if value > 150 else 0)
        expected = reference.crop(box).convert("L").point(lambda value: 255 if value > 150 else 0)
        changed = ImageChops.difference(actual, expected).histogram()[255]
        ink = max(actual.histogram()[255], expected.histogram()[255])
        if not ink:
            raise RuntimeError("reference has no visible caption glyph")
        errors.append(changed / ink)
    return max(errors)


def check(folder: Path) -> list[str]:
    report = json.loads((folder / "recording.json").read_text(encoding="utf-8"))
    errors = trace_checks(report)
    if any(not sample.get("uncovered", True) for sample in report["samples"]):
        errors.append("desktop fixture was occluded; capture cannot certify W16")
    if any(not sample.get("inputOwnerMatches", True) for sample in report["samples"]):
        errors.append("presentation window intercepted native hit-testing from the canonical owner")
    groups = load_references(folder, report)
    states = {tuple(report["before"]): "restore"}
    states.update({tuple(t["target"]): t["action"] for t in report["transitions"]})
    frames = json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "v:0",
        "-show_entries", "frame=best_effort_timestamp_time", "-of", "json",
        str(folder / "desktop-lossless.mkv")]))["frames"]
    pts = [float(frame["best_effort_timestamp_time"]) for frame in frames]
    maximum_gap = max((b - a for a, b in zip(pts, pts[1:])), default=0)
    rate = report["video"]["captureRate"]
    native_frames = report["video"].get("nativeFrames")
    if native_frames:
        missed = [f for f in native_frames if f["accumulated"] > 1]
        if missed:
            errors.append(f"DXGI reports missed desktop updates in {len(missed)} acquisitions")
        if len(native_frames) != len(frames):
            errors.append("encoded video dropped or invented native desktop updates")
    elif maximum_gap > 1.5 / rate:
        errors.append(f"recording cadence gap {maximum_gap * 1000:.3f} ms exceeds native-refresh coverage")
    w, h = report["desktop"]
    size = w * h * 3
    decoder = subprocess.Popen(["ffmpeg", "-v", "error", "-i", str(folder / "desktop-lossless.mkv"),
        "-fps_mode", "passthrough", "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    seen, sequence, index, matches_report = {}, [], 0, []
    try:
        while True:
            raw = decoder.stdout.read(size)
            if not raw:
                break
            while len(raw) < size:
                block = decoder.stdout.read(size - len(raw))
                if not block:
                    raise RuntimeError("truncated desktop video")
                raw += block
            desktop = Image.frombytes("RGB", (w, h), raw)
            visible = []
            for rect, action in states.items():
                x, y, width, height = rect
                image = desktop.crop((x, y, x + width, y + height))
                candidates = groups.get(image.size, [])
                if candidates and changed_fraction(image.crop((0, 0, 300, 32)),
                        candidates[0]["image"].crop((0, 0, 300, 32))) < 0.02:
                    visible.append((action, image, candidates))
            if len(visible) != 1:
                errors.append(f"frame {index}: no coherent window rectangle")
            else:
                action, image, candidates = visible[0]
                if not sequence or sequence[-1]["action"] != action:
                    sequence.append(dict(action=action, frame=index, poses=set()))
                digest = (action, zlib.crc32(image.tobytes()))
                if digest not in seen:
                    best = min(candidates, key=lambda ref:
                        (changed_fraction(image.crop(ref["heading"]), ref["glyphs"]),
                         changed_fraction(image, ref["image"])))
                    glyph_error = changed_fraction(image.crop(best["heading"]), best["glyphs"])
                    frame_error = changed_fraction(image, best["image"])
                    iw, ih = image.size
                    edges = [(0, 0, iw, 1), (0, 0, 1, ih), (iw - 1, 0, iw, ih), (0, ih - 1, iw, ih)]
                    edge_error = max(changed_fraction(image.crop(edge), best["image"].crop(edge)) for edge in edges)
                    entry = best["entry"]
                    caption = caption_error(image, best["image"], entry)
                    pose = (entry["layoutWidth"], entry["layoutHeight"])
                    seen[digest] = pose
                    sequence[-1]["poses"].add(pose)
                    matches_report.append(dict(frame=index, action=action, layout=pose,
                        glyphError=glyph_error, frameError=frame_error, edgeError=edge_error,
                        captionError=caption))
                    print(f"video {index} {action} layout={pose}: glyph={glyph_error:.2%}, "
                          f"frame={frame_error:.2%}, edge={edge_error:.2%}, caption={caption:.2%}")
                    if glyph_error > 0.03 or frame_error > 0.02 or edge_error > 0.02 or caption > 0.10:
                        errors.append(f"frame {index}: stale/scaled/unfilled pixels "
                            f"(glyph={glyph_error:.2%}, frame={frame_error:.2%}, edge={edge_error:.2%}, caption={caption:.2%})")
                        image.save(folder / f"w16-failure-{index:04d}.png")
                else:
                    # A repeated recorded image can still belong to a new cycle.
                    sequence[-1]["poses"].add(seen[digest])
            index += 1
        if decoder.wait(timeout=10):
            raise RuntimeError(decoder.stderr.read().decode(errors="replace"))
    finally:
        if decoder.poll() is None:
            decoder.terminate()
            decoder.wait(timeout=10)
    expected = ["restore"] + [t["action"] for t in report["transitions"]]
    if [part["action"] for part in sequence] != expected:
        errors.append(f"incomplete desktop transition sequence: {sequence}")
    for part in sequence[1:]:
        if len(part["poses"]) < 4:
            errors.append(f"{part['action']} at video {part['frame']}: fewer than four distinct visible reflow poses")
    serial_sequence = [dict(part, poses=sorted(part["poses"])) for part in sequence]
    result = dict(frameCount=index, captureRate=rate, maxIntervalMs=maximum_gap * 1000,
                  sequence=serial_sequence, matches=matches_report, errors=errors)
    (folder / "w16-results.json").write_text(json.dumps(result, indent=2), encoding="utf-8")
    print(f"Checked {index} actual desktop frames; max interval {maximum_gap * 1000:.3f} ms")
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--recording", type=Path)
    parser.add_argument("--host", type=Path)
    parser.add_argument("--plugin", type=Path)
    parser.add_argument("--scene", type=Path)
    parser.add_argument("--native-host", action="store_true")
    parser.add_argument("--glyph-anchor", choices=("lite", "workspace"), default="lite")
    parser.add_argument("--out", type=Path, default=APP / "build/w16-recording")
    parser.add_argument("--cycles", type=int, default=1)
    args = parser.parse_args()
    if not args.recording:
        command = [sys.executable, "-B", str(APP / "tools/record_window_transition.py"),
            "--layout-references", "--cycles", str(args.cycles), "--out", str(args.out)]
        if args.host:
            command += ["--host", str(args.host)]
        if args.plugin:
            command += ["--plugin", str(args.plugin)]
        if args.scene:
            command += ["--scene", str(args.scene)]
        if args.native_host:
            command += ["--native-host"]
        command += ["--glyph-anchor", args.glyph_anchor]
        subprocess.run(command, check=True)
    errors = check(args.recording or args.out)
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    print("W16 passed: complete background, fixed native bounds, live crisp UI motion in both directions")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
