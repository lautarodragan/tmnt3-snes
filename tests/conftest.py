"""pytest configuration of the SNES port's suite.

    python3 -m pytest tests                       # with ../tmnt3-disassembly
    TMNT3_DISASM=path python3 -m pytest tests     # another disassembly checkout

The disassembly (tools/snes/disasm.py) gives the NES ROM (its byte-identical
build, or $TMNT3_ROM), the Mesen core (`make -C $TMNT3_DISASM cores`) and
tools.emu. Without the ROM or a core the emulator tests are skipped, not
failed: no ROM is ever committed.
"""
import os
import sys

import pytest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

import tools.snes  # noqa: E402,F401  (puts the disassembly on sys.path)
from tools.snes import disasm  # noqa: E402

disasm.require()

from tools.emu import retro              # noqa: E402
from tools.emu import rom as rommod      # noqa: E402


def pytest_addoption(parser):
    parser.addoption("--rom", default=None,
                     help="NES ROM (default: $TMNT3_ROM, else the disassembly's build/tmnt3.nes or rom/tmnt3.nes)")
    parser.addoption("--core", default=None,
                     help="NES libretro core (default: $TMNT3_CORE, else the disassembly's build/cores/mesen_libretro.so)")


@pytest.fixture(scope="session")
def rom(request):
    try:
        return rommod.rom_path(request.config.getoption("--rom"))
    except SystemExit as e:
        pytest.skip(str(e))


@pytest.fixture(scope="session")
def core(request):
    path = request.config.getoption("--core") or retro.default_core()
    if not os.path.exists(path):
        pytest.skip("no libretro core at %s (make -C $TMNT3_DISASM cores)" % path)
    return path
