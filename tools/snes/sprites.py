#!/usr/bin/env python3
"""The metasprite shadows of the SNES port's native sprite loop (snes/runtime/
oam.asm, rt_draw_pieces; docs/snes-native.md 9.2).

The game's metasprites (draw_metasprite, banks $10-$13: a count, then per
piece Y offset, tile, attributes, X offset) are read by the SNES build's
sprite loop from a copy of their view with each piece pre-converted, at the
same CPU address in another SNES bank, so that the loop only switches the
data bank. One copy per variant of the loop:

  n    draw_metasprite, not mirrored
  h    draw_metasprite, mirrored (bit 6 of zp_08)
  p    draw_player2_metasprite, not mirrored
  ph   draw_player2_metasprite, mirrored

A piece in a copy, 4 bytes as on the NES:

  +0  the Y offset, as it is
  +1  the tile with bit 0 clear (the top of an 8x16 sprite; the loop ORs in
      bit 6 of zp_1D)
  +2  the SNES object attributes of the NES attributes (oam.asm's
      oam_attr_tab; for p and ph first the player-2 palette: bit 0 set
      where bit 1 is clear). The loop EORs in the table's value of zp_08
      (and $20): the table is affine, T(a ^ b) = T(a) ^ T(b) ^ $20
  +3  the X offset as the NES adds it: mirrored, $F8 - X (h, ph); for p
      plus bit 1 of the attributes (the NES's player-2 loop adds with the
      carry its LSRs leave)

The count bytes and everything that is not a metasprite stay as they are.
The metasprites are the labels metasprite_<set>_<id> of the SNES program's
debug information (every pointer of the four sets' tables that points into
the pair is one); a byte that two of them read in different roles is an
error.

The copies are SNES banks SHADOW_FIRST and up ($80 + n: $8000-$FFFF, the
upper half of 64 KB bank n), in the order of SHADOWS; oam.asm's
shadow_tab names the same banks.
"""
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

SHADOW_FIRST = 17            # (oam.asm: SHADOW_BANK = $80 + 17)
# (view's pair, variant), in bank order
SHADOWS = [((16, 17), "n"), ((16, 17), "h"), ((16, 17), "p"), ((16, 17), "ph"),
           ((18, 19), "n"), ((18, 19), "h")]
SPRITE_VIEWS = {(16, 17): 8, (18, 19): 9}   # (oam.asm: the views of the pairs)


def snes_attr(i):
    """oam.asm's oam_attr_tab."""
    return (i & 0xC0) | ((i & 3) << 1) | (0x20 - ((i & 0x20) >> 1))


def records(dbg):
    """[(pair, CPU address)] of the metasprites in the SNES program's debug
    information (ld65 --dbgfile)."""
    from tools.snes import nesdbg
    info = nesdbg.parse(dbg)
    out = []
    for name, off in info.symbols.items():
        if not name.startswith("metasprite_"):
            continue
        bank = off >> 13
        for pair in SPRITE_VIEWS:
            if bank in pair:
                out.append((pair, (0xA000 if bank == pair[0] else 0xC000) + (off & 0x1FFF)))
    return sorted(out)


def shadow(banks, pair, variant, recs):
    """The 32 KB of a copy ($8000-$FFFF: banks 30, the pair, 31)."""
    img = bytearray(banks[30] + banks[pair[0]] + banks[pair[1]] + banks[31])
    role = {}

    def at(addr):
        return addr - 0x8000

    for p, addr in recs:
        if p != pair:
            continue
        n = img[at(addr)]
        if n == 0:
            raise SystemExit("metasprite at $%04X: no pieces" % addr)
        for k in range(1 + 4 * n):
            a = addr + k
            r = "c" if k == 0 else "ytax"[(k - 1) % 4]
            if role.setdefault(a, r) != r:
                raise SystemExit("metasprite byte $%04X read as %s and %s" % (a, role[a], r))
            if not 0xA000 <= a < 0xE000:
                raise SystemExit("metasprite at $%04X runs out of the pair" % addr)
    src = bytes(img)
    for a, r in role.items():
        if r == "t":
            img[at(a)] = src[at(a)] & 0xFE
        elif r == "a":
            v = src[at(a)]
            if variant in ("p", "ph") and not v & 2:
                v |= 1
            img[at(a)] = snes_attr(v)
        elif r == "x":
            x = src[at(a)]
            if variant in ("h", "ph"):
                x = ((x ^ 0xFF) + 0xF9) & 0xFF
            elif variant == "p":
                c = (src[at(a - 1)] >> 1) & 1
                if c and x == 0x7F:
                    raise SystemExit("metasprite piece at $%04X: X $7F plus the carry" % (a - 3))
                x = (x + c) & 0xFF
            img[at(a)] = x
    return bytes(img)


def all_shadows(banks, views, dbg):
    """[(SNES bank, 32 KB)] for mkrom."""
    for pair, v in SPRITE_VIEWS.items():
        if tuple(views[v]) != pair:
            raise SystemExit("view %d is %s, oam.asm expects the pair %s" % (v, views[v], pair))
    if len(views) > SHADOW_FIRST:
        raise SystemExit("%d views: the sprite shadows start at bank %d" % (len(views), SHADOW_FIRST))
    recs = records(dbg)
    return [(SHADOW_FIRST + i, shadow(banks, pair, var, recs)) for i, (pair, var) in enumerate(SHADOWS)]
