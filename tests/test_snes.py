"""The SNES port's milestone-0 tooling (docs/snes-port.md): the view set from
the CDL, the ROM layout of build/tmnt3-snes.sfc, the start-up stub in both
SNES cores, and the lag-free NES reference.

The layout and boot tests need `make snes` (build/tmnt3-snes.sfc, built
from src/ without the original ROM) and the SNES cores (`make snes-cores`);
they are skipped without them."""
import os

import pytest

from tools.emu import game, plays
from tools.snes import emu as snes, sync
from tools.emu.cdl import Cdl
from tools.snes import chr as snes_chr
from tools.snes import mkrom, views
from tools.snes import disasm

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SFC = os.path.join(ROOT, "build", "tmnt3-snes.sfc")
NES = os.path.join(ROOT, "build", "snes", "program.nes")  # the -D SNES program the views hold
CHR0 = os.path.join(disasm.ASSETS, "chr", "chr_00.bin")


def test_views_file_is_fresh():
    assert views.main(["--check"]) == 0, "rerun python3 -m tools.snes.views --write"


def test_views_serve_every_context():
    cdl = Cdl.load(disasm.CDL)
    p = views.plan(cdl)
    assert len(p.views) <= 64
    vs, seen = views.read_views()
    assert vs == p.views
    table = views.table(vs, seen)
    for k, n, used, idx, kind in p.contexts:
        assert views.serves(p.views[idx], k, used), (k, idx)
        if k[0] == 30 and k[3] == 31:
            assert table[k[1] * 32 + k[2]] == idx
    # every regular pair that runs code has its own view
    for a in range(0, 26, 2):
        assert (a, a + 1) in vs


def test_context_use_roundtrip(tmp_path):
    c = Cdl(0x40000, 0x40000)
    c.add_context((30, 12, 13, 31), 5)
    c.add_context_use((30, 12, 13, 31), Cdl.use_mask("code", [0x8000, 0xA000])
                      | Cdl.use_mask("data", [0xC000]) | Cdl.use_mask("dmc", [0xE000]))
    c.save(str(tmp_path / "x.cdl"))
    d = Cdl.load(str(tmp_path / "x.cdl"))
    assert d.context_use == c.context_use
    assert views.used_windows(d.context_use[(30, 12, 13, 31)]) == {0x8000, 0xA000, 0xC000}


def test_chr_conversion():
    nes = bytes(range(16))
    assert snes_chr.to_snes_2bpp(nes) == bytes([0, 8, 1, 9, 2, 10, 3, 11, 4, 12, 5, 13, 6, 14, 7, 15])


@pytest.fixture(scope="module")
def sfc():
    if not (os.path.exists(SFC) and os.path.exists(NES)):
        pytest.skip("no build/tmnt3-snes.sfc (make snes)")
    return open(SFC, "rb").read()


def test_rom_layout(sfc):
    banks = mkrom.load_prg(NES)
    vs, _ = views.read_views()
    assert len(sfc) & (len(sfc) - 1) == 0 and len(sfc) >= len(vs) * 0x10000
    for i, (a, c) in enumerate(vs):
        base = i * 0x10000 + 0x8000
        assert sfc[base:base + 0x2000] == banks[30]
        assert sfc[base + 0x2000:base + 0x4000] == banks[a]
        assert sfc[base + 0x4000:base + 0x6000] == banks[c]
        b31 = sfc[base + 0x6000:base + 0x8000]
        # bank 31: identical to the NES's where the game has code or data
        changed = [0xE000 + j for j in range(0x2000) if b31[j] != banks[31][j]]
        assert all(banks[31][x - 0xE000] == 0xFF or x in mkrom.RESET_VECTOR for x in changed)
        assert b31 == sfc[0xE000:0x10000]
    hdr = sfc[0xFFC0:0xFFE0]
    assert hdr[0x15] == 0x31                       # HiROM, FastROM
    assert 1 << hdr[0x17] == len(sfc) // 1024
    checksum = hdr[0x1E] | hdr[0x1F] << 8
    assert checksum ^ (hdr[0x1C] | hdr[0x1D] << 8) == 0xFFFF
    assert sum(sfc) & 0xFFFF == checksum


def boot(core):
    if not os.path.exists(core):
        pytest.skip("no core at %s (make snes-cores)" % core)
    c = snes.Console(SFC, core=core)
    c.run(70)
    return c


@pytest.mark.parametrize("core", [snes.SNES9X, snes.BSNES], ids=["snes9x", "bsnes"])
def test_boots_into_the_game(sfc, core):
    """The start-up runs the NES reset handler: the game's frame counter
    (game.GAME_FRAME) counts the NES NMI handler's frames."""
    c = boot(core)
    try:
        assert c.ram(0x800, 4) == b"SNES"
        c.run(200)
        assert c.peek(game.GAME_FRAME) >= 150
        if c.has_mem_api:
            r = c.regs()
            assert r["emulation"] == 0 and 0x100 <= r["s"] <= 0x1FF
    finally:
        c.close()


def test_attract_ram_matches_the_nes(sfc, rom, core):
    """Milestone 0's exit criterion: the first 300 logic frames from power-on
    (no input: the logos, the attract mode's start) leave the same RAM on
    the SNES as on the NES, but for compare.EXCLUDE (stack page, OAM buffer,
    IRQ machinery), the RNG (stirred by the idle loop, CPU timing) and
    compare.LAG (a scratch byte the lagging NMI path writes: the SNES lags
    in other frames)."""
    from tools.snes import compare
    from tools.emu import retro

    def logic_frames(c, n):
        # {logic frame: RAM after it}, the logic frames counted from the first
        # sampled one: a logic frame that ends in the emulated frame the next
        # one starts in is not sampled (tools/emu/sync.py: record)
        out, last, seen, k = {}, None, c.peek(game.GAME_FRAME), 0
        first = None
        while len(out) < n and c.frame_count < 3 * n:
            c.run(1)
            g = c.peek(game.GAME_FRAME)
            step = (g - seen) & 0xFF
            k += step if step <= 4 else 1
            seen = g
            if g != last and not c.peek(game.NMI_BUSY):
                last = g
                if first is None:
                    first = k
                out[k - first] = c.ram(0, 0x800)
        c.close()
        return out

    if not os.path.exists(snes.SNES9X):
        pytest.skip("no snes9x core")
    nes = logic_frames(retro.Console(rom, core=core), 300)
    sn = logic_frames(snes.Console(SFC), 300)
    assert len(sn) == 300
    m = compare.mask(compare.EXCLUDE + compare.RNG + compare.LAG)
    common = sorted(set(nes) & set(sn))
    assert len(common) >= 280
    for i in common:
        x, y = nes[i], sn[i]
        diff = [(hex(j), x[j], y[j]) for j in range(0x800) if x[j] != y[j] and m[j]]
        assert not diff, (i, diff[:8])


def test_cores_agree(sfc):
    shots = []
    for core in (snes.SNES9X, snes.BSNES):
        c = boot(core)
        shots.append(bytes(v >> 3 for v in c.image().tobytes()))
        c.close()
    assert shots[0] == shots[1]


def test_lag_free_reference(rom, core):
    """Mesen's overclock after NMI: stage 2 in 2 players, which lags about
    5% of its frames, runs without a lagged frame."""
    c = sync.machine("nes-lagfree", rom)
    lagged, playing, last = 0, 0, [None]

    def on_frame(c):
        nonlocal lagged, playing
        now = c.peek(game.GAME_FRAME)
        if c.peek(game.GAME_MODE) == 6 and c.peek(game.PLAY_STATE) == game.PLAY_STATE_PLAYING:
            playing += 1
            lagged += now == last[0]
        last[0] = now

    p = plays.PLAYS["stage2_2p"]
    p = plays.Play(p.name, p.stage, 2000, p.seed, players=2)
    try:
        for _ in plays.run(c, p, every=10 ** 9, on_frame=on_frame,
                           start=lambda c, **kw: sync.start_game(c, **kw)):
            pass
    finally:
        c.close()
    assert playing >= 2000 and lagged == 0


def test_title_matches_the_nes(sfc, rom, core):
    """Milestone 1: the title screen from the real game code (the menu's
    letters come from the MMC3 IRQ's CHR switch, replayed with the runtime's
    timer IRQ) is the NES's picture, pixel for pixel at 15-bit colour (NES
    lines 6-229, SNES lines 0-223), 40 frames into the menu on both."""
    import numpy as np
    from tools.emu import retro

    def title(c, limit):
        for _ in range(limit):
            c.run(1)
            if (c.peek(0x20), c.peek(0x21)) == (2, 3):
                c.run(40)
                img = np.asarray(c.image(), dtype=np.uint8) >> 3
                c.close()
                return img
        c.close()
        return None

    if not os.path.exists(snes.SNES9X):
        pytest.skip("no snes9x core")
    nes = title(retro.Console(rom, core=core), 3000)
    sn = title(snes.Console(SFC), 6000)
    assert nes is not None and sn is not None, "no title menu"
    diff = (sn != nes[6:230]).any(axis=2)
    assert not diff.any(), "lines differing: %s" % sorted(set(np.nonzero(diff)[0].tolist()))[:8]
