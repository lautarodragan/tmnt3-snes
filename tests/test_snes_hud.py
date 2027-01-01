"""The status bar on the SNES against the NES while stage 1 scrolls
vertically (the HUD moves between its three places in the nametables,
hud_location_vram; reported on 917a371: the status bar drawn 40-55 lines
too high, or as garbage, while the screen scrolled down).

Stage 1's play (plays.py, VERIFY builds): the play spends logic frames
~25300-31200 in the part of stage 1 that scrolls down and up again
(camera_y moving, the HUD at $2AE0, then $21E0). In that section:

* lag-free machines: every EVERY-th logic frame of the NES's, its status
  bar (NES lines 192-229, 15-bit colour) must have an equal SNES picture
  within SLACK logic frames;
* the normal SNES (it lags there): the right half of the status bar of
  every emulated frame (the logo: the same in every frame, where the left
  half has the score and health of a play that goes its own way once the
  machine lags) must be one the lag-free NES showed in the section, but
  for a few pixels (that play's sprites over it).

About 3 minutes."""
import os

import numpy as np
import pytest

from tools.emu import plays
from tools.snes import emu as snes, sync

START = 24800
END = 32000
EVERY = 25
SLACK = 3
HUD = (192, 230)                # NES lines (190-191 are still the playfield)
RIGHT = 136                     # the logo's columns: x 136-255
SPRITE_PIXELS = 96


class Done(Exception):
    pass


def pictures(machine, rom, keep):
    """{(logic frame, emulated frame): the status bar} for the frames of the
    section that keep(logic frame) wants."""
    c = sync.machine(machine, rom)
    feed = sync.Feeder(c)
    out = {}
    top = HUD[0] - 6 if machine.startswith("snes") else HUD[0]

    def on(cc):
        feed()
        i = feed.started
        if START <= i < END and keep(i):
            im = np.asarray(cc.image().convert("RGB")) >> 3
            out[i, cc.frame_count] = im[top:top + HUD[1] - HUD[0]]
        if i >= END:
            raise Done

    try:
        for _ in plays.run(c, plays.PLAYS["stage1"], every=1 << 30, on_frame=on,
                           start=lambda cc, stage, players, menu:
                           sync.start_game(cc, stage, players, menu, on_frame=on)):
            pass
    except Done:
        pass
    c.close()
    return out


@pytest.fixture(scope="module")
def roms(tmp_path_factory):
    if not os.path.exists(snes.SNES9X):
        pytest.skip("no snes9x core")
    from tools.snes import bench
    nes, sfc = bench.verify_roms(str(tmp_path_factory.mktemp("verify")))
    by_logic = {}
    for (i, _), v in pictures("nes-lagfree", nes, lambda i: True).items():
        by_logic.setdefault(i, v)
    return nes, sfc, by_logic


def test_status_bar_lag_free(roms):
    nes, sfc, a = roms
    b = {}
    for (i, _), v in pictures("snes-lagfree", sfc, lambda i: True).items():
        b.setdefault(i, v)
    bad = []
    for i in range(START, END, EVERY):
        if i not in a:
            continue
        cand = [(int((a[i] != b[j]).any(axis=2).sum()), j) for j in range(i - SLACK, i + SLACK + 1) if j in b]
        best = min(cand)
        if best[0]:
            rows = sorted(set(np.nonzero((a[i] != b[best[1]]).any(axis=2))[0].tolist()))
            bad.append((i, best[0], [HUD[0] + r for r in rows[:4]]))
    assert len(a) > (END - START) - 50
    assert not bad, "logic frame, pixels, NES lines: %s" % bad[:8]


def test_status_bar_lagging(roms):
    nes, sfc, a = roms
    want = [np.frombuffer(w, dtype=a[START].dtype).reshape(a[START][:, RIGHT:].shape)
            for w in {v[:, RIGHT:].tobytes() for v in a.values()}]
    got = pictures("snes", sfc, lambda i: True)
    # (a black status bar: the picture off, a screen load the lagging machine
    # shows a frame longer; up to SPRITE_PIXELS differing: the play's sprites
    # over the status bar, where the lagging play has gone its own way)
    bad = [k for k, v in sorted(got.items())
           if v.any() and min(int((v[:, RIGHT:] != w).any(axis=2).sum()) for w in want) > SPRITE_PIXELS]
    assert len(got) > (END - START) - 50
    assert not bad, "(logic frame, emulated frame) of %d frames: %s" % (len(bad), bad[:8])


HUD_DRAW_STEP = 0x91            # hud_draw_step (src/ram.inc)
HUD_LOCATION = 0x94


def test_status_bar_redraw_keeps_the_picture():
    """The status bar's redraw (hud_draw_step: one row a frame, when the
    vertical scroll takes the camera into another HUD zone) turns rendering
    off in the last IRQ, below the picture, and the NMI turns it back on:
    the NES shows every picture. The SNES showed 5 black frames (reported
    on b0c1169, stage 1's dock): rt_frame_end took the mask at the frame's
    end for the whole picture. The redraw started by hand at stage 1's
    start, where the status bar is (the same tiles drawn again)."""
    sfc = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                       "build", "tmnt3-snes.sfc")
    if not (os.path.exists(snes.SNES9X) and os.path.exists(sfc)):
        pytest.skip("no snes9x core or no build/tmnt3-snes.sfc")
    c = snes.Console(sfc)
    sync.start_game(c, stage=1)
    sync.run_logic(c, 60)
    assert c.peek(HUD_DRAW_STEP) & 0x80
    c.write_ram(HUD_DRAW_STEP, c.peek(HUD_LOCATION) * 8)
    frames = []
    for _ in range(10):
        c.run(1)
        frames.append((c.peek(HUD_DRAW_STEP), len(c.image().getcolors(1 << 16))))
    c.close()
    assert any(step < 0x80 for step, _ in frames)
    assert all(colours > 1 for _, colours in frames), "(hud_draw_step, colours): %s" % frames
