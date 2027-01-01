"""Long parity test: the lag-free NES against the lag-free SNES, logic frame
by logic frame, with constant offsets told apart from drift.

    python3 -m tools.snes.parity [PLAY ...] [--frames 2400] [--json OUT]

Default plays: stage2, stage2_2p, stage1, stage3. Both machines run their
VERIFY build (tools/snes/bench.py: verify_roms) with the RNG and the pads
fed per logic frame (tools/emu/sync.py: Feeder), each with its CPU sped up
so that it never lags (sync.machine "nes-lagfree", "snes-lagfree"); the RAM
($0000-$07FF) is kept after every logic frame and compared by logic-frame
number.

What is compared: every byte but EXCLUDE below (each with the reason).
Two kinds of difference are told apart:

* **A constant offset**: the run is cut into segments at transitions (game
  mode, stage, play state); in each, the offset d (-MAX_OFFSET ... +MAX)
  is chosen under which the most frames of the SNES (frame f + d) equal the
  NES's (frame f). A segment whose best offset is not 0 is reported with
  where it starts: the port is d logic frames ahead or behind there, which
  does not change the game.
* **Drift or a real difference**: inside a segment, the best offset of
  each window of WINDOW frames; if it moves, the offset grows (drift). And
  every frame that differs under the segment's offset is a residual
  difference, reported with the bytes, their first frame and count.

Residual differences that are understood are classified (KNOWN) instead of
failing the test, each with its explanation; anything else fails:

* the same code address in both builds: a pointer left in RAM (a jump
  table's target, a return address the game keeps) to a routine of the
  fixed banks, whose addresses differ in the SNES build (bank 31 holds the
  runtime's stubs). Two bytes that differ as a word are equal when both
  words name the same label + offset in their build;
* stage 2's water bands ($0390-$03BA): the NES moves them in the IRQ at
  line 2, the SNES at the start of its NMI, before the game logic; a logic
  write to a band in the frame's first lines (on the lag-free NES the
  "line 2" comes after 250 extra scanlines) then lands in a different
  order, for the frames until the bands' periodic reset (11 frames at
  most). Only the band scroll on screen is affected.
* stage 3's sprite wave: irq_parallax_bands' first split sets sprite_wave_y
  (the waves' bob), which draw_objects subtracts from every object's
  height. On the lag-free NES the first IRQ comes after the frame's work
  (250 extra scanlines after the NMI), so the objects are drawn with the
  frame's old value; the SNES (and the real NES, whose line-47 IRQ comes
  before draw_objects) with the new one: the last object's zp_1E and zp_09
  differ by the wave's step, nothing else.

Exit status 0 when every play has no unexplained residual and no drift.
"""
import argparse
import json
import os
import subprocess
import sys
import tempfile

import numpy as np

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, ROOT)

from tools.snes import sync  # noqa: E402  (first: it puts the disassembly on sys.path)
from tools.emu import game, plays  # noqa: E402

DEFAULT_PLAYS = ["stage2", "stage2_2p", "stage1", "stage3"]
MAX_OFFSET = 8
WINDOW = 200

# (start, length, why): RAM not compared
EXCLUDE = [
    (0x0100, 0x100, "the stack page: return addresses of two different builds (the SNES's runtime "
                    "calls) and the sound driver's state ($0100-$0147, see SOUND)"),
    (0x0200, 0x100, "oam_buffer: the SNES draws its sprites straight into the SNES OAM buffer; only the "
                    "OAM DMA reads it on the NES"),
    (0x00E3, 3, "irq_trampoline: the IRQ handler's address (bank 31 of each build)"),
    (0x00E6, 1, "irq_count: the SNES replays a frame's IRQs at once"),
    (0x0043, 2, "random_hi/random_lo: VERIFY builds copy the mailbox at the start of every logic frame "
                "on both; between frames the idle loop copies the next frame's, so the sampled value "
                "depends on when the sample falls (a lagging frame on the SNES: before the idle loop "
                "ran); the logic's use of it is checked through everything it decides"),
    (0x037F, 1, "the idle loop's RNG scratch (not used by VERIFY builds)"),
]
# the sound driver: it runs once per vblank, lagged or not; the lag-free
# SNES still lags a frame at a few loads (two compressed screens drawn in
# one NES frame: the intro's pictures), so its music is that many vblanks
# ahead until the next song starts
SOUND = [(0x00D0, 16, "sound_stream ... sound_channel_flags (sound driver)"),
         (0x07C0, 0x3C, "sound_ptr_lo ... sound_return_hi (sound driver)"),
         (0x00F0, 1, "zp_F0: the $A000 bank kept around a sound call, also by update_sound_lagged")]
WATER = (0x0390, 0x03BB)
SPRITE_WAVE_Y = 0x078D
WATER_HEAL = 11
SEGMENT_KEYS = (game.GAME_MODE, game.STAGE, game.PLAY_STATE)


def mask(exclude):
    m = np.ones(0x800, dtype=bool)
    for start, length, _ in exclude:
        m[start:start + length] = False
    return m


# --- code addresses of the two builds ---------------------------------------------

def _labels(defines, cfg):
    """{PRG offset: label} (global labels) of the game built with defines and
    cfg: "SNES" among the defines is the SNES program (the disassembly's
    src/ patched, build/snes/src: tools/snes/disasm.py), else the
    disassembly's NES build; cfg "src/tmnt3.cfg" is the disassembly's."""
    from tools.snes import disasm, nesdbg
    with tempfile.TemporaryDirectory() as tmp:
        obj, dbg, rom = (os.path.join(tmp, n) for n in ("p.o", "p.dbg", "p.nes"))
        others = [d for d in defines if d != "SNES"]
        if "SNES" in defines:
            cmd = disasm.program_ca65(obj, others)
        else:
            cmd = disasm.nes_ca65(obj, others)
        if cfg == "src/tmnt3.cfg":
            cfg = disasm.NES_CFG
        subprocess.check_call(cmd, cwd=ROOT)
        subprocess.check_call(["ld65", "-C", cfg, "--dbgfile", dbg, "-o", rom, obj], cwd=ROOT)
        info = nesdbg.parse(dbg)
    return {off: name for name, off in info.symbols.items() if not name.startswith("@")}


class CodeMap:
    """A word in RAM as a code address of the fixed banks: (label, offset)."""

    def __init__(self, defines, cfg, labels=None):
        labs = _labels(defines, cfg) if labels is None else labels
        self.offs = sorted(o for o in labs if o >= 0x3C000)
        self.names = labs
        self.by_name = {labs[o]: o for o in self.offs}

    @staticmethod
    def address(off):
        return off - 0x3C000 + 0x8000 if off < 0x3E000 else off - 0x3E000 + 0xE000

    def name(self, word):
        if 0x8000 <= word < 0xA000:
            off = 0x3C000 + word - 0x8000
        elif word >= 0xE000:
            off = 0x3E000 + word - 0xE000
        else:
            return None
        import bisect
        i = bisect.bisect_right(self.offs, off) - 1
        if i < 0:
            return None
        base = self.offs[i]
        if (base < 0x3E000) != (off < 0x3E000):
            return None
        return self.names[base], off - base


def code_high_pairs(maps):
    """{(NES high byte, SNES high byte)} of the fixed banks' labels found in
    both builds."""
    out = set()
    for name, off in maps[0].by_name.items():
        o2 = maps[1].by_name.get(name)
        if o2 is not None:
            out.add((maps[0].address(off) >> 8, maps[1].address(o2) >> 8))
    return out


# scratch bytes of dispatch_jump_table: zp_08/09 the table, zp_0A/0B the
# target; the low byte is often reused at once, the high byte left behind
POINTER_SCRATCH = (0x00, 0x01, 0x08, 0x09, 0x0A, 0x0B)


def same_code(a, b, addr, maps, pairs=None):
    """Bytes at addr differ: is it a word (addr-1 or addr as the low byte)
    holding the same code address in both builds? Or, in POINTER_SCRATCH,
    the high byte of such an address left behind (a pair of high bytes of
    the same label in the two builds)?"""
    if pairs is not None and addr in POINTER_SCRATCH and (int(a[addr]), int(b[addr])) in pairs:
        return True
    for lo in (addr - 1, addr):
        if lo < 0 or lo + 1 >= 0x800:
            continue
        wa = int(a[lo]) | int(a[lo + 1]) << 8
        wb = int(b[lo]) | int(b[lo + 1]) << 8
        if wa == wb:
            continue
        na, nb = maps[0].name(wa), maps[1].name(wb)
        if na is not None and na == nb:
            return True
    return False


# --- recording ---------------------------------------------------------------------

def record(machine, rom, play, frames):
    c = sync.machine(machine, rom)
    try:
        rec = sync.record(c, play, frames, name=machine, verify=True)
    finally:
        c.close()
    base = rec.index[0]
    idx = np.array([i - base for i in rec.index])
    ram = np.frombuffer(b"".join(rec.ram), dtype=np.uint8).reshape(-1, 0x800)
    keys = ram[:, list(SEGMENT_KEYS)]
    return {"index": idx, "ram": ram, "keys": keys, "emulated": rec.emulated}


def dense(r):
    """RAM by logic frame 0..N-1 (a frame missing from the samples takes the
    previous one's) and which frames were really sampled."""
    n = int(r["index"].max()) + 1
    out = np.zeros((n, 0x800), dtype=np.uint8)
    have = np.zeros(n, dtype=bool)
    out[r["index"]] = r["ram"]
    have[r["index"]] = True
    for i in range(1, n):
        if not have[i]:
            out[i] = out[i - 1]
    return out, have


# --- comparison ----------------------------------------------------------------------

def segments(keys):
    """[(start, end)] of runs of equal (mode, stage, play state)."""
    out, start = [], 0
    for i in range(1, len(keys)):
        if (keys[i] != keys[i - 1]).any():
            out.append((start, i))
            start = i
    out.append((start, len(keys)))
    return out


def differs(A, B, m, lo, hi, d):
    """Bool per frame f in [lo, hi): A[f] != B[f + d] (masked); frames
    whose f + d is outside B count as differing."""
    n = hi - lo
    res = np.ones(n, dtype=bool)
    b0, b1 = max(lo + d, 0), min(hi + d, len(B))
    if b1 <= b0:
        return res
    a0, a1 = b0 - d, b1 - d
    res[a0 - lo:a1 - lo] = ((A[a0:a1] != B[b0:b1]) & m).any(axis=1)
    return res


def best_offset(A, B, m, lo, hi):
    best = None
    for d in sorted(range(-MAX_OFFSET, MAX_OFFSET + 1), key=abs):
        bad = int(differs(A, B, m, lo, hi, d).sum())
        if best is None or bad < best[1]:
            best = (d, bad)
    return best


def classify(A, B, f, d, m, maps):
    """The differing bytes of NES frame f against SNES frame f + d:
    ([(addr, a, b)] unexplained, {class: [(addr, a, b)]})."""
    a, b = A[f], B[f + d]
    unexplained, known = [], {}
    wave_step = (int(A[f][SPRITE_WAVE_Y]) - int(A[f - 1][SPRITE_WAVE_Y])) & 0xFF if f else 0
    wave = (wave_step and (int(a[0x1E]) - int(b[0x1E])) & 0xFF == wave_step
            and (int(b[0x09]) - int(a[0x09])) & 0xFF == wave_step)
    for addr in np.nonzero((a != b) & m)[0]:
        addr = int(addr)
        t = (addr, int(a[addr]), int(b[addr]))
        if wave and addr in (0x09, 0x1E):
            known.setdefault("sprite wave", []).append(t)
        elif same_code(a, b, addr, maps, maps[2]):
            known.setdefault("code address", []).append(t)
        elif WATER[0] <= addr < WATER[1]:
            known.setdefault("water bands", []).append(t)
        else:
            unexplained.append(t)
    return unexplained, known


def compare_play(name, ra, rb, maps, sound=False):
    A, ha = dense(ra)
    B, hb = dense(rb)
    m = mask(EXCLUDE + ([] if sound else SOUND))
    n = min(len(A), len(B))
    keys = A[:n][:, list(SEGMENT_KEYS)]
    report = {"play": name, "frames": n, "segments": [], "drift": [], "residual": {}, "known": {},
              "water_runs": []}
    water_frames = {}
    for lo, hi in segments(keys):
        d, bad = best_offset(A, B, m, lo, hi)
        seg = {"start": lo, "end": hi, "mode": [int(x) for x in keys[lo]], "offset": d,
               "differing": bad}
        # drift: the best offset of each window
        wins = []
        for w0 in range(lo, hi, WINDOW):
            w1 = min(hi, w0 + WINDOW)
            if w1 - w0 >= WINDOW // 2:
                wins.append((w0, best_offset(A, B, m, w0, w1)[0]))
        if len(set(o for _, o in wins)) > 1:
            report["drift"].append({"segment": lo, "windows": wins})
        report["segments"].append(seg)
        for f in np.nonzero(differs(A, B, m, lo, hi, d))[0] + lo:
            f = int(f)
            if f + d >= len(B) or f + d < 0:
                continue
            if d and f < lo + abs(d):
                # the frames where the offset changes: the machine that is
                # ahead has skipped (or the other repeated) these
                seg["realigned"] = seg.get("realigned", 0) + 1
                continue
            un, kn = classify(A, B, f, d, m, maps)
            for cls, ts in kn.items():
                k = report["known"].setdefault(cls, {})
                for addr, x, y in ts:
                    e = k.setdefault("%04X" % addr, [f, 0])
                    e[1] += 1
                if cls == "water bands":
                    for addr, _, _ in ts:
                        water_frames.setdefault(addr, []).append(f)
            for addr, x, y in un:
                e = report["residual"].setdefault("%04X" % addr, {"first": f, "count": 0, "nes": x, "snes": y,
                                                                  "frames": []})
                e["count"] += 1
                if len(e["frames"]) < 16:
                    e["frames"].append(f)
    for addr, fs in sorted(water_frames.items()):
        for f in fs:
            runs = report["water_runs"]
            if runs and runs[-1][0] == addr and runs[-1][2] == f - 1:
                runs[-1][2] = f
            else:
                runs.append([addr, f, f])
    long_water = [r for r in report["water_runs"] if r[2] - r[1] + 1 > WATER_HEAL]
    report["water_unhealed"] = long_water
    report["ok"] = not report["residual"] and not report["drift"] and not long_water
    return report


def print_report(r):
    print("%s: %d logic frames, %d segments" % (r["play"], r["frames"], len(r["segments"])))
    offs = [s for s in r["segments"] if s["offset"]]
    for s in offs:
        print("  offset %+d from logic frame %d to %d (mode/stage/state %s; %d frames at the start "
              "skipped)" % (s["offset"], s["start"], s["end"], s["mode"], s.get("realigned", 0)))
    if not offs:
        print("  no offset: every segment lines up at 0")
    for dr in r["drift"]:
        print("  DRIFT in the segment from %d: window offsets %s" % (dr["segment"], dr["windows"]))
    for cls, k in r["known"].items():
        print("  known (%s): %s" % (cls, ", ".join("$%s (%d frames from %d)" % (a, c, f)
                                                  for a, (f, c) in sorted(k.items())[:12])))
    for w in r["water_unhealed"]:
        print("  water band $%04X differs for %d frames from %d (more than %d)" % (
            w[0], w[2] - w[1] + 1, w[1], WATER_HEAL))
    for a, e in sorted(r["residual"].items(), key=lambda t: t[1]["first"])[:24]:
        print("  RESIDUAL $%s: %d frames from %d (NES $%02X, SNES $%02X there): %s" % (
            a, e["count"], e["first"], e["nes"], e["snes"], e["frames"][:8]))
    print("  %s" % ("clean" if r["ok"] else "NOT CLEAN"))


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("plays", nargs="*", default=DEFAULT_PLAYS)
    ap.add_argument("--frames", type=int, default=2400, help="logic frames of play (after the start)")
    ap.add_argument("--json", help="write the reports here")
    ap.add_argument("--sound", action="store_true", help="compare the sound driver's RAM too")
    ap.add_argument("--roms", nargs=2, metavar=("NES", "SFC"), help="VERIFY builds (default: built now)")
    args = ap.parse_args(argv)
    if args.roms:
        nes, sfc = args.roms
    else:
        from tools.snes import bench
        nes, sfc = bench.verify_roms(tempfile.mkdtemp())
    from tools.snes import bench
    maps = (CodeMap(["VERIFY"], "src/tmnt3.cfg"),
            CodeMap(["SNES", "VERIFY"] + bench.build_options(), "snes/program.cfg"))
    maps = maps + (code_high_pairs(maps),)
    reports, ok = [], True
    for name in args.plays:
        play = plays.PLAYS[name]
        ra = record("nes-lagfree", nes, play, args.frames)
        rb = record("snes-lagfree", sfc, play, args.frames)
        r = compare_play(name, ra, rb, maps, sound=args.sound)
        r["emulated"] = {"nes": ra["emulated"], "snes": rb["emulated"]}
        print_report(r)
        reports.append(r)
        ok = ok and r["ok"]
    if args.json:
        with open(args.json, "w") as f:
            json.dump(reports, f, indent=1)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
