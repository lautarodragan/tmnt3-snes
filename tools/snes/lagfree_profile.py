"""Where the lag-free work of a play's stretch goes, per routine (the method
of tools/snes/bench.py's lag-free column: an overclocked run's instruction
counts, the wait loops capped by the normal run's per logic frame, charged
the normal run's cycles, the DMA starts their own transfers), in percent of
a frame per logic frame.

    python3 -m tools.snes.lagfree_profile PLAY [--frames N] [--top N]
"""
import argparse
import bisect
import ctypes
import os
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, ROOT)

FRAME = 262 * 1364


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("play")
    ap.add_argument("--frames", type=int, default=1000)
    ap.add_argument("--top", type=int, default=40)
    ap.add_argument("--procs", action="store_true",
                    help="the runtime by proc (macro and local labels folded into theirs)")
    ap.add_argument("--save", metavar="NPZ", help="keep the per-address work (np.savez)")
    args = ap.parse_args(argv)
    import numpy as np
    from tools.snes import emu as snes
    from tools.snes import bench, profile
    from tools.snes.views import read_views
    _, sfc = bench.verify_roms(tempfile.mkdtemp())
    runs = []
    for opts in ({}, {"snes9x_overclock_cycles": "max"}):
        c = snes.Console(sfc, options=opts)
        c.feed = bench.feeder(c)
        L = c.lib
        L.retro_prof_cycles.restype = ctypes.POINTER(ctypes.c_uint32)
        L.retro_prof_counts.restype = ctypes.POINTER(ctypes.c_uint32)
        L.retro_prof_enable(1)
        L.retro_prof_clear()
        f, n = bench.stretch(c, args.play, args.frames, begin=L.retro_prof_clear)
        cy = np.ctypeslib.as_array(L.retro_prof_cycles(), shape=(1 << 24,)).astype(np.float64)
        ct = np.ctypeslib.as_array(L.retro_prof_counts(), shape=(1 << 24,)).astype(np.float64)
        runs.append((cy.copy(), ct.copy(), n))
        c.close()
    (cy, ct, n0), (cy2, ct2, n1) = runs
    avg = np.where(ct > 0, cy / np.maximum(ct, 1), 24.0)
    oc, pl = ct2 / max(1, n1), ct / max(1, n0)
    counts = np.where(oc > bench.SPIN * pl, pl, oc)       # (bench.py: only wait loops capped)
    for pc in bench.dma_starts():
        if ct2[pc] > 0:
            avg[pc] = cy2[pc] / ct2[pc] * bench.DMA_COST
    w = counts * avg
    views, _ = read_views()
    rt = profile.runtime_labels()
    if args.procs:
        rt = [(a, n) for a, n in rt if "MACRO" not in n and "::" not in n]
    ra = [a for a, _ in rt]
    if args.save:
        np.savez_compressed(args.save, w=w, n=counts, avg=avg)
    prog = profile.program_labels()
    totals = {}
    for pc in np.nonzero(w)[0]:
        pc = int(pc)
        bank, addr = pc >> 16, pc & 0xFFFF
        if bank >= 0xC0:
            i = bisect.bisect_right(ra, pc) - 1
            name = "rt:" + rt[i][1]
        elif (bank & 0x7F) < len(views) and addr >= 0x8000:
            v = views[bank & 0x7F]
            nb = (30, v[0], v[1], 31)[(addr - 0x8000) >> 13]
            labs = prog.get(nb, [])
            i = bisect.bisect_right(labs, (addr & 0x1FFF, "\uffff")) - 1
            name = "%02X:%s" % (nb, labs[i][1] if i >= 0 else "?")
        else:
            name = "other"
        totals[name] = totals.get(name, 0) + float(w[pc])
    idle = sum(v for k, v in totals.items() if k.endswith("reset_handler") or k.endswith("rt_snd_feed"))
    whole = sum(totals.values()) - idle
    rt_sum = sum(v for k, v in totals.items() if k.startswith("rt:"))
    print("%s: lag-free work %.1f%% of a frame per logic frame: runtime %.1f%%, game %.1f%%"
          % (args.play, 100 * whole / FRAME, 100 * rt_sum / FRAME, 100 * (whole - rt_sum) / FRAME))
    for k, v in sorted(totals.items(), key=lambda kv: -kv[1])[:args.top]:
        if not (k.endswith("reset_handler") or k.endswith("rt_snd_feed")):
            print("  %-36s %6.1f%%" % (k, 100 * v / FRAME))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
