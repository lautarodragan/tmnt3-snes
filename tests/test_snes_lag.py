"""No slowdown in one player (tools/snes/lag.py): the VERIFY SNES at normal
speed against the VERIFY NES without lag, the same pads and RNG by logic frame,
from power-on into a stage. Every lag frame of the SNES (an emulated frame that
starts no logic frame: what Mesen counts) that the original does not have by
design is real lag, and the play may have none; outside it (the screens before
the stage) the stage's load costs LOADS. Nor may the play repeat a picture (a
vblank without a new one) more than `late` times: a frame whose work runs
past the vblank is made up for by the next one (snes/runtime/nmi.asm,
rt_late), but its picture comes a vblank late.

stage2_wave goes into stage 2's surfing waves, up to 12 enemies: the heaviest
of the game. The whole game (about an hour): docs/snes-native.md 9.5.

    SNES_LAG_PLAYS="stage4 stage5" SNES_LAG_FRAMES=10000 python3 -m pytest -s tests/test_snes_lag.py
"""
import os

import pytest

from tools.snes import emu as snes

PLAYS = os.environ.get("SNES_LAG_PLAYS", "stage1 stage2_wave stage3").split()
FRAMES = int(os.environ.get("SNES_LAG_FRAMES", "2300"))
LOADS = 1           # the stage's load (logic frame 1380: two screens, two frames' work)
WRONG = 2
LATE = {"stage1": 0, "stage2_wave": 4, "stage3": 10}


@pytest.fixture(scope="module")
def roms(tmp_path_factory, rom, core):
    if not os.path.exists(snes.SNES9X):
        pytest.skip("no snes9x core")
    from tools.snes import bench
    return bench.verify_roms(str(tmp_path_factory.mktemp("lag")))


@pytest.mark.parametrize("name", PLAYS)
def test_no_lag_in_one_player(name, roms):
    from tools.snes import lag
    r = lag.census(roms[0], roms[1], name, FRAMES)
    tag = r["run"]["tag"]
    play = [e for e in r["events"] if lag.playing(e[2])]
    late = [i for i in r["late"] if lag.playing(tag[i])]
    print("%s: %d logic frames, lag %d (the NES %d), loads %d, real %s, late pictures in the play %d, load %.1f%%"
          % (name, r["logic"], r["lag"], r["nes_lag"], r["loads"], r["events"], len(late), r["mean"]))
    assert r["diverged"] is None, "the games differ from logic frame %s" % r["diverged"]
    assert not play, play
    assert r["real"] <= LOADS, r["events"]
    assert len(late) <= LATE.get(name, 30), late


@pytest.mark.parametrize("name", [p for p in PLAYS if p != "stage1"])
def test_the_pictures_are_those_without_lag(name, roms):
    """Every picture shown at normal speed is one that the SNES without lag
    (overclocked) shows about then: a frame late at times, never a torn or a
    wrong one. (WRONG: pictures that the overclocked run is the one to miss.)"""
    from tools.snes import lag
    script = lag.nes_run(roms[0], name, FRAMES)
    wrong = lag.wrong_pictures(lag.pictures(roms[1], name, script), lag.pictures(roms[1], name, script, lagfree=True))
    print("%s: pictures not shown without lag, at logic frames %s" % (name, wrong))
    assert len(wrong) <= WRONG, wrong
