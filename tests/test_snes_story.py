"""The story before stage 1 (a new game, no input: the beach, the TV with
April, Shredder, Manhattan lifted out of the sea) on the SNES against the
NES, picture by picture: every 20th logic frame of the NES's has an equal
SNES picture (15-bit colour, NES lines 6-229) within 4 logic frames (the
SNES lags a frame or two at some screen loads, the NES at others). Its IRQ
handlers (irq_story_chr, sub_1FF151, sub_1FF466, sub_1FF4C6) are the ones
the plays never reach; a split a line off shows here.

VERIFY builds (tools/snes/bench.py), lag-free machines, ~1 minute."""
import os

import numpy as np
import pytest

from tools.emu import game
from tools.snes import emu as snes, sync

STORY = 2700
EVERY = 20
SLACK = 4


def pictures(machine, rom, keep):
    c = sync.machine(machine, rom)
    feed = sync.Feeder(c)

    def on(cc):
        feed()

    while (c.peek(game.GAME_MODE), c.peek(game.GAME_SUBMODE)) != (2, 3):
        sync.run_logic(c, 1, on)
    sync.press_logic(c, "start", frames=3, after=200, on_frame=on)
    sync.press_logic(c, "start", frames=3, after=10, on_frame=on)
    out = {}
    for i in range(STORY):
        sync.run_logic(c, 1, on)
        if keep(i):
            im = np.asarray(c.image().convert("RGB")) >> 3
            out[i] = im if machine.startswith("snes") else im[6:230]
    c.close()
    return out


def test_story_matches_the_nes(tmp_path):
    if not os.path.exists(snes.SNES9X):
        pytest.skip("no snes9x core")
    from tools.snes import bench
    nes, sfc = bench.verify_roms(str(tmp_path))
    a = pictures("nes-lagfree", nes, lambda i: i % EVERY == 0)
    b = pictures("snes-lagfree", sfc, lambda i: min(i % EVERY, EVERY - i % EVERY) <= SLACK)
    bad = []
    for i, pa in sorted(a.items()):
        best = min((int((pa != b[j]).any(axis=2).sum()), j) for j in range(i - SLACK, i + SLACK + 1) if j in b)
        if best[0]:
            rows = sorted(set(np.nonzero((pa != b[best[1]]).any(axis=2))[0].tolist()))
            bad.append((i, best[0], rows[:6]))
    assert not bad, "logic frame, pixels, NES lines - 6: %s" % bad[:8]
