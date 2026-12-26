#!/usr/bin/env python3
"""Verify the aurora-host checkout without writing into it."""
from __future__ import annotations

import pathlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
REPO = ROOT.parent
AURORA = REPO / "aurora-d"
CORE = REPO / "aurora-host-core"
STANDARD = REPO / "aurora-standard"
MAIN = ROOT / "source" / "host_main.d"

sys.dont_write_bytecode = True
os.environ["PYTHONDONTWRITEBYTECODE"] = "1"
sys.path.insert(0, str(ROOT / "tools"))
from check_boundary import verify_boundary  # noqa: E402
from check_crt_imports import verify_crt_imports  # noqa: E402
from image_io import nearest_resize, read_image  # noqa: E402


class VerificationError(Exception):
    pass


def run(command: list[str], *, cwd: pathlib.Path = ROOT, expect: int = 0,
        env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    completed = subprocess.run(
        command,
        cwd=cwd,
        capture_output=True,
        text=True,
        env=env,
    )
    if completed.returncode != expect:
        raise VerificationError(
            "command failed: "
            + " ".join(command)
            + f"\nexpected exit {expect}, got {completed.returncode}\n"
            + completed.stdout
            + completed.stderr
        )
    return completed


def build(dmd: str, temp: pathlib.Path, name: str, *, headless: bool) -> pathlib.Path:
    object_dir = temp / f"obj-{name}"
    object_dir.mkdir()
    executable = temp / f"{name}.exe"
    command = [
        dmd,
        f"-I{AURORA / 'source'}",
        f"-I{STANDARD / 'source'}",
        f"-I{CORE / 'source'}",
        f"-I{CORE / 'generated'}",
        f"-I{ROOT / 'generated'}",
        f"-I{ROOT / 'source'}",
        f"-J{CORE / 'assets'}",
        f"-J{ROOT / 'assets'}",
        "-mscrtlib=msvcrt",
        "-i",
        f"-od={object_dir}",
        f"-of={executable}",
    ]
    if headless:
        command.append("-version=AuroraHeadless")
    command += [str(MAIN), "user32.lib", "gdi32.lib"]
    run(command)
    if not executable.is_file():
        raise VerificationError(f"expected executable was not produced: {executable}")
    return executable


def verify_ppm(path: pathlib.Path) -> None:
    data = path.read_bytes()
    match = re.match(rb"P6\s+(\d+)\s+(\d+)\s+(\d+)\s", data)
    if not match:
        raise VerificationError("render output has no valid P6 header")
    width, height, maximum = (int(value) for value in match.groups())
    if maximum != 255:
        raise VerificationError("render output is not 8-bit RGB")
    pixels = data[match.end():]
    if len(pixels) != width * height * 3:
        raise VerificationError("render output pixel payload has the wrong size")
    colors = {
        pixels[index:index + 3]
        for index in range(0, len(pixels), 3 * 97)
    }
    if len(colors) < 8:
        raise VerificationError(
            f"render output appears blank: only {len(colors)} sampled colors"
        )


def verify_ppm_colors(path: pathlib.Path, expected: list[bytes],
                      minimum: int = 100) -> None:
    data = path.read_bytes()
    match = re.match(rb"P6\s+(\d+)\s+(\d+)\s+(\d+)\s", data)
    if not match:
        raise VerificationError("render output has no valid P6 header")
    pixels = data[match.end():]
    counts = {color: 0 for color in expected}
    for index in range(0, len(pixels), 3):
        color = pixels[index:index + 3]
        if color in counts:
            counts[color] += 1
    missing = [
        color.hex() for color, count in counts.items() if count < minimum
    ]
    if missing:
        raise VerificationError(
            "design colors are missing from the render: "
            + ", ".join(missing)
        )


def verify_ui_reference() -> None:
    source = ROOT / "samples" / "ui-depth-reference.png"
    reference = ROOT / "samples" / "ui-depth-ref1x.png"
    source_width, source_height, source_pixels = read_image(source)
    target_width, target_height, target_pixels = read_image(reference)
    projected = nearest_resize(
        source_pixels,
        source_width,
        source_height,
        target_width,
        target_height,
    )
    if projected != target_pixels:
        raise VerificationError(
            "the 1x UI-depth reference is not the committed projection"
        )


def main() -> int:
    dmd = shutil.which("dmd")
    if not dmd:
        print("dmd is not on PATH", file=sys.stderr)
        return 1
    try:
        boundary = verify_boundary(ROOT, REPO)
        if boundary:
            raise VerificationError(
                "host boundary violations:\n" + "\n".join(boundary)
            )
        verify_ui_reference()
        run([sys.executable, str(ROOT / "tools" / "generate_reference.py"), "--check"])
        with tempfile.TemporaryDirectory(prefix="aurora-host-") as temp_name:
            temp = pathlib.Path(temp_name)
            headless = build(dmd, temp, "host-headless", headless=True)
            gui = build(dmd, temp, "host", headless=False)
            crt_errors = (
                verify_crt_imports(headless) + verify_crt_imports(gui)
            )
            if crt_errors:
                raise VerificationError(
                    "host CRT imports are invalid:\n" + "\n".join(crt_errors)
                )

            version = run([str(headless), "--version"]).stdout
            schema = json.loads(
                (ROOT / "protocol" / "aurora-host.api.json").read_text(
                    encoding="utf-8"
                )
            )
            expected_protocol = f"protocol {schema['protocolVersion']}"
            if (expected_protocol not in version
                    or "Unicode 17.0.0" not in version):
                raise VerificationError("version output is missing protocol or Unicode version\n" + version)

            capabilities = run([str(headless), "--capabilities"]).stdout
            if ("headless-render" not in capabilities
                    or "textArea" not in capabilities
                    or "editor-view" not in capabilities
                    or "text-field" not in capabilities
                    or "text-selection" not in capabilities
                    or "editor-events" not in capabilities
                    or "canvas" not in capabilities
                    or "surface" not in capabilities
                    or "shared-surface" not in capabilities
                    or "tooltips" not in capabilities
                    or "scene-icon" not in capabilities
                    or "live-icon-control" not in capabilities
                    or "design-tokens" not in capabilities
                    or "style-presets" not in capabilities
                    or "host-components" not in capabilities
                    or "ui-modules" not in capabilities):
                raise VerificationError("capabilities output is incomplete\n" + capabilities)

            checked = run([str(headless), "--check", "samples/hello.scene.json"]).stdout
            if "scene OK" not in checked:
                raise VerificationError("valid scene was not accepted\n" + checked)

            editor_checked = run(
                [str(headless), "--check", "samples/editor.scene.json"]
            ).stdout
            if "scene OK" not in editor_checked:
                raise VerificationError(
                    "editor scene was not accepted\n" + editor_checked
                )

            canvas_checked = run(
                [str(headless), "--check", "samples/canvas.scene.json"]
            ).stdout
            if "scene OK" not in canvas_checked:
                raise VerificationError(
                    "canvas scene was not accepted\n" + canvas_checked
                )

            image_checked = run(
                [str(headless), "--check", "samples/image.scene.json"]
            ).stdout
            if "scene OK" not in image_checked:
                raise VerificationError(
                    "image scene was not accepted\n" + image_checked
                )

            icon_checked = run(
                [str(headless), "--check", "samples/notepad-icon.scene.json"]
            ).stdout
            if "scene OK" not in icon_checked:
                raise VerificationError(
                    "scene icon sample was not accepted\n" + icon_checked
                )

            sticky_checked = run(
                [str(headless), "--check", "samples/notepad-sticky.scene.json"]
            ).stdout
            if "scene OK" not in sticky_checked:
                raise VerificationError(
                    "sticky icon sample was not accepted\n" + sticky_checked
                )

            surface_checked = run(
                [str(headless), "--check", "samples/surface.scene.json"]
            ).stdout
            if "scene OK" not in surface_checked:
                raise VerificationError(
                    "surface scene was not accepted\n" + surface_checked
                )

            surface_dpi = run(
                [
                    sys.executable,
                    "-B",
                    str(ROOT / "tools" / "surface_dpi_test.py"),
                    "--host",
                    str(headless),
                ]
            )
            if "surface dpi test passed" not in surface_dpi.stdout:
                raise VerificationError(
                    "surface DPI contract test did not report success\n"
                    + surface_dpi.stdout
                )

            animation_checked = run(
                [str(headless), "--check", "samples/animation.scene.json"]
            ).stdout
            if "scene OK" not in animation_checked:
                raise VerificationError(
                    "animation scene was not accepted\n" + animation_checked
                )

            design_checked = run(
                [str(headless), "--check", "samples/design.scene.json"]
            ).stdout
            if "scene OK" not in design_checked:
                raise VerificationError(
                    "design scene was not accepted\n" + design_checked
                )

            invalid = run(
                [str(headless), "--check", "tests/invalid.scene.json"],
                expect=1,
            )
            combined = invalid.stdout + invalid.stderr
            if "unknown node type" not in combined:
                raise VerificationError("invalid scene failed for the wrong reason\n" + combined)

            for fixture, expected in (
                ("tests/duplicate-id.scene.json", "duplicate node id: same"),
                ("tests/unknown-field.scene.json", "unknown field 'actionn'"),
                ("tests/tick-without-rate.scene.json", "tickHz"),
                ("tests/unknown-token.scene.json", "unknown color token"),
                ("tests/unknown-preset.scene.json", "unknown style preset"),
                ("tests/token-cycle.scene.json", "color token cycle"),
            ):
                rejected = run(
                    [str(headless), "--check", fixture],
                    expect=1,
                )
                combined = rejected.stdout + rejected.stderr
                if expected not in combined:
                    raise VerificationError(
                        f"{fixture} failed for the wrong reason\n" + combined
                    )

            image = temp / "hello.ppm"
            rendered = run(
                [
                    str(headless),
                    "--render",
                    "samples/hello.scene.json",
                    "--out",
                    str(image),
                ]
            ).stdout
            if "rendered:" not in rendered:
                raise VerificationError("render did not report success\n" + rendered)
            if not image.is_file() or image.stat().st_size < 1000:
                raise VerificationError("render output is missing or too small")
            verify_ppm(image)

            design_image = temp / "design.ppm"
            design_rendered = run(
                [
                    str(headless),
                    "--render",
                    "samples/design.scene.json",
                    "--out",
                    str(design_image),
                ]
            ).stdout
            if "rendered:" not in design_rendered:
                raise VerificationError(
                    "design render did not report success\n" + design_rendered
                )
            verify_ppm(design_image)
            verify_ppm_colors(
                design_image,
                [
                    bytes((0x4F, 0x8C, 0xFF)),  # $accent badge/value
                    bytes((0x2A, 0x32, 0x3D)),  # $panelElevated card
                    bytes((0x17, 0x1B, 0x21)),  # $windowBackground page
                ],
            )

            control_image = temp / "control.ppm"
            control_png = temp / "control.png"
            control_env = os.environ.copy()
            control_env["AURORA_HOST_EXE"] = str(gui)
            control_env["AURORA_HOST_BACKGROUND_TEST"] = "1"
            control = run(
                [
                    sys.executable,
                    str(ROOT / "tools" / "control_client.py"),
                    "--out",
                    str(control_image),
                    "--png",
                    str(control_png),
                ],
                env=control_env,
            )
            if "control demo passed" not in control.stdout:
                raise VerificationError(
                    "control demo did not report success\n" + control.stdout
                )
            verify_ppm(control_image)

            run([sys.executable, "-B", str(ROOT / "tools/project_test.py"),
                 "--host", str(gui)], env=control_env)

            inspector = run(
                [
                    sys.executable,
                    "-B",
                    str(ROOT / "tools" / "dev_inspector_test.py"),
                    "--exe",
                    str(gui),
                ],
                env=control_env,
            )
            if "dev inspector test passed" not in inspector.stdout:
                raise VerificationError(
                    "dev style inspector test did not report success\n"
                    + inspector.stdout
                )

            run([sys.executable, "-B", str(ROOT / "tools" / "live_module_build_test.py")],
                env=control_env)
            module_test = run(
                [
                    sys.executable,
                    "-B",
                    str(ROOT / "tools" / "ui_module_test.py"),
                    "--host",
                    str(gui),
                ],
                env=control_env,
            )
            if "ui module test passed" not in module_test.stdout:
                raise VerificationError(
                    "UI module generation test did not report success\n"
                    + module_test.stdout
                )

            layout = run(
                [
                    sys.executable,
                    "-B",
                    str(ROOT / "tools" / "scene_layout_test.py"),
                    "--host",
                    str(gui),
                ],
                env=control_env,
            )
            if "scene layout passed" not in layout.stdout:
                raise VerificationError(
                    "scene layout contract test did not report success\n"
                    + layout.stdout
                )

            editor_image = temp / "editor.ppm"
            editor = run(
                [
                    sys.executable,
                    "-B",
                    str(ROOT / "tools" / "editor_control_test.py"),
                    "--out",
                    str(editor_image),
                ],
                env=control_env,
            )
            if "editor control passed" not in editor.stdout:
                raise VerificationError(
                    "editor control test did not report success\n" + editor.stdout
                )
            verify_ppm(editor_image)

            ui = run(
                [
                    sys.executable,
                    "-B",
                    str(ROOT / "tools" / "ui_depth_test.py"),
                    "--out-dir",
                    str(temp),
                ],
                env=control_env,
            )
            if "ui depth test passed" not in ui.stdout:
                raise VerificationError(
                    "UI depth test did not report success\n" + ui.stdout
                )
            for name in ("ui-depth.ppm", "ui-depth-menu.ppm",
                         "ui-depth-context.ppm", "ui-depth-no-tooltip.ppm",
                         "ui-depth-tooltip.ppm",
                         "ui-depth-tooltip-hidden.ppm"):
                verify_ppm(temp / name)

            canvas_image = temp / "canvas.ppm"
            canvas = run(
                [
                    sys.executable,
                    "-B",
                    str(ROOT / "tools" / "canvas_test.py"),
                    "--host",
                    str(headless),
                    "--scene",
                    str(ROOT / "samples" / "canvas.scene.json"),
                    "--out",
                    str(canvas_image),
                ]
            )
            if "canvas pixel test passed" not in canvas.stdout:
                raise VerificationError(
                    "canvas test did not report success\n" + canvas.stdout
                )

            canvas_live_image = temp / "canvas-live.ppm"
            canvas_live = run(
                [
                    sys.executable,
                    "-B",
                    str(ROOT / "tools" / "canvas_control_test.py"),
                    "--host",
                    str(gui),
                    "--out",
                    str(canvas_live_image),
                ],
                env=control_env,
            )
            if "canvas control passed" not in canvas_live.stdout:
                raise VerificationError(
                    "canvas control test did not report success\n"
                    + canvas_live.stdout
                )

            surface = run(
                [
                    sys.executable,
                    "-B",
                    str(ROOT / "tools" / "drive_surface.py"),
                ],
                env=control_env,
            )
            surface_report = json.loads(surface.stdout)
            if (surface_report.get("input_dropped", 0) <= 0
                    or surface_report.get("input_dropped_discrete") != 0
                    or surface_report.get("input_coalesced", 0) <= 0):
                raise VerificationError(
                    "surface input saturation report is invalid\n"
                    + surface.stdout
                )
            if (not surface_report.get("stale_after_idle", {}).get("stale")
                    or surface_report.get("fresh_after_publish", {}).get("stale")
                    or surface_report.get("stale_after_idle", {}).get(
                        "staleAfterMs") != 250):
                raise VerificationError(
                    "surface stale policy was not applied\n" + surface.stdout
                )
            if "missing" not in surface_report.get("missing", {}).get(
                    "error", "").lower():
                raise VerificationError(
                    "surface missing-file diagnostic was not reported\n"
                    + surface.stdout
                )
            if not surface_report.get("open_failed", {}).get(
                    "error", "").lower().startswith("surface open failed:"):
                raise VerificationError(
                    "surface open-failure diagnostic was not reported\n"
                    + surface.stdout
                )
            if not surface_report.get("invalid", {}).get("error"):
                raise VerificationError(
                    "surface invalid-mapping diagnostic was not reported\n"
                    + surface.stdout
                )
            if any(surface_report.get("invalid_stale_colors", {}).values()):
                raise VerificationError(
                    "stale surface pixels survived mapping failure\n"
                    + surface.stdout
                )
            ring_kinds = {
                event.get("kind") for event in surface_report.get("input_ring", [])
            }
            if not {5, 6}.issubset(ring_kinds):
                raise VerificationError(
                    "key down/up did not survive saturation\n" + surface.stdout
                )
            run(
                [
                    sys.executable,
                    "-B",
                    str(ROOT / "tools" / "crt_edge_test.py"),
                    "--host",
                    str(gui),
                ]
            )
    except VerificationError as error:
        print(f"aurora-host verification failed: {error}", file=sys.stderr)
        return 1

    print("generated reference: current")
    print("UI reference: reproducible 1x projection verified")
    print("host boundary: dependencies, imports, and leaf status verified")
    print("headless host: built")
    print("windowed host: built")
    print("CRT imports: Windows msvcrt.dll only")
    print("version/capabilities: verified")
    print("scene check: valid accepted, invalid rejected")
    print("headless render: binary PPM produced")
    print("design system: tokens, presets, and portable components verified")
    print("control demo: click, tree update, and live screenshot verified")
    print("dev design inspector: presets, colors, and metrics edit live")
    print("UI module incremental builds, dependency invalidation and superseded saves verified")
    print("UI module: generation swap, state, and failure rollback verified")
    print("editor control: text, state, selection, events, wrap, action, and screenshot verified")
    print("UI depth: menus, cascade submenu, tabs, toolbar, context menu, and pixels verified")
    print("text weight: approved natural hinting C; minimum ink 0.039")
    print("canvas: retained shapes, colors, and text pixels verified")
    print("canvas control: live setCanvas redraw verified")
    print("surface: input reserve, diagnostics, stale policy, and pixels verified")
    print("CRT edge cases: Unicode argv/environment, locale, time, and paths verified")
    print("aurora-host verification passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
