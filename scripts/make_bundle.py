#!/usr/bin/env python3
"""Build a shippable AppDir + tar.gz for Quire.

Produces:
  dist/quire/            AppDir tree:
    bin/quire            launcher script (sets env, execs quire.bin)
    bin/quire.bin        the linked Mojo binary
    bin/ffmpeg, bin/ffprobe
    lib/                 recursive pixi-owned shared-lib closure (+ libpython)
    python3.x/           Python home: lib/python3.x = stdlib + site-packages
                          (the env's ACTIVE python version — detected, never
                          hardcoded, so a pixi lockfile bump can't desync it)
  dist/quire-linux-x86_64.tar.gz

Run from the repo root (or via `pixi run dist`).
"""

import os
import shutil
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
ENV_LIB = REPO / ".pixi/envs/default/lib"
PIXI_LIB = REPO / ".pixi/lib"
ENV_BIN = REPO / ".pixi/envs/default/bin"
MAIN = REPO / ".pixi/main"

DIST = REPO / "dist"
APPDIR = DIST / "quire"

# System libs we must NOT bundle (present on every linux-64 host).
SYSTEM_PREFIXES = ("/usr/lib", "/lib", "libc.so", "libm.so", "ld-linux",
                   "linux-vdso", "libpthread.so", "libdl.so", "librt.so")


def ldd_closure(entry: Path, index: dict[str, Path]) -> set:
    """Recursive pixi-owned .so closure of `entry` (resolved via env libs)."""
    env = dict(os.environ)
    env["LD_LIBRARY_PATH"] = f"{PIXI_LIB}:{ENV_LIB}"
    found, stack = [], [entry]
    while stack:
        cur = stack.pop()
        out = subprocess.run(["ldd", str(cur)], capture_output=True, text=True,
                             env=env).stdout
        for line in out.splitlines():
            if "=>" not in line:
                continue
            lib = line.split("=>")[1].split("(")[0].strip()
            if not lib or not lib.startswith("/"):
                continue
            p = Path(lib).resolve()
            # Record both names: the loader matches DT_NEEDED against the
            # SONAME file (often a versioned symlink like libavdevice.so.63),
            # while the walk needs the resolved real file for transitive
            # deps. Recording only the real name shipped `.so.63.1.102`
            # without the `.so.63` link the loader looks for.
            if p.name not in found:
                found.append(p.name)
            if Path(lib).name not in found:
                found.append(Path(lib).name)
            if (not p.as_posix().startswith(SYSTEM_PREFIXES) or
                    "pixi" in p.as_posix()):
                if p.name not in [s.name for s in stack]:
                    stack.append(p)
    # keep only pixi-owned libs
    return {n for n in found if n in index}


def build_lib_index() -> dict[str, Path]:
    """Map lib file name -> source path, recursively under ENV_LIB/PIXI_LIB.

    ENV_LIB entries win, so a name resolves to its env copy. Subdirectories
    matter: conda scatters deps in them (e.g. lib/pulseaudio/
    libpulsecommon-17.0.so, which libpulse finds via its $ORIGIN RPATH).
    """
    index: dict[str, Path] = {}
    for d in (ENV_LIB, PIXI_LIB):
        for p in d.rglob("*"):
            if p.is_symlink() or p.is_file():
                index.setdefault(p.name, p)
    return index


def find_lib(name: str, index: dict[str, Path]) -> Path | None:
    return index.get(name)


def active_python() -> str:
    """The env's active python tag."""
    out = subprocess.run([str(ENV_BIN / "python"), "--version"],
                         capture_output=True, text=True)
    if out.returncode != 0:
        sys.exit(f"error: no python in pixi env ({ENV_BIN}): {out.stderr}")
    # --version prints to stdout (3.4+) or stderr (older); "Python 3.15.3".
    words = (out.stdout or out.stderr).strip().split()
    if len(words) < 2 or "." not in words[1]:
        sys.exit(f"error: unparseable python version: {out.stdout!r}")
    return ".".join(words[1].split(".")[:2])


def libpython_soname(py: str) -> str:
    """The real libpython SONAME file for the active version (e.g.
    'libpython3.15.so.1.0'), globbed from ENV_LIB """
    cands = sorted(ENV_LIB.glob(f"libpython{py}.so*"))
    real = [p for p in cands if p.is_file() and not p.is_symlink()]
    if not real:
        sys.exit(f"error: no libpython{py}.so* in {ENV_LIB}")
    return real[0].name


def copy_lib(name: str, dst_dir: Path, copied: set,
             index: dict[str, Path]) -> None:
    if name in copied:
        return
    src = find_lib(name, index)
    if src is None:
        print(f"WARN: lib not found in pixi env: {name}", file=sys.stderr)
        return
    if src.is_symlink():
        target = src.resolve()
        shutil.copy2(target, dst_dir / target.name)
        # keep a symlink copy for versioned SONAMEs (libz.so.1 style)
        (dst_dir / src.name).symlink_to(target.name)
        copied.add(src.name)
        copied.add(target.name)
        # recurse on symlink chain
        copy_lib(target.name, dst_dir, copied, index)
    else:
        shutil.copy2(src, dst_dir / name)
        copied.add(name)


def main() -> None:
    if not MAIN.exists():
        sys.exit("error: .pixi/main missing — run `pixi run build` first")
    if dist_marker := (APPDIR / ".bundle_built"):
        _ = dist_marker  # unused; keep APPDIR rebuilds clean each run
    shutil.rmtree(APPDIR, ignore_errors=True)
    (APPDIR / "bin").mkdir(parents=True)
    (APPDIR / "lib").mkdir(parents=True)

    # -- binary ---------------------------------------------------------------
    shutil.copy2(MAIN, APPDIR / "bin/quire.bin")

    # -- shared library closure ------------------------------------------------
    index = build_lib_index()
    closure: set = set()
    for entry in (MAIN, ENV_BIN / "ffmpeg", ENV_BIN / "ffprobe"):
        if entry.exists():
            closure |= ldd_closure(entry, index)
    copied: set = set()
    for name in sorted(closure):
        copy_lib(name, APPDIR / "lib", copied, index)

    # -- python runtime ---------------------------------------------------------
    # resolves stdlib as <PYTHONHOME>/lib/<platlibdir>/python3.x and
    # site processing picks up <stdlib>/site-packages — so pointing
    # PYTHONHOME at py_dest works on any machine.
    py = active_python()
    soname = libpython_soname(py)
    copy_lib(soname, APPDIR / "lib", copied, index)
    for sym in (f"libpython{py}.so", "libpython3.so"):
        src = ENV_LIB / sym
        if src.is_symlink():
            (APPDIR / "lib" / sym).symlink_to(src.resolve().name)

    # -- ffmpeg / ffprobe ------------------------------------------------------
    for tool in ("ffmpeg", "ffprobe"):
        src = ENV_BIN / tool
        if src.exists():
            shutil.copy2(src, APPDIR / "bin" / tool)
        else:
            print(f"WARN: {tool} not in env bin", file=sys.stderr)

    py_dest = APPDIR / f"python{py}"
    if py_dest.exists():
        shutil.rmtree(py_dest)
    other_py = [
        p.name for p in ENV_LIB.glob("python3.*") if p.name != f"python{py}"
    ]
    shutil.copytree(ENV_LIB, py_dest / "lib", symlinks=True,
                    ignore=shutil.ignore_patterns(
                        "__pycache__", "*.pyc", *other_py
                    ))

    # -- data assets -------------------------------------------------------------
    assets_src = REPO / "assets"
    if assets_src.is_dir():
        shutil.copytree(assets_src, APPDIR / "assets",
                        ignore=shutil.ignore_patterns("__pycache__"))
    else:
        print("WARN: no assets/ dir found", file=sys.stderr)

    # -- launcher ----------------------------------------------------------------
    launcher = APPDIR / "bin/quire"
    launcher.write_text("""#!/usr/bin/env bash
# Quire bundle launcher — resolves its own location, wires env, execs binary.
set -euo pipefail
HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
ROOT="$(dirname "$HERE")"
export LD_LIBRARY_PATH="$ROOT/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
# python@PY@/ is a python home (<pyhome>/lib/<platlibdir>/python@PY@ = stdlib).
# Without PYTHONHOME, getpath falls back to the build machine's compiled-in
# prefix (e.g. the dev .pixi env), which breaks the bundle on any other
# machine — and inside flatpak sandboxes.
export PYTHONHOME="$ROOT/python@PY@"
export PYTHONPATH="$ROOT/python@PY@/lib/python@PY@/site-packages${PYTHONPATH:+:$PYTHONPATH}"
export CONDA_PREFIX="$ROOT"
# Mojo's Python interop loads libpython via this exact path (no guessing).
export MOJO_PYTHON_LIBRARY="$ROOT/lib/@SONAME@"
# The binary resolves assets/ (UI font) relative to CWD — pin it to the root.
cd "$ROOT"
exec "$ROOT/bin/quire.bin" "$@"
""".replace("@PY@", py).replace("@SONAME@", soname))
    launcher.chmod(0o755)
    (APPDIR / "bin/quire.bin").chmod(0o755)

    # -- sanity: bundled binaries resolve all libs against bundle lib/ ---------
    env = dict(os.environ)
    env["LD_LIBRARY_PATH"] = str(APPDIR / "lib")
    for exe in ("bin/quire.bin", "bin/ffmpeg", "bin/ffprobe"):
        exe_path = APPDIR / exe
        if not exe_path.exists():
            print(f"WARN: {exe} missing from bundle", file=sys.stderr)
            continue
        out = subprocess.run(["ldd", str(exe_path)],
                             capture_output=True, text=True, env=env)
        missing = [ln for ln in out.stdout.splitlines() if "not found" in ln]
        if missing:
            print(f"--- {exe}", file=sys.stderr)
            print("\n".join(missing), file=sys.stderr)
            sys.exit(f"error: unresolved libs in bundle ({exe})")

    # -- tarball -----------------------------------------------------------------
    tarball = DIST / "quire-linux-x86_64.tar.gz"
    if tarball.exists():
        tarball.unlink()
    subprocess.run(["tar", "-czf", str(tarball), "-C", str(DIST), "quire"],
                   check=True)

    size = subprocess.run(["du", "-sh", str(APPDIR), str(tarball)],
                          capture_output=True, text=True).stdout
    print(size)
    print(f"bundle ok: {APPDIR} + {tarball}")


if __name__ == "__main__":
    main()