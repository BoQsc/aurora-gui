"""Compile and atomically publish a native Aurora Host UI module on Windows."""
from __future__ import annotations

import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

from live_files import staging

CORE = Path(__file__).resolve().parents[2] / "aurora-host-core"
SHIM = CORE / "source/aurorahost/crt/msvcrt_shim.d"
LIBS = ["kernel32.lib", "advapi32.lib", "user32.lib", "gdi32.lib", "ole32.lib",
        "shell32.lib", "winmm.lib", "avrt.lib", "msvcrt.lib", "oldnames.lib"]


def _compile(cwd: Path, compiler: str, source: Path, flags, *args, on_start=None) -> None:
    with subprocess.Popen(
        [compiler, "-shared", f"-I{source.parent}", f"-I{CORE / 'source'}",
         "-mscrtlib=msvcrt", *flags, *args], cwd=cwd,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as process:
        try:
            if on_start is not None:
                on_start()
            stdout, stderr = process.communicate(timeout=300)
        except BaseException:
            process.kill()
            process.communicate()
            raise
    if process.returncode:
        raise RuntimeError((stdout + stderr).strip()[-3000:]
                           or f"compiler exited with {process.returncode}")
    if stdout or stderr:
        print(stdout + stderr, file=sys.stderr, end="")


def build_module(source: Path, output: Path, *flags: str) -> None:
    """One-shot and distribution builds always compile the whole module."""
    source, output = source.resolve(), output.resolve()
    with staging(output) as candidate:
        _compile(candidate.parent, os.environ.get("DC", "dmd"), source, flags,
                 "-i", f"-of={candidate}", source, SHIM, *LIBS)
    print(f"{source.stem} built {output} ({output.stat().st_size} bytes)")


class Superseded(RuntimeError):
    """A later save arrived while the compiler was running."""


def _dependencies(path: Path) -> tuple[Path, ...]:
    # DMD writes one dependency on each continuation line, including absolute
    # paths with a drive colon. Make escapes spaces even on Windows.
    lines = path.read_text(encoding="utf-8").splitlines()
    result = []
    for line in lines[1:]:
        item = line.removesuffix("\\").strip().replace("\\ ", " ").replace("\\#", "#")
        if item:
            dep = Path(item)
            result.append(Path(os.path.abspath(path.parent / dep)))
    if not result or SHIM not in result:
        raise ValueError("unrecognized DMD dependency file")
    return tuple(result)


class LiveModuleBuilder:
    """One replaceable support object per entry point in a private watch session.

    Compile the imported D modules and CRT shim together. The entry point is
    always compiled from source and linked into a complete, independent DLL.
    Reuse is optional. A different compiler or an unsplittable import graph
    takes the same whole-module path as a clean build.
    """

    def __init__(self, directory: Path, source: Path, imports, *flags: str):
        self.source = source.resolve()
        self.imports = tuple(sorted(set(imports)))
        self.flags = flags
        self.directory = directory.resolve()
        self.directory.mkdir(parents=True, exist_ok=True)
        self.obj = self.directory / "support.obj"
        self.compiler = Path(shutil.which(os.environ.get("DC", "dmd")) or "dmd").absolute()
        self.inputs = ()
        self.local = set()
        self.revision = None
        self.compilations = 0
        self.reuses = 0
        self.started = self.published = 0.0

    def _snapshot(self):
        # Hash local inputs, including the ABI, even on a same-stamp rewrite.
        # System imports and toolchain files use filesystem revision metadata.
        result = []
        for path in self.inputs:
            if path in self.local:
                result.append(hashlib.sha256(path.read_bytes()).digest())
            else:
                stat = path.stat()
                result.append((stat.st_mtime_ns, stat.st_size))
        return result

    def prepare(self):
        if self.compiler.stem.lower() != "dmd" or not self.imports:
            return False
        if self.revision is not None and self.obj.is_file():
            try:
                if self._snapshot() == self.revision:
                    return True
            except FileNotFoundError:
                pass  # a removed import requires a fresh dependency list
        self.revision = None
        deps = self.directory / "support.dep"
        started = time.time_ns()
        _compile(self.directory, self.compiler, self.source, self.flags,
                 "-i", "-c", "-of=support.obj", "-makedeps=support.dep", *self.imports, SHIM)
        self.compilations += 1
        self.inputs = _dependencies(deps) + (self.compiler,)
        config = self.compiler.with_name("sc.ini")
        if config.is_file():
            self.inputs += (config,)
        if self.source in self.inputs or any(p.stat().st_mtime_ns > started for p in self.inputs):
            return False
        self.local = {p for p in self.inputs if p.is_relative_to(self.source.parent)
                      or p.is_relative_to(CORE / "source")}
        self.revision = self._snapshot()
        return True

    def build(self, output: Path, *, on_start=None) -> bool:
        """Return whether the entry used an existing object, after publication."""
        self.started = time.perf_counter()
        initial = self.source.read_bytes()
        count = self.compilations

        # A watcher can query the old generation while DMD runs. Invoke
        # only once, even if an incremental link needs a clean retry.
        def started():
            nonlocal on_start
            callback, on_start = on_start, None
            if callback is not None:
                callback()

        try:
            if self.prepare():
                with staging(output.resolve()) as candidate:
                    _compile(candidate.parent, self.compiler, self.source, self.flags,
                             f"-of={candidate}", self.source, self.obj, *LIBS, on_start=started)
                    if initial != self.source.read_bytes() or self.revision != self._snapshot():
                        raise Superseded("source changed during compilation")
                self.published = time.perf_counter()
                if count == self.compilations:
                    self.reuses += 1
                    return True
                return False
        except Superseded:
            raise
        except (OSError, ValueError, RuntimeError) as error:
            if initial != self.source.read_bytes():
                raise Superseded("source changed during compilation") from error
            print(f"[live] retrying a clean build: {error}", file=sys.stderr)
        with staging(output.resolve()) as candidate:
            _compile(candidate.parent, self.compiler, self.source, self.flags,
                     "-i", f"-of={candidate}", self.source, SHIM, *LIBS, on_start=started)
            if initial != self.source.read_bytes():
                raise Superseded("source changed during compilation")
        self.published = time.perf_counter()
        return False


def prewarm(builders):
    """Prepare frequently edited widgets before the watcher accepts saves."""
    from concurrent.futures import ThreadPoolExecutor

    def prepare(builder):
        try:
            builder.prepare()
        except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
            print(f"[live] precompile unavailable for {builder.source.name}: {error}",
                  file=sys.stderr)

    with ThreadPoolExecutor(max_workers=2) as pool:
        list(pool.map(prepare, builders))


def build_batch(jobs, *, on_start=None, is_current=None):
    """Build independent UI entry points with at most two concurrent compilers.

    Hold all candidates until every build succeeds. Each rename is atomic,
    but a group is not a single filesystem transaction.
    """
    from concurrent.futures import ThreadPoolExecutor
    from contextlib import ExitStack

    jobs = list(jobs)
    if (len({builder.directory for builder, _ in jobs}) != len(jobs) or
            len({out.resolve() for _, out in jobs}) != len(jobs)):
        raise ValueError("each widget needs its own build directory and output")
    inputs = [(builder.source, builder.source.read_bytes()) for builder, _ in jobs]
    with ExitStack() as stack:
        candidates = [stack.enter_context(staging(out.resolve())) for _, out in jobs]
        with ThreadPoolExecutor(max_workers=2) as pool:
            futures = [pool.submit(builder.build, candidate)
                       for (builder, _), candidate in zip(jobs, candidates)]
            if on_start is not None:
                on_start()
        # A newer save supersedes the whole group, including an earlier
        # widget that finished before its sibling.
        if (any(path.read_bytes() != data for path, data in inputs) or
                (is_current is not None and not is_current())):
            raise Superseded("widget sources changed during batch compilation")
        for future in futures:
            future.result()
        for builder, _ in jobs:
            if builder.revision is not None and builder._snapshot() != builder.revision:
                raise Superseded("widget dependencies changed during batch compilation")
    for builder, _ in jobs:
        builder.published = time.perf_counter()


def main(source: Path | None = None, default: Path | None = None,
         probe: str | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    if source is None:
        parser.add_argument("source", type=Path)
    parser.add_argument("--out", type=Path, default=default, required=default is None)
    if probe:
        parser.add_argument("--probe", action="store_true")
    args = parser.parse_args()
    output = args.out
    if default and not output.is_absolute():
        output = default.parent.parent / output
    flags = [f"-version={probe}"] if probe and args.probe else []
    try:
        build_module(source or args.source, output, *flags)
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        print(error, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
