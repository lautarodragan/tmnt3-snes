"""The SNES port's build id (tools/snes/build_id.py, snes/runtime/build_id.asm,
docs/snes-native.md "Build id"): the tag's bytes, reading it from a ROM and
from a Mesen 2 savestate, and, with `make snes` and the snes9x core, the
runtime's copy in WRAM ($7F:0000) after start-up and through a play."""

import os
import struct
import zlib

import pytest

from tools.snes import build_id

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SFC = os.path.join(ROOT, "build", "tmnt3-snes.sfc")


def test_tag_bytes():
    t = build_id.tag_bytes("10f3ab6+")
    assert len(t) == build_id.SIZE
    assert t.startswith(b"TMNT3SNES:10f3ab6+\x00")
    assert build_id.find_ids(b"xx" + t + b"yy") == ["10f3ab6+"]
    assert build_id.find_ids(b"xx" + build_id.tag_bytes("unknown")) == ["unknown"]
    assert build_id.find_ids(b"TMNT3SNES:nothex\x00") == []


def test_git_id_shape():
    s = build_id.git_id(ROOT)
    assert s == "unknown" or (len(s.rstrip("+")) == 7 and int(s.rstrip("+"), 16) >= 0)


def test_git_id_without_git(tmp_path):
    assert build_id.git_id(str(tmp_path)) == "unknown"


def test_inc_rewritten_only_on_change(tmp_path):
    p = str(tmp_path / "build_id.inc")
    assert build_id.write_inc(p, "abcdef0")
    assert not build_id.write_inc(p, "abcdef0")
    assert build_id.write_inc(p, "abcdef0+")
    assert '"abcdef0+"' in open(p).read()


def fake_mss(wram):
    """A savestate shaped as Mesen 2 writes them: "MSS", version words, a
    compressed screenshot, the ROM's name, the compressed state."""
    shot = zlib.compress(bytes(256 * 239 * 2))
    state = zlib.compress(b"\x00" * 1000 + wram + b"\x00" * 1000)
    name = b"tmnt3-snes-0000000.sfc"
    return (b"MSS" + struct.pack("<BHBI", 1, 0x0202, 0, 4) + bytes(4)
            + struct.pack("<IIIII", 256 * 239 * 2, 256, 239, 100, len(shot)) + shot
            + struct.pack("<I", len(name)) + name + b"\x01"
            + struct.pack("<II", len(state) * 4, len(state)) + state)


def test_mesen_savestate(tmp_path):
    wram = bytearray(0x20000)
    wram[0x10000:0x10020] = build_id.tag_bytes("0123abc")
    data = fake_mss(bytes(wram))
    assert build_id.find_ids(data) == ["0123abc"]       # only in the compressed state
    p = tmp_path / "s.mss"
    p.write_bytes(data)
    assert build_id.main([str(p)]) == 0
    p.write_bytes(fake_mss(bytes(0x20000)))
    assert build_id.main([str(p)]) == 1


@pytest.fixture(scope="module")
def sfc():
    if not os.path.exists(SFC):
        pytest.skip("no build/tmnt3-snes.sfc (make snes)")
    return open(SFC, "rb").read()


def test_rom_tag(sfc):
    tag = sfc[build_id.ROM_OFFSET:build_id.ROM_OFFSET + build_id.SIZE]
    ids = build_id.find_ids(tag)
    assert len(ids) == 1 and build_id.find_ids(sfc) == ids


def test_wram_tag_through_a_play(sfc):
    from tools.emu import plays
    from tools.snes import emu as snes, sync
    if not os.path.exists(snes.SNES9X):
        pytest.skip("no snes9x core (make snes-cores)")
    tag = sfc[build_id.ROM_OFFSET:build_id.ROM_OFFSET + build_id.SIZE]
    c = snes.Console(SFC)
    seen = []

    def on_frame(c):
        if len(seen) % 100 == 0:
            assert c.ram(build_id.WRAM_ADDR & 0x1FFFF, build_id.SIZE) == tag
        seen.append(1)

    p = plays.PLAYS["stage1"]
    p = plays.Play(p.name, p.stage, 1500, p.seed)
    try:
        for _ in range(10):         # the start-up: until snes_magic ($0800)
            c.run(1)
            if c.ram(0x800, 4) == b"SNES":
                break
        assert c.ram(build_id.WRAM_ADDR & 0x1FFFF, build_id.SIZE) == tag
        for _ in plays.run(c, p, every=10 ** 9, on_frame=on_frame,
                           start=lambda c, **kw: sync.start_game(c, **kw)):
            pass
        assert c.ram(build_id.WRAM_ADDR & 0x1FFFF, build_id.SIZE) == tag
    finally:
        c.close()
    assert len(seen) >= 1500
