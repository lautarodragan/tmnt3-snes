"""The SNES port's sound program (snes/sound/, docs/snes-port.md 3.7): its
pieces without an emulator, then the standalone test: stage 2's APU writes
recorded from the NES (Mesen), played through the sound program in snes9x,
the audio compared (tools/snes/apu_test.py, apu_compare.py).

The standalone test needs the ROM (or the byte-identical build/tmnt3.nes),
the Mesen core and the snes9x core; it is skipped without them."""
import os

import numpy as np
import pytest

from tools.snes import apu_build, apu_packets, brr, spcasm
from tools.snes import disasm

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def test_program_assembles_and_fits():
    at, code = spcasm.assemble(apu_build.SRC)
    assert at == apu_build.LOAD and at + len(code) <= apu_build.TABLES


def test_waveforms_are_exact():
    # pulse, 25% duty, 32 samples a period: low 4, high 8, low 20 samples
    pcm = brr.decode(apu_build.pulse_sample(1, 2))
    assert len(pcm) == 32
    lo, hi = -2 << apu_build.PULSE_SHIFT, 6 << apu_build.PULSE_SHIFT
    assert pcm == [lo] * 4 + [hi] * 8 + [lo] * 20
    tri = brr.decode(apu_build.tri_sample(0))
    assert tri == [(v - 8) << apu_build.TRI_SHIFT for v in apu_build.TRI_SEQ]


def test_brr_encoder():
    t = np.arange(4000)
    pcm = (8000 * np.sin(2 * np.pi * t / 37) + 3000 * np.sin(2 * np.pi * t / 5.3)).astype(int)
    out = np.array(brr.decode(brr.encode(list(pcm))))[:len(pcm)]
    snr = 10 * np.log10((pcm ** 2).mean() / ((out - pcm) ** 2).mean())
    assert snr > 25


def test_pitch_table():
    for t in range(8, 2048):
        p, level = apu_build.pitch_entry(t)
        f = apu_build.CPU / (16 * (t + 1))
        assert 0 < p <= 0x3FFF
        assert abs(p * 32000 / 4096 / (8 << level) - f) / f < 0.002 or p == 0x3FFF
        if level < apu_build.PULSE_LEVELS - 1 and t > 100:
            assert (8 << level) * f <= 32000 < (16 << level) * f


def test_packets():
    sh = apu_packets.ApuShadow()
    p = sh.frame([(0x15, 0x0F), (0x00, 0xBF), (0x03, 0x08), (0x0F, 0x08)])
    assert p[23] == 0x09 and p[20] == 0x09 and p[21] == 0x80
    p = sh.frame([(0x15, 0x0B), (0x15, 0x0F)])      # triangle off and on: its length is gone
    assert p[23] == 0x09 and p[20] == 0
    p = sh.frame([(0x15, 0x0F), (0x10, 0x0D), (0x15, 0x1F)])
    assert p[23] == 0x09 and p[24] == 3             # restart: cleared then set
    assert sh.frame([(0x15, 0x1F)])[24] == 2        # set only: start if idle
    assert sh.frame([(0x15, 0x0F)])[24] == 1        # stop
    assert len(p) == apu_packets.PACKET


@pytest.fixture(scope="module")
def standalone(rom, core, tmp_path_factory):
    from tools.snes import emu as snes
    if not os.path.exists(snes.SNES9X):
        pytest.skip("no snes9x core (make snes-cores)")
    from tools.snes import apu_log, apu_test
    out = str(tmp_path_factory.mktemp("sound") / "stage2")
    log, audio, stage = apu_log.record("stage2", 2700, rom)
    apu_log.save(log, audio, out)
    image, _ = apu_build.build(rom, disasm.CDL)
    sfc = out + ".sfc"
    n = apu_test.build_rom(apu_packets.packets(log), image, sfc)
    for suffix, mute in [("", 0)] + [("_" + v, 0x1F & ~(1 << i))
                                     for i, v in enumerate(apu_test.VOICES[:3])]:
        pcm, rate = apu_test.play(sfc, n, mute)
        apu_test.save_wav(out + "_snes%s.wav" % suffix, pcm, rate)
    return out, stage


def test_sounds_like_the_nes(standalone):
    from tools.snes import apu_compare as C, apu_log
    out, stage = standalone
    assert stage is not None and stage < 2700
    nes, sn = C.load(out + "_nes.wav"), C.load(out + "_snes.wav")
    r = C.compare_mix(nes, sn)
    assert abs(r["lag"]) <= 2                       # frames
    assert r["env_all"] > 0.95                      # loudness per frame
    assert r["spec"] > 0.95                         # log spectra per frame
    assert abs(r["rms_nes"] - r["rms_snes"]) < 3
    exp = C.expected(apu_log.load(out + ".apulog"))
    for voice in ("pulse1", "pulse2", "triangle"):
        p = C.pitch_errors(C.load("%s_snes_%s.wav" % (out, voice)), exp, voice)
        assert p and p["median_cents"] < 5 and p["peak_held"] > 0.9, (voice, p)


STORY_SOUND = 0xBB          # the first sound of the story after the title menu


def test_driver_runs_per_vblank_match_the_nes(rom, core):
    """The sound driver runs once per vblank on both machines except where
    the game's NMIs are off (tools/snes/sound_ticks.py): from power-on,
    through the intro and, after Start at the title menu, the story before
    stage 1. Lined up by the sound starts: through the intro the vblanks
    without a run since the intro's music differ by at most 2 (screen loads
    that cover one vblank more or less than on the NES); in the story, by at
    most one more between two sound starts (each start follows a screen load;
    the SNES port's two-screen loads take 2-3 frames against the NES's 1-2,
    docs/snes-native.md 9.1). At 8415991 the intro alone had lost 51 more."""
    from tools.snes import emu as snes
    from tools.snes import sound_ticks
    if not os.path.exists(snes.SNES9X):
        pytest.skip("no snes9x core (make snes-cores)")
    sfc = os.path.join(ROOT, "build", "tmnt3-snes.sfc")
    if not os.path.exists(sfc):
        pytest.skip("no SNES build (make snes)")
    frames = 4000
    lbl = os.path.join(ROOT, "build", "tmnt3-snes.lbl")
    driver = os.path.exists(lbl) and ".snd_items" in open(lbl).read()
    if driver:
        # the SPC700 driver build (SPC_DRIVER=1): the runs the 65816 sends,
        # against the NES's runs and play_sound's starts (the intro has one,
        # its music: the driver's own starts are the sound program's)
        rows = sound_ticks.compare(sound_ticks.record_nes_driver(frames, rom, story=True),
                                   sound_ticks.record_snes(frames, sfc, story=True, driver=True))
    else:
        rows = sound_ticks.compare(sound_ticks.record_nes(frames, rom, story=True),
                                   sound_ticks.record_snes(frames, sfc, story=True))
    story = next(i for i, r in enumerate(rows) if r[0] == STORY_SOUND)
    assert story > (0 if driver else 40) and len(rows) - story > 20
    intro = [r[4] - r[3] for r in rows[:story]]
    assert max(map(abs, intro)) <= 2, intro
    steps = [(rows[i][0], rows[i][2], (rows[i][4] - rows[i][3]) - (rows[i - 1][4] - rows[i - 1][3]))
             for i in range(story + 1, len(rows))]
    assert all(-1 <= d <= 1 for _, _, d in steps), [s for s in steps if not -1 <= s[2] <= 1]
