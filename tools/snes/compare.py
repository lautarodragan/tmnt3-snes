"""Compare two machines logic frame by logic frame (docs/snes-port.md, 5.1):
the RAM ($0000-$07FF) after every logic frame of the same play, from
power-on, with logic-frame inputs (tools/emu/sync.py).

    python3 -m tools.snes.compare stage2 --a nes --b nes-lagfree --frames 2000
    python3 -m tools.snes.compare stage1 --a nes --b snes --frames 300
    python3 -m tools.snes.compare --list

Machines: nes, nes-lagfree, snes, snes-bsnes (tools/emu/sync.py). Each run
is recorded in turn (the cores are process-wide singletons) and then
compared. Left out of the comparison (EXCLUDE): the stack page, the OAM
buffer, the IRQ machinery, and the random number generator unless --rng
(two machines with different CPU timing stir it differently, section 3.9;
the VERIFY builds of milestone 5 take it from a mailbox).

--verify: both ROMs are VERIFY builds (make VERIFY=1, make snes VERIFY=1,
from the src/hw.inc pass on): the harness writes the same RNG to both
machines' mailboxes before every logic frame (tools/emu/sync.py), and the
RNG bytes are compared too: any difference is then a real one. --report
writes every differing frame and address as JSON.

Until the SNES build runs the game (the src/hw.inc pass), only nes against
nes-lagfree compares anything, and without VERIFY builds it diverges where
the RNG does (the lag-free NES idles longer, so its idle loop stirs the RNG
more).
"""
import argparse
import json
import sys

from tools.snes import sync
from tools.emu import plays

# (start, length, what): RAM bytes not compared (src/ram.inc names)
EXCLUDE = [
    (0x0100, 0x100, "stack page"),
    (0x0200, 0x100, "oam_buffer"),
    (0x00E3, 3, "irq_trampoline"),
    (0x00E6, 1, "irq_count"),
]
RNG = [(0x0043, 2, "random_hi/random_lo"), (0x037F, 1, "the idle loop's RNG scratch")]
# bytes whose value depends on which frames lag (the SNES port's lag frames
# fall elsewhere): left out of the SNES comparisons
LAG = [(0x00F0, 1, "zp_F0: the $A000 bank kept around a sound call, also by update_sound_lagged")]
# the sound driver's RAM: it runs once per vblank, lagged or not (the music
# goes on while the logic freezes), so on a machine that lags in other
# frames it is that many steps ahead or behind: left out of the SNES
# comparisons with LAG (the driver's state at $0100-$0147 is in the stack
# page, out already)
SOUND = [(0x00D0, 16, "sound_stream ... sound_channel_flags (sound driver)"),
         (0x07C0, 0x3C, "sound_ptr_lo ... sound_return_hi (sound driver)")]


def mask(exclude):
    m = bytearray(b"\x01" * 0x800)
    for start, length, _ in exclude:
        m[start:start + length] = bytes(length)
    return m


def first_difference(a, b, m):
    """[(address, a, b)] of the compared bytes that differ."""
    return [(i, x, y) for i, (x, y) in enumerate(zip(a, b)) if x != y and m[i]]


def compare(ra, rb, exclude, limit=8, report=None):
    """Returns (frames compared, first differing frame or None, differences
    at that frame, frames that differ). report, a list, gets (frame,
    [(address, a, b)]) of every differing frame."""
    m = mask(exclude)
    # the same logic frames of both (a machine misses the sample of a logic
    # frame that ends in the emulated frame the next one starts in)
    # (counted from each machine's first sample: the counter's moves before
    # the game clears the RAM at power-on differ between the machines)
    ia = {i - ra.index[0]: r for i, r in zip(ra.index, ra.ram)} if ra.index else dict(enumerate(ra.ram))
    ib = {i - rb.index[0]: r for i, r in zip(rb.index, rb.ram)} if rb.index else dict(enumerate(rb.ram))
    frames = sorted(set(ia) & set(ib))
    first, diffs, count = None, [], 0
    for f in frames:
        if ia[f] == ib[f]:
            continue
        d = first_difference(ia[f], ib[f], m)
        if d:
            count += 1
            if report is not None:
                report.append((f, d))
            if first is None:
                first, diffs = f, d[:limit]
    return len(frames), first, diffs, count


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("play", nargs="?", default="stage1")
    ap.add_argument("--a", default="nes", choices=sync.MACHINES)
    ap.add_argument("--b", default="nes-lagfree", choices=sync.MACHINES)
    ap.add_argument("--rom-a")
    ap.add_argument("--rom-b")
    ap.add_argument("--frames", type=int, default=1000, help="game frames of play (after the start)")
    ap.add_argument("--rng", action="store_true", help="compare the RNG bytes too")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--verify", action="store_true",
                    help="VERIFY builds: feed the RNG mailbox, compare the RNG too")
    ap.add_argument("--report", metavar="JSON", help="every differing frame and address")
    args = ap.parse_args(argv)
    if args.list:
        print(" ".join(plays.PLAYS))
        return 0
    play = plays.PLAYS[args.play]
    recs = []
    for name, rom in ((args.a, args.rom_a), (args.b, args.rom_b)):
        c = sync.machine(name, rom)
        try:
            rec = sync.record(c, play, args.frames, name=name, verify=args.verify)
        except sync.Stall as e:
            print("%s: %s" % (name, e))
            return 2
        finally:
            c.close()
        print("%-12s %6d logic frames in %6d emulated (%d without logic)" % (
            name, rec.logic, rec.emulated, rec.lagged))
        recs.append(rec)
    # the RNG: VERIFY builds feed both the same values (record.rng), but the
    # NES's idle loop copies the next frame's into RAM before the sample,
    # the SNES takes it at its NMI: its RAM bytes are not compared, unless
    # --rng
    exclude = EXCLUDE + ([] if args.rng else RNG)
    if any(m.startswith("snes") for m in (args.a, args.b)):
        exclude = exclude + LAG + SOUND
    report = [] if args.report else None
    n, first, diffs, count = compare(recs[0], recs[1], exclude, report=report)
    if args.report:
        with open(args.report, "w") as f:
            json.dump({"a": args.a, "b": args.b, "play": args.play, "frames": n,
                       "excluded": [w for _, _, w in exclude],
                       "differences": [{"frame": fr, "bytes": [["%04X" % a, x, y] for a, x, y in d]}
                                       for fr, d in report]}, f, indent=0)
    if first is None:
        print("RAM identical for %d logic frames (%s left out)" % (
            n, ", ".join(w for _, _, w in exclude)))
        return 0
    print("RAM differs from logic frame %d (%d of %d frames differ):" % (first, count, n))
    for addr, x, y in diffs:
        print("  $%04X  %s $%02X  %s $%02X" % (addr, args.a, x, args.b, y))
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
