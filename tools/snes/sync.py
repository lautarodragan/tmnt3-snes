"""The disassembly's tools/emu/sync.py (running machines in step by the
game's logic frames) with the SNES machines added (docs/snes-port.md, 5.2):

    snes          the SNES port (build/tmnt3-snes.sfc) in snes9x
    snes-bsnes    the same in bsnes
    snes-lagfree  the SNES build in snes9x with its CPU overclocked ("max"):
                  no lagged frame where the NES lag-free machine has none

Everything else is tools.emu.sync's; a VERIFY SNES build's mailboxes are the
runtime's (tools/snes/emu.py: Console.rng_mailbox, verify_pad_mailbox).
"""
from tools.emu.sync import *  # noqa: F401,F403
from tools.emu import sync as _nes
from tools.emu.sync import LAG_FREE, NES_PAD_MAILBOX, NES_RNG_MAILBOX, Stall  # noqa: F401

from . import emu as snes

MACHINES = _nes.MACHINES + ("snes", "snes-bsnes", "snes-lagfree")
SNES_LAG_FREE = {"snes9x_overclock_cycles": "max"}


def machine(name, rom=None):
    """A fresh Console for one of MACHINES (rom: the NES or SNES ROM)."""
    if name == "snes":
        return snes.Console(rom)
    if name == "snes-lagfree":
        return snes.Console(rom, options=SNES_LAG_FREE)
    if name == "snes-bsnes":
        return snes.Console(rom, core=snes.BSNES)
    if name in _nes.MACHINES:
        return _nes.machine(name, rom)
    raise ValueError("unknown machine %s (%s)" % (name, ", ".join(MACHINES)))
