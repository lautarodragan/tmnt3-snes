"""The sound driver on the SPC700 (docs/snes-native.md 6): the translation
of bank 26's code (tools/snes/sound_xlate.py) and its standalone test
against the NES driver (tools/snes/sound_harness.py)."""
import os

import pytest

from tools.snes import disasm, sound_harness, sound_xlate

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LBL = os.path.join(ROOT, "build", "snes", "program.lbl")


@pytest.fixture(scope="module")
def lbl():
    if not os.path.exists(LBL):
        pytest.skip("no SNES build (make snes): build/snes/program.lbl")
    return LBL


def test_translation_assembles(lbl, tmp_path):
    """Every instruction of bank 26's code has a translation; the SPC700
    code assembles (long branches where needed) and fits below bank $1A's
    data."""
    t = sound_xlate.Translator(lbl)
    at, code, labels = sound_xlate.assemble(str(tmp_path / "drv.s"), t, "\t.org $0700\n",
                                            "snd_bank_delta:\n\t.byte " + ", ".join(["0"] * 32) + "\n")
    assert at == 0x0700 and 3000 < len(code) < 6000
    for name in ("sound_start", "sound_frame", "sound_stop_all", "snd_map", "snd_w4015"):
        assert name in labels


@pytest.fixture(scope="module")
def runs(lbl, rom, core):
    r = sound_harness.record("stage2", 3000, lbl, rom)
    assert len(r) >= 3000 and sum(len(x["req"]) for x in r) > 50
    return r


def test_same_apu_writes_as_the_nes(lbl, runs, tmp_path):
    """The NES driver (Mesen) and the SPC700 driver (tools/snes/spc_cpu.py)
    given the same requests and ticks, from power-on through stage 2: the
    same APU writes, in the same order, run for run."""
    bad, d = sound_harness.compare(runs, lbl, str(tmp_path / "h.s"), verbose=3)
    assert bad == 0


def test_driver_build_layout(lbl, runs, tmp_path):
    """The driver build's sound program (tools/snes/apu_build.py
    build_driver): everything in ARAM below the IPL ROM, the channel banks
    where snd_bank_delta says, the same APU writes as the NES from it."""
    from tools.snes import apu_build
    image = apu_build.build_driver(disasm.NES_ROM, disasm.CDL, lbl)
    data, info = image
    assert 0x0200 + len(data) <= apu_build.IPL and info["code_end"] <= apu_build.TABLES
    bad, d = sound_harness.compare(runs, lbl, str(tmp_path / "h.s"), verbose=3, image=image)
    assert bad == 0
