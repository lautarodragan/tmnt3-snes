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
from tools.emu import game
from tools.emu.sync import LAG_FREE, NES_PAD_MAILBOX, NES_RNG_MAILBOX, Stall  # noqa: F401

from . import emu as snes

MACHINES = _nes.MACHINES + ("snes", "snes-bsnes", "snes-lagfree")
SNES_LAG_FREE = {"snes9x_overclock_cycles": "max"}


class Feeder(_nes.Feeder):
    """tools.emu.sync's Feeder for the SNES's mailboxes too, which hold two
    logic frames' RNG and pads (snes/runtime/verify.asm): a logic frame that
    starts late (the one before ran past the vblank) and the next one on time
    can both start within one emulated frame."""

    def _advance(self):
        if getattr(self.c, "verify_base_mailbox", None) is None:
            return super()._advance()
        step = (self.c.peek(game.GAME_FRAME) - self.last) & 0xFF
        self.last = self.last + step & 0xFF
        if step > 4:
            step = 1 if self.started else 0     # (the RAM cleared)
        for _ in range(step):
            if self.on_start:
                self.on_start(self.started)
            self.started += 1

    def pad_source(self):
        pad = super().pad_source()
        if getattr(self.c, "verify_base_mailbox", None) is None:
            return pad
        return bytes(pad) + bytes(self.pads.get(self.started + 1, pad))

    def __call__(self):
        base = getattr(self.c, "verify_base_mailbox", None)
        if base is None:
            return super().__call__()
        self._advance()
        v = [_nes.rng_value(self.started + k) for k in (0, 1)]
        self.c.write_ram(self.rng_address, bytes(b for x in v for b in (x >> 8 & 0xFF, x & 0xFF)))
        self.c.write_ram(base, self.last)

_nes.Feeder = Feeder        # (for tools.emu.sync's own record())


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
