#!/usr/bin/env python3
"""Record what the game writes to the APU, frame by frame, and the NES audio
of the same frames (for the SNES port's sound, docs/snes-port.md 3.7).

    python3 -m tools.snes.apu_log stage2 --frames 3600 --out out/sound/stage2
    python3 -m tools.snes.apu_log --stats out/sound/stage2.apulog

Runs a play of tools/emu/plays.py in Mesen with the write watch on
$4000-$4017 and keeps, per emulated frame from power-on, the APU writes in
order and the core's audio (48 kHz stereo): the title music, the turtle
select, the intro skipped, then the stage.

Files: NAME.apulog (per frame: a count byte, then count pairs of register
offset from $4000 and value) and NAME_nes.wav (16-bit stereo, 48 kHz).
--stats reports how the registers are used: constant volume, length
counters, sweep, noise mode, DMC settings, writes per frame.
"""
import argparse
import collections
import os
import sys
import wave

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, ROOT)

NES_RATE = 48000


def record(play_name, frames, rom=None):
    """From power-on: the APU writes and the audio of every emulated frame,
    up to `frames`, while the play runs (title, turtle select, then the
    stage). Returns (log, audio, frame the stage started)."""
    from tools.emu import game, plays, retro
    from tools.emu.rom import rom_path
    c = retro.Console(rom_path(rom), audio=True)
    c.watch(0x4000, 0x18)
    log, audio = [], bytearray()
    stage = [None]
    run1 = c.run

    def run(n=1):
        for _ in range(n):
            run1(1)
            if len(log) >= frames:
                continue
            log.append([(a - 0x4000, v) for pc, loc, a, v, f, dummy in c.watch_log()
                        if not dummy and a not in (0x4014, 0x4016)])  # OAM DMA, joypad strobe
            audio.extend(c.take_audio())
            if stage[0] is None and c.peek(game.GAME_MODE) == 6 and \
                    c.peek(game.PLAY_STATE) == game.PLAY_STATE_PLAYING:
                stage[0] = len(log)

    c.run = run
    play = plays.PLAYS[play_name]
    p = plays.Play(play.name, play.stage, frames, play.seed, players=play.players,
                   menu=play.menu, aim=play.aim, scroll=play.scroll)
    for _ in plays.run(c, p, every=100):
        if len(log) >= frames:
            break
    c.close()
    return log, bytes(audio), stage[0]


def save(log, audio, out):
    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    with open(out + ".apulog", "wb") as f:
        for writes in log:
            f.write(bytes([len(writes)]))
            for a, v in writes:
                f.write(bytes([a, v]))
    with wave.open(out + "_nes.wav", "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(NES_RATE)
        w.writeframes(audio)


def load(path):
    data = open(path, "rb").read()
    log, i = [], 0
    while i < len(data):
        n = data[i]
        log.append([(data[i + 1 + 2 * k], data[i + 2 + 2 * k]) for k in range(n)])
        i += 1 + 2 * n
    return log


def stats(log):
    st = collections.Counter()
    per_frame = collections.Counter()
    order = collections.Counter()
    timers = {0: [], 1: [], 2: []}
    period = [0, 0, 0]
    for writes in log:
        counts = collections.Counter(a for a, _ in writes)
        for a, n in counts.items():
            per_frame["$%04X x%d" % (0x4000 + a, n)] += 1
        seq = [a for a, _ in writes]
        if 0x15 in seq:
            i = seq.index(0x15)
            order["$4015 before a length load" if any(a in (3, 7, 11, 15) for a in seq[i:])
                  else "$4015 after the length loads"] += 1
        for a, v in writes:
            if a in (0, 4, 0xC):
                st["$%04X constant=%d halt=%d" % (0x4000 + a, v >> 4 & 1, v >> 5 & 1)] += 1
                if a != 0xC:
                    st["$%04X duty=%d" % (0x4000 + a, v >> 6)] += 1
            elif a in (1, 5):
                st["$%04X sweep enable=%d shift=%d" % (0x4000 + a, v >> 7, v & 7)] += 1
            elif a == 8:
                st["$4008 control=%d reload=%d" % (v >> 7, v & 0x7F)] += 1
            elif a == 0xE:
                st["$400E mode=%d" % (v >> 7)] += 1
            elif a == 0x10:
                st["$4010 irq=%d loop=%d rate=%d" % (v >> 7, v >> 6 & 1, v & 15)] += 1
            elif a in (0x11, 0x12, 0x13, 0x15, 0x17):
                st["$%04X = $%02X" % (0x4000 + a, v)] += 1
            if a in (2, 6, 0xA):
                ch = a // 4
                period[ch] = (period[ch] & 0x700) | v
                timers[ch].append(period[ch])
            elif a in (3, 7, 0xB):
                ch = a // 4
                period[ch] = (period[ch] & 0xFF) | (v & 7) << 8
                timers[ch].append(period[ch])
                st["$%04X length index=%d" % (0x4000 + a, v >> 3)] += 1
    out = ["%d frames" % len(log)]
    out += ["  %-40s %d" % kv for kv in sorted(st.items())]
    out.append("writes per frame (register x count: frames):")
    out += ["  %-40s %d" % kv for kv in sorted(per_frame.items())]
    out += ["  %-40s %d" % kv for kv in sorted(order.items())]
    for ch, name in ((0, "pulse 1"), (1, "pulse 2"), (2, "triangle")):
        t = [x for x in timers[ch] if x]
        if t:
            out.append("%s timer: min %d max %d" % (name, min(t), max(t)))
    return "\n".join(out)


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("play", nargs="?", default="stage2")
    ap.add_argument("--frames", type=int, default=6000)
    ap.add_argument("--out", default=os.path.join(ROOT, "out", "sound", "stage2"))
    ap.add_argument("--rom")
    ap.add_argument("--stats", metavar="APULOG")
    args = ap.parse_args(argv)
    if args.stats:
        print(stats(load(args.stats)))
        return 0
    log, audio, stage = record(args.play, args.frames, args.rom)
    save(log, audio, args.out)
    print("stage playing from frame %s" % stage)
    print(stats(log[stage or 0:]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
