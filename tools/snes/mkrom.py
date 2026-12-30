#!/usr/bin/env python3
"""Assembles the SNES port's ROM, build/tmnt3-snes.sfc (docs/snes-port.md,
3.2 and 4.1): HiROM, FastROM.

    python3 -m tools.snes.mkrom --prg build/tmnt3.nes --views snes/views.txt \\
        --runtime build/snes/runtime.bin --out build/tmnt3-snes.sfc

Inputs:
  --prg      the NES-shaped program: an iNES file (its 256 KB of PRG, 32
             banks of 8 KB at their home windows). Milestone 0 uses the NES
             build itself; from the src/hw.inc pass on, the -D SNES build of
             the same sources.
  --views    snes/views.txt (tools/snes/views.py): view i is (A, C).
  --runtime  ld65's output for snes/snes.cfg: RUNTIME (32 KB, $C0:0000)
             followed by VIEWTAIL (256 bytes, $FF00-$FFFF of bank 31) and
             RUNTIME2 (32 KB, $DF:0000: more of the runtime's code, the
             lower half of bank $DF).

Layout: SNES bank $80+i ($C0+i) is 64 KB of ROM at offset i * $10000. Its
upper half ($80+i:8000-FFFF) is view i: bank 30, bank A, bank C, bank 31
with VIEWTAIL laid over it. Its lower half ($C0+i:0000-7FFF) is runtime
space: bank $C0's is RUNTIME, those of $C1 and up the runtime's data
(--layout: build/snes/layout.json, tools/snes/layout.py), $DF's RUNTIME2. The ROM is
padded with $FF to a power of two.

VIEWTAIL's $FF bytes keep bank 31's; any other byte replaces it, and may
only fall on a $FF byte of bank 31 or an equal byte: the overlay never
changes what the game reads. The reset vector ($FFFC-$FFFD) is always
VIEWTAIL's: the SNES starts in the runtime, not in the NES reset handler. The header's
ROM size ($FFD7) and checksum ($FFDC-$FFDF) are set here, the same in
every view.

--sprites puts the metasprite shadows of the native sprite loop in the
upper halves of banks 17 and up, and the native draw_objects' tables in a
whole bank (tools/snes/sprites.py).

--map writes a listing: ROM offset and SNES address of every view and bank.
"""
import argparse
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, ROOT)

from tools.snes.views import read_views  # noqa: E402

BANK = 0x2000
TAIL = 0xFF00               # VIEWTAIL's CPU address
RESET_VECTOR = (0xFFFC, 0xFFFD)
RUNTIME_SIZE = 0x8000
RUNTIME2_BANK = 0x1F        # (snes/snes.cfg: RUNTIME2 at $DF:0000)


def load_prg(path):
    data = open(path, "rb").read()
    if data[:4] != b"NES\x1a":
        raise SystemExit("%s: not an iNES file" % path)
    prg = data[16:16 + data[4] * 0x4000]
    if len(prg) != 32 * BANK:
        raise SystemExit("%s: %d bytes of PRG, 256 KB expected" % (path, len(prg)))
    return [prg[i * BANK:(i + 1) * BANK] for i in range(32)]


def overlay_tail(bank31, tail):
    out = bytearray(bank31)
    base = TAIL - 0xE000
    for i, v in enumerate(tail):
        addr = TAIL + i
        old = out[base + i]
        if addr not in RESET_VECTOR and (v == 0xFF or v == old):
            continue
        if old != 0xFF and addr not in RESET_VECTOR:
            raise SystemExit("VIEWTAIL would change bank 31 at $%04X ($%02X -> $%02X)" % (addr, old, v))
        out[base + i] = v
    return out


def build(banks, views, runtime, layout_items=None, shadows=()):
    if len(runtime) != 2 * RUNTIME_SIZE + 0x100:
        raise SystemExit("runtime: %d bytes, %d expected (snes/snes.cfg)" % (len(runtime), 2 * RUNTIME_SIZE + 0x100))
    tail = runtime[RUNTIME_SIZE:RUNTIME_SIZE + 0x100]
    runtime2 = runtime[RUNTIME_SIZE + 0x100:]
    b31 = overlay_tail(banks[31], tail)
    nbanks = max([RUNTIME2_BANK + 1, len(views)] + [b + 1 for b, _ in shadows])
    size = 0x10000
    while size < nbanks * 0x10000:
        size *= 2
    rom = bytearray(b"\xFF" * size)
    rom[0:RUNTIME_SIZE] = runtime[:RUNTIME_SIZE]
    rom[RUNTIME2_BANK * 0x10000:RUNTIME2_BANK * 0x10000 + RUNTIME_SIZE] = runtime2
    # ROM size in the header: 2^n KB
    kb, n = size // 1024, 0
    while (1 << n) < kb:
        n += 1
    b31[0xFFD7 - 0xE000] = n
    b31[0xFFDC - 0xE000:0xFFE0 - 0xE000] = b"\xFF\xFF\x00\x00"
    if layout_items:
        from tools.snes import layout
        end = max(it["offset"] + it["size"] for it in layout_items)
        while size < end:
            size *= 2
            rom += b"\xFF" * (size - len(rom))
        for it in layout_items:
            if it["offset"] & 0xFFFF >= 0x8000 or it["offset"] < 0x10000:
                raise SystemExit("layout data outside the lower halves of banks $C1 and up")
            if it["offset"] >> 16 == RUNTIME2_BANK:
                raise SystemExit("layout data in RUNTIME2's bank")
        layout.place_all(rom, layout_items)
        kb, n = size // 1024, 0
        while (1 << n) < kb:
            n += 1
        b31[0xFFD7 - 0xE000] = n
    for i, (a, c) in enumerate(views):
        base = i * 0x10000 + 0x8000
        for w, data in enumerate((banks[30], banks[a], banks[c], b31)):
            rom[base + w * BANK:base + (w + 1) * BANK] = data
    for b, data in shadows:
        if len(data) == 0x10000:            # (a whole bank: its lower half must be free)
            if b * 0x10000 < max([0] + [it["offset"] + it["size"] for it in layout_items or []]):
                raise SystemExit("bank $%02X: the runtime's data is there" % b)
            rom[b * 0x10000:(b + 1) * 0x10000] = data
        else:
            rom[b * 0x10000 + 0x8000:(b + 1) * 0x10000] = data
    total = sum(rom) & 0xFFFF
    for i in range(len(views)):
        at = i * 0x10000 + 0xFFDC
        rom[at:at + 4] = bytes([~total & 0xFF, (~total >> 8) & 0xFF, total & 0xFF, total >> 8])
    return bytes(rom), total


def listing(views, size):
    lines = ["# build/tmnt3-snes.sfc: %d KB, %d views (tools/snes/mkrom.py)" % (size // 1024, len(views)),
             "# view  SNES bank  ROM offset  $8000 $A000 $C000 $E000"]
    for i, (a, c) in enumerate(views):
        lines.append("view %3d  $%02X/$%02X    $%06X     %5d %5d %5d %5d" % (
            i, 0x80 + i, i, i * 0x10000 + 0x8000, 30, a, c, 31))
    lines.append("runtime   $C0:0000    $000000")
    return "\n".join(lines) + "\n"


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--prg", required=True)
    ap.add_argument("--views", default=os.path.join(ROOT, "snes", "views.txt"))
    ap.add_argument("--runtime", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--map")
    ap.add_argument("--layout", help="build/snes/layout.json: the runtime's data (tools/snes/layout.py)")
    ap.add_argument("--sprites", metavar="DBG",
                    help="the program's ld65 debug file: the metasprite shadows (tools/snes/sprites.py)")
    args = ap.parse_args(argv)
    banks = load_prg(args.prg)
    views, _ = read_views(args.views)
    if len(views) > 64:
        raise SystemExit("%d views: more than the 64 FastROM banks" % len(views))
    runtime = open(args.runtime, "rb").read()
    items = None
    if args.layout:
        import json
        items = json.load(open(args.layout))
    shadows = ()
    if args.sprites:
        from tools.snes import sprites
        shadows = sprites.all_shadows(banks, views, args.sprites)
    rom, total = build(banks, views, runtime, items, shadows)
    with open(args.out, "wb") as f:
        f.write(rom)
    if args.map:
        with open(args.map, "w") as f:
            f.write(listing(views, len(rom)))
    print("%s: %d KB, %d views, checksum $%04X" % (args.out, len(rom) // 1024, len(views), total))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
