"""The SNES port's runtime (snes/runtime/) against the NES: a trace of the
game's PPU, mapper and APU accesses recorded from Mesen, played through the
runtime in snes9x; after every frame VRAM (tilemaps, CHR images), CGRAM,
OAM and the sound packet must be what the NES state becomes under the
port's rules (tools/snes/runtime_test.py, docs/snes-port.md 3.3-3.7).

Needs the ROM (or the byte-identical build/tmnt3.nes), the Mesen core and
the snes9x core; skipped without them."""
import os

import pytest

from tools.snes import runtime_test

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FRAMES = 2400       # power-on, title, turtle select, about 600 frames of stage 2


@pytest.fixture(scope="module")
def result(rom, core):
    from tools.emu import snes
    if not os.path.exists(snes.SNES9X):
        pytest.skip("no snes9x core (make snes-cores)")
    rec, rom_data = runtime_test.record("stage2", FRAMES, rom)
    sfc, labels = runtime_test.build_rom(rec, rom, apu=True)
    return runtime_test.run(rec, rom_data, sfc, labels, apu=True)


def test_ppu_state_matches_the_nes(result):
    stats, first, (deferred, overruns, maxline) = result
    assert stats["frames compared"] > FRAMES - 200
    # one frame at power-on: the NES shows its power-on palette RAM, which
    # the game has not written yet
    assert stats["frames compared"] - stats["frames identical"] <= 1, first
    for part in ("nametable 0", "nametable 1", "BG image", "OBJ image", "OAM"):
        assert stats[part + " differs"] == 0, (part, first.get(part))


def test_vblank_budget(result):
    stats, first, (deferred, overruns, maxline) = result
    assert overruns == 0                # every flush ended within the vblank
    assert 225 <= maxline <= 261


def test_apu_packets(result):
    stats, first, _ = result
    assert stats["apu packet differs"] == 0, first.get("apu")
    assert stats["apu packet ok"] == FRAMES
    assert stats["sound program has the last packet"] == 1
