#!/usr/bin/env python3
"""Measure what NES hardware TMNT III uses while a stage is played, for the
SNES port design (docs/snes-port.md, "What the game asks of the NES").

    python3 prototypes/snes/measure_hw.py [FRAMES] [PLAY ...]
    python3 prototypes/snes/measure_hw.py 5000 stage2_2p stage3

Throwaway research tool, outside the build: it runs the scripted plays of
tools/emu/plays.py (default: every stage in 1 player, then stage 2 in 2
players) for FRAMES game frames each, with the write watch of the patched
Mesen core on the MMC3 registers, the PPU registers and the APU registers,
and reads OAM after every frame. Only frames where the stage is being played
count. It prints one JSON line per play and writes out/snes_measure.json.

What it reports, per play:
  irq                 IRQs per frame (histogram)
  handler             the IRQ handler installed at the end of the frame
  chr_values          every value written to MMC3 R0-R5
  chr_nmi_changes     how many frames the NMI's set_chr_banks changed each
                      register from the frame before
  chr_mid             MMC3 R0-R5 writes from elsewhere (the IRQ handlers),
                      by writer PC and register
  mirroring           values written to MMC3_MIRRORING, and how many writes
                      came from outside the NMI
  ppudata             bytes the NMI's flush_ppu_queue wrote (max, average)
  ppuctrl             PPUCTRL values written
  dmc                 DMC_START values (which sample)
  apu                 APU register use (constant volume, sweep, ...)
  oam                 visible sprites per frame (max, average), frames with
                      the 64-entry buffer full, most sprites on one line,
                      frames with more than 8 (NES limit) and more than 32
                      (SNES limit) sprites on a line, tile index parity
                      (8x16 sprites: odd = pattern table $1000), the
                      behind-background attribute bit, the palettes used
"""
import collections
import copy
import json
import os
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
sys.path.insert(0, ROOT)
import tools.snes  # noqa: E402,F401  (puts the disassembly on sys.path: tools.emu)
from tools.emu import game, plays, retro, rom  # noqa: E402

FRAMES = int(sys.argv[1]) if len(sys.argv) > 1 else 4000
NAMES = sys.argv[2:] or ["stage%d" % i for i in range(1, 9)] + ["stage2_2p"]

# CPU address ranges of routines in the fixed banks (build/tmnt3.nes):
SET_CHR_BANKS = (0xF5A6, 0xF622)    # set_chr_banks, set_chr_banks_lag
FLUSH_PPU_QUEUE = (0x81A9, 0x821A)  # flush_ppu_queue
NMI = (0xF814, 0xF8A9)              # nmi_handler, nmi_lagged, set_scroll
IRQ_HANDLERS = (0xE800, 0xF559)     # the MMC3 IRQ handlers (tbl_irq_handlers)


def inside(pc, r):
    return r[0] <= pc < r[1]


def measure(c, play):
    st = collections.defaultdict(collections.Counter)
    n = collections.Counter()
    chr_values = collections.defaultdict(set)
    state = {"sel": 0, "prev": None, "armed": False, "counter": c.peek(game.GAME_FRAME)}
    for addr, length in ((0x8000, 2), (0xA000, 1), (0x2000, 8), (0x4000, 0x16)):
        c.watch(addr, length)
    c.timing(True, idle=[game.IDLE_LOOP])

    def on_frame(c):
        log = c.watch_log()
        frames = c.frames()
        now = c.peek(game.GAME_FRAME)
        lagged = now == state["counter"]
        state["counter"] = now
        if c.peek(game.PLAY_STATE) != game.PLAY_STATE_PLAYING or not state["armed"]:
            state["armed"] = True       # the first call also flushes start_game's logs
            return
        n["frames"] += 1
        n["lagged"] += lagged
        for f in frames:
            st["irq"][f.irq_count] += 1
        st["handler"]["%04X" % (c.peek(0xE4) | c.peek(0xE5) << 8)] += 1
        chr_now, ppudata = {}, 0
        for pc, loc, a, v, frame, dummy in log:
            if dummy:
                continue
            if a == 0x8000:
                state["sel"] = v
            elif a == 0x8001:
                r = state["sel"] & 7
                if r <= 5:
                    chr_values[r].add(v)
                    if inside(pc, SET_CHR_BANKS):
                        chr_now[r] = v
                    else:
                        st["chr_mid"]["%04X R%d" % (pc, r)] += 1
            elif a == 0xA000:
                st["mirroring"][v] += 1
                if not inside(pc, NMI):
                    n["mirroring_outside_nmi"] += 1
            elif a == 0x2007:
                if inside(pc, FLUSH_PPU_QUEUE):
                    ppudata += 1
                else:
                    n["ppudata_elsewhere"] += 1
            elif a == 0x2000:
                st["ppuctrl"]["%02X" % v] += 1
            elif a in (0x2005, 0x2006) and inside(pc, IRQ_HANDLERS):
                n["irq_%04X_writes" % a] += 1
            elif a == 0x4012:
                st["dmc"]["%02X" % v] += 1
            elif a in (0x4000, 0x4004, 0x400C):
                st["apu"]["%04X const=%d halt=%d" % (a, v >> 4 & 1, v >> 5 & 1)] += 1
            elif a in (0x4001, 0x4005):
                st["apu"]["%04X sweep=%d" % (a, v >> 7)] += 1
            elif a == 0x4008:
                st["apu"]["4008 control=%d" % (v >> 7)] += 1
            elif a == 0x400E:
                st["apu"]["400E short=%d" % (v >> 7)] += 1
            elif a == 0x4010:
                st["apu"]["4010 loop=%d rate=%d" % (v >> 6 & 1, v & 15)] += 1
        n["ppudata_max"] = max(n["ppudata_max"], ppudata)
        n["ppudata_sum"] += ppudata
        if chr_now:
            t = tuple(chr_now.get(r) for r in range(6))
            if state["prev"] is not None:
                for r in range(6):
                    if t[r] != state["prev"][r]:
                        st["chr_nmi_changes"]["R%d" % r] += 1
            state["prev"] = t
        oam = c.oam()
        lines = [0] * 256
        visible = 0
        for i in range(64):
            y, tile, attr = oam[4 * i], oam[4 * i + 1], oam[4 * i + 2]
            if y >= 0xEF:
                continue
            visible += 1
            st["oam"]["tile odd" if tile & 1 else "tile even"] += 1
            st["oam"]["behind bg" if attr & 0x20 else "in front"] += 1
            st["oam"]["palette %d" % (attr & 3)] += 1
            for line in range(y + 1, min(y + 17, 256)):
                lines[line] += 1
        n["oam_max"] = max(n["oam_max"], visible)
        n["oam_sum"] += visible
        n["oam_full_64"] += visible == 64
        most = max(lines)
        n["line_max"] = max(n["line_max"], most)
        n["frames_line_over_8"] += most > 8
        n["frames_line_over_32"] += most > 32

    for _ in plays.run(c, play, every=1000, on_frame=on_frame):
        pass
    out = dict(n)
    frames = max(1, n["frames"])
    out["ppudata_avg"] = round(n.pop("ppudata_sum") / frames, 2) if "ppudata_sum" in n else 0
    out["oam_avg"] = round(out.pop("oam_sum", 0) / frames, 1)
    out.pop("ppudata_sum", None)
    out["chr_values"] = {"R%d" % r: sorted(v) for r, v in sorted(chr_values.items())}
    for k, v in st.items():
        out[k] = dict(v.most_common(16))
    return out


def main():
    results = {}
    for name in NAMES:
        play = copy.copy(plays.PLAYS[name])
        play.frames = FRAMES
        c = retro.Console(rom.rom_path())
        results[name] = measure(c, play)
        print(name, json.dumps(results[name], default=str), flush=True)
    os.makedirs(os.path.join(ROOT, "out"), exist_ok=True)
    with open(os.path.join(ROOT, "out", "snes_measure.json"), "w") as f:
        json.dump(results, f, indent=1, default=str)


if __name__ == "__main__":
    main()
