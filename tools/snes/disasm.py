"""Where the NES disassembly is, and what the SNES build takes from it
(README: How the build uses the disassembly).

The SNES port is built from a checkout of lautarodragan/tmnt3-disassembly:
$TMNT3_DISASM, else ../tmnt3-disassembly next to this repository. The
disassembly knows nothing of the port; this repository takes from it

  * src/ and assets/: the game, copied to build/snes/src with the port's
    changes applied (snes/patches/, tools/snes/patch_src.py) and assembled
    there with snes/include/ (hw.inc) ahead of it;
  * build/tmnt3.nes: its byte-identical NES build (`make -C $TMNT3_DISASM`);
  * cdl/tmnt3.cdl: the code/data log the view set is computed from;
  * tools/emu/: the libretro harness (Mesen, the plays), imported as
    tools.emu (tools/ is a namespace package over both repositories:
    tools/snes/__init__.py puts the disassembly on sys.path).

disassembly.ref pins the disassembly commit this repository is known to
build from; CI checks out exactly that commit.

    python3 -m tools.snes.disasm            where it is, its commit, the ref
    python3 -m tools.snes.disasm --check    fail unless HEAD is the ref, clean
"""
import argparse
import os
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
DISASM = os.path.abspath(os.environ.get("TMNT3_DISASM") or os.path.join(ROOT, "..", "tmnt3-disassembly"))
REF_FILE = os.path.join(ROOT, "disassembly.ref")

SRC = os.path.join(DISASM, "src")
ASSETS = os.path.join(DISASM, "assets")
CDL = os.path.join(DISASM, "cdl", "tmnt3.cdl")
NES_CFG = os.path.join(SRC, "tmnt3.cfg")
NES_ROM = os.path.join(DISASM, "build", "tmnt3.nes")

BUILD = os.path.join(ROOT, "build", "snes")
PROGRAM_SRC = os.path.join(BUILD, "src")          # src/ with snes/patches/ applied
INCLUDE = os.path.join(ROOT, "snes", "include")   # the SNES hw.inc, hw_stubs.inc
PATCHES = os.path.join(ROOT, "snes", "patches")
PROGRAM_CFG = os.path.join(ROOT, "snes", "program.cfg")


def require():
    """Exits with a hint when there is no disassembly checkout."""
    if not os.path.exists(os.path.join(SRC, "main.asm")):
        raise SystemExit("no disassembly at %s: clone lautarodragan/tmnt3-disassembly there "
                         "or set TMNT3_DISASM (README)" % DISASM)
    return DISASM


def ref():
    """The pinned disassembly commit (disassembly.ref's first word)."""
    with open(REF_FILE) as f:
        for line in f:
            line = line.split("#", 1)[0].strip()
            if line:
                return line
    raise SystemExit("%s: no commit" % REF_FILE)


def _git(*args):
    return subprocess.run(["git", "-C", DISASM] + list(args), capture_output=True, text=True,
                          check=True).stdout.strip()


def head():
    """The disassembly's HEAD commit and whether its tree has changes:
    (sha, dirty), or (None, False) without git."""
    try:
        sha = _git("rev-parse", "HEAD")
        dirty = bool(_git("status", "--porcelain", "--untracked-files=no"))
    except (OSError, subprocess.CalledProcessError):
        return None, False
    return sha, dirty


def matches_ref():
    """True when the disassembly checkout is the pinned commit, unchanged."""
    sha, dirty = head()
    return sha is not None and not dirty and sha.startswith(ref())


def nes_ca65(obj, defines=(), debug=True):
    """ca65 arguments for the disassembly's NES build, as its Makefile does
    (run from any directory: the paths are absolute)."""
    cmd = ["ca65"] + (["-g"] if debug else []) + ["-I", SRC, "--bin-include-dir", ASSETS]
    for d in defines:
        cmd += ["-D", d]
    return cmd + ["-o", obj, os.path.join(SRC, "main.asm")]


def program_ca65(obj, defines=(), debug=True):
    """ca65 arguments for the SNES program: the patched copy of src/
    (build/snes/src, `make build/snes/src/main.asm`), snes/include/ for the
    files the copy leaves out (hw.inc), build/snes/ (rt_symbols.inc) and
    snes/ (irq_sites.inc)."""
    cmd = ["ca65"] + (["-g"] if debug else []) + [
        "-I", PROGRAM_SRC, "-I", INCLUDE, "-I", BUILD, "-I", os.path.join(ROOT, "snes"),
        "--bin-include-dir", ASSETS]
    for d in defines:
        cmd += ["-D", d]
    return cmd + ["-o", obj, os.path.join(PROGRAM_SRC, "main.asm")]


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--check", action="store_true", help="fail unless the checkout is the pinned commit, unchanged")
    args = ap.parse_args(argv)
    require()
    sha, dirty = head()
    print("disassembly: %s" % DISASM)
    print("HEAD:        %s%s" % (sha or "(no git)", " (changes)" if dirty else ""))
    print("ref:         %s" % ref())
    if args.check and not matches_ref():
        print("the checkout is not disassembly.ref (or has changes)", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
