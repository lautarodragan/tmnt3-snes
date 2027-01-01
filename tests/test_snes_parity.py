"""The long parity test (opt-in: SNES_PARITY=1, a few minutes): the lag-free
NES against the lag-free SNES, VERIFY builds, logic frame by logic frame
(tools/snes/parity.py): stage 2 in 1 and 2 players, stages 1 and 3, 2400 logic
frames of play each. No residual difference beyond the classified ones of
tools/snes/parity.py, no drift; constant offsets are allowed (reported).

    SNES_PARITY=1 python3 -m pytest -s tests/test_snes_parity.py
    SNES_PARITY_FRAMES=4000 SNES_PARITY_PLAYS="stage2 stage4" ...
"""
import os

import pytest

from tools.snes import emu as snes

opt_in = pytest.mark.skipif(not os.environ.get("SNES_PARITY"), reason="opt-in: SNES_PARITY=1")

PLAYS = os.environ.get("SNES_PARITY_PLAYS", "stage2 stage2_2p stage1 stage3").split()
FRAMES = int(os.environ.get("SNES_PARITY_FRAMES", "2400"))


@pytest.fixture(scope="module")
def roms(tmp_path_factory, rom):
    if not os.path.exists(snes.SNES9X):
        pytest.skip("no snes9x core")
    from tools.snes import bench
    return bench.verify_roms(str(tmp_path_factory.mktemp("parity")))


@pytest.fixture(scope="module")
def maps():
    from tools.snes import parity
    from tools.snes import bench
    # (the SNES program's labels as the ROM has them: the options of the last `make snes`)
    m = (parity.CodeMap(["VERIFY"], "src/tmnt3.cfg"),
         parity.CodeMap(["SNES", "VERIFY"] + bench.build_options(), "snes/program.cfg"))
    return m + (parity.code_high_pairs(m),)


@opt_in
@pytest.mark.parametrize("name", PLAYS)
def test_parity(name, roms, maps):
    from tools.snes import parity
    from tools.emu import plays
    nes, sfc = roms
    ra = parity.record("nes-lagfree", nes, plays.PLAYS[name], FRAMES)
    rb = parity.record("snes-lagfree", sfc, plays.PLAYS[name], FRAMES)
    r = parity.compare_play(name, ra, rb, maps)
    parity.print_report(r)
    assert not r["drift"], r["drift"]
    assert not r["residual"], sorted(r["residual"].items(), key=lambda t: t[1]["first"])[:8]
    assert not r["water_unhealed"], r["water_unhealed"]


def test_offsets_and_drift_are_told_apart():
    """tools/snes/parity.py on made-up records (no emulator): a segment where the
    second machine is 3 frames ahead is an offset, not a difference; a
    segment where it slips one frame more every 200 frames is drift."""
    import numpy as np
    from tools.snes import parity

    def rec(ram):
        return {"index": np.arange(len(ram)), "ram": ram, "keys": None, "emulated": len(ram)}

    n = 1200
    A = np.zeros((n, 0x800), dtype=np.uint8)
    A[:, 0x300] = np.arange(n) & 0xFF                   # a counter
    A[:, 0x301] = np.arange(n) * 7 & 0xFF
    A[600:, parity.SEGMENT_KEYS[0]] = 1                 # a transition at 600
    B = A.copy()
    B[600:n - 3] = A[603:]                              # 3 frames skipped at the transition
    none = (parity.CodeMap(None, None, labels={}),) * 2 + (set(),)
    r = parity.compare_play("synthetic", rec(A), rec(B), none)
    offs = [(s["start"], s["offset"]) for s in r["segments"]]
    assert offs == [(0, 0), (600, -3)] or offs == [(0, 0), (600, 3)], offs
    assert r["ok"], r
    C = A.copy()
    for k in range(600, n):                              # slipping: 1 frame per 200
        C[k] = A[min(n - 1, k + (k - 600) // 200)]
    r = parity.compare_play("drift", rec(A), rec(C), none)
    assert r["drift"] and not r["ok"]
