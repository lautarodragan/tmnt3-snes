#!/usr/bin/env python3
"""Builds the SNES port's sound program image (docs/snes-port.md 3.7):
snes/sound/apu.s assembled, plus the tables and samples it reads.

    python3 -m tools.snes.apu_build --nes build/tmnt3.nes --out build/snes/apu.bin

The image is loaded at $0200 of the sound CPU's RAM and started there:

  $0200        the program (snes/sound/apu.s), up to $0DFF
  $0E00        volume, noise-rate and DMC tables (see apu.s for the layout)
  $0F00        the sample directory (DSP register DIR = $0F)
  $1000-$27FF  pitch table by NES period (2048 entries): low byte, high
               byte, sample length level
  $2800-       the samples (BRR)

Samples:

  pulse        SRCN duty * 6 + level (levels 0-5): one period of the duty
               cycle in N = 8 << level samples (16 samples, two periods, for
               N = 8), each of the 8 sequencer steps N / 8 samples long,
               starting where the NES sequencer starts after a $4003 write;
               levels zero-mean, exact in BRR (filter 0, shift 11)
  triangle     SRCN 24 + level (levels 0-4): the 32-step sequence in
               N = 32 << level samples (filter 0, shift 10, exact)
  DMC          SRCN 29 and up: each sample of the driver's table
               (dmc_samples, 9 entries, found with tools/snes/nesdbg.py), delta-decoded from its
               $4011 level as the NES does it, one PCM sample per DMC bit,
               BRR-encoded; played at the DMC rate's frequency

The pitch table gives, for each period t, the shortest sample length N that
keeps the DSP at or below 32 kHz (one sample per output sample or fewer:
no skipped samples) and the DSP pitch for it: P = f * N * 4096 / 32000,
f = 1789773 / (16 (t + 1)). The triangle (f / 2 at the same period) uses
the same entry with the triangle sample one level down.

Volumes: the NES mixer's linear approximation (pulse 0.00752, triangle
0.00851, noise 0.00494, DMC 0.00335 per step), scaled by GAIN to DSP
volumes for the amplitudes of the samples; the DSP noise generator's
output is uniform rather than two-valued, so its volume is raised by
sqrt(3) to match the RMS.

NES facts (periods, duty sequences, triangle sequence, noise periods, DMC
rates and delta decoding) as Mesen emulates them (build/src/mesen/Core);
DSP noise rates as snes9x emulates them (apu/bapu/dsp/SPC_DSP.cpp).
"""
import argparse
import math
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, ROOT)

from tools.snes import brr, spcasm  # noqa: E402

CPU = 1789773
DSP_RATE = 32000
SRC = os.path.join(ROOT, "snes", "sound", "apu.s")

LOAD = 0x0200
TABLES = 0x0E00
DIR = 0x0F00
PTAB = 0x1000
SAMPLES = 0x2800

PULSE_LEVELS = 6        # N = 8 .. 256
TRI_LEVELS = 5          # N = 32 .. 512
SRC_TRI = 24
SRC_DMC = 29
DUTY_STEPS = [          # sequencer output, in the order the steps play after a reset
    [0, 1, 0, 0, 0, 0, 0, 0],     # 12.5%
    [0, 1, 1, 0, 0, 0, 0, 0],     # 25%
    [0, 1, 1, 1, 1, 0, 0, 0],     # 50%
    [1, 0, 0, 1, 1, 1, 1, 1],     # 75% (25% inverted)
]
TRI_SEQ = list(range(15, -1, -1)) + list(range(16))
NOISE_PERIODS = [4, 8, 16, 32, 64, 96, 128, 160, 202, 254, 380, 508, 762, 1016, 2034, 4068]
DMC_PERIODS = [428, 380, 340, 320, 286, 254, 226, 214, 190, 160, 142, 128, 106, 84, 72, 54]
DSP_NOISE_DIVIDERS = [None, 2048, 1536, 1280, 1024, 768, 640, 512, 384, 320, 256, 192, 160,
                      128, 96, 80, 64, 48, 40, 32, 24, 20, 16, 12, 10, 8, 6, 5, 4, 3, 2, 1]

PULSE_SHIFT, TRI_SHIFT = 11, 10          # BRR shifts: one nibble step = 2048, 1024
DMC_UNIT = 300                           # 16-bit units per DMC level step
MIX = {"pulse": 0.00752, "tri": 0.00851, "noise": 0.00494, "dmc": 0.00335}
GAIN = 80000.0                           # DSP 16-bit units per NES mixer unit (matched to Mesen's output by tools/snes/apu_compare.py)
DMC_HIGHPASS = 90.0                      # Hz, the NES's first output high-pass
DMC_ENTRIES = 9                          # sound ids $B3-$BB (play_sample)


def pulse_sample(duty, level):
    n = 8 << level
    hi = 8 - sum(DUTY_STEPS[duty])       # zero mean: high and low nibbles
    lo = -sum(DUTY_STEPS[duty])
    period = []
    for step in DUTY_STEPS[duty]:
        period += [hi if step else lo] * (n // 8)
    samples = period * max(1, 16 // n)
    return periodic_brr(samples, PULSE_SHIFT)


def tri_sample(level):
    n = 32 << level
    samples = []
    for v in TRI_SEQ:
        samples += [v - 8] * (n // 32)
    return periodic_brr(samples, TRI_SHIFT)


def periodic_brr(nibbles, shift):
    """A looped sample of exact nibble values (filter 0)."""
    assert len(nibbles) % 16 == 0
    out = bytearray()
    nb = len(nibbles) // 16
    for b in range(nb):
        out += brr.block([v & 15 for v in nibbles[16 * b:16 * b + 16]], shift,
                         end=b == nb - 1, loop=b == nb - 1)
    return bytes(out)


def pitch_entry(t):
    f = CPU / (16.0 * (t + 1))
    level = 0
    while level + 1 < PULSE_LEVELS and (8 << (level + 1)) * f <= DSP_RATE:
        level += 1
    p = int(round(f * (8 << level) * 4096 / DSP_RATE))
    return min(p, 0x3FFF), level


def nearest_noise_rate(period):
    f = CPU / period
    best = min(range(1, 32), key=lambda r: abs(math.log(DSP_RATE / DSP_NOISE_DIVIDERS[r] / f)))
    return best


def dmc_decode(data, level):
    """PCM (level steps relative to the start level) of DMC bytes."""
    out = []
    for byte in data:
        for bit in range(8):
            if byte >> bit & 1:
                if level <= 125:
                    level += 2
            elif level >= 2:
                level -= 2
            out.append(level)
    return out


def highpass(x, rate, fc=DMC_HIGHPASS):
    """First-order high-pass: the NES's output stage takes the DC away (and
    Mesen's output has none), but a DMC sample that climbs from its $4011
    level would put a DC step into the DSP's output for as long as it plays."""
    a = 1.0 / (1.0 + 2 * math.pi * fc / rate)
    out, prev_x, prev_y = [], 0.0, 0.0
    for v in x:
        y = a * (prev_y + v - prev_x)
        out.append(int(round(y)))
        prev_x, prev_y = v, y
    return out


def dmc_samples(nes, table_off, cdl):
    """[(rate index, level, $4012 value, $4013 value, PRG offset, bytes)] of
    the driver's table. A sample at $C000-$DFFF is in whichever bank the
    CDL saw the DMC fetch it from."""
    prg = nes[16:16 + 0x40000]
    at = table_off
    out = []
    for e in range(DMC_ENTRIES):
        rate, level, addr_v, len_v = prg[at + 4 * e:at + 4 * e + 4]
        addr = 0xC000 + addr_v * 64
        length = len_v * 16 + 1
        if addr >= 0xE000:
            off = 0x3E000 + addr - 0xE000
        else:
            banks = [b for b in range(32) if cdl.prg_a[b * 0x2000 + addr - 0xC000] & cdl.A_DMC
                     and cdl.prg_b[b * 0x2000 + addr - 0xC000] & cdl.B_WC000]
            if len(banks) != 1:
                raise SystemExit("DMC sample at $%04X: banks %s in the CDL" % (addr, banks))
            off = banks[0] * 0x2000 + addr - 0xC000
        out.append((rate & 15, level, addr_v, len_v, off, prg[off:off + length]))
    return out


def build(nes_path, cdl_path):
    """(image, info) of the sound program for the NES build (or ROM) at nes_path."""
    from tools.emu.cdl import Cdl
    from tools.snes import nesdbg
    code_at, code = spcasm.assemble(SRC)
    assert code_at == LOAD
    if LOAD + len(code) > TABLES:
        raise SystemExit("apu.s: the code reaches $%04X, past $%04X" % (LOAD + len(code), TABLES))
    img = bytearray(0x10000)
    img[LOAD:LOAD + len(code)] = code

    # samples
    sources = {}
    for d in range(4):
        for lv in range(PULSE_LEVELS):
            sources[d * 6 + lv] = pulse_sample(d, lv)
    for lv in range(TRI_LEVELS):
        sources[SRC_TRI + lv] = tri_sample(lv)
    nes = open(nes_path, "rb").read()
    dmc = dmc_samples(nes, nesdbg.load().symbols["dmc_samples"], Cdl.load(cdl_path))
    dmc_src = {}
    dmc_tab = []
    for rate, level, addr_v, len_v, off, data in dmc:
        key = (off, len(data), level)
        if key not in dmc_src:
            pcm = highpass([(v - level) * DMC_UNIT for v in dmc_decode(data, level)],
                           CPU / DMC_PERIODS[rate])
            n = SRC_DMC + len(dmc_src)
            dmc_src[key] = n
            sources[n] = brr.encode(pcm)
        if (addr_v, len_v) not in [(a, b) for a, b, _ in dmc_tab]:
            dmc_tab.append((addr_v, len_v, dmc_src[key]))
    at = SAMPLES
    for n in sorted(sources):
        data = sources[n]
        img[DIR + 4 * n:DIR + 4 * n + 4] = bytes([at & 0xFF, at >> 8, at & 0xFF, at >> 8])
        img[at:at + len(data)] = data
        at += len(data)
    if at > 0xFFC0:
        raise SystemExit("samples reach $%04X" % at)
    end = at

    # pitch table
    for t in range(2048):
        p, lv = pitch_entry(t)
        img[PTAB + t] = p & 0xFF
        img[PTAB + 0x800 + t] = p >> 8
        img[PTAB + 0x1000 + t] = lv

    # volumes
    def vol(x):
        return max(0, min(127, int(round(x))))
    pulse_pp = 8 << PULSE_SHIFT                  # peak to peak of a pulse sample
    tri_pp = 15 << TRI_SHIFT
    noise_pp = 65536
    t = img
    for v in range(16):
        t[TABLES + v] = vol(v * MIX["pulse"] * GAIN * 128 / pulse_pp)
        t[TABLES + 0x10 + v] = vol(v * MIX["noise"] * GAIN * 128 / noise_pp * math.sqrt(3))
        t[TABLES + 0x20 + v] = 0x20 | nearest_noise_rate(NOISE_PERIODS[v])
        p = int(round(CPU / DMC_PERIODS[v] * 4096 / DSP_RATE))
        t[TABLES + 0x30 + v] = p & 0xFF
        t[TABLES + 0x40 + v] = p >> 8
    t[TABLES + 0x50] = vol(15 * MIX["tri"] * GAIN * 128 / tri_pp)
    t[TABLES + 0x51] = vol(MIX["dmc"] * GAIN * 128 / DMC_UNIT)
    t[TABLES + 0x52] = len(dmc_tab)
    for i, (a, b, n) in enumerate(dmc_tab):
        t[TABLES + 0x60 + 3 * i:TABLES + 0x63 + 3 * i] = bytes([a, b, n])
    return bytes(img[LOAD:end]), {"code_end": LOAD + len(code), "end": end,
                                  "dmc": [(a, b, n) for a, b, n in dmc_tab],
                                  "dmc_samples": len(dmc_src)}


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--nes", default=os.path.join(ROOT, "build", "tmnt3.nes"))
    ap.add_argument("--cdl", default=os.path.join(ROOT, "cdl", "tmnt3.cdl"))
    ap.add_argument("--out", default=os.path.join(ROOT, "build", "snes", "apu.bin"))
    args = ap.parse_args(argv)
    image, info = build(args.nes, args.cdl)
    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    with open(args.out, "wb") as f:
        f.write(image)
    print("%s: $%04X-$%04X (code to $%04X), %d DMC samples, table %s" % (
        args.out, LOAD, info["end"], info["code_end"], info["dmc_samples"], info["dmc"]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
