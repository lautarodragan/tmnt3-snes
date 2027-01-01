#!/usr/bin/env python3
"""The PRG views of the SNES port (docs/snes-port.md, 3.2), from the CDL.

A view is a 32 KB block of the SNES ROM: bank 30 at $8000, bank A at
$A000, bank C at $C000, bank 31 at $E000. The NES code runs in whichever
view holds the banks it uses, so the view set must serve every MMC3
mapping context of the CDL (cdl/tmnt3.cdl.json "contexts") in the windows
that context *used*: executed (code) or read by the CPU (data, vectors
included) or by OAM DMA, the "code"/"data"/"oamdma" lists the tracer
records per context (cores/patches/mesen-windows.patch). DMC fetches are
left out: the SNES port plays the samples from BRR copies, not from the
view.

    python3 -m tools.snes.views                   report (from cdl/tmnt3.cdl)
    python3 -m tools.snes.views --write           rewrite snes/views.txt
    python3 -m tools.snes.views --check           exit 1 if snes/views.txt is stale
    python3 -m tools.snes.views --table OUT.bin   the runtime's 32x32 view table,
                                                  from snes/views.txt alone

The set: every combination whose $A000 and $C000 windows were both used
needs its own view ("exact"); a context that used only one of them is
served by any view with that bank in that window ("fallback"); one that
used neither (fixed-bank code between two bank writes) by any view.
Banks that are still needed in one window only are paired up, regular
pairs (2k at $A000, 2k+1 at $C000) first. With the exact views forced,
that is the smallest set.

The table (1024 bytes, index A * 32 + C, the banks mapped at $A000 and
$C000) gives the view for any combination: the view the CDL assigned for
a seen one, else the exact view, else a view with the same $A000 bank
(the regular pair first), else one with the same $C000 bank, else view
0. Bit 7 is set for combinations the CDL never saw: a debug build traps
on those.
"""
import argparse
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, ROOT)

from tools.emu.cdl import Cdl  # noqa: E402
from tools.snes import disasm

CDL = disasm.CDL
VIEWS = os.path.join(ROOT, "snes", "views.txt")
FIXED = {0x8000: 30, 0xE000: 31}
WINDOWS = (0x8000, 0xA000, 0xC000, 0xE000)
UNSEEN = 0x80


def used_windows(use):
    """Windows whose contents matter in a context: code, CPU data, OAM DMA."""
    out = set()
    for kind in ("code", "data", "oamdma"):
        out.update(Cdl.use_windows(use, kind))
    return out


INFERRED = set()


def bank_windows(cdl):
    """{bank: windows its bytes were executed or read through}, plane B."""
    out = {}
    for off in range(0, cdl.prg_size):
        b = cdl.prg_b[off] & 0x0F
        if b:
            out.setdefault(off >> 13, set()).update(
                0x8000 + 0x2000 * w for w in range(4) if b >> w & 1)
    return out


def view_banks(view):
    a, c = view
    return {0x8000: 30, 0xA000: a, 0xC000: c, 0xE000: 31}


def serves(view, banks, used):
    vb = view_banks(view)
    return all(vb[w] == banks[WINDOWS.index(w)] for w in used)


def regular(view):
    a, c = view
    return a % 2 == 0 and c == a + 1


class Plan:
    def __init__(self, views, contexts):
        self.views = views          # [(A, C)]
        self.contexts = contexts    # [(banks, count, used, view index, kind)]


def plan(cdl):
    seen = bank_windows(cdl)
    ctxs = []
    for k in set(cdl.contexts) | set(cdl.context_use):
        if k in cdl.context_use:
            used = used_windows(cdl.context_use[k])
        else:
            # traced before the window column: the windows whose bank was
            # ever seen through them (plane B, all contexts together) are
            # the ones it may have used
            used = {w for i, w in enumerate(WINDOWS) if w in seen.get(k[i], ())}
            INFERRED.add(k)
        for w in used & set(FIXED):
            if k[WINDOWS.index(w)] != FIXED[w]:
                raise SystemExit("context %s uses %04X with bank %d: no view can serve it"
                                 % (k, w, k[WINDOWS.index(w)]))
        ctxs.append((k, cdl.contexts.get(k, 0), used))
    exact = {(k[1], k[2]) for k, _, used in ctxs if {0xA000, 0xC000} <= used}
    need_a = {k[1] for k, _, used in ctxs if 0xA000 in used and 0xC000 not in used}
    need_c = {k[2] for k, _, used in ctxs if 0xC000 in used and 0xA000 not in used}
    need_a -= {a for a, _ in exact}
    need_c -= {c for _, c in exact}
    extra = []
    for a in sorted(need_a):
        if a % 2 == 0 and a + 1 in need_c:
            extra.append((a, a + 1))
            need_c.discard(a + 1)
    need_a -= {a for a, _ in extra}
    la, lc = sorted(need_a), sorted(need_c)
    while la or lc:
        a = la.pop(0) if la else None
        c = lc.pop(0) if lc else None
        if a is None:
            a = c - 1 if c % 2 else c
        if c is None:
            c = a + 1 if a % 2 == 0 else a
        extra.append((a, c))
    views = sorted(set(exact) | set(extra), key=lambda v: (not regular(v), v))
    if not views:
        views = [(0, 1)]
    out = []
    for k, n, used in sorted(ctxs, key=lambda t: (-t[1], t[0])):
        pair = (k[1], k[2])
        if pair in views and serves(pair, k, used):
            idx, kind = views.index(pair), "exact"
        else:
            cands = [i for i, v in enumerate(views) if serves(v, k, used)]
            # among them, one that also has the context's other banks: code
            # that did not use a window in the traces may still read it
            # (an NMI between two bank writes reads the bank number at $A000)
            cands.sort(key=lambda i: (views[i][0] != k[1], views[i][1] != k[2],
                                      not regular(views[i]), i))
            idx, kind = cands[0], "fallback"
        if k in INFERRED:
            kind += "*"
        out.append((k, n, used, idx, kind))
    return Plan(views, out)


def fmt_used(used):
    return "".join("8ACE"[WINDOWS.index(w)] if w in used else "." for w in WINDOWS)


def render(p, cdl_name):
    total = sum(n for _, n, _, _, _ in p.contexts) or 1
    per_view = {}
    for k, n, used, idx, kind in p.contexts:
        s = per_view.setdefault(idx, [0, 0, 0])
        s[0] += 1
        s[1] += n
        s[2] += n if kind.startswith("exact") else 0
    lines = [
        "# The PRG views of the SNES port (docs/snes-port.md, 3.2). Generated by",
        "# tools/snes/views.py from %s: do not edit; rerun after a trace." % cdl_name,
        "#",
        "# view: the SNES bank $80+view holds bank 30, A000, C000, bank 31 at $8000-$FFFF.",
        "# kind: pair (2k, 2k+1) or other; contexts and instructions: what the CDL ran",
        "# in that view (share of all instructions), of which in its own combination.",
        "#",
        "# view  A000  C000  kind   contexts  instructions  share   own",
    ]
    for i, v in enumerate(p.views):
        c, n, own = per_view.get(i, [0, 0, 0])
        lines.append("view %3d  %4d  %4d  %-5s  %8d  %12d  %5.2f%%  %5.2f%%" % (
            i, v[0], v[1], "pair" if regular(v) else "other", c, n, 100.0 * n / total,
            100.0 * own / total))
    lines += [
        "#",
        "# Every mapping context of the CDL: banks at $8000 $A000 $C000 $E000, the",
        "# windows it used (8 A C E: executed, read by the CPU or by OAM DMA), the",
        "# instructions it ran, and its view (exact: its own combination; *: traced",
        "# before the window column, used windows inferred from plane B).",
        "#",
        "#    $8000 $A000 $C000 $E000  used  instructions  view  kind",
    ]
    for k, n, used, idx, kind in p.contexts:
        lines.append("ctx  %5d %5d %5d %5d  %s  %12d  %4d  %s" % (k + (fmt_used(used), n, idx, kind)))
    exact_n = sum(n for _, n, _, _, kind in p.contexts if kind.startswith("exact"))
    pairs_n = sum(n for _, n, _, idx, _ in p.contexts if regular(p.views[idx]))
    lines += [
        "#",
        "# %d views, %d contexts; instructions in their own view %.2f%%, in a fallback %.2f%%;"
        % (len(p.views), len(p.contexts), 100.0 * exact_n / total, 100.0 * (total - exact_n) / total),
        "# in the regular pairs' views %.2f%%." % (100.0 * pairs_n / total),
    ]
    return "\n".join(lines) + "\n"


def read_views(path=VIEWS):
    """(views [(A, C)], {(A, C): view} of the seen contexts with $8000/$E000
    = 30/31) from snes/views.txt."""
    views, seen = [], {}
    with open(path) as f:
        for line in f:
            t = line.split()
            if not t or t[0].startswith("#"):
                continue
            if t[0] == "view":
                if int(t[1]) != len(views):
                    raise ValueError("%s: views out of order" % path)
                views.append((int(t[2]), int(t[3])))
            elif t[0] == "ctx":
                b = tuple(int(x) for x in t[1:5])
                if b[0] == 30 and b[3] == 31:
                    seen[(b[1], b[2])] = int(t[7])
    return views, seen


def table(views, seen):
    out = bytearray(1024)
    for a in range(32):
        for c in range(32):
            if (a, c) in seen:
                v = seen[(a, c)]
            elif (a, c) in views:
                v = views.index((a, c)) | UNSEEN
            else:
                same_a = [i for i, x in enumerate(views) if x[0] == a]
                same_a.sort(key=lambda i: (not regular(views[i]), i))
                same_c = [i for i, x in enumerate(views) if x[1] == c]
                v = (same_a or same_c or [0])[0] | UNSEEN
            out[a * 32 + c] = v
    return bytes(out)


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--cdl", default=CDL)
    ap.add_argument("--views", default=VIEWS)
    ap.add_argument("--write", action="store_true", help="rewrite the views file")
    ap.add_argument("--check", action="store_true", help="exit 1 if the views file is stale")
    ap.add_argument("--table", metavar="OUT", help="write the 32x32 view table (from the views file)")
    args = ap.parse_args(argv)
    if args.table:
        views, seen = read_views(args.views)
        if len(views) > 64:
            raise SystemExit("%d views: more than the 64 FastROM banks" % len(views))
        os.makedirs(os.path.dirname(os.path.abspath(args.table)), exist_ok=True)
        with open(args.table, "wb") as f:
            f.write(table(views, seen))
        return 0
    p = plan(Cdl.load(args.cdl))
    cdl = os.path.abspath(args.cdl)
    text = render(p, os.path.relpath(cdl, disasm.DISASM if cdl.startswith(disasm.DISASM + os.sep) else ROOT))
    if args.check:
        old = open(args.views).read() if os.path.exists(args.views) else ""
        if old != text:
            print("%s is stale: python3 -m tools.snes.views --write" % args.views)
            return 1
        return 0
    if args.write:
        os.makedirs(os.path.dirname(args.views), exist_ok=True)
        with open(args.views, "w") as f:
            f.write(text)
    else:
        sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
