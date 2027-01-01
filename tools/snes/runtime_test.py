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
  pictures    (--shots) the SNES picture against Mesen's at 15-bit colour,
              SNES line s = NES line s + 6: that checks the CHR images, the
              HDMA tables of the mid-frame effects, the scroll, the sprites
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
from tools.snes import disasm

BUILD = os.path.join(ROOT, "build", "snes")
TEST_BUILD = os.path.join(BUILD, "rt_test")   # the test ROM's sound program and layout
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
        self.irqs = []          # per frame [(scanline, cycle)] of the MMC3 IRQs
        self.splits = []        # per frame [(address, value, scanline, cycle)] written in the picture
        self.mmc3 = []          # per frame [(address, value, scanline, cycle)] of $C000-$E001
        self.shots = {}         # frame -> Mesen's picture (RGB, 256 x 240)
        self.bad_shots = {}     # frame -> (SNES, NES, differing pixels) where they differ


SPLIT_REGS = (0x2000, 0x2001, 0x2005, 0x2006, 0x8001, 0xA000)


def effective_line(addr, scanline, cycle):
    """The NES line a write made during the picture takes effect at
    (docs/snes-port.md 3.6), as the runtime's records read it: t's
    horizontal bits reach v at cycle 257 (PPUCTRL; for PPUSCROLL the record
    line is that of fine X, which acts at once, and coarse X follows a line
    later), a $2006 write sets v at once (the record line is the first line
    that shows v's row), the background of line S+1 is fetched from cycle
    321 of line S. Checked by the picture comparison."""
    if addr == 0x2000:
        return scanline + (1 if cycle < H_COPY else 2)
    if addr == 0x2005:
        # fine X and coarse X from the next line; written after cycle 257
        # (a "late" marker), coarse X a line later still (ppu.asm)
        return scanline + 1
    if addr == 0x2006:
        # from the next line; set before the line's Y increment (cycle 256,
        # an "early" marker), one row down (ppu.asm)
        return scanline + 1
    if addr in (0x8001, 0xA000):
        return scanline + (1 if cycle < BG_FETCH else 2)
    return scanline + 1


H_COPY, BG_FETCH = 257, 321


def record(play_name, frames, rom=None, shots=()):
    """Plays from power-on and records every frame's PPU, mapper and APU
    accesses, in order, with the line each mid-frame write takes effect at
    (event $0E), the NES state at the frame's end, and Mesen's picture for
    the frames in `shots`."""
    from tools.emu import game, plays, retro
    from tools.emu.rom import rom_path
    c = retro.Console(rom_path(rom))
    c.watch(0x2000, 8)
    c.watch(0x4000, 0x18)
    c.watch(0x8000, 2)
    c.watch(0xA000, 1)
    c.watch(0xC000, 2)
    c.watch(0xE000, 2)
    c.watch_reads(0x2002, 1)
    c.watch_reads(0x2007, 1)
    c.watch_irqs()
    rec = Recording()
    shots = set(shots)
    state = {"oam": None, "ctrl": 0, "mask": 0, "sel": 0}
    run1 = c.run

    def run(n=1):
        for _ in range(n):
            run1(1)
            if len(rec.frames) >= frames:
                continue
            k = len(rec.frames)
            ev = bytearray()
            apu = []
            irqs = []
            splits = []
            mmc3 = []
            oam = c.oam()
            pending = []            # consecutive PPUDATA writes
            marker = None
            mask_start = None
            for kind, addr, value, line, cycle, pc in c.watch_events():
                if pending and not (kind == "w" and addr == 0x2007):
                    while pending:
                        chunk, pending = pending[:255], pending[255:]
                        ev += bytes([0x0D, len(chunk)]) + bytes(chunk) if len(chunk) > 1 \
                            else bytes([0x07, chunk[0]])
                if kind == "irq":
                    irqs.append((line, cycle))
                    continue
                if kind == "nmi":
                    continue
                picture = 0 <= line <= 239
                if picture and mask_start is None:
                    mask_start = state["mask"]
                if kind == "w" and picture:
                    splits.append((addr, value, line, cycle))
                if kind == "w" and addr >= 0xC000:
                    mmc3.append((addr, value, line, cycle))
                if kind == "w" and addr in SPLIT_REGS and (picture or marker is not None):
                    eff = min(240, effective_line(addr, line, cycle)) if picture else 240
                    if addr == 0x8001 and (state["sel"] & 7) >= 6:
                        pass            # PRG banks: not the picture
                    else:
                        late = picture and ((addr == 0x2005 and cycle >= H_COPY) or
                                            (addr == 0x2006 and cycle >= 256))
                        if (eff, late) != marker:
                            ev += bytes([0x0F if late else 0x0E, eff])
                            marker = (eff, late)
                if kind == "r":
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
                    elif addr == 0x2001:
                        state["mask"] = value
                    elif addr == 0x8000:
                        state["sel"] = value
                    ev += bytes([REG_EVENTS[addr], value])
            while pending:
                chunk, pending = pending[:255], pending[255:]
                ev += bytes([0x0D, len(chunk)]) + bytes(chunk) if len(chunk) > 1 else bytes([0x07, chunk[0]])
            ev.append(0)
            rec.frames.append(bytes(ev))
            rec.apu.append(apu)
            rec.irqs.append(irqs)
            rec.splits.append(splits)
            rec.mmc3.append(mmc3)
            m = c.mapping()
            rec.refs.append((c.vram()[:0x800], c.palette(), oam, m["chr"], state["ctrl"],
                             state["mask"] if mask_start is None else mask_start))
            if k in shots:
                rec.shots[k] = c.image().tobytes()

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
    flags = ["--cpu", "65816", "-I", "snes", "-I", "snes/runtime", "-I", TEST_BUILD, "-I", "build/snes",
             "--bin-include-dir", "build/snes", "-D", "RT_TEST"]
    from tools.snes import views
    views.main(["--table", os.path.join(BUILD, "view_table.bin")])
    for m in MODULES:
        o = os.path.join(BUILD, "rt_test_%s.o" % m)     # (not make snes's rt_*.o)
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
    image, _ = apu_build.build(nes_path, disasm.CDL)
    # (its own sound program and layout: not `make snes`'s, whose options may differ)
    os.makedirs(TEST_BUILD, exist_ok=True)
    apu_bin = os.path.join(TEST_BUILD, "apu.bin")
    open(apu_bin, "wb").write(image)
    items, next_bank = layout.build(nes_path, apu_bin, TEST_BUILD)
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
            sy = (y - 5) & 0xFF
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


# --- the MMC3's IRQ lines ----------------------------------------------------------------

IRQ_CLOCK = 260         # the counter is clocked on each rendered line near this cycle (A12)


def predict_irqs(rec):
    """The lines the MMC3 would raise its IRQs on, from the latch, reload,
    disable and enable writes alone (the counter clocked once per rendered
    line, the pre-render line included), against the IRQs Mesen took: what
    the IRQ replay (docs/snes-port.md 3.6) has to compute without a PPU.
    Returns (frames, frames whose IRQ lines all match)."""
    counter, latch, reload, enabled = 0, 0, False, False
    match = total = 0
    for k in range(len(rec.frames)):
        # (the frame's records run from the vblank (241-260, -1) to line 240)
        order = sorted(rec.mmc3[k], key=lambda w: ((w[2] - 241) % 262, w[3]))
        events = [((line - 241) % 262, cycle, "w", (addr, value)) for addr, value, line, cycle in order]
        events += [((line - 241) % 262, IRQ_CLOCK, "clk", line) for line in list(range(-1, 240))]
        events.sort(key=lambda e: (e[0], e[1], e[2] == "clk"))
        predicted = []
        for _, _, kind, data in events:
            if kind == "w":
                addr, value = data
                if addr == 0xC000:
                    latch = value
                elif addr == 0xC001:
                    reload = True
                elif addr == 0xE000:
                    enabled = False
                elif addr == 0xE001:
                    enabled = True
            else:
                if counter == 0 or reload:
                    counter, reload = latch, False
                else:
                    counter -= 1
                if counter == 0 and enabled:
                    predicted.append(data)
        actual = [line for line, cycle in rec.irqs[k] if line < 240]
        total += 1
        match += predicted == actual
    return total, match


# --- pictures -------------------------------------------------------------------------

CROP = 6                # SNES line s shows NES line s + 6 (224 of the 240 lines)


def dropout_lines(oam, ctrl):
    """NES lines where more than 8 sprites meet: the NES drops some, the SNES
    does not (the flicker the port removes), so the pictures may differ."""
    h = 16 if ctrl & 0x20 else 8
    count = [0] * 256
    for i in range(64):
        y = oam[4 * i]
        if y >= 0xEF:
            continue
        for line in range(y + 1, min(256, y + 1 + h)):
            count[line] += 1
    return {line for line in range(240) if count[line] > 8}


MIDLINE_X = 192         # differences only right of this: a write in the visible
                        # part of a line, which HDMA can only apply from the next


def pixel_check(c, rec, k, oam, ctrl, stats, first, deferred=False):
    """The SNES picture against Mesen's for frame k, at 15-bit colour: NES
    lines 6-229, leaving out the lines where the NES dropped sprites. A
    differing picture counts as explained when the vblank deferred a
    transfer (deferred: an image or row arrives a frame late) or when every
    differing pixel is right of MIDLINE_X (a mid-line write)."""
    import numpy as np
    snes_img = np.asarray(c.image(), dtype=np.uint8) >> 3
    nes = np.frombuffer(rec.shots[k], dtype=np.uint8).reshape(240, 256, 3)[CROP:CROP + 224] >> 3
    diff = (snes_img != nes).any(axis=2)
    skip = [line - CROP for line in dropout_lines(oam, ctrl) if CROP <= line < CROP + 224]
    diff[skip, :] = False
    n = int(diff.sum())
    stats["pictures compared"] += 1
    stats["lines left out for the NES sprite dropout"] += len(skip)
    if n == 0:
        stats["pictures identical"] += 1
        return
    rows = sorted(set(np.nonzero(diff)[0].tolist()))
    stats["pixels differing"] += n
    rec.bad_shots[k] = (snes_img, nes, diff)
    if deferred:
        stats["pictures differing: a transfer deferred"] += 1
    elif not diff[:, :MIDLINE_X].any():
        stats["pictures differing: mid-line writes only"] += 1
    else:
        stats["pictures differing: unexplained"] += 1
        first.setdefault("picture", (k, n, [r + CROP for r in rows[:8]]))


# --- run and compare ------------------------------------------------------------------

def run(rec, rom_data, sfc, labels, apu=False, core=None, every=1):
    from tools.snes import emu as snes
    from tools.snes import apu_packets
    exp = Expect(rom_data)
    c = snes.Console(sfc, core=core)
    stats = collections.Counter()
    first = {}
    shadow = apu_packets.ApuShadow()
    want_pkt = b""
    deferred_frames = set()
    last_deferred = 0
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
            d = c.peek16(labels["rt_vblank_deferred"])
            if d != last_deferred:
                deferred_frames.update((k, k + 1))
                last_deferred = d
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
            if k in rec.shots:
                pixel_check(c, rec, k, oam, ctrl, stats, first, deferred=k in deferred_frames)
            for name, got, want in (
                    ("nametable 0", vram[0x3000:0x3000 + 1920], exp.tilemap(nt, 0)),
                    ("nametable 1", vram[0x3000 + 0x800:0x3800 + 1920], exp.tilemap(nt, 1))):
                ok = got == want
                if not ok and k in deferred_frames:
                    # (the vblank's budget left rows for the next frame:
                    # the order is OAM, palette, CHR, rows)
                    stats[name + " a row deferred"] += 1
                    continue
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


def save_bad_shots(rec, out):
    import numpy as np
    from PIL import Image
    os.makedirs(out, exist_ok=True)
    for k, (a, b, d) in sorted(rec.bad_shots.items())[:20]:
        vis = np.concatenate([a << 3, b << 3, (d[:, :, None] * 255).repeat(3, 2)], axis=1)
        Image.fromarray(vis.astype(np.uint8)).save(os.path.join(out, "frame%05d.png" % k))


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--play", default="stage1")
    ap.add_argument("--frames", type=int, default=3000)
    ap.add_argument("--apu", action="store_true")
    ap.add_argument("--rom")
    ap.add_argument("--every", type=int, default=1, help="compare every n-th frame")
    ap.add_argument("--shots", type=int, default=0, metavar="N",
                    help="compare the pictures of every N-th frame (and save the differing ones in out/rt_shots/)")
    args = ap.parse_args(argv)
    shots = range(0, args.frames, args.shots) if args.shots else ()
    rec, rom_data = record(args.play, args.frames, args.rom, shots=shots)
    nes_path = disasm.NES_ROM
    sfc, labels = build_rom(rec, nes_path, args.apu)
    print("%s: %d frames, trace %d KB" % (sfc, len(rec.frames), sum(map(len, rec.frames)) // 1024))
    stats, first, deferred = run(rec, rom_data, sfc, labels, args.apu, every=args.every)
    total, match = predict_irqs(rec)
    stats["MMC3 IRQ lines predicted (frames)"] = match
    for k, v in sorted(stats.items()):
        print("  %-24s %d" % (k, v))
    print("  transfers deferred %d, flushes past the vblank %d, latest line %d" % deferred)
    for k, v in first.items():
        print("  first %s difference: %s" % (k, v))
    if rec.bad_shots:
        save_bad_shots(rec, os.path.join(ROOT, "out", "rt_shots"))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
