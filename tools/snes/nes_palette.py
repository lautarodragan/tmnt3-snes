#!/usr/bin/env python3
"""The NES colours as the reference emulator shows them, for the SNES port's
palette conversion (docs/snes-port.md 3.3).

    python3 -m tools.snes.nes_palette            rewrite snes/runtime/nes_palette.txt

Measured, not copied: each of the 64 colours is written to all 32 entries
of Mesen's palette RAM (harness, no game state involved for those frames)
and read back from the picture. The file has one line per colour index:
`$II RRGGBB`. tools/snes/layout.py turns it into the runtime's 64-entry
BGR15 table (each channel's top 5 bits).
"""
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, ROOT)
OUT = os.path.join(ROOT, "snes", "runtime", "nes_palette.txt")


def measure(rom=None):
    from tools.emu import retro
    from tools.emu.rom import rom_path
    c = retro.Console(rom_path(rom))
    c.run(2)
    out = []
    for i in range(64):
        for _ in range(3):
            c.lib.retro_nes_write(retro.SPACE_PALETTE, 0, bytes([i]) * 32, 32)
            c.run(1)
        if c.palette() != bytes([i]) * 32:
            raise RuntimeError("the game wrote the palette while measuring colour $%02X" % i)
        out.append(c.image().getpixel((128, 120)))
    c.close()
    return out


def load(path=OUT):
    cols = []
    for line in open(path):
        t = line.split()
        if t and not t[0].startswith("#"):
            v = int(t[1], 16)
            cols.append((v >> 16, v >> 8 & 0xFF, v & 0xFF))
    assert len(cols) == 64
    return cols


def bgr15(rgb):
    r, g, b = rgb
    return (r >> 3) | (g >> 3) << 5 | (b >> 3) << 10


def main(argv):
    cols = measure(argv[0] if argv else None)
    with open(OUT, "w") as f:
        f.write("# The 64 NES colours as Mesen shows them (tools/snes/nes_palette.py): index, RGB\n")
        for i, (r, g, b) in enumerate(cols):
            f.write("$%02X %02X%02X%02X\n" % (i, r, g, b))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
