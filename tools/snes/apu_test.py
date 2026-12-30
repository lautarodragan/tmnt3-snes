#!/usr/bin/env python3
"""Standalone test of the SNES port's sound program: the APU writes recorded
from the NES (tools/snes/apu_log.py) played through snes/sound/apu.s in an
SNES core, and the audio compared with the NES's (docs/snes-port.md 3.7).

    python3 -m tools.snes.apu_test                  build, play, compare (stage 2)
    python3 -m tools.snes.apu_test --solo           also one run per voice

Steps:
  1. build/snes/apu.bin (tools/snes/apu_build.py)
  2. packets from out/sound/stage2.apulog (tools/snes/apu_packets.py)
  3. build/snes/apu-test.sfc: snes/sound/player.asm + the image + packets
  4. play it in snes9x, one packet per frame, recording the audio:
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

from tools.snes import apu_build, apu_log, apu_packets  # noqa: E402

BUILD = os.path.join(ROOT, "build", "snes")
VOICES = ["pulse1", "pulse2", "triangle", "noise", "dmc"]


def build_rom(packets, image, out):
    obj = os.path.join(BUILD, "player.o")
    code = os.path.join(BUILD, "player.bin")
    subprocess.check_call(["ca65", "--cpu", "65816", "-o", obj, "snes/sound/player.asm"], cwd=ROOT)
    subprocess.check_call(["ld65", "-C", "snes/sound/player.cfg", "-o", code, obj], cwd=ROOT)
    n = len(packets) // apu_packets.PACKET
    P = apu_packets.PACKET
    slots = bytearray()
    for i in range(n):          # (player.asm: the wire form, its length in byte 26)
        w = apu_packets.wire(packets[i * P:(i + 1) * P], extras=True)
        slots += w + bytes(26 - len(w)) + bytes([-(-len(w) // 3) * 3])
    packets = bytes(slots)
    size = 0x20000 + len(packets)
    total = 0x10000
    while total < size:
        total *= 2
    rom = bytearray(b"\xFF" * total)
    rom[0x8000:0x10000] = open(code, "rb").read()
    hdr = [len(image), apu_build.LOAD, apu_build.LOAD, n]
    rom[0x10000:0x10008] = b"".join(v.to_bytes(2, "little") for v in hdr)
    if len(image) > 0x10000 - 8:
        raise SystemExit("image too large for one bank")
    rom[0x10008:0x10008 + len(image)] = image
    rom[0x20000:0x20000 + len(packets)] = packets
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


def play(rom, frames, mute=0, core=None):
    """Audio (s16 stereo bytes, the core's rate) of the packets, from the
    frame the first one is sent; and that rate."""
    from tools.emu import snes
    c = snes.Console(rom, core=core, audio=True)
    try:
        for _ in range(600):
            c.run(1)
            if c.peek(0x0C):
                break
        else:
            raise RuntimeError("the sound program did not answer")
        c.write_ram(0x01, mute)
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


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--log", default=os.path.join(ROOT, "out", "sound", "stage2"))
    ap.add_argument("--solo", action="store_true")
    ap.add_argument("--core")
    args = ap.parse_args(argv)
    os.makedirs(BUILD, exist_ok=True)
    image, info = apu_build.build(os.path.join(ROOT, "build", "tmnt3.nes"),
                                  os.path.join(ROOT, "cdl", "tmnt3.cdl"))
    with open(os.path.join(BUILD, "apu.bin"), "wb") as f:
        f.write(image)
    log = apu_log.load(args.log + ".apulog")
    rom = os.path.join(BUILD, "apu-test.sfc")
    n = build_rom(apu_packets.packets(log), image, rom)
    print("%s: %d packets" % (rom, n))
    runs = [("", 0)]
    if args.solo:
        runs += [("_" + v, 0x1F & ~(1 << i)) for i, v in enumerate(VOICES)]
    for suffix, mute in runs:
        pcm, rate = play(rom, n, mute, args.core)
        path = args.log + "_snes%s.wav" % suffix
        save_wav(path, pcm, rate)
        print("%s: %.1f s at %d Hz" % (path, len(pcm) / 4 / rate, rate))
    if os.environ.get("APU_TEST_NO_COMPARE"):
        return 0
    from tools.snes import apu_compare
    return apu_compare.main([args.log])


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
