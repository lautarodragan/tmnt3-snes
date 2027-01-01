"""Frame time of the SNES port against the NES: how many emulated frames
each takes for the same game work, in five stretches.

    python3 -m tools.snes.bench [intro attract stage2 stage2_2p stage3] [--frames N]

  intro      power-on to the title menu (GAME_MODE 2, submode 3)
  attract    the attract demo: N logic frames from its start
  stage2     stage 2 in 1 player (plays.py's script), N logic frames
  stage2_2p  the same in 2 players
  stage3     stage 3 in 1 player (its parallax bands: eight IRQs a frame)
  stage2_wave  stage 2 in 1 player going for the enemies (plays.py's aim), N
             logic frames from 1850 into the play: the surfing waves (SKIP)

For each: emulated frames on the NES (Mesen) and on the SNES (snes9x) for
the same logic frames, the SNES's lag (frames without a new logic frame),
the runtime's vblank counters (overruns: a flush ended after the vblank;
deferred: a frame left work for the next), and the SNES CPU's work per
logic frame (snes9x's profiler: all the cycles but the game's idle loop),
in percent of a frame (262 lines of 1364 master cycles): the robust number,
as the plays go their own way on each machine once their timing differs.
Under 100% on average is needed for no lag (the NES: 77% in stage 2 2P's
on-time frames, docs/profile-stage2.md).

The last column, "lag-free", is the same work as the game would take with
no lag at all, which the other numbers are not (the SNES's IRQ work is per
emulated frame, so a lagging stretch costs more per logic frame: lag feeds
itself, and the measured numbers jump between builds): a second SNES run
with snes9x's CPU overclock ("max": the game does not lag) counts how many
times each instruction runs per logic frame (at most as often as on the
normal run: that takes out the wait loops the faster CPU spins in); each
is charged the cycles it takes on the normal run. That is the number to
bring under 100%.

Two corrections keep it from moving with the normal run's lag (docs/
snes-native.md 9, "The lag-free figure"): the counts are capped at the
normal run's only where the overclocked run runs an instruction more than
SPIN times as often (a wait loop: before, every instruction was capped,
which undercounted the per-frame work a lagging run drops with its
pictures), and the DMA starts are charged what the overclocked run's own
transfers take (its "max" overclock costs 3 master cycles a CPU cycle and
a DMA byte, the real DMA 8 a byte: DMA_COST), not the normal run's average,
which grows with the transfers a lagging frame piles up. --cap-all gives
the old figure.
"""
import argparse
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, ROOT)

from tools.emu import game, plays  # noqa: E402
from tools.snes import sync

SFC = os.path.join(ROOT, "build", "tmnt3-snes.sfc")


def build_options():
    """The assemble-time options of the last `make snes` (build/snes/options.txt):
    ["SPC_DRIVER"] for `make snes SPC_DRIVER=1`, else []."""
    opts = os.path.join(ROOT, "build", "snes", "options.txt")
    if os.path.exists(opts) and "SPC_DRIVER=1" in open(opts).read().split():
        return ["SPC_DRIVER"]
    return []


def verify_roms(tmp):
    """(NES ROM, SNES ROM) of the VERIFY build (-D VERIFY: the RNG from the
    harness's mailbox, tools/emu/sync.py), built into directory tmp from
    the disassembly's src/ (the SNES one: its patched copy, build/snes/src)
    and the runtime of `make snes`."""
    import subprocess

    from tools.snes import disasm

    def run(*cmd):
        subprocess.check_call(cmd, cwd=ROOT)
    o = os.path.join(tmp, "n.o")
    nes = os.path.join(tmp, "verify.nes")
    run(*disasm.nes_ca65(o, ["VERIFY"], debug=False))
    run("ld65", "-C", disasm.NES_CFG, "-o", nes, o)
    o = os.path.join(tmp, "s.o")
    prg = os.path.join(tmp, "program.nes")
    sfc = os.path.join(tmp, "verify.sfc")
    dbg = os.path.join(tmp, "program.dbg")
    defines = ["VERIFY"] + build_options()  # (the runtime of the last `make snes`)
    run(*disasm.program_ca65(o, defines))
    run("ld65", "-C", "snes/program.cfg", "--dbgfile", dbg, "-o", prg, o)
    run(sys.executable, "-m", "tools.snes.mkrom", "--prg", prg, "--views", "snes/views.txt",
        "--runtime", "build/snes/runtime.bin", "--layout", "build/snes/layout.json", "--sprites", dbg,
        "--out", sfc, "--map", os.path.join(tmp, "views.map"))
    return nes, sfc


def feeder(c):
    """A function to call after every emulated frame: the VERIFY mailboxes
    (the RNG, sync.rng_value(i), and the pads) for the next logic frame i."""
    return sync.Feeder(c)


# snes9x's "max" overclock makes every CPU cycle and every DMA byte cost 3
# master cycles; a DMA byte costs 8 (SLOW_ONE_CYCLE)
DMA_COST = 8 / 3
SPIN = 2


def dma_starts():
    """The runtime's DMA starts (STA MDMAEN, $8D $0B $42) as profiler
    indices: the runtime runs in banks $C0 and $DF (snes/snes.cfg). Only executed
    ones count, so a match in data does no harm."""
    import re
    code = open(os.path.join(ROOT, "build", "snes", "runtime.bin"), "rb").read()
    # (RUNTIME at $C0:0000, VIEWTAIL, then RUNTIME2 at $DF:0000)
    return [0xC00000 + m.start() if m.start() < 0x8100 else 0xDF0000 + m.start() - 0x8100
            for m in re.finditer(b"\x8d\x0b\x42", code)]


def labels():
    out = {}
    for line in open(os.path.join(ROOT, "build", "tmnt3-snes.lbl")):
        t = line.split()
        out[t[2].lstrip(".")] = int(t[1], 16)
    return out


class Counter:
    """Emulated frames and logic frames (GAME_FRAME changes) of a console."""

    def __init__(self, c):
        self.c = c
        self.frames = 0
        self.logic = 0
        self.last = c.peek(game.GAME_FRAME)

    def step(self, n=1):
        for _ in range(n):
            self.c.run(1)
            if self.c.feed:
                self.c.feed()
            self.frames += 1
            g = self.c.peek(game.GAME_FRAME)
            if g != self.last:
                self.last = g
                self.logic += 1

    def until_logic(self, n, limit):
        start = self.logic
        while self.logic - start < n and self.frames < limit:
            self.step()


# plays measured from a later point of the play: logic frames of play left
# out before the counting starts (stage2_wave: stage 2's surfing waves, up to
# 12 foot soldiers and their splashes, from about 1850 logic frames in)
SKIP = {"stage2_wave": 1850}


def stretch(c, name, n, begin=lambda: None):
    """(emulated frames, logic frames) of stretch `name` on console c;
    begin() is called where the counting starts."""
    k = Counter(c)
    if name == "intro":
        while (c.peek(game.GAME_MODE), c.peek(0x21)) != (2, 3) and k.frames < 20000:
            k.step()
        return k.frames, k.logic
    if name == "attract":
        while c.peek(game.GAME_MODE) != 3 and k.frames < 20000:
            k.step()
        begin()
        k = Counter(c)
        k.until_logic(n, 30 * n)
        return k.frames, k.logic
    play = plays.PLAYS[name]
    skip = SKIP.get(name, 0)
    p = plays.Play(play.name, play.stage, n + skip, play.seed, players=play.players, menu=play.menu,
                   aim=play.aim, scroll=play.scroll)
    marks = {}

    def on_frame(cc):
        if "play" not in marks and cc.peek(game.PLAY_STATE) == game.PLAY_STATE_PLAYING \
                and cc.peek(game.GAME_MODE) == 6:
            marks["play"] = counter.logic
        if "start" not in marks and "play" in marks and counter.logic - marks["play"] >= skip:
            marks["start"] = (counter.frames, counter.logic)
            begin()
        counter.step(0)

    counter = Counter(c)
    run1 = c.run

    def run(m=1):
        for _ in range(m):
            run1(1)
            if c.feed:
                c.feed()
            counter.frames += 1
            g = c.peek(game.GAME_FRAME)
            if g != counter.last:
                counter.last = g
                counter.logic += 1
    c.run = run
    for _ in plays.run(c, p, every=10 ** 9, on_frame=on_frame,
                       start=lambda cc, stage, players, menu: sync.start_game(cc, stage, players, menu)):
        pass
    c.run = run1
    f0, l0 = marks.get("start", (0, 0))
    return counter.frames - f0, counter.logic - l0


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("stretches", nargs="*", default=["intro", "attract", "stage2", "stage2_2p", "stage3"])
    ap.add_argument("--frames", type=int, default=1500)
    ap.add_argument("--cap-all", action="store_true",
                    help="the old lag-free figure (before 2026-12): every instruction capped at its "
                    "normal-run count, the DMA starts charged the normal run's average")
    ap.add_argument("--no-verify", action="store_true",
                    help="the normal builds (the RNG, and so the plays, then depend on timing)")
    args = ap.parse_args(argv)
    import tempfile
    from tools.emu import retro
    from tools.snes import emu as snes
    from tools.emu.rom import rom_path
    tmp = tempfile.mkdtemp()
    if args.no_verify:
        nes_rom, sfc = rom_path(), SFC
    else:
        nes_rom, sfc = verify_roms(tmp)
    import ctypes
    import numpy as np
    from tools.snes import profile
    lb = labels()
    dma_pcs = dma_starts()
    prog = profile.program_labels()
    idle = [a for a, n in prog[31] if n == "reset_handler"][0]
    nxt = min(a for a, n in prog[31] if a > idle)
    idle_lo, idle_hi = 0xE000 + idle, 0xE000 + nxt
    # the idle loop's call of the runtime (the SPC700 driver build: rt_snd_feed,
    # which works only in the time the game leaves)
    rtl = profile.runtime_labels()
    feed = [(a, min(b for b, _ in rtl if b > a)) for a, n in rtl if n == "rt_snd_feed"]
    print("%-10s %8s %8s %8s %8s %7s %9s %9s %10s %9s" % ("stretch", "logic", "NES fr", "SNES fr", "SNES/NES",
                                                        "lag%", "overruns", "deferred", "work/logic", "lag-free"))
    for name in args.stretches:
        n = retro.Console(nes_rom)
        n.feed = None if args.no_verify else feeder(n)
        nf, nl = stretch(n, name, args.frames)
        n.close()
        s = snes.Console(sfc)
        s.feed = None if args.no_verify else feeder(s)
        L = s.lib
        L.retro_prof_cycles.restype = ctypes.POINTER(ctypes.c_uint32)
        L.retro_prof_enable(1)
        L.retro_prof_clear()
        sf, sl = stretch(s, name, args.frames, begin=L.retro_prof_clear)
        cy = np.ctypeslib.as_array(L.retro_prof_cycles(), shape=(1 << 24,))
        L.retro_prof_counts.restype = ctypes.POINTER(ctypes.c_uint32)
        ct = np.ctypeslib.as_array(L.retro_prof_counts(), shape=(1 << 24,))
        total = int(cy.sum())
        idle_mask = np.zeros(1 << 24, dtype=bool)
        for b in range(0x80, 0x91):
            idle_mask[(b << 16) | idle_lo:(b << 16) | idle_hi] = True
        for lo, hi in feed:
            idle_mask[lo:hi] = True
        idle_c = int(cy[idle_mask].sum())
        work = 100.0 * (total - idle_c) / max(1, sl) / (262 * 1364)
        avg = np.where(ct > 0, cy / np.maximum(ct, 1), 24.0)
        per_logic = ct.astype(np.float64) / max(1, sl)
        over = int.from_bytes(s.ram(lb["rt_vblank_overruns"] & 0x1FFFF, 2), "little")
        defer = int.from_bytes(s.ram(lb["rt_vblank_deferred"] & 0x1FFFF, 2), "little")
        s.close()
        s = snes.Console(sfc, options={"snes9x_overclock_cycles": "max"})
        s.feed = None if args.no_verify else feeder(s)
        L = s.lib
        L.retro_prof_counts.restype = ctypes.POINTER(ctypes.c_uint32)
        L.retro_prof_enable(1)
        L.retro_prof_clear()
        of, ol = stretch(s, name, args.frames, begin=L.retro_prof_clear)
        ct2 = np.ctypeslib.as_array(L.retro_prof_counts(), shape=(1 << 24,)).astype(np.float64)
        L.retro_prof_cycles.restype = ctypes.POINTER(ctypes.c_uint32)
        cy2 = np.ctypeslib.as_array(L.retro_prof_cycles(), shape=(1 << 24,)).astype(np.float64)
        ct2[idle_mask] = 0
        # the wait loops the faster CPU spins in: an instruction that runs
        # more than twice as often per logic frame as on the normal run is
        # counted as often as there (args.cap_all: every instruction, the
        # old figure)
        oc_counts = ct2 / max(1, ol)
        if args.cap_all:
            lag_free_counts = np.minimum(oc_counts, per_logic)
        else:
            lag_free_counts = np.where(oc_counts > SPIN * per_logic, per_logic, oc_counts)
        cost = avg.copy()
        if not args.cap_all:
            # the DMA starts: charged the bytes the overclocked run itself
            # transfers (DMA_COST), not the normal run's average
            for pc in dma_pcs:
                if ct2[pc] > 0:
                    cost[pc] = cy2[pc] / ct2[pc] * DMA_COST
        lagfree = 100.0 * float((lag_free_counts * cost).sum()) / (262 * 1364)
        s.close()
        if of > ol * 1.02:
            print("  (the overclocked run lagged too: %d frames for %d logic frames)" % (of, ol))
        print("%-10s %8d %8d %8d %8.2f %6.1f%% %9d %9d %9.1f%% %8.1f%%" % (
            name, sl, nf, sf, sf / max(1, nf), 100.0 * (sf - sl) / max(1, sf), over, defer, work, lagfree),
            flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
