"""Verify incremental DMD builds against a clean native DLL in a private folder."""
import ctypes
import os
from pathlib import Path
import tempfile
from unittest.mock import patch

import build_ui_module as build


def value(path):
    # This fixture exports just one arithmetic function. It never starts a
    # private runtime or creates callbacks. Release the mapping before publish.
    dll = ctypes.CDLL(str(path))
    try:
        return dll.view_value()
    finally:
        import _ctypes
        _ctypes.FreeLibrary(dll._handle)


def test(root):
    source, support, abi = (root / f"{name}.d" for name in ("view", "model", "layout"))
    output, clean = root / "view.dll", root / "clean.dll"
    abi.write_text("module layout; enum offset = 3;")
    support.write_text("module model; import layout; int read() { return offset; }")

    def edit(n):
        source.write_text("module view; import model; "
                          f"export extern(C) int view_value() {{ return read() + {n}; }}")

    edit(1)
    builder = build.LiveModuleBuilder(root / "objects", source, [support])
    assert builder.prepare() and builder.build(output)
    assert value(output) == 4
    edit(2)
    seen = []
    assert builder.build(output, on_start=lambda: seen.append(value(output)))
    assert seen == [4] and builder.compilations == 1
    assert value(output) == 5

    # A transitive change must rebuild the support object even with exactly
    # the previous file timestamp and byte count.
    stamp = abi.stat().st_mtime_ns
    abi.write_text("module layout; enum offset = 7;")
    os.utime(abi, ns=(stamp, stamp))
    assert not builder.build(output) and builder.compilations == 2
    build.build_module(source, clean)
    assert value(clean) == value(output) == 9
    previous = output.read_bytes()
    source.write_text("module view; import model; invalid syntax!")
    try:
        builder.build(output)
    except RuntimeError as error:
        assert "Error" in str(error)
    else:
        raise AssertionError("invalid source accepted")
    assert output.read_bytes() == previous

    # Deterministically put a new save between compiler exit and publication.
    edit(3)
    compile_step = build._compile

    def save_again(*args, **kwargs):
        compile_step(*args, **kwargs)
        edit(4)

    with patch.object(build, "_compile", save_again):
        try:
            builder.build(output)
        except build.Superseded:
            pass
        else:
            raise AssertionError("obsolete source published")
    assert output.read_bytes() == previous
    assert builder.build(output) and value(output) == 11
    assert builder.compilations == 2
    support.write_text("module model; int read() { return 12; }")
    abi.unlink()
    assert not builder.build(output) and builder.compilations == 3
    assert builder.build(output) and value(output) == 16
    assert abi not in builder.inputs

    other = root / "second.d"
    other_out = root / "second.dll"
    second = build.LiveModuleBuilder(root / "second-objects", other, [support])
    jobs = [(builder, output), (second, other_out)]
    build.prewarm([builder, second])
    assert builder.compilations == 3 and second.compilations == 1
    edit(6)
    other.write_text("module second; invalid syntax!")
    try:
        build.build_batch(jobs)
    except RuntimeError as error:
        assert "Error" in str(error)
    else:
        raise AssertionError("partial build published")
    assert value(output) == 16 and not other_out.exists()
    other.write_text("module second; import model; "
                     "export extern(C) int view_value() { return read(); }")
    try:
        build.build_batch(jobs, is_current=lambda: False)
    except build.Superseded:
        pass
    else:
        raise AssertionError("obsolete batch published")
    assert value(output) == 16 and not other_out.exists()
    def rewrite_support():
        support.write_text("module model; int read() { return 13; }")
        return True

    try:
        build.build_batch(jobs, is_current=rewrite_support)
    except build.Superseded:
        pass
    else:
        raise AssertionError("obsolete shared dependency published")
    assert value(output) == 16 and not other_out.exists()
    seen.clear()
    build.build_batch(jobs, on_start=lambda: seen.append(value(output)))
    assert seen == [16]
    assert value(output) == 19 and value(other_out) == 13
    assert not list(root.glob(".live-*"))


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="host live build ") as directory:
        test(Path(directory))
    print("live module build passed")
