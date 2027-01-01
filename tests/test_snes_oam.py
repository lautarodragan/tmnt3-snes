"""The sprites shown in every SNES frame are those of the last complete
NES frame (the OAM page of the game's last $4014), never the objects the
game is still drawing (docs/snes-native.md 4: two object buffers, the
drawing in one, the vblank's DMA from the other).

Stage 1 in 1 player with the enemies near (plays.py's stage1): the SNES
lags there, and a frame end left for the next NMI once showed the buffer
the next NES frame was drawing into (Leo's jumps went forward a frame and
back). Per emulated frame: the buffer handed over at the last $4014
(rt_oam_src, frozen until the next one) is kept; the displayed OAM must be
one of those, and never one last handed over before another shown earlier.
"""
import os

import pytest

from tools.emu import plays
from tools.snes import emu as snes

SFC = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "build", "tmnt3-snes.sfc")
LBL = os.path.join(os.path.dirname(SFC), "tmnt3-snes.lbl")


def label(name):
    for line in open(LBL):
        t = line.split()
        if len(t) == 3 and t[2].lstrip(".") == name:
            return int(t[1], 16) & 0x1FFFF
    raise KeyError(name)


def test_displayed_sprites_are_complete():
    if not os.path.exists(snes.SNES9X) or not os.path.exists(SFC):
        pytest.skip("no snes9x core or no build/tmnt3-snes.sfc")
    src_addr = label("rt_oam_src")
    c = snes.Console(SFC)
    handed = {}             # OAM content -> the frames it was the handed-over page
    seen = []               # per frame: the frames the shown content was handed over

    def on(cc):
        src = int.from_bytes(cc.ram(src_addr, 2), "little")
        handed.setdefault(bytes(cc.ram(src, 544)), []).append(len(seen))
        seen.append(list(handed.get(bytes(cc.oam())[:544], [])))

    p = plays.PLAYS["stage1"]
    p = plays.Play(p.name, p.stage, 900, p.seed, players=1, aim=True)
    for _ in plays.run(c, p, every=1 << 30, on_frame=on):
        pass
    c.close()
    # (the same page can be handed over more than once: a still picture with
    # the draw order of the same parity; the earliest handover not older
    # than the last shown is taken)
    bad, last = [], -1
    for f, hs in enumerate(seen[200:], 200):     # (from the stage on)
        later = [h for h in hs if h >= last]
        if not later:
            bad.append((f, hs[-4:], last))
            continue
        last = min(later)
    assert not bad, "frames showing objects not handed over, or older than shown before: %s" % bad[:8]
