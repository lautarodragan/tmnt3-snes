"""Where the SNES port's CPU time goes: snes9x's cycle profiler
(cores/patches/snes9x-profile.patch) over a stretch of frames, summed per
routine (the runtime's labels from build/tmnt3-snes.lbl, the game's from
the SNES program's debug information), in master cycles per frame and in
percent of a frame (262 lines of 1364).

    python3 -m tools.snes.profile START END [--top N] [--hold BUTTONS]

Frames START to END from power-on (no input unless --hold).
"""
import argparse
import bisect
import ctypes
import os
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, ROOT)

FRAME = 262 * 1364


def runtime_labels():
    """[(address, label)] of the runtime, every label of its procs (the
    runtime assembled with debug information into a temporary directory)."""
    import re
    mods = ["boot"] + ["runtime/" + m for m in RT_MODULES]
    with tempfile.TemporaryDirectory() as tmp:
        objs = []
        for m in mods:
            o = os.path.join(tmp, m.replace("/", "_") + ".o")
            subprocess.check_call(["ca65", "--cpu", "65816", "-g", "-I", "snes", "-I", "snes/runtime",
                                   "-I", "build/snes", "--bin-include-dir", "build/snes", "-o", o,
                                   "snes/%s.asm" % m], cwd=ROOT)
            objs.append(o)
        dbg = os.path.join(tmp, "rt.dbg")
        subprocess.check_call(["ld65", "-C", "snes/snes.cfg", "--dbgfile", dbg, "-o",
                               os.path.join(tmp, "rt.bin")] + objs, cwd=ROOT)
        scopes, out = {}, []
        for text in open(dbg):
            if text.startswith("scope\t"):
                kv = dict(p.split("=", 1) for p in text[6:].strip().split(","))
                scopes[kv["id"]] = kv.get("name", '""').strip('"')
        for text in open(dbg):
            if text.startswith("sym\t") and "type=lab" in text:
                kv = dict(p.split("=", 1) for p in text[4:].strip().split(","))
                a = int(kv["val"], 16)
                if a < 0xC00000:
                    continue
                name = kv["name"].strip('"')
                sc = scopes.get(kv.get("scope", ""), "")
                if sc and not name.startswith("@") and sc != name:
                    name = sc + "::" + name
                elif name.startswith("@"):
                    continue
                out.append((a, name))
    return sorted(set(out))


RT_MODULES = ["ppu", "oam", "vblank", "apu", "data", "verify", "init", "hwentry", "nmi", "irq"]


def program_labels():
    """[(bank, cpu address, label)] of the SNES program (src/ with -D SNES)."""
    from tools.snes import nesdbg
    with tempfile.TemporaryDirectory() as tmp:
        obj, dbg, rom = (os.path.join(tmp, n) for n in ("p.o", "p.dbg", "p.nes"))
        subprocess.check_call(["ca65", "-g", "-I", "src", "--bin-include-dir", "assets", "-D", "SNES",
                               "-I", "build/snes", "-I", "snes", "-o", obj, "src/main.asm"], cwd=ROOT)
        subprocess.check_call(["ld65", "-C", "snes/program.cfg", "--dbgfile", dbg, "-o", rom, obj], cwd=ROOT)
        info = nesdbg.parse(dbg)
    out = {}
    for name, off in info.symbols.items():
        if name.startswith("@"):
            continue
        out.setdefault(off >> 13, []).append((off & 0x1FFF, name))
    return {b: sorted(v) for b, v in out.items()}


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("start", type=int)
    ap.add_argument("end", type=int)
    ap.add_argument("--top", type=int, default=40)
    ap.add_argument("--sfc", default=os.path.join(ROOT, "build", "tmnt3-snes.sfc"))
    args = ap.parse_args(argv)
    from tools.emu import snes
    from tools.snes.views import read_views
    views, _ = read_views()
    c = snes.Console(args.sfc)
    L = c.lib
    L.retro_prof_cycles.restype = ctypes.POINTER(ctypes.c_uint32)
    L.retro_prof_counts.restype = ctypes.POINTER(ctypes.c_uint32)
    c.run(args.start)
    L.retro_prof_enable(1)
    L.retro_prof_clear()
    n = args.end - args.start
    c.run(n)
    L.retro_prof_enable(0)
    cyc = L.retro_prof_cycles()
    cnt = L.retro_prof_counts()
    import numpy as np
    cy = np.ctypeslib.as_array(cyc, shape=(1 << 24,))
    ct = np.ctypeslib.as_array(cnt, shape=(1 << 24,))
    rt = runtime_labels()
    rt_addr = [a for a, _ in rt]
    prog = program_labels()
    totals = {}
    for pc in np.nonzero(cy)[0]:
        pc = int(pc)
        bank, addr = pc >> 16, pc & 0xFFFF
        if bank >= 0xC0:
            i = bisect.bisect_right(rt_addr, pc) - 1
            name = "rt:" + (rt[i][1] if i >= 0 else "?")
        elif (bank & 0x7F) < len(views) and addr >= 0x8000:
            v = views[bank & 0x7F]
            nb = (30, v[0], v[1], 31)[(addr - 0x8000) >> 13]
            labs = prog.get(nb, [])
            i = bisect.bisect_right(labs, (addr & 0x1FFF, "\uffff")) - 1
            name = "%02X:%s" % (nb, labs[i][1] if i >= 0 else "?")
        elif addr < 0x2000:
            name = "wram"
        else:
            name = "bank %02X" % bank
        t = totals.setdefault(name, [0, 0])
        t[0] += int(cy[pc])
        t[1] += int(ct[pc])
    c.close()
    whole = sum(t[0] for t in totals.values())
    rt_sum = sum(t[0] for k, t in totals.items() if k.startswith("rt:"))
    print("frames %d-%d: %.1f%% of the frames busy (the rest waits), runtime %.1f%%, game %.1f%%"
          % (args.start, args.end, 100 * whole / (n * FRAME), 100 * rt_sum / (n * FRAME),
             100 * (whole - rt_sum) / (n * FRAME)))
    print("%-36s %10s %7s %10s" % ("routine", "cyc/frame", "%frame", "instr/fr"))
    for name, (cyc_, ins) in sorted(totals.items(), key=lambda kv: -kv[1][0])[:args.top]:
        print("%-36s %10d %6.1f%% %10.1f" % (name, cyc_ / n, 100 * cyc_ / (n * FRAME), ins / n))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
