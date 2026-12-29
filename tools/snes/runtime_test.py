#!/usr/bin/env python3
"""Tests the SNES port's runtime (snes/runtime/) against the NES: a trace of
the game's PPU, mapper and APU accesses recorded from Mesen is played
through the runtime's entry points in snes9x (snes/runtime/test/player.asm),
and after every NES frame the SNES VRAM, CGRAM and OAM are compared with
what the NES state of the same frame (Mesen's nametables, palette RAM, OAM
and CHR mapping) becomes under the port's rules (docs/snes-port.md 3.3-3.5).
Frames where the NES shows no picture (PPUMASK bits 3, 4 clear, the SNES in
forced blank) are not compared: there the NES state still holds power-on
values the game has not written yet, and nothing of it is visible.

    python3 -m tools.snes.runtime_test [--play stage1] [--frames 3000] [--apu]

Recording: power-on, the title, the turtle select and a play of
tools/emu/plays.py, with the write watch on $2000-$2007, $4000-$4017,
$8000-$8001 and $A000 and the read watch on $2002 and $2007, all in their
order; OAM DMA becomes an event with the 256 bytes the NES's OAM holds at
the end of that frame. The expected SNES state, per frame:

  tilemaps    VRAM $3000/$3800: rows 0-29 of the two nametables, word = tile
              number | palette << 10 (palette from the attribute byte)
  BG image    VRAM $2000-$2FFF: the 4 KB the NES maps at $0000-$0FFF, 2bpp
  OBJ image   VRAM $0000-$1FFF: the 4 KB at $1000-$1FFF, 4bpp
  CGRAM       0-15 the background palettes, 128 + 16p + 1..3 the sprite
              palettes' colours (the NES colour table, snes/runtime/nes_palette.txt)
  OAM         tools/snes/runtime_test.py: oam() below (the rules of oam.asm)

--apu also uploads the sound program and checks that the packet the 65816
side sent each frame equals tools/snes/apu_packets.py's for the same writes.
"""
import argparse
import collections
import os
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, ROOT)

from tools.snes import layout, nes_palette  # noqa: E402
from tools.snes.chr import to_snes_2bpp  # noqa: E402

BUILD = os.path.join(ROOT, "build", "snes")
MODULES = ["ppu", "oam", "vblank", "apu", "data", "verify", "init"]
REG_EVENTS = {0x2000: 1, 0x2001: 2, 0x2003: 4, 0x2004: None, 0x2005: 5, 0x2006: 6, 0x2007: 7,
              0x8000: 10, 0x8001: 11, 0xA000: 12}
TRACE_BANK_FIRST = 0x10000


# --- recording -----------------------------------------------------------------

class Recording:
    def __init__(self):
        self.frames = []        # bytes of each frame's events
        self.refs = []          # (nametables 2 KB, palette 32, oam 256, chr offsets [8], ctrl)
        self.apu = []           # per frame [(reg, value)]


def record(play_name, frames, rom=None):
    from tools.emu import game, plays, retro
    from tools.emu.rom import rom_path
    c = retro.Console(rom_path(rom))
    c.watch(0x2000, 8)
    c.watch(0x4000, 0x18)
    c.watch(0x8000, 2)
    c.watch(0xA000, 1)
    c.watch_reads(0x2002, 1)
    c.watch_reads(0x2007, 1)
    rec = Recording()
    state = {"oam": None, "ctrl": 0, "mask": 0}
    run1 = c.run

    def run(n=1):
        for _ in range(n):
            run1(1)
            if len(rec.frames) >= frames:
                continue
            ev = bytearray()
            apu = []
            oam = c.oam()
            pending = []            # consecutive PPUDATA writes
            for pc, loc, addr, value, frame, dummy, read in c.watch_log(reads=True):
                if dummy:
                    continue
                if pending and not (addr == 0x2007 and not read):
                    while pending:
                        chunk, pending = pending[:255], pending[255:]
                        ev += bytes([0x0D, len(chunk)]) + bytes(chunk) if len(chunk) > 1 \
                            else bytes([0x07, chunk[0]])
                if read:
                    ev.append(0x03 if addr == 0x2002 else 0x08)
                elif addr == 0x2007:
                    pending.append(value)
                elif addr == 0x4014:
                    if oam != state["oam"]:
                        ev += b"\x09" + oam
                        state["oam"] = oam
                elif 0x4000 <= addr <= 0x4017:
                    if addr != 0x4016:
                        ev += bytes([0x10 + addr - 0x4000, value])
                        apu.append((addr - 0x4000, value))
                elif addr in REG_EVENTS and REG_EVENTS[addr]:
                    if addr == 0x2000:
                        state["ctrl"] = value
                    if addr == 0x2001:
                        state["mask"] = value
                    ev += bytes([REG_EVENTS[addr], value])
            while pending:
                chunk, pending = pending[:255], pending[255:]
                ev += bytes([0x0D, len(chunk)]) + bytes(chunk) if len(chunk) > 1 else bytes([0x07, chunk[0]])
            ev.append(0)
            rec.frames.append(bytes(ev))
            rec.apu.append(apu)
            m = c.mapping()
            rec.refs.append((c.vram()[:0x800], c.palette(), oam, m["chr"], state["ctrl"],
                             state["mask"]))

    c.run = run
    play = plays.PLAYS[play_name]
    p = plays.Play(play.name, play.stage, frames, play.seed, players=play.players,
                   menu=play.menu, aim=play.aim, scroll=play.scroll)
    for _ in plays.run(c, p, every=100):
        if len(rec.frames) >= frames:
            break
    rom_data = c.rom_data
    c.close()
    return rec, rom_data


# --- the test ROM --------------------------------------------------------------------

def assemble(apu=False):
    os.makedirs(BUILD, exist_ok=True)
    objs = []
    flags = ["--cpu", "65816", "-I", "snes", "-I", "snes/runtime", "-I", "build/snes", "-D", "RT_TEST"]
    for m in MODULES:
        o = os.path.join(BUILD, "rt_%s.o" % m)
        subprocess.check_call(["ca65"] + flags + ["-o", o, "snes/runtime/%s.asm" % m], cwd=ROOT)
        objs.append(o)
    o = os.path.join(BUILD, "rt_player.o")
    subprocess.check_call(["ca65"] + flags + ["-o", o, "snes/runtime/test/player.asm"], cwd=ROOT)
    objs.append(o)
    out = os.path.join(BUILD, "rt_test.bin")
    lbl = os.path.join(BUILD, "rt_test.lbl")
    subprocess.check_call(["ld65", "-C", "snes/runtime/test/test.cfg", "-Ln", lbl, "-o", out] + objs,
                          cwd=ROOT)
    labels = {}
    for line in open(lbl):
        t = line.split()
        labels[t[2].lstrip(".")] = int(t[1], 16)
    return open(out, "rb").read(), labels


def build_rom(rec, nes_path, apu=False, out=None):
    """The test ROM for a recording; nes_path: the NES build (or ROM) the data comes from."""
    from tools.snes import apu_build
    image, _ = apu_build.build(nes_path, os.path.join(ROOT, "cdl", "tmnt3.cdl"))
    apu_bin = os.path.join(BUILD, "apu.bin")
    open(apu_bin, "wb").write(image)
    items, next_bank = layout.build(nes_path, apu_bin)
    code, labels = assemble(apu)
    trace = b"".join(rec.frames)
    start = next_bank * 0x10000
    size = start + len(trace)
    total = 0x10000
    while total < size:
        total *= 2
    if total > 0x400000:
        raise SystemExit("trace too long for a 4 MB ROM")
    rom = bytearray(b"\xFF" * total)
    rom[0:0x10000] = code
    layout.place_all(rom, items)
    rom[start:start + len(trace)] = trace
    addr = 0xC00000 + start
    rom[0xFF80:0xFF84] = bytes([addr & 0xFF, addr >> 8 & 0xFF, addr >> 16, 1 if apu else 0])
    kb, e = total // 1024, 0
    while (1 << e) < kb:
        e += 1
    rom[0xFFD7] = e
    rom[0xFFDC:0xFFE0] = b"\xFF\xFF\x00\x00"
    s = sum(rom) & 0xFFFF
    rom[0xFFDC:0xFFE0] = bytes([~s & 0xFF, (~s >> 8) & 0xFF, s & 0xFF, s >> 8])
    out = out or os.path.join(BUILD, "rt_test.sfc")
    open(out, "wb").write(rom)
    return out, labels


# --- the expected SNES state ---------------------------------------------------------

class Expect:
    def __init__(self, rom_data):
        self.chr = rom_data[16 + 0x40000:16 + 0x80000]
        self.c2 = to_snes_2bpp(self.chr)
        self.c4 = layout.to_snes_4bpp(self.c2)
        self.pal = [nes_palette.bgr15(c) for c in nes_palette.load()]

    def tilemap(self, nt, phys):
        out = bytearray()
        base = phys * 0x400
        for row in range(30):
            for col in range(32):
                tile = nt[base + row * 32 + col]
                a = nt[base + 0x3C0 + (row >> 2) * 8 + (col >> 2)]
                shift = ((row & 2) << 1) | (col & 2)
                pal = a >> shift & 3
                out += bytes([tile, pal << 2])
        return bytes(out)

    def images(self, chr_offs):
        bg = b"".join(self.c2[o:o + 1024] for o in chr_offs[:4])
        obj = b"".join(self.c4[2 * o:2 * o + 2048] for o in chr_offs[4:])
        return bg, obj

    def cgram(self, pal):
        cg = {}
        for i in range(16):
            cg[i] = self.pal[pal[i] & 0x3F]
        for p in range(4):
            for k in range(1, 4):
                cg[128 + 16 * p + k] = self.pal[pal[16 + 4 * p + k] & 0x3F]
        return cg

    @staticmethod
    def oam(oam, ctrl):
        out = bytearray()
        for i in range(64):
            y, t, a, x = oam[4 * i:4 * i + 4]
            if y >= 0xEF:
                out += bytes([0, 0xF0, 0, 0, 0, 0xF0, 0, 0])
                continue
            attr = (a & 0xC0) | (0x10 if a & 0x20 else 0x20) | (a & 3) << 1
            sy = (y - 6) & 0xFF
            if ctrl & 0x20:
                top, bot = t & 0xFE, t | 1
                if a & 0x80:
                    top, bot = bot, top
                out += bytes([x, sy, top, attr, x, (sy + 8) & 0xFF, bot, attr])
            else:
                out += bytes([x, sy, t, attr, x, 0xF0, 0, 0])
        return bytes(out)


def oam_equal(got, want):
    """Hidden objects compare by Y only."""
    for i in range(128):
        g, w = got[4 * i:4 * i + 4], want[4 * i:4 * i + 4]
        if w[1] == 0xF0:
            if g[1] != 0xF0:
                return False
        elif g != w:
            return False
    return got[512:544] == bytes(32)


# --- run and compare ------------------------------------------------------------------

def run(rec, rom_data, sfc, labels, apu=False, core=None, every=1):
    from tools.emu import snes
    from tools.snes import apu_packets
    exp = Expect(rom_data)
    c = snes.Console(sfc, core=core)
    stats = collections.Counter()
    first = {}
    shadow = apu_packets.ApuShadow()
    want_pkt = b""
    try:
        for _ in range(900):
            c.run(1)
            if c.peek(0x16):        # waiting for go
                break
        else:
            raise RuntimeError("the test ROM did not start")
        c.write_ram(0x10, 1)
        done = 0
        stall = 0
        while done < len(rec.frames):
            c.run(1)
            n = c.peek16(0x12)
            if n == done:
                stall += 1
                if stall > 600:
                    raise RuntimeError("the player stalls at frame %d" % done)
                continue
            stall = 0
            k = done
            done = n
            if apu:
                want_pkt = shadow.frame(rec.apu[k])
                got = bytes(c.ram(0x3400 + 27 * (k & 255), 27))
                ok = got[:25] == want_pkt[:25]
                stats["apu packet ok" if ok else "apu packet differs"] += 1
                if not ok and "apu" not in first:
                    first["apu"] = (k, got.hex(), want_pkt.hex())
            nt, pal, oam, chr_offs, ctrl, mask = rec.refs[k]
            if k % every:
                continue
            if not mask & 0x18:
                stats["frames with the NES picture off (not compared)"] += 1
                continue
            vram = c.vram()
            ok_all = True
            for name, got, want in (
                    ("nametable 0", vram[0x3000:0x3000 + 1920], exp.tilemap(nt, 0)),
                    ("nametable 1", vram[0x3800:0x3800 + 1920], exp.tilemap(nt, 1)),
                    ("BG image", vram[0x2000:0x3000], exp.images(chr_offs)[0]),
                    ("OBJ image", vram[0x0000:0x2000], exp.images(chr_offs)[1])):
                ok = got == want
                stats[name + (" ok" if ok else " differs")] += 1
                if not ok:
                    ok_all = False
                    if name not in first:
                        diff = [i for i in range(len(want)) if got[i] != want[i]]
                        first[name] = (k, len(diff), diff[:4])
            cg = c.cgram()
            want = exp.cgram(pal)
            ok = all(cg[i] == v for i, v in want.items())
            stats["CGRAM" + (" ok" if ok else " differs")] += 1
            if not ok:
                ok_all = False
                first.setdefault("CGRAM", (k, [(i, cg[i], v) for i, v in want.items() if cg[i] != v][:4]))
            got_oam = c.oam()
            ok = oam_equal(got_oam, exp.oam(oam, ctrl))
            stats["OAM" + (" ok" if ok else " differs")] += 1
            if not ok:
                ok_all = False
                first.setdefault("OAM", (k,))
            stats["frames compared"] += 1
            stats["frames identical"] += ok_all
        if apu:
            # the sound program got the last packet (its copy at $0010 of the sound RAM)
            aram = c.read(snes.SPACE_ARAM, 0x10, 27)
            stats["sound program has the last packet"] = int(aram[:25] == want_pkt[:25])
        deferred = (c.peek16(labels["rt_vblank_deferred"]), c.peek16(labels["rt_vblank_overruns"]),
                    c.peek16(labels["rt_vblank_maxline"]))
    finally:
        c.close()
    return stats, first, deferred


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--play", default="stage1")
    ap.add_argument("--frames", type=int, default=3000)
    ap.add_argument("--apu", action="store_true")
    ap.add_argument("--rom")
    ap.add_argument("--every", type=int, default=1, help="compare every n-th frame")
    args = ap.parse_args(argv)
    rec, rom_data = record(args.play, args.frames, args.rom)
    nes_path = os.path.join(ROOT, "build", "tmnt3.nes")
    sfc, labels = build_rom(rec, nes_path, args.apu)
    print("%s: %d frames, trace %d KB" % (sfc, len(rec.frames), sum(map(len, rec.frames)) // 1024))
    stats, first, deferred = run(rec, rom_data, sfc, labels, args.apu, every=args.every)
    for k, v in sorted(stats.items()):
        print("  %-24s %d" % (k, v))
    print("  transfers deferred %d, flushes past the vblank %d, latest line %d" % deferred)
    for k, v in first.items():
        print("  first %s difference: %s" % (k, v))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
