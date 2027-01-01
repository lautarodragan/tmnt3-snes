"""No cumulative drift through the stages: the VERIFY NES against the VERIFY
SNES at normal speed (both lag as they lag), from power-on through the
start of a stage and 1500 logic frames of play (tools/snes/bench.py's
stretch). Per logic frame the SNES's emulated frame less the NES's: after
the boot (the SNES starts about 62 frames later) it may not grow by more
than TOLERANCE frames. A SNES that lags less than the NES (stage 2 in two
players: the NES lags there) passes; one that loses vblanks the NES does not
lose drifts (stage2_wave: stage 2's surfing waves, where the NES lags a
third of its frames, from 1850 logic frames into the play, bench.SKIP; stage 3 lost 14 frames per 100 logic frames before the frame
end's window ran the next NES NMI handler during a full build; stage 3 in
two players drifted +13 in its last 300 logic frames until the native
draw_objects: docs/snes-native.md 9.2). Nor may it grow by more than
TOLERANCE from its lowest point so far: where the NES lags more than the
SNES (stage 2 in two players, the waves), the SNES may not lose those
frames back later where the NES does not lag (a lag of the SNES hidden
behind the NES's own).

    python3 -m pytest tests/test_snes_drift.py
    SNES_DRIFT_PLAYS="stage4 stage5" python3 -m pytest tests/test_snes_drift.py
"""
import os

import pytest

from tools.snes import emu as snes

PLAYS = os.environ.get("SNES_DRIFT_PLAYS", "stage1 stage2 stage2_2p stage2_wave stage3 stage3_2p stage4 stage5 stage6 stage7").split()
FRAMES = 1500
BOOT = 300          # the logic frame the offset is taken at (after the boot)
TOLERANCE = 3       # frames (stage 1: +2 at the story's loads)
KNOWN = {}          # play: the reason it is an expected failure (strict: it fails once it passes)


@pytest.fixture(scope="module")
def roms(tmp_path_factory, rom):
    if not os.path.exists(snes.SNES9X):
        pytest.skip("no snes9x core")
    from tools.snes import bench
    return bench.verify_roms(str(tmp_path_factory.mktemp("drift")))


def logic_frames(console, name):
    """The emulated frame (from power-on) of every logic frame."""
    from tools.emu import game
    from tools.snes import bench
    seq = []
    state = {"frame": 0, "game": console.peek(game.GAME_FRAME)}
    run1 = console.run

    def run(n=1):
        for _ in range(n):
            run1(1)
            state["frame"] += 1
            g = console.peek(game.GAME_FRAME)
            if g != state["game"]:
                state["game"] = g
                seq.append(state["frame"])
    console.run = run
    bench.stretch(console, name, FRAMES)
    return seq


@pytest.mark.parametrize("name", [pytest.param(p, marks=pytest.mark.xfail(reason=KNOWN[p], strict=True))
                                  if p in KNOWN else p for p in PLAYS])
def test_no_drift(name, roms):
    from tools.emu import retro
    from tools.snes import bench
    out = []
    for make, path in ((retro.Console, roms[0]), (snes.Console, roms[1])):
        c = make(path)
        c.feed = bench.feeder(c)
        out.append(logic_frames(c, name))
        c.close()
    nes, sfc = out
    n = min(len(nes), len(sfc))
    assert n > BOOT + FRAMES // 2, (len(nes), len(sfc))
    drift = [sfc[i] - nes[i] for i in range(n)]
    worst = max(range(BOOT, n), key=lambda i: drift[i])
    grown = drift[worst] - drift[BOOT]
    low, rise, rise_at = drift[BOOT], 0, BOOT
    for i in range(BOOT, n):
        low = min(low, drift[i])
        if drift[i] - low > rise:
            rise, rise_at = drift[i] - low, i
    print("%s: offset %+d at logic frame %d, %+d at the end, at most %+d (logic frame %d), "
          "%+d from its lowest (logic frame %d)"
          % (name, drift[BOOT], BOOT, drift[-1] - drift[BOOT], grown, worst, rise, rise_at))
    assert grown <= TOLERANCE, "the SNES drifts %+d frames by logic frame %d" % (grown, worst)
    assert rise <= TOLERANCE, "the SNES drifts %+d frames from its lowest by logic frame %d" % (rise, rise_at)
