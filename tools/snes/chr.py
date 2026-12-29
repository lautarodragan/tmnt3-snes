#!/usr/bin/env python3
"""NES CHR to SNES 2bpp tiles (docs/snes-port.md, 3.4).

An NES tile is 16 bytes: the 8 rows of bit plane 0, then the 8 rows of
plane 1. An SNES 2bpp tile is the same 16 bytes interleaved by row: plane 0
and plane 1 of row 0, then of row 1, and so on. The pixels are unchanged.

    python3 -m tools.snes.chr assets/chr/chr_00.bin build/snes/chr_00.2bpp
"""
import sys


def to_snes_2bpp(data):
    if len(data) % 16:
        raise ValueError("not a whole number of tiles: %d bytes" % len(data))
    out = bytearray(len(data))
    for t in range(0, len(data), 16):
        for row in range(8):
            out[t + 2 * row] = data[t + row]
            out[t + 2 * row + 1] = data[t + 8 + row]
    return bytes(out)


def main(argv):
    if len(argv) != 2:
        raise SystemExit("usage: python3 -m tools.snes.chr IN.bin OUT.2bpp")
    with open(argv[0], "rb") as f:
        data = f.read()
    with open(argv[1], "wb") as f:
        f.write(to_snes_2bpp(data))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
