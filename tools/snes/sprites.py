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
shadow_tab names the same banks. The native draw_objects' (NATIVES and
TABLE_BANK, below) follow; TABLE_BANK is a whole 64 KB bank.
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


# The native draw_objects' data (oam.asm, rt_draw_objects): for the variants
# n and h of both views, a bank of pieces in the SNES's own form at the
# metasprite's CPU address (a metasprite's bytes, count and pieces, are its
# own: no byte is read in two roles, so two metasprites share all of their
# bytes or none):
#
#   at +1 + 4 i: the word X | Y << 8 that the loop adds the object's
#     zp_0A | zp_09 << 8 to: X the offset as the NES adds it, Y the offset
#     less 5 (the SNES's first line) and less 1 when X is negative (the
#     add's carry out of X, which a drawn piece with a negative offset
#     always has); then the word tile | attributes, as in the shadows
#     (in the Z40_FIRST copies with bit 6 of the tile set).
#
# and one 64 KB bank (TABLE_BANK) of what draw_metasprite reads per object:
# a record of 16 bytes by m (mirrored: bit 6 of zp_08), the set (0-3) and
# the sprite number, at (m * $400 + set * $100 + number) * 16 (the lower
# 32 KB; sets 0, 1 in view A, 2, 3 in view B; the pointer tables t = set * 2
# + bit 7 of the number, j = the number * 2 & $FF):
#
#   +0   the pointer (a word), as draw_metasprite reads it from the set's
#        tables: set 2's low table at ptrs_metasprites_2 - 2
#   +2   zp_09 (after the NES's sbc zp_1E) for which every piece is drawn,
#        as a range mod 256: its first value, and at +3 its length
#        ((zp_09 - first) & $FF < length; 0: never, also for a pointer
#        that is no metasprite)
#   +4   zp_0A, the same (first, and at +5 the length; a length of 255
#        leaves zp_0A = first + 255 to the general loop)
#   +6   the count of pieces n
#   +7   the pieces' bank (NATIVE_FIRST + view B * 2 + m, as an SNES bank),
#        at +14 the same with bit 6 of the tiles (Z40_FIRST + ...)
#   +8   n * 2 (a word: oam.asm's fast_entry), +10 n * 4, +11 the pair
#        ($30: sets 0, 1; $32: sets 2, 3), +12 n * 8 (a word)
NATIVE_FIRST = 23            # (oam.asm: NAT_BANK = $80 + 23)
NATIVES = [((16, 17), "n"), ((16, 17), "h"), ((18, 19), "n"), ((18, 19), "h")]
NATIVE_MAX = 22              # (oam.asm: FAST_MAX, the pieces of the longest metasprite)
TABLE_BANK = 27              # (oam.asm: TAB_BANK = $C0 + 27, the whole 64 KB bank)
TABLES = ["ptrs_metasprites_0", "ptrs_metasprites_0_80", "ptrs_metasprites_1",
          "ptrs_metasprites_1_80", ("ptrs_metasprites_2", -2), "ptrs_metasprites_2_80",
          "ptrs_metasprites_3", "ptrs_metasprites_3_80"]


def visible_range(ok):
    """The longest run of True in ok (256 values, cyclic): (first, length)."""
    if all(ok):
        raise SystemExit("a metasprite drawn at every zp_09")
    best = (0, 0)
    for first in range(256):
        if ok[first] and not ok[(first - 1) & 0xFF]:
            n = 0
            while ok[(first + n) & 0xFF]:
                n += 1
            best = max(best, (n, first))
    return best[1], best[0]


Z40_FIRST = 28               # (oam.asm: NAT_Z40, 5 banks on: the same with bit 6 of the tiles set)


def native_pieces(shadow_img, pair, recs, z40=False):
    """The pieces' bank (32 KB) of one variant, from its shadow (z40: bit 6
    of the tiles set, draw_metasprite's zp_1D bit 6)."""
    pieces = bytearray(b"\xFF" * 0x8000)
    for p, addr in sorted(set(recs)):
        if p != pair:
            continue
        a = addr - 0x8000
        n = shadow_img[a]
        if n > NATIVE_MAX:
            raise SystemExit("metasprite at $%04X: %d pieces, NATIVE_MAX %d" % (addr, n, NATIVE_MAX))
        pieces[a] = n
        for i in range(n):
            y, t, at, x = shadow_img[a + 1 + 4 * i:a + 5 + 4 * i]
            hi = (y - 5 - (1 if x >= 0x80 else 0)) & 0xFF
            pieces[a + 1 + 4 * i:a + 5 + 4 * i] = bytes([x, hi, t | (0x40 if z40 else 0), at])
    return bytes(pieces)


def header(shadow_img, addr):
    """(zp_09 first, length, zp_0A first, length, count) of the metasprite at
    addr in a shadow."""
    a = addr - 0x8000
    n = shadow_img[a]
    ys = [shadow_img[a + 1 + 4 * i] for i in range(n)]
    xs = [shadow_img[a + 4 + 4 * i] for i in range(n)]
    yf, yl = visible_range([all((y + z) & 0xFF < 0xC0 for y in ys) for z in range(256)])
    lo = max([0] + [0x100 - x for x in xs if x >= 0x80])
    hi = min([0xFF] + [0xFF - x for x in xs if x < 0x80])
    if lo > hi:
        return (0, 0, 0, 0, n)
    return (yf, yl, lo & 0xFF, min(hi - lo + 1, 0xFF), n)


def table_bank(banks, recs, shadows, dbg):
    """TABLE_BANK's 64 KB; shadows: {(pair, variant): 32 KB}."""
    from tools.snes import nesdbg
    syms = nesdbg.parse(dbg).symbols
    out = bytearray(0x10000)
    for t, name in enumerate(TABLES):
        name, delta = name if isinstance(name, tuple) else (name, 0)
        pair = (16, 17) if t < 4 else (18, 19)
        img = bytes(banks[30] + banks[pair[0]] + banks[pair[1]] + banks[31])
        off = syms[name]
        if off >> 13 not in pair:
            raise SystemExit("%s is not in the pair %s" % (name, pair))
        base = (0xA000 if off >> 13 == pair[0] else 0xC000) + (off & 0x1FFF) + delta
        st, half = t >> 1, t & 1
        for j in range(0, 256, 2):
            ptr = img[base + j - 0x8000] | img[base + j + 1 - 0x8000] << 8
            number = half * 0x80 + j // 2
            for m, var in enumerate("nh"):
                at = (m * 0x400 + st * 0x100 + number) * 16
                rec = bytearray(16)
                rec[0:2] = bytes([ptr & 0xFF, ptr >> 8])
                rec[7] = 0x80 + NATIVE_FIRST + (t >= 4) * 2 + m
                rec[14] = 0x80 + Z40_FIRST + (t >= 4) * 2 + m
                rec[11] = 0x30 if t < 4 else 0x32
                if (pair, ptr) in recs:
                    yf, yl, xf, xl, n = header(shadows[(pair, var)], ptr)
                    rec[2:7] = bytes([yf, yl, xf, xl, n])
                    rec[8], rec[10] = n * 2, n * 4
                    rec[12], rec[13] = (n * 8) & 0xFF, (n * 8) >> 8
                out[at:at + 16] = rec
    return bytes(out)


def all_shadows(banks, views, dbg):
    """[(SNES bank, 32 KB)] for mkrom."""
    for pair, v in SPRITE_VIEWS.items():
        if tuple(views[v]) != pair:
            raise SystemExit("view %d is %s, oam.asm expects the pair %s" % (v, views[v], pair))
    if len(views) > SHADOW_FIRST:
        raise SystemExit("%d views: the sprite shadows start at bank %d" % (len(views), SHADOW_FIRST))
    recs = records(dbg)
    out = [(SHADOW_FIRST + i, shadow(banks, pair, var, recs)) for i, (pair, var) in enumerate(SHADOWS)]
    imgs = {sv: out[i][1] for i, sv in enumerate(SHADOWS)}
    for i, (pair, var) in enumerate(NATIVES):
        out.append((NATIVE_FIRST + i, native_pieces(imgs[(pair, var)], pair, recs)))
        out.append((Z40_FIRST + i, native_pieces(imgs[(pair, var)], pair, recs, z40=True)))
    out.append((TABLE_BANK, table_bank(banks, set(recs), imgs, dbg)))
    return out
