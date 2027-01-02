"""The lag census: every lag frame of a play, against the NES without lag.

    python3 -m tools.snes.lag [stage1 ... stage8 stage2_wave] [--frames N]
                              [--sfc ROM] [--save DIR] [--list N]

Each play (the disassembly's tools/emu/plays.py, VERIFY builds: the RNG and
the pads by logic frame) runs from power-on on the NES without lag
(sync.LAG_FREE: 250 more scanlines of CPU after each NMI) and on the SNES at
its normal speed. A *lag frame* is what Mesen's counter counts: an emulated
frame in which the game does not read the pads, that is, one that starts no
logic frame (the NES NMI handler reads them once in each). The NES without
lag has them too: screen loads, the frames with the NMI off. So:

  lag      the SNES's lag frames in the play
  design   the lag-free NES's
  real     the lag frames the SNES has more than the lag-free NES, event by
           event: the logic frames where the SNES took longer than the NES,
           less those next to them (WINDOW) where it took less (the same load
           at another phase)
  late     vblanks that showed no new picture though the lag-free NES had one
           (a frame end not done in time: the last picture again), without
           the loads
  load     the busy part of each emulated frame (all but the game's idle
           loop), the play's mean, 99th percentile and the frames with no
           idle time at all

The census of docs/snes-native.md 9.5 is this tool's output;
tests/test_snes_lag.py is the gate.
"""
import argparse
import hashlib
import os
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, ROOT)

PLAYS = ["attract", "stage1", "stage2", "stage2_wave", "stage3", "stage4", "stage5", "stage6", "stage7", "stage8"]
ATTRACT = 12000     # logic frames of "attract": power-on, no input (the intro, the title, the demos)
WINDOW = 12         # logic frames around an event in which the SNES may make up for it
TAGS = ("mode", "submode", "state", "stage", "spawn", "enemies", "aux")


def tags(c):
    """What the game is doing (TAGS), to place an event."""
    from tools.emu import game
    r = c.ram(0, 0x800)
    return (r[game.GAME_MODE], r[game.GAME_SUBMODE], r[game.PLAY_STATE], r[game.STAGE], r[game.SPAWN_INDEX],
            sum(1 for i in range(game.ENEMY_SLOTS) if r[game.ENEMY_TYPE + i]),
            sum(1 for i in range(game.AUX_SLOTS) if r[game.AUX_TYPE + i]))


def run(console, name, frames, replay=None, probe=None):
    """Plays `name` for `frames` logic frames of play (from power-on).
    Returns (seq, tag, script): per logic frame (as sync.Feeder counts them)
    its emulated frame and its TAGS, and the script the play made: the pads
    of every logic frame and the bytes it poked, by logic frame. With
    replay (the script of another run) the play is that script instead of
    plays.py's, which reads the RAM at the emulated frames' ends: in the
    middle of a logic frame that runs past the vblank. So every machine plays
    the same game. probe(): called after every emulated frame."""
    from tools.emu import plays
    from tools.snes import bench, sync
    seq, tag, pokes = [], [], []
    feed = bench.feeder(console)
    state = {"frame": 0}
    run1, write1 = console.run, console.write_ram
    if replay:
        feed.pads = {i: bytes(p) for i, p in enumerate(replay["pads"])}
        todo = [tuple(int(x) for x in p) for p in replay["pokes"]][::-1]

    def step(n=1):
        for _ in range(n):
            run1(1)
            feed()
            state["frame"] += 1
            if probe:
                probe()
            while len(seq) < feed.started:
                seq.append(state["frame"])
                tag.append(tags(console))
            if replay:
                while todo and todo[-1][0] <= feed.started:
                    write1(*todo.pop()[1:])

    def write(address, data):
        if address < 0x800:
            pokes.append((feed.started, address, data))
        write1(address, data)
    if replay:
        while len(seq) < replay["logic"] and state["frame"] < 4 * replay["logic"] + 1000:
            step()
        return np_arrays(seq, tag), None
    console.run, console.write_ram = step, write
    play = plays.PLAYS.get(name)
    if not play:
        while len(seq) < (frames or ATTRACT):
            step()
    else:
        p = plays.Play(play.name, play.stage, frames or play.frames, play.seed, players=play.players,
                       menu=play.menu, stop_at_stage=play.stop_at_stage, aim=play.aim, scroll=play.scroll)
        for _ in plays.run(console, p, every=10 ** 9,
                           start=lambda c, stage, players, menu: sync.start_game(c, stage, players, menu)):
            pass
    console.run, console.write_ram = run1, write1
    pads = [tuple(feed.pads.get(i, (0, 0))) for i in range(feed.started + 1)]
    return np_arrays(seq, tag), dict(pads=pads, pokes=pokes, logic=len(seq))


def np_arrays(seq, tag):
    import numpy as np
    return np.array(seq), np.array(tag, dtype=np.uint8)


def nes_run(rom, name, frames, lagfree=True):
    """run() on the NES without lag, which makes the script, or the plain one
    (replaying it), kept in build/lag (they only change with the
    disassembly): dict seq, tag, and the script's pads, pokes, logic."""
    import numpy as np
    from tools.emu import plays, retro
    from tools.snes import sync
    key = hashlib.sha1(open(rom, "rb").read() + open(plays.__file__, "rb").read()).hexdigest()[:10]
    d = os.path.join(ROOT, "build", "lag")
    path = os.path.join(d, "%s_%s_%s_%s.npz" % ("neslf" if lagfree else "nes", name, frames or "all", key))
    if not os.path.exists(path):
        script = None if lagfree else nes_run(rom, name, frames)
        c = retro.Console(rom, options=sync.LAG_FREE if lagfree else None)
        (seq, tag), made = run(c, name, frames, replay=script)
        c.close()
        script = script or made
        os.makedirs(d, exist_ok=True)
        np.savez_compressed(path + ".tmp.npz", seq=seq, tag=tag, pads=np.array(script["pads"], dtype=np.uint8),
                            pokes=np.array(script["pokes"], dtype=np.int64).reshape(-1, 3), logic=script["logic"])
        os.replace(path + ".tmp.npz", path)
    z = np.load(path)
    return {k: z[k] for k in z.files}


class Probe:
    """Per emulated frame of an SNES console: the idle loop's part of it, and
    whether its vblank took a new picture (snes9x's profiler)."""

    def __init__(self, c, labels):
        import ctypes
        import numpy as np
        from tools.snes import bench, profile
        L = c.lib
        for f in (L.retro_prof_cycles, L.retro_prof_counts):
            f.restype = ctypes.POINTER(ctypes.c_uint32)
        L.retro_prof_enable(1)
        L.retro_prof_clear()
        self.cy = np.ctypeslib.as_array(L.retro_prof_cycles(), shape=(1 << 24,))
        self.ct = np.ctypeslib.as_array(L.retro_prof_counts(), shape=(1 << 24,))
        prog = profile.program_labels()
        idle = [a for a, n in prog[31] if n == "reset_handler"][0]
        nxt = min(a for a, n in prog[31] if a > idle)
        pcs = [b << 16 | 0xE000 + a for b in range(0x80, 0x91) for a in range(idle, nxt)]
        rtl = profile.runtime_labels()
        for a, n in rtl:
            if n == "rt_snd_feed":
                pcs += range(a, min(b for b, _ in rtl if b > a))
        self.idle_pcs = np.array(pcs)
        # the vblank takes a picture where rt_vblank clears frame_ready (STZ abs)
        code = open(os.path.join(ROOT, "build", "snes", "runtime.bin"), "rb").read()
        at = labels["rt_vblank"] & 0xFFFF
        stz = bytes([0x9C]) + (labels["frame_ready"] & 0xFFFF).to_bytes(2, "little")
        self.pic_pc = 0xC00000 | code.index(stz, at)
        self.last = (0, 0)
        self.idle, self.pics = [], []

    def __call__(self):
        now = int(self.cy[self.idle_pcs].sum(dtype="u8")), int(self.ct[self.pic_pc])
        self.idle.append(now[0] - self.last[0] & 0xFFFFFFFF)
        self.pics.append(now[1] - self.last[1] & 0xFFFFFFFF)
        self.last = now


def snes_run(sfc, name, script):
    """The script of nes_run on the SNES at normal speed: dict seq, tag, idle (master cycles of
    idle loop per emulated frame), pics (pictures sent per emulated frame)."""
    import numpy as np
    from tools.snes import bench, emu as snes
    c = snes.Console(sfc)
    probe = Probe(c, bench.labels())
    (seq, tag), _ = run(c, name, None, replay=script, probe=probe)
    c.close()
    return dict(seq=seq, tag=tag, idle=np.array(probe.idle),
                pics=np.array(probe.pics, dtype=np.uint8))


def loads(sfc, name, script, over=None, within=None):
    """The lag-free work of every logic frame (bench.py's "lag-free" column,
    frame by frame): the script on the SNES with its CPU overclocked, each
    instruction's runs in the frame charged the cycles it takes at normal
    speed (a first run), in percent of a frame, the idle loop left out.
    Returns (load per logic frame, which are of the play (playing), the work by address: (pcs, mean work, mean
    work of the play's frames over `over` percent, [(logic frame, (indices in pcs, work))] of those,
    the cost of a run of each)). within (first, end): the frames over `over`
    of these logic frames, of the play or not."""
    import ctypes
    import numpy as np
    from tools.snes import bench, emu as snes, sync
    c = snes.Console(sfc)
    p = Probe(c, bench.labels())
    (seq, _), _ = run(c, name, None, replay=script)
    cy, ct, n0 = p.cy.astype(np.float64), p.ct.astype(np.float64), len(seq)
    c.close()
    c = snes.Console(sfc, options=sync.SNES_LAG_FREE)
    L = c.lib
    for f in (L.retro_prof_cycles, L.retro_prof_counts):
        f.restype = ctypes.POINTER(ctypes.c_uint32)
    L.retro_prof_enable(1)
    L.retro_prof_clear()
    ct2 = np.ctypeslib.as_array(L.retro_prof_counts(), shape=(1 << 24,))
    pcs = np.nonzero(ct)[0]
    pcs = np.setdiff1d(pcs, p.idle_pcs)
    frames, last = [], [ct2[pcs].copy()]

    def each():
        now = ct2[pcs]
        frames.append(now - last[0])
        last[0] = now
        if len(frames) % 2000 == 0:
            pack()
    rows = []

    def pack():
        # (two passes would need the averages first: the counts are kept sparse)
        for f in frames:
            nz = np.nonzero(f)[0]
            rows.append((nz.astype(np.uint32), f[nz].astype(np.uint32)))
        frames.clear()
    (seq2, tag), _ = run(c, name, None, replay=script, probe=each)
    pack()
    cy2 = np.ctypeslib.as_array(L.retro_prof_cycles(), shape=(1 << 24,))[pcs].astype(np.float64)
    tot2 = ct2[pcs].astype(np.float64)
    c.close()
    cost = cy[pcs] / ct[pcs]
    dma = np.isin(pcs, bench.dma_starts())
    cost[dma] = cy2[dma] / np.maximum(tot2[dma], 1) * bench.DMA_COST
    per0, per2 = ct[pcs] / n0, tot2 / len(seq2)         # (wait loops: as often as at normal speed)
    cost = np.where(per2 > bench.SPIN * per0, cost * per0 / np.maximum(per2, 1e-9), cost) * 100 / (262 * 1364)
    load = np.zeros(len(seq2))
    mean, high, big = np.zeros(len(pcs)), np.zeros(len(pcs)), []
    at = np.searchsorted(seq2, np.arange(1, len(rows) + 1), side="right") - 1
    for (nz, k), i in zip(rows, at):
        w = k * cost[nz]
        if i >= 0:
            load[i] += w.sum()
            mean[nz] += w
            if over and w.sum() > over and (not within and playing(tag[i]) or within and within[0] <= i < within[1]):
                high[nz] += w
                big.append((int(i), nz, w))
    play = np.array([playing(t) for t in tag])
    return load, play, (pcs, mean / len(seq2), high / max(1, len(big)), big, cost)


def by_routine(pcs, work):
    """{routine: percent of a frame} of work by address."""
    import bisect
    from tools.snes import profile
    from tools.snes.views import read_views
    global _names
    if "_names" not in globals():
        views, _ = read_views()
        rt = [(a, n) for a, n in profile.runtime_labels() if "MACRO" not in n and "::" not in n]
        _names = views, rt, [a for a, _ in rt], profile.program_labels()
    views, rt, ra, prog = _names
    out = {}
    for pc, w in zip(pcs, work):
        if not w:
            continue
        pc = int(pc)
        bank, addr = pc >> 16, pc & 0xFFFF
        if bank >= 0xC0:
            name = "rt:" + rt[bisect.bisect_right(ra, pc) - 1][1]
        elif (bank & 0x7F) < len(views) and addr >= 0x8000:
            v = views[bank & 0x7F]
            nb = (30, v[0], v[1], 31)[(addr - 0x8000) >> 13]
            labs = prog.get(nb, [])
            i = bisect.bisect_right(labs, (addr & 0x1FFF, "\uffff")) - 1
            name = "%02X:%s" % (nb, labs[i][1] if i >= 0 else "?")
        else:
            name = "wram" if bank == 0x7E else "other"
        out[name] = out.get(name, 0) + w
    return out


def playing(tag):
    """Is it the play (or the demo), not the screens between?"""
    from tools.emu import game
    return tag[0] in (3, 6) and tag[2] == game.PLAY_STATE_PLAYING


def print_loads(name, load, play, work, over, top):
    import numpy as np
    pcs, mean, high, big, _ = work
    a, others = load[play], load[200:][~play[200:]]
    print("%-12s lag-free load: mean %.1f%%, 99th %.1f%%, 99.9th %.1f%%, worst %.1f%%, over 100%%: %d of %d; "
          "outside the play: worst %.1f%%, over 100%%: %d of %d"
          % (name, a.mean(), np.percentile(a, 99), np.percentile(a, 99.9), a.max(), int((a > 100).sum()), len(a),
             others.max(), int((others > 100).sum()), len(others)))
    worst = np.argsort(-load * play)[:12]
    print("    worst: " + " ".join("%d:%.0f" % (i, load[i]) for i in worst))
    if over and top:
        h, m = by_routine(pcs, high), by_routine(pcs, mean)
        print("    over %d%% (%d frames) / all, by routine:" % (over, len(big)))
        for k, v in sorted(h.items(), key=lambda t: -t[1])[:top]:
            print("    %6.2f %6.2f  %s" % (v, m.get(k, 0), k))


def pictures(sfc, name, script, lagfree=False):
    """[(logic frame, hash)] of the picture after every emulated frame of the
    script on the SNES, at normal speed or with its CPU overclocked."""
    from tools.snes import emu as snes, sync
    c = snes.Console(sfc, options=sync.SNES_LAG_FREE if lagfree else None)
    out = []

    def each():
        out.append(hashlib.md5(c.image().tobytes()).digest())
    (seq, _), _ = run(c, name, None, replay=script, probe=each)
    c.close()
    import numpy as np
    at = np.searchsorted(seq, np.arange(1, len(out) + 1), side="right") - 1
    return list(zip((int(i) for i in at), out))


def wrong_pictures(shown, free, near=6):
    """The logic frames of the pictures shown at normal speed that the run
    without lag (overclocked) does not show within `near` logic frames: a
    picture half one frame's and half another's, or a wrong one."""
    at = {}
    for i, h in free:
        at.setdefault(h, []).append(i)
    return sorted({i for i, h in shown if not any(abs(i - j) <= near for j in at.get(h, ()))})


def events(nes, sfc):
    """The real lag: [(logic frame, lag frames)], from both machines' seq.
    Where the SNES takes more emulated frames for a logic frame than the
    lag-free NES, less where it takes fewer within WINDOW."""
    import numpy as np
    n = min(len(nes), len(sfc))
    extra = np.diff(sfc[:n]) - np.diff(nes[:n])
    at = [int(i) for i in np.nonzero(extra)[0]]
    out, k = [], 0
    while k < len(at):
        j = k
        while j + 1 < len(at) and at[j + 1] - at[j] <= WINDOW and (extra[at[k]:at[j] + 1] < 0).any() | \
                (extra[at[j + 1]] < 0):
            j += 1
        net = int(extra[at[k]:at[j] + 1].sum())
        if net > 0:
            worst = max(range(k, j + 1), key=lambda m: extra[at[m]])
            out.append((at[worst] + 1, net))
        k = j + 1
    return out


def late_pictures(nes, r):
    """Emulated frames of the SNES run that took no new picture, in logic
    frames where the lag-free NES runs one logic frame per frame (WINDOW
    clear of its loads): list of logic frames."""
    import numpy as np
    sfc, pics = r["seq"], r["pics"]
    n = min(len(nes), len(sfc))
    load = np.zeros(n, dtype=bool)
    for i in np.nonzero(np.diff(nes[:n]) != 1)[0]:
        load[max(0, i - WINDOW):i + WINDOW] = True
    load[:200] = True
    none = np.nonzero(pics == 0)[0] + 1                 # (emulated frames count from 1)
    i = np.searchsorted(sfc[:n], none, side="right") - 1
    return [int(k) for k in i if 0 <= k < n - 1 and not load[k]]


def census(nes_rom, sfc, name, frames=None):
    """The play's census: a dict of the numbers the module's text names, with
    the real events (logic frame, lag frames, TAGS)."""
    import numpy as np
    script = nes_run(nes_rom, name, frames)
    nes, ntag = script["seq"], script["tag"]
    plain = nes_run(nes_rom, name, frames, lagfree=False)["seq"]
    r = snes_run(sfc, name, script)
    s, n = r["seq"], min(len(nes), len(r["seq"]))
    same = (ntag[:n] == r["tag"][:n]).all(axis=1)
    # (the tags are read at the emulated frame's end, where a long logic frame
    # is not done: only a lasting difference counts)
    wrong = np.convolve(~same, np.ones(30, dtype=int), "valid") == 30
    diverged = int(np.argmax(wrong)) if wrong.any() else None
    ev, load_ev = [], []
    gap = np.diff(plain)
    for i, k in events(nes, s):
        # outside the play (the loads between the scenes) a lag frame the NES
        # has too, there, is the original's
        near = gap[max(0, i - WINDOW):i + WINDOW]
        if not playing(r["tag"][i]) and (i < 5 or int((near - 1).sum()) >= k):
            load_ev.append((i, k))
        else:
            ev.append((i, k))
    f0 = s[min(200, n - 1)]
    load = 100.0 * (1 - r["idle"][f0:s[n - 1]] / (262 * 1364))
    return dict(name=name, logic=n, lag=int(s[n - 1] - s[0]) - (n - 1), nes_lag=int(plain[min(n, len(plain)) - 1] - plain[0]) - (min(n, len(plain)) - 1),
                loads=sum(k for _, k in load_ev),
                real=sum(k for _, k in ev), events=[(i, k, tuple(int(x) for x in r["tag"][i])) for i, k in ev],
                late=late_pictures(nes, r), mean=float(load.mean()), p99=float(np.percentile(load, 99)),
                full=int((load >= 99.9).sum()), diverged=diverged, run=r, nes=nes, plain=plain, load_events=load_ev)


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("plays", nargs="*", default=PLAYS)
    ap.add_argument("--frames", type=int, help="logic frames of play (default: the play's own)")
    ap.add_argument("--nes", help="a VERIFY NES ROM (default: built)")
    ap.add_argument("--sfc", help="a VERIFY SNES ROM of this tree's build (default: built)")
    ap.add_argument("--save", help="keep each play's census in this directory (pickle)")
    ap.add_argument("--load", action="store_true", help="the lag-free work per logic frame instead (loads)")
    ap.add_argument("--over", type=float, default=100, help="--load: the frames to profile, over this percent")
    ap.add_argument("--within", type=int, nargs=2, metavar=("FIRST", "END"), help="--load: only these logic frames")
    ap.add_argument("--top", type=int, default=0, help="--load: routines to print")
    ap.add_argument("--list", type=int, default=40, help="real lag events to print per play")
    args = ap.parse_args(argv)
    import pickle
    from tools.snes import bench
    nes, sfc = args.nes, args.sfc
    if not nes or not sfc:
        built = bench.verify_roms(tempfile.mkdtemp())
        nes, sfc = nes or built[0], sfc or built[1]
    if args.load:
        for name in args.plays:
            load, play, work = loads(sfc, name, nes_run(nes, name, args.frames), args.over, args.within)
            print_loads(name, load, play, work, args.over, args.top)
            if args.save:
                os.makedirs(args.save, exist_ok=True)
                with open(os.path.join(args.save, name + ".load.pkl"), "wb") as f:
                    pickle.dump((load, play, work), f)
        return 0
    print("%-12s %7s %6s %6s %6s %6s %6s %7s %7s %6s" % ("play", "logic", "lag", "NES", "loads", "real", "late", "load", "99%",
                                                     "full"))
    for name in args.plays:
        r = census(nes, sfc, name, args.frames)
        print("%-12s %7d %6d %6d %6d %6d %6d %6.1f%% %6.1f%% %6d%s" % (
            name, r["logic"], r["lag"], r["nes_lag"], r["loads"], r["real"], len(r["late"]), r["mean"], r["p99"], r["full"],
            "" if r["diverged"] is None else "  (the games differ from logic frame %d)" % r["diverged"]), flush=True)
        for i, k, t in r["events"][:args.list]:
            print("    logic frame %6d: %d  %s" % (i, k, " ".join("%s %d" % x for x in zip(TAGS, t))))
        if args.save:
            os.makedirs(args.save, exist_ok=True)
            with open(os.path.join(args.save, name + ".pkl"), "wb") as f:
                pickle.dump(r, f)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
