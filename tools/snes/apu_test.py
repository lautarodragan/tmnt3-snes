#!/usr/bin/env python3
"""Standalone test of the SNES port's sound program: the sound driver's
requests and runs recorded from the NES (tools/snes/sound_harness.py)
played through it (snes/sound/) in an SNES core, and the audio compared with the NES's (docs/snes-port.md 3.7).

    python3 -m tools.snes.apu_test                  build, play, compare (stage 2)
    python3 -m tools.snes.apu_test --solo           also one run per voice

Steps:
  1. the sound program (tools/snes/apu_build.py)
  2. per frame, the messages the 65816 would send (snes/sound/tick.s) for the
     requests and runs of the play that tools/snes/apu_log.py recorded
  3. build/snes/apu-test.sfc: snes/sound/player.asm + the image + them
  4. play it in snes9x, a frame's messages per frame, recording the audio:
     out/sound/stage2_snes.wav (and stage2_snes_<voice>.wav with --solo)
  5. compare with out/sound/stage2_nes.wav (tools/snes/apu_compare.py)
"""
import argparse
import os
import subprocess
import sys
import wave

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, ROOT)

from tools.snes import apu_build, apu_log, sound_harness  # noqa: E402
from tools.snes import disasm

BUILD = os.path.join(ROOT, "build", "snes")
VOICES = ["pulse1", "pulse2", "triangle", "noise", "dmc"]


SLOT = 64           # player.asm: a frame's messages


def messages(play, frames, rom=None):
    """Per emulated frame of the play from power-on: the messages (bytes) the
    65816 would send for the NES driver's requests and runs in it."""
    per_frame = []
    runs = sound_harness.record(play, frames, None, rom, audio=per_frame)
    out, done = [], 0
    for n, _ in per_frame[:frames]:
        msgs = []
        for r in runs[done:n]:
            items = []
            for q in r["req"]:
                items.append({"start": (1,), "stop": (2, 0), "ch4": (3,), "clear7": (4, 0),
                              "w": (5,)}[q[0]] + tuple(q[1:]))
            items.append((6, r["paused"]))
            if len(items) == 1:                     # (the run alone, or one start and the run)
                msgs.append(bytes([0x20, r["paused"], 0]))
                continue
            if len(items) == 2 and items[0][0] == 1:
                msgs.append(bytes([0x21, r["paused"], items[0][1]]))
                continue
            for k in range(0, len(items), 8):
                part = items[k:k + 8]
                msgs.append(bytes([len(part), 0, 0]) + b"".join(bytes((i + (0, 0))[:3]) for i in part))
        done = max(done, n)
        out.append(msgs)
    return out


def build_rom(frames, built, out):
    """The test ROM: frames (messages()), built (apu_build.build)."""
    image, info = built
    obj = os.path.join(BUILD, "player.o")
    code = os.path.join(BUILD, "player.bin")
    subprocess.check_call(["ca65", "--cpu", "65816", "-o", obj, "snes/sound/player.asm"], cwd=ROOT)
    subprocess.check_call(["ld65", "-C", "snes/sound/player.cfg", "-o", code, obj], cwd=ROOT)
    slots, left = bytearray(), []
    for msgs in frames:         # (more than two in a frame, the start-up's: the rest in the next ones)
        left += msgs
        now, left = left[:2], left[2:]
        slots += (bytes([len(now)]) + b"".join(bytes([len(m)]) + m + bytes(27 - len(m)) for m in now)).ljust(
            SLOT, b"\0")
    n = len(frames)
    ring, fill0 = info["ring"], info["fill0"]
    size = 0x30000 + len(slots)
    total = 0x10000
    while total < size:
        total *= 2
    rom = bytearray(b"\xFF" * total)
    rom[0x8000:0x10000] = open(code, "rb").read()
    hdr = [len(image), apu_build.LOAD, apu_build.LOAD, n, ring[1], fill0[1], fill0[0] - apu_build.LOAD + 0x10]
    rom[0x10000:0x1000E] = b"".join(v.to_bytes(2, "little") for v in hdr)
    if len(image) > 0x10000 - 0x10:
        raise SystemExit("image too large for one bank")
    rom[0x10010:0x10010 + len(image)] = image
    rom[0x20000:0x20000 + len(info["stream"])] = info["stream"]
    rom[0x30000:0x30000 + len(slots)] = slots
    kb, e = total // 1024, 0
    while (1 << e) < kb:
        e += 1
    rom[0xFFD7] = e
    rom[0xFFDC:0xFFE0] = b"\xFF\xFF\x00\x00"
    s = sum(rom) & 0xFFFF
    rom[0xFFDC:0xFFE0] = bytes([~s & 0xFF, (~s >> 8) & 0xFF, s & 0xFF, s >> 8])
    with open(out, "wb") as f:
        f.write(rom)
    return n


def play(rom, frames, core=None):
    """Audio (s16 stereo bytes, the core's rate) of the frames, from the
    frame the first one is sent; and that rate."""
    from tools.snes import emu as snes
    c = snes.Console(rom, core=core, audio=True)
    try:
        for _ in range(600):
            c.run(1)
            if c.peek(0x0C):
                break
        else:
            raise RuntimeError("the sound program did not answer")
        c.write_ram(0x00, 1)
        c.take_audio()
        while c.peek16(0x02) == 0:
            c.run(1)
            c.take_audio()
        out = bytearray()
        for _ in range(frames):
            c.run(1)
            out += c.take_audio()
        rate = int(round(c.sample_rate()))
        return bytes(out), rate
    finally:
        c.close()


def save_wav(path, pcm, rate):
    with wave.open(path, "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(pcm)


def render(frames, out, voices=(), core=None):
    """The frames' audio into out_snes.wav, and out_snes_<voice>.wav for each
    of voices (the others muted in the sound program)."""
    rom = out + ".sfc"
    for suffix, mute in [("", 0)] + [("_" + v, 0x1F & ~(1 << VOICES.index(v))) for v in voices]:
        n = build_rom(frames, apu_build.build(disasm.NES_ROM, disasm.CDL, mute=mute), rom)
        pcm, rate = play(rom, n, core)
        save_wav(out + "_snes%s.wav" % suffix, pcm, rate)
        print("%s_snes%s.wav: %.1f s at %d Hz" % (out, suffix, len(pcm) / 4 / rate, rate))


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--play", default="stage2")
    ap.add_argument("--log", default=os.path.join(ROOT, "out", "sound", "stage2"),
                    help="apu_log.py's recording of the play")
    ap.add_argument("--solo", action="store_true")
    ap.add_argument("--core")
    args = ap.parse_args(argv)
    os.makedirs(BUILD, exist_ok=True)
    frames = messages(args.play, len(apu_log.load(args.log + ".apulog")))
    render(frames, args.log, VOICES if args.solo else [], args.core)
    if os.environ.get("APU_TEST_NO_COMPARE"):
        return 0
    from tools.snes import apu_compare
    return apu_compare.main([args.log])


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
