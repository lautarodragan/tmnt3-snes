#!/usr/bin/env python3
"""The sound driver's runs per vblank, NES against the SNES port, from
power-on through the intro and the story (no input).

    python3 -m tools.snes.sound_ticks [--frames 2400] [--story] [--sfc build/tmnt3-snes.sfc]

The game's sound driver (sound_frame, bank 26) runs once per vblank on the
NES, from nmi_handler or from its lagging path nmi_lagged; only a vblank
with the game's NMIs off (a screen drawn with rendering off) has no run.
Each missing run holds the music for a frame, so the SNES port must miss
the same ones (docs/snes-native.md 9.1, "Sound driver runs").

A run is a write of 0 to sound_channel ($011B) by sound_frame (its first
channel); its address is the most common one among those writes. The two
machines are lined up by the sound starts (writes to sound_new_id, $0120):
the game logic and the music start the same sounds in the same order on
both. For each start, `lost` is the vblanks without a run since the intro's
music started (sound $A9) on that machine.
"""
import argparse
import collections
import ctypes
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, ROOT)

SOUND_CHANNEL = 0x011B
SOUND_NEW_ID = 0x0120
INTRO_MUSIC = 0xA9


def _nes_watch(rom):
    from tools.emu import retro
    from tools.emu.rom import rom_path
    c = retro.Console(rom_path(rom))
    c.watch(SOUND_CHANNEL, 1)
    c.watch(SOUND_NEW_ID, 1)

    def take():
        return [(pc & 0xFFFF, a, v) for pc, loc, a, v, f, dummy in c.watch_log() if not dummy]
    return c, take


def _snes_watch(sfc, core=None):
    from tools.snes import emu as snes
    c = snes.Console(sfc, core=core)
    L = c.lib
    L.retro_cdl_watch.argtypes = [ctypes.c_uint32, ctypes.c_uint32, ctypes.c_int]
    L.retro_cdl_watch_log.restype = ctypes.c_size_t
    L.retro_cdl_watch_log.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
    L.retro_cdl_watch(SOUND_CHANNEL, 1, 1)
    L.retro_cdl_watch(SOUND_NEW_ID, 1, 1)
    c.watches = [(SOUND_CHANNEL, 1), (SOUND_NEW_ID, 1)]

    def take():
        n = L.retro_cdl_watch_log(None, 0)
        buf = (ctypes.c_uint32 * (4 * n))()
        L.retro_cdl_watch_log(buf, n)
        L.retro_cdl_watch_clear()
        return [(buf[4 * i] & 0xFFFF, buf[4 * i + 1] & 0x1FFFF, buf[4 * i + 2] & 0xFF) for i in range(n)]
    return c, take


def _nes_driver_watch(rom):
    """The NES for a comparison with the SPC700 driver build: a run is
    sound_frame's read of game_paused, a start a write of sound_new_id
    outside a run (play_sound's; the driver's own, a drum's effect, are the
    sound program's on the SNES)."""
    from tools.emu import retro
    from tools.emu.rom import rom_path
    from tools.snes import sound_xlate
    sf = sound_xlate.data_labels()["sound_frame"]
    c = retro.Console(rom_path(rom))
    c.watch(SOUND_NEW_ID, 1)
    c.watch(0x2A, 1)
    c.watch(0xE9, 1)
    c.watch_reads(0x45, 1)
    st = [False]

    def take():
        out = []
        for pc, loc, a, v, f, dummy, is_read in c.watch_log(reads=True):
            b = None if loc & 0x01000000 else (loc & 0xFFFFFF) >> 13
            if is_read:
                if a == 0x45 and pc == sf:
                    st[0] = True
                    out.append((1, SOUND_CHANNEL, 0))
            elif a in (0x2A, 0xE9) and b == 0x1E:
                st[0] = False
            elif a == SOUND_NEW_ID and not st[0] and not dummy:
                out.append((0, SOUND_NEW_ID, v))
        return out
    return c, take


def _snes_driver_watch(sfc, core=None):
    """The SPC700 driver build: the items the 65816 sends (snes/runtime/
    apu.asm snd_items: a write of the type 6 is a run, of the type 1 a start
    of the id written just before it)."""
    from tools.snes import emu as snes
    lbl = os.path.join(os.path.dirname(os.path.abspath(sfc)), "tmnt3-snes.lbl")
    items = next(int(l.split()[1], 16) for l in open(lbl) if l.split()[2:3] == [".snd_items"])
    c = snes.Console(sfc, core=core)
    L = c.lib
    L.retro_cdl_watch.argtypes = [ctypes.c_uint32, ctypes.c_uint32, ctypes.c_int]
    L.retro_cdl_watch_log.restype = ctypes.c_size_t
    L.retro_cdl_watch_log.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
    L.retro_cdl_watch(items & 0xFFFF, 96, 1)
    c.watches = [(items & 0xFFFF, 96)]
    last = {}

    def take():
        n = L.retro_cdl_watch_log(None, 0)
        buf = (ctypes.c_uint32 * (4 * n))()
        L.retro_cdl_watch_log(buf, n)
        L.retro_cdl_watch_clear()
        out = []
        for i in range(n):
            a, v = (buf[4 * i + 1] & 0x1FFFF) - (items & 0xFFFF), buf[4 * i + 2] & 0xFF
            last[a] = v
            if a % 3 == 0 and v == 6:
                out.append((1, SOUND_CHANNEL, 0))
            elif a % 3 == 0 and v == 1:
                out.append((0, SOUND_NEW_ID, last.get(a + 1, 0)))
        return out
    return c, take


def _record(c, take, frames, story):
    """Per emulated frame from power-on: [(pc, address, value)] of the
    writes to sound_channel and sound_new_id. story: at the title menu,
    Start twice (a new game: the story before stage 1), by logic frames as
    tests/test_snes_story.py does; else no input (the intro, then the
    attract mode)."""
    from tools.emu import game
    from tools.snes import sync
    out = []

    def on(cc):
        out.append(take())
    try:
        if story:
            while (c.peek(game.GAME_MODE), c.peek(game.GAME_SUBMODE)) != (2, 3) and len(out) < frames:
                sync.run_logic(c, 1, on)
            sync.press_logic(c, "start", frames=3, after=200, on_frame=on)
            sync.press_logic(c, "start", frames=3, after=10, on_frame=on)
        while len(out) < frames:
            c.run(1)
            on(c)
    finally:
        # (the core's watch stays with the library, not the console: off, for
        # the next console in this process)
        for a, n in getattr(c, "watches", ()):
            c.lib.retro_cdl_watch(a, n, 0)
        c.close()
    return out[:frames]


def record_nes(frames, rom=None, story=False):
    """The writes per emulated frame on the NES (Mesen)."""
    return _record(*_nes_watch(rom), frames, story)


def record_snes(frames, sfc, core=None, story=False, driver=False):
    """The same on the SNES build (snes9x's WRAM write watch); driver: the
    SPC700 driver build (SPC_DRIVER=1), its runs and starts from the items
    the 65816 sends."""
    return _record(*(_snes_driver_watch if driver else _snes_watch)(sfc, core), frames, story)


def record_nes_driver(frames, rom=None, story=False):
    """The NES's runs and play_sound's starts, for the driver build."""
    return _record(*_nes_driver_watch(rom), frames, story)


def runs(log):
    """(runs per frame, [(sound id, frame)] of the sound starts)."""
    pcs = collections.Counter(pc for w in log for pc, a, v in w if a == SOUND_CHANNEL and v == 0)
    tick = pcs.most_common(1)[0][0]
    per = [sum(1 for pc, a, v in w if a == SOUND_CHANNEL and v == 0 and pc == tick) for w in log]
    starts = [(v, f) for f, w in enumerate(log) for pc, a, v in w if a == SOUND_NEW_ID]
    return per, starts


def lost_at_starts(per, starts):
    """[(sound id, frame, vblanks without a run since the intro's music)]."""
    first = next((f for i, f in starts if i == INTRO_MUSIC), None)
    if first is None:
        return []
    out = []
    for i, f in starts:
        if f >= first:
            out.append((i, f, (f - first) - sum(per[first:f])))
    return out


def compare(nes_log, snes_log):
    """[(sound id, NES frame, SNES frame, NES lost, SNES lost)], lined up by
    the sound starts from the intro's music on."""
    a = lost_at_starts(*runs(nes_log))
    b = lost_at_starts(*runs(snes_log))
    return [(x[0], x[1], y[1], x[2], y[2]) for x, y in zip(a, b) if x[0] == y[0]]


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--frames", type=int, default=2400)
    ap.add_argument("--sfc", default=os.path.join(ROOT, "build", "tmnt3-snes.sfc"))
    ap.add_argument("--story", action="store_true", help="start a new game: the story before stage 1")
    ap.add_argument("--driver", action="store_true", help="the SPC700 driver build (SPC_DRIVER=1)")
    args = ap.parse_args(argv)
    if args.driver:
        rows = compare(record_nes_driver(args.frames, story=args.story),
                       record_snes(args.frames, args.sfc, story=args.story, driver=True))
    else:
        rows = compare(record_nes(args.frames, story=args.story),
                       record_snes(args.frames, args.sfc, story=args.story))
    print("sound  NES frame  SNES frame  lost: NES  SNES  difference")
    for i, fn, fs, ln, ls in rows:
        print("  $%02X  %9d  %10d  %9d  %4d  %+d" % (i, fn, fs, ln, ls, ls - ln))
    print("largest difference: %+d" % max((r[4] - r[3] for r in rows), key=abs, default=0))


if __name__ == "__main__":
    main(sys.argv[1:])
