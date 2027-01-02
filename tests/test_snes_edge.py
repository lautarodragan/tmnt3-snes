"""The column entering at the right while the screen scrolls (docs/
snes-native.md 9.4): from its first pixel, the map's tiles and palettes.

The NES writes a map column with 4 of its pixels in the picture and its
palettes with 8, so what shows there until then is the column that leaves at
the left, or the new tiles in the old palettes. tools/snes/edge.py reads what
the SNES's picture was drawn from (HDMA scroll, tilemap in VRAM) in every
emulated frame and compares the edge with the area's map. About a minute."""
import os

import pytest

from tools.emu import plays
from tools.snes import edge, emu as snes, sync

PAUSED, PAUSE_STEP = 0x45, 0x48     # game_paused, pause_step (src/ram.inc)
NMI_BUSY, PPU_QUEUE_END, PPU_QUEUE = 0x24, 0x26, 0x0300


@pytest.fixture(scope="module")
def roms(tmp_path_factory):
    if not os.path.exists(snes.SNES9X):
        pytest.skip("no snes9x core")
    from tools.snes import bench
    return bench.verify_roms(str(tmp_path_factory.mktemp("verify")))


@pytest.mark.parametrize("play,machine,frames,least", [
    ("stage1", "snes-lagfree", 900, 150), ("stage3", "snes", 1200, 250), ("stage5", "snes", 900, 250),
    ("attract", "snes", 2900, 100)])
def test_entering_column(roms, play, machine, frames, least):
    sc = edge.scan(machine, roms[1], play, frames)
    print(sc.report())
    assert sc.frames >= least, "the play scrolls less than expected: " + sc.report()
    assert sc.bad_frames == 0, sc.report()
    assert sc.prev[1:] == [0, 0], sc.report()


def test_the_nes_shows_it_wrong(roms):
    """The scan sees what it is for: the NES's own pictures."""
    sc = edge.scan("nes-lagfree", roms[0], "stage5", 900)
    assert sc.bad_frames > sc.frames / 2
    assert set(sc.tile) == {1, 2, 3, 9, 10, 11}      # (camera X mod 16: until the 4th pixel)
    assert set(sc.pal) >= {4, 5, 6, 7} and max(sc.pal) == 7      # (until the 8th of a 16-pixel block)


def test_every_direction(roms):
    """The game's debug free scroll (pause_step 3: the pad moves the camera 4
    pixels a frame): left, up, down and diagonally, in stage 7's map of 3
    screens' height."""
    c = sync.machine("snes-lagfree", roms[1])
    feed = sync.Feeder(c)
    sc = edge.Scan(c, True)

    def on(cc):
        feed()
        sc()
    sync.start_game(c, stage=7, on_frame=on)
    sync.run_logic(c, 60, on)
    sync.press_logic(c, "start", frames=3, after=5, on_frame=on)
    assert c.peek(PAUSED) == 1
    c.write_ram(PAUSE_STEP, 3)
    seen = set()
    for move, n in (("right", 100), ("left", 60), ("up", 60), ("up right", 60), ("down left", 80), ("down", 50),
                    ("right", 40)):
        c.hold("b", *move.split())                  # (B: scroll_mode 4, every direction)
        sync.run_logic(c, n, on)
        seen.add((c.peek16(edge.CAMERA_X), c.peek16(edge.CAMERA_Y)))
    c.close()
    assert len(seen) == 7, seen
    assert sc.frames > 200
    assert sc.bad_frames == 0, sc.report()
    assert sc.prev[1:] == [0, 0], sc.report()


def test_what_the_game_draws_over_the_column_comes_back(roms):
    """A tile the game draws in the entering column (a broken wall) is under
    the map's while the column enters, and in VRAM once it is in: VRAM is the
    nametable shadow again."""
    c = sync.machine("snes-lagfree", roms[1])
    feed = sync.Feeder(c)
    labels = {n: snes.runtime_label(n) for n in ("e_vc",)}
    TILEMAP = 0x2000
    done = []

    def on(cc):
        feed()
        x = cc.peek16(edge.CAMERA_X)
        if cc.peek(edge.PLAY_STATE) != 14 or cc.peek(edge.GAME_MODE) != 6 or cc.peek(NMI_BUSY):
            return
        if not done and x > 40 and x & 15 == 5:
            # one string more in the queue: $77 in row 10 of the column
            col = cc.peek16(labels["e_vc"]) & 31
            at = 0x2000 + 10 * 32 + col
            end = cc.peek(PPU_QUEUE_END)
            cc.write_ram(PPU_QUEUE + end, bytes([1, at & 0xFF, at >> 8, 0x77, 0xFF, 0]))
            done.append((x, col))
        elif done and len(done) == 1 and x >= done[0][0] + 12:
            a = (10 * 32 + done[0][1]) * 2
            done.append((cc.ram(TILEMAP + a, 2), cc.read(snes.SPACE_VRAM, 0x3000 + a, 2)))
    p = plays.PLAYS["stage5"]
    for _ in plays.run(c, plays.Play(p.name, p.stage, 900, p.seed, aim=p.aim), every=1 << 30, on_frame=on,
                       start=lambda cc, stage, players, menu: sync.start_game(cc, stage, players, menu, on_frame=on)):
        pass
    c.close()
    assert len(done) == 2, done
    shadow, vram = done[1]
    assert shadow[0] == 0x77, done      # (the game's RAM took it)
    assert vram == shadow, done
