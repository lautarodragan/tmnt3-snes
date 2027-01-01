"""The objects and the sprite CHR banks shown in every SNES frame come from
the same NES frame (docs/snes-native.md 9.1, the broken jump poses).

On the NES the NMI hands over the OAM page ($4014) and right after sets
R2-R5 (set_chr_banks, which copies them to chr_banks_1000_lag): what a
frame shows is one such pair, the last full NMI's (a lagged NMI changes
neither: it writes chr_banks_1000_lag again). The SNES runtime prepares
the vblank's queue (the OBJ banks to load, the object buffer to send) at
its frame end, which a lagging frame leaves for the next NMI: the objects
of one NMI with the banks of the one before drew a new pose with the old
pose's tiles (a jump start).

Stage 1 in 1 player with the enemies near (plays.py's stage1, the SNES
lags there) and stage 2 in 2 players (both players' banks change in one
NMI), at normal speed. Only the blocks the visible objects above the status
bar draw from count. A write watch on rt_oam_src and
chr_banks_1000_lag gives the pairs in order: each full NMI's object buffer
and the banks it set; the buffer's content is read at the frame end (it is
not drawn into again while it is the one handed over). Per emulated frame
the objects shown (OAM) and the banks in the OBJ image of the picture's
top (OBSEL's first HDMA entry: one of three images, four 2 KB blocks each,
identified by their 4bpp data) must be one of the pairs, and never one
older than a pair shown before.
"""
import ctypes
import os

import pytest

from tools.emu import plays
from tools.snes import emu as snes

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SFC = os.path.join(ROOT, "build", "tmnt3-snes.sfc")
LBL = os.path.join(os.path.dirname(SFC), "tmnt3-snes.lbl")
CHR_BANKS_1000_LAG = 0x0038     # src/ram.inc
CH_OBSEL = 0x900                # snes/runtime/split.inc: OBSEL's HDMA table in a buffer


def label(name, lbl=LBL):
    for line in open(lbl):
        t = line.split()
        if len(t) == 3 and t[2].lstrip(".") == name:
            return int(t[1], 16)
    raise KeyError(name)


def obj_banks(sfc, lbl):
    """(the 2 KB of 4bpp tiles -> the first bank with them, bank -> that
    first bank): rt_chr_obj, a 3-byte pointer per NES 1 KB bank (HiROM,
    $C0:0000 is the file's start); banks with the same tiles count as one."""
    rom = open(sfc, "rb").read()
    tab = label("rt_chr_obj", lbl) - 0xC00000
    first, canon = {}, {}
    for b in range(256):
        p = int.from_bytes(rom[tab + 3 * b:tab + 3 * b + 3], "little")
        off = p - 0xC00000
        if p < 0xC00000 or off + 2048 > len(rom):
            continue
        canon[b] = first.setdefault(rom[off:off + 2048], b)
    return first, canon


HUD_LINE = 184                  # the status bar's first SNES line (NES 190): its own image


def used_blocks(oam):
    """The OBJ image's blocks (0-3: R2-R5) the visible objects above the
    status bar draw from."""
    out = set()
    for i in range(128):
        x, y, tile, attr = oam[4 * i:4 * i + 4]
        if y + 8 <= HUD_LINE and not (attr & 1):
            out.add(tile >> 6)
    return out


def check(sfc=SFC, lbl=LBL, play="stage1", frames=900, debug=None):
    """The frames whose objects and OBJ banks are not one pair handed over
    (at most 8 of them), and the number of frames checked."""
    src_addr = label("rt_oam_src", lbl) & 0x1FFFF
    front_addr = label("hdma_front", lbl) & 0x1FFFF
    banks_of, canon = obj_banks(sfc, lbl)
    c = snes.Console(sfc)
    L = c.lib
    L.retro_cdl_watch.argtypes = [ctypes.c_uint32, ctypes.c_uint32, ctypes.c_int]
    L.retro_cdl_watch_log.restype = ctypes.c_size_t
    L.retro_cdl_watch_log.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
    L.retro_cdl_watch(src_addr, 2, 1)
    L.retro_cdl_watch(CHR_BANKS_1000_LAG, 4, 1)
    wram = bytearray(c.ram(0, 0x1000))
    state = {"src": None, "pending": []}
    pairs = []              # (content, banks), in the order of the NMIs
    index = {}              # content -> its indices in pairs
    shown = []              # per frame: (content, banks) shown

    def on(cc):
        n = L.retro_cdl_watch_log(None, 0)
        buf = (ctypes.c_uint32 * (4 * n))()
        L.retro_cdl_watch_log(buf, n)
        L.retro_cdl_watch_clear()
        for i in range(n):
            off, size, val = buf[4 * i + 1] & 0xFFFFFF, buf[4 * i + 1] >> 24, buf[4 * i + 2]
            if off + max(1, size) > len(wram):
                continue            # (a watch another test in this process left on)
            for k in range(max(1, size)):
                wram[off + k] = (val >> (8 * k)) & 0xFF
            if src_addr in range(off, off + max(1, size)) or src_addr + 1 in range(off, off + max(1, size)):
                state["src"] = wram[src_addr] | wram[src_addr + 1] << 8
            if off + max(1, size) - 1 >= CHR_BANKS_1000_LAG + 3 >= off:
                # (set_chr_banks writes byte 3 last)
                state["pending"].append((state["src"], bytes(
                    canon.get(x, x) for x in wram[CHR_BANKS_1000_LAG:CHR_BANKS_1000_LAG + 4])))
        now = int.from_bytes(cc.ram(src_addr, 2), "little")
        content = bytes(cc.ram(now, 544))
        for src, b in state["pending"]:
            if src == now:
                index.setdefault(content, []).append(len(pairs))
                pairs.append((content, b))
        state["pending"] = []
        vram = cc.vram()
        front = int.from_bytes(cc.ram(front_addr, 2), "little")
        base = (cc.ram(front + CH_OBSEL + 1, 1)[0] & 7) * 0x4000
        blocks = [banks_of.get(vram[base + 2048 * k:base + 2048 * (k + 1)]) for k in range(4)]
        shown.append((bytes(cc.oam())[:544], None if None in blocks else bytes(blocks)))

    p = plays.PLAYS[play]
    p = plays.Play(p.name, p.stage, frames, p.seed, players=p.players, aim=True)
    for _ in plays.run(c, p, every=1 << 30, on_frame=on):
        pass
    c.close()
    if debug is not None:
        debug.update(pairs=pairs, index=index, shown=shown)
    bad, last, checked = [], -1, 0
    for f, (oam, blocks) in enumerate(shown[200:], 200):     # (from the stage on)
        if blocks is None or not pairs:
            continue
        used = used_blocks(oam)
        hs = [h for h in index.get(oam, []) if all(pairs[h][1][k] == blocks[k] for k in used)]
        later = [h for h in hs if h >= last]
        if not later:
            bad.append((f, blocks.hex(), sorted(used), [pairs[h][1].hex() for h in index.get(oam, [])[-3:]]))
            continue
        checked += 1
        last = min(later)
    return bad[:8], checked


@pytest.mark.parametrize("play,frames", [("stage1", 900), ("stage2_2p", 1200)])
def test_objects_and_obj_banks_together(play, frames):
    if not os.path.exists(snes.SNES9X) or not os.path.exists(SFC):
        pytest.skip("no snes9x core or no build/tmnt3-snes.sfc")
    bad, checked = check(play=play, frames=frames)
    assert checked > 400, "too few frames checked: %d" % checked
    assert not bad, "frames showing objects with the OBJ banks of another NES frame: %s" % bad
