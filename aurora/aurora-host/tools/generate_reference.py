#!/usr/bin/env python3
"""Generate the aurora-host protocol constants and reference."""
from __future__ import annotations

import argparse
import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCHEMA = ROOT / "protocol" / "aurora-host.api.json"
D_OUTPUT = ROOT / "generated" / "aurorahost" / "protocol.d"
CORE_OUTPUT = ROOT.parent / "aurora-host-core/source/aurorahost/protocol.d"
CORE_REFERENCE = ROOT.parent / "aurora-host-core/generated/api.md"
MD_OUTPUT = ROOT / "generated" / "api.md"


def d_string(value: str) -> str:
    return json.dumps(value)


def render_d(schema: dict) -> str:
    lines = [
        "module aurorahost.protocol;",
        "",
        "/**",
        " * Generated from protocol/aurora-host.api.json.",
        " * Do not edit manually; run tools/generate_reference.py.",
        " */",
        "",
        f'enum HostVersion = {d_string(schema["hostVersion"])};',
        f'enum ProtocolVersion = {schema["protocolVersion"]};',
        f'enum SchemaVersion = {schema["schemaVersion"]};',
        "",
        "immutable string[] Capabilities = [",
    ]
    for capability in schema["capabilities"]:
        lines.append(f"    {d_string(capability)},")
    lines += [
        "];",
        "",
        "immutable string[] NodeTypes = [",
    ]
    for node_type in schema["nodeTypes"]:
        lines.append(f"    {d_string(node_type)},")
    lines += [
        "];",
        "",
        f'enum MaxSceneDepth = {schema["limits"]["maxSceneDepth"]};',
        f'enum MaxSceneNodes = {schema["limits"]["maxSceneNodes"]};',
        f'enum MaxCanvasCommands = {schema["limits"]["maxCanvasCommands"]};',
        f'enum MaxSurfacePixels = {schema["limits"]["maxSurfacePixels"]};',
        f'enum MaxInputEvents = {schema["limits"]["maxInputEvents"]};',
        "",
        f'enum SurfaceMagic = {d_string(schema["surface"]["magic"])};',
        f'enum SurfaceVersion = {schema["surface"]["version"]};',
        f'enum SurfaceHeaderSize = {schema["surface"]["headerSize"]};',
        f'enum SurfaceInputEventSize = {schema["surface"]["inputEventSize"]};',
        f'enum SurfaceInputReserve = {schema["surface"]["inputReserve"]};',
        f'enum SurfaceBufferCount = {schema["surface"]["bufferCount"]};',
        "",
    ]
    return "\n".join(lines)


def render_markdown(schema: dict) -> str:
    lines = [
        "# Aurora Host protocol",
        "",
        "**Generated from `protocol/aurora-host.api.json`.** Do not edit manually.",
        "",
        f"- Host version: `{schema['hostVersion']}`",
        f"- Protocol version: `{schema['protocolVersion']}`",
        f"- Schema version: `{schema['schemaVersion']}`",
        f"- Max scene depth: `{schema['limits']['maxSceneDepth']}`",
        f"- Max scene nodes: `{schema['limits']['maxSceneNodes']}`",
        f"- Max canvas commands: `{schema['limits']['maxCanvasCommands']}`",
        f"- Max surface pixels: `{schema['limits']['maxSurfacePixels']}`",
        f"- Max input events: `{schema['limits']['maxInputEvents']}`",
        "",
        "## Capabilities",
        "",
    ]
    for capability in schema["capabilities"]:
        lines.append(f"- `{capability}`")
    lines += [
        "",
        "## Window",
        "",
        "| Field | Type |",
        "|---|---|",
    ]
    for field, kind in schema["window"].items():
        lines.append(f"| `{field}` | {kind} |")
    lines += [
        "",
        "## Node types",
        "",
        "| Type | Children | Text | Scale | Spacing |",
        "|---|---|---|---|---|",
    ]
    for name, fields in schema["nodeTypes"].items():
        lines.append(
            "| `{}` | {} | {} | {} | {} |".format(
                name,
                "yes" if fields["children"] else "no",
                "yes" if fields["text"] else "no",
                "yes" if fields["scale"] else "no",
                "yes" if fields["spacing"] else "no",
            )
        )
    caption = schema["nodeTypes"].get("titleBar", {})
    if caption.get("maxChildren") == 1:
        lines += [
            "",
            "A `titleBar` accepts one optional content widget. Use a `row` to group controls.",
            "With native window decorations the content appears in a separate row.",
            f"`titleWidth` {caption['titleWidth']}",
        ]
    if "common" in schema:
        lines += [
            "",
            "## Common node fields",
            "",
        ]
        for field, description in schema["common"].items():
            lines.append(f"- `{field}`: {description}")
    lines += [
        "",
        "## Scene actions",
        "",
        "`actions` maps action names to ordered arrays of steps. Each step names a",
        "`command` and target `node`. Use `setText` with `text` or `from`, `setVisible`",
        "with `visible`, `setEnabled` with `enabled`, `toggleVisible` or `focus`.",
        "Steps run locally before the normal action callback and event.",
        "",
        "## Commands",
        "",
        "| Command | Meaning |",
        "|---|---|",
    ]
    for command, description in schema["commands"].items():
        lines.append(f"| `{command}` | {description} |")
    if "control" in schema:
        lines += [
            "",
            "## Control channel",
            "",
            f"Transport: {schema['control']['transport']}",
            "",
            "| Command | Meaning |",
            "|---|---|",
        ]
        for command, description in schema["control"]["commands"].items():
            lines.append(f"| `{command}` | {description} |")
    if "surface" in schema:
        surface = schema["surface"]
        lines += [
            "",
            "## Shared surface",
            "",
            f"- Magic: `{surface['magic']}`",
            f"- Version: `{surface['version']}`",
            f"- Header size: `{surface['headerSize']}`",
            f"- Input event size: `{surface['inputEventSize']}`",
            f"- Frame buffers: `{surface['bufferCount']}`",
            f"- Input layout: {surface['inputEventLayout']}",
            f"- Frame layout: {surface['frameLayout']}",
        ]
        for name, description in surface.get("semantics", {}).items():
            lines.append(f"- {name}: {description}")
        lines += [
            "",
            "| Header offset | Field |",
            "|---|---|",
        ]
        for field, offset in surface["offsets"].items():
            lines.append(f"| `{offset}` | `{field}` |")
    lines.append("")
    return "\n".join(lines)


def expected_files(schema: dict) -> dict[pathlib.Path, str]:
    return {
        D_OUTPUT: render_d(schema),
        MD_OUTPUT: render_markdown(schema),
    }


def write_files(files: dict[pathlib.Path, str], output_root: pathlib.Path) -> None:
    for target, content in files.items():
        if output_root == ROOT:
            destination = target
        else:
            destination = output_root / target.relative_to(ROOT)
        destination.parent.mkdir(parents=True, exist_ok=True)
        with destination.open("w", encoding="utf-8", newline="\n") as stream:
            stream.write(content)
        print(f"Wrote {destination}")


def check_files(files: dict[pathlib.Path, str]) -> int:
    problems: list[str] = []
    for target, content in files.items():
        if not target.is_file():
            problems.append(f"missing: {target.relative_to(ROOT.parent)}")
            continue
        if target.read_text(encoding="utf-8") != content:
            problems.append(f"stale: {target.relative_to(ROOT.parent)}")
    if problems:
        for problem in problems:
            print(problem, file=sys.stderr)
        print("run tools/generate_reference.py to refresh the generated reference", file=sys.stderr)
        return 1
    print("generated reference is current")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--output-root", type=pathlib.Path)
    args = parser.parse_args()
    schema = json.loads(SCHEMA.read_text(encoding="utf-8"))
    files = expected_files(schema)
    # The CLI consumes the core copy. Keep the distributable reference in sync.
    if args.output_root is None or args.check:
        files[CORE_OUTPUT] = files[D_OUTPUT]
        files[CORE_REFERENCE] = files[MD_OUTPUT]
    if args.check:
        return check_files(files)
    write_files(files, args.output_root or ROOT)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
