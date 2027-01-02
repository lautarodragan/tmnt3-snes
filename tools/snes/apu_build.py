#!/usr/bin/env python3
"""Builds the SNES port's sound program image (docs/snes-port.md 3.7):
snes/sound/*.s and bank 26's driver translated (tools/snes/sound_xlate.py)
assembled, plus the tables, the samples and the driver's data.

    python3 -m tools.snes.apu_build --nes build/tmnt3.nes --out build/snes/apu.bin

The image is loaded at $0200 of the sound CPU's RAM and started there (the
RAM's layout: "the program", below; snes/runtime/apu.asm rt_apu_upload).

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
from tools.snes import disasm

CPU = 1789773
DSP_RATE = 32000
SOUND = os.path.join(ROOT, "snes", "sound")
SRC = os.path.join(SOUND, "apu.s")

LOAD = 0x0200
TABLES = 0x0E00
DIR = 0x0F00
PTAB = 0x1000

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


# --- the program ----------------------------------------------------------------
# snes/sound/apu.s (the NES APU on the DSP), tick.s (the 65816's messages),
# ring.s (the longest DMC sample, the title's "Cowabunga", $BB: 18 KB of BRR
# at its full rate, played from a ring the 65816 keeps filled) and bank 26's
# driver translated (tools/snes/sound_xlate.py), with the driver's data.
#
# ARAM: $0200 apu.s, the tick and the ring's code, then small samples;
# $0E00 tables; $0EA0 the driver's $07C0-$07FB; $0F00 directory; $1000-$1FFF
# pitch (low, high); $2000 samples; the driver's code; the channel banks, a
# whole page each from the first page of their data: $1D and $0F after the
# driver, $1B at $C000 (its NES address), $1C at $E000; the ring from the end
# of $0F's data up to bank $1A's data (note_periods_low to $BFB7, at its NES
# address).
#
# The upload (snes/runtime/apu.asm rt_apu_upload): the IPL loads only
# snes/sound/loader.s (into the ring, which is filled later), which then takes the
# rest of the image at three bytes a handshake (the IPL: one); the ring is
# filled by the 65816 while the intro runs (its first "restore", below).
SAMPLES = 0x2000
DRV_DATA = {0x1A: None, 0x1B: 0xC000, 0x1C: 0xE000, 0x1D: "low", 0x0F: "low"}
IPL = 0xFFC0
RING_MIN = 0x2000       # a DMC sample longer than this (BRR bytes) plays from the ring
ST_PER = 128            # timer 0's divider: 8 kHz / 128, a count every 16 ms
ST_MARGIN = 48          # blocks the ring's writes stay behind the DSP's reads
TICK_PER = 104          # timer 1's divider: a run's apply 13 ms after its message (tick_wait)
FAST_CHUNK = 85         # the loader's transfers to a chunk (255 bytes)
ST_K = 4                # the ring's blocks to a data message
ST_SINK = 0x0E70        # where a data message not asked for goes (36 bytes free in the tables)


def _ring_msgs(rb, nb):
    """Data messages of a play."""
    return -(-(nb - rb) // ST_K) if nb > rb else 0


def _ring_consts(ring, rb, nb, srcn, pace, f0):
    return ("FADE_STEPS = $0130\nSND_IDS = $010C\nRING = $%04X\nRING_SRCN = %d\nST_RB = %d\nST_MSGS = %d\nST_FILL = %d\n"
            "ST_WRAP = %d\nST_PACE = %d\nST_MARGIN = %d\nST_PER = %d\nTICK_PER = %d\nST_K = %d\n"
            "ST_KB = %d\nST_XF = %d\nST_SINK = $%04X\nFILL0 = $%04X\nST_F0M = %d\n" % (
                ring, srcn, rb, _ring_msgs(rb, nb), (f0[1] + rb) // ST_K, 1 if nb > rb else 0,
                pace, ST_MARGIN, ST_PER, TICK_PER, ST_K, 9 * ST_K, 3 * ST_K, ST_SINK, f0[0], f0[1] // ST_K))


def build(nes_path, cdl_path, lbl=None, mute=0):
    """(image, info) of the sound program; mute: debug, bit n mutes voice n
    (the standalone test's solo voices). info["ring"]:
    (ARAM address, ring blocks, sample blocks, SRCN); info["stream"]: the
    ring's sample as the 65816 sends it (the ring's first blocks as the ring
    has them); info["upload"]: [(start, end)] of the image the loader takes
    (all of it but the ring); info["loader"]: (address, bytes)."""
    from tools.emu.cdl import Cdl
    from tools.snes import nesdbg, sound_xlate
    nes = open(nes_path, "rb").read()
    prg = nes[16:16 + 0x40000]
    levels = [pitch_entry(t)[1] for t in range(2048)]
    assert levels == sorted(levels)
    thresholds = [levels.index(k) if k in levels else 2048 for k in range(1, 6)]

    # samples
    img = bytearray(0x10000)
    sources = {}
    for d in range(4):
        for lv in range(PULSE_LEVELS):
            sources[d * 6 + lv] = pulse_sample(d, lv)
    for lv in range(TRI_LEVELS):
        sources[SRC_TRI + lv] = tri_sample(lv)
    dmc = dmc_samples(nes, nesdbg.load().symbols["dmc_samples"], Cdl.load(cdl_path))
    dmc_src, dmc_tab, dmc_rate = {}, [], {}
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
        dmc_rate.setdefault(dmc_src[key], set()).add(rate)
    ring_n = max(dmc_src.values(), key=lambda n: len(sources[n]))
    if len(sources[ring_n]) <= RING_MIN:
        raise SystemExit("no DMC sample for the ring (the longest: %d bytes)" % len(sources[ring_n]))
    ring_data = sources.pop(ring_n)
    nb = len(ring_data) // 9
    # the DSP's blocks per timer count at the sample's fastest rate (rounded down, less one)
    blocks_per_count = max(CPU / DMC_PERIODS[r] for r in dmc_rate[ring_n]) / 16 * ST_PER / 8000
    pace = int(blocks_per_count) - 1

    text = open(SRC).read()
    tick = "\n" + open(os.path.join(SOUND, "tick.s")).read() + "\n" + open(os.path.join(SOUND, "ring.s")).read()
    thr = "".join("THR_%d = %d\n" % (k + 1, t) for k, t in enumerate(thresholds))
    if mute:
        text = text.replace("dsp_init_done:\n", "dsp_init_done:\n\tmov MUTE, #%d\n" % mute)
    lo = sound_xlate.data_labels(lbl)[sound_xlate.END]
    t = sound_xlate.Translator(lbl)
    src_path = os.path.join(disasm.BUILD, "apu_driver.s")

    def assemble(consts, samples_end, delta):
        head = text + thr + consts + tick + "\n\t.org $%04X\n" % samples_end
        tail = "snd_bank_delta:\n\t.byte " + ", ".join("$%02X" % d for d in delta) + "\n"
        return sound_xlate.assemble(src_path, t, head, tail)

    # the code's size first (the constants do not change it)
    _, code, labels = assemble(_ring_consts(0x8000, 4, nb, ring_n, pace, (0xE000, 4)), SAMPLES,
                               [0] * 32)
    code_end = labels["tick_end"]
    drv_len = len(code) - (SAMPLES - LOAD)
    if code_end > TABLES:
        raise SystemExit("apu.s, the tick and the ring's code reach $%04X, past $%04X" % (code_end, TABLES))

    # samples: the longest first into the room after the code, the rest from SAMPLES
    place = {}
    low = code_end
    for n in sorted(sources, key=lambda n: (-len(sources[n]), n)):
        if low + len(sources[n]) <= TABLES:
            place[n] = low
            low += len(sources[n])
    at = SAMPLES
    for n in sorted(sources):
        if n not in place:
            place[n] = at
            at += len(sources[n])
    samples_end = at
    for n, a in place.items():
        img[DIR + 4 * n:DIR + 4 * n + 4] = bytes([a & 0xFF, a >> 8, a & 0xFF, a >> 8])
        img[a:a + len(sources[n])] = sources[n]

    # the driver's code after the samples; banks 1D and 0F after it; the ring after them
    drv_end = samples_end + drv_len
    page = (drv_end + 0xFF) >> 8
    places, delta = {}, [0] * 32
    for b in (0x1D, 0x0F):
        first = _first_data(prg, b) >> 8
        places[b] = ((page - first) & 0xFF) << 8     # (the ARAM address of its $C000)
        delta[b] = (page - (0xC0 + first)) & 0xFF
        page += 0x20 - first
    for b in (0x1B, 0x1C):
        places[b] = DRV_DATA[b]
        delta[b] = ((DRV_DATA[b] >> 8) - 0xC0) & 0xFF
    ring = max(places[b] + _last_data(prg, b) + 1 for b in (0x1D, 0x0F))
    rb = (lo - ring) // 9 // ST_K * ST_K
    if rb < 0x100:
        raise SystemExit("the ring: %d blocks from $%04X to bank $1A's data at $%04X" % (rb, ring, lo))
    rb = min(rb, -(-nb // ST_K) * ST_K)
    # the pace keeps every block ahead of the DSP (the check: the last one
    # written well before the DSP plays it)
    if nb > rb:
        t_last = (ST_MARGIN + (nb - rb)) / pace              # counts, its write allowed
        t_play = nb / blocks_per_count                       # the DSP plays it
        assert t_play - t_last > 10, (t_play, t_last)

    # FILL0: bank $1C's data ($E000 to the end), sent after the start
    f0_at = DRV_DATA[0x1C]
    f0 = (f0_at, -(-(places[0x1C] + _last_data(prg, 0x1C) + 1 - f0_at) // (9 * ST_K)) * ST_K)
    at2, code, labels = assemble(_ring_consts(ring, rb, nb, ring_n, pace, f0), samples_end, delta)
    assert at2 == LOAD and labels["tick_end"] == code_end and len(code) == samples_end - LOAD + drv_len
    img[LOAD:code_end] = code[:code_end - LOAD]
    img[samples_end:drv_end] = code[samples_end - LOAD:]
    for b, a in places.items():
        first = _first_data(prg, b) & 0xFF00
        last = _last_data(prg, b)
        img[a + first:a + last + 1] = prg[b * 0x2000 + first:b * 0x2000 + last + 1]
    img[lo:_last_data(prg, 0x1A) + 0xA000 + 1] = prg[0x1A * 0x2000 + lo - 0xA000:
                                                     0x1A * 0x2000 + _last_data(prg, 0x1A) + 1]
    end = max(a + _last_data(prg, b) + 1 for b, a in places.items())
    if end > IPL:
        raise SystemExit("the driver's data reaches $%04X (the IPL ROM at $FFC0)" % end)
    if ring + 9 * rb > lo:
        raise SystemExit("the ring overlaps the channel banks")

    # the ring: its sample as sent (whole messages of ST_K blocks: the blocks
    # past the sample's end are never played, the restore writes over them),
    # the ring's last block with the loop flag
    stream = bytearray(ring_data)
    stream += bytes(9 * max(rb, rb + ST_K * _ring_msgs(rb, nb)) - len(stream))
    if nb > rb:
        stream[9 * (rb - 1)] |= 0x03
    img[DIR + 4 * ring_n:DIR + 4 * ring_n + 4] = bytes([ring & 0xFF, ring >> 8, ring & 0xFF, ring >> 8])
    # the loader, in the ring (filled after the start)
    ld_path = os.path.join(disasm.BUILD, "apu_loader.s")
    with open(ld_path, "w") as f:
        f.write("\t.org $%04X\n" % ring + open(os.path.join(SOUND, "loader.s")).read())
    ld_at, ld = spcasm.assemble(ld_path)
    assert ld_at == ring and len(ld) < 9 * rb
    img[ring:ring + len(ld)] = ld

    # pitch (low, high), volumes, DMC tables
    for tt in range(2048):
        p, lv = pitch_entry(tt)
        img[PTAB + tt] = p & 0xFF
        img[PTAB + 0x800 + tt] = p >> 8

    def vol(x):
        return max(0, min(127, int(round(x))))
    pulse_pp = 8 << PULSE_SHIFT
    tri_pp = 15 << TRI_SHIFT
    noise_pp = 65536
    for v in range(16):
        img[TABLES + v] = vol(v * MIX["pulse"] * GAIN * 128 / pulse_pp)
        img[TABLES + 0x10 + v] = vol(v * MIX["noise"] * GAIN * 128 / noise_pp * math.sqrt(3))
        img[TABLES + 0x20 + v] = 0x20 | nearest_noise_rate(NOISE_PERIODS[v])
        p = int(round(CPU / DMC_PERIODS[v] * 4096 / DSP_RATE))
        img[TABLES + 0x30 + v] = p & 0xFF
        img[TABLES + 0x40 + v] = p >> 8
    img[TABLES + 0x50] = vol(15 * MIX["tri"] * GAIN * 128 / tri_pp)
    img[TABLES + 0x51] = vol(MIX["dmc"] * GAIN * 128 / DMC_UNIT)
    img[TABLES + 0x52] = len(dmc_tab)
    assert TABLES + 0x60 + 3 * len(dmc_tab) <= ST_SINK
    for i, (a, b, n) in enumerate(dmc_tab):
        img[TABLES + 0x60 + 3 * i:TABLES + 0x63 + 3 * i] = bytes([a, b, n])
    assert end == places[0x1C] + _last_data(prg, 0x1C) + 1 and f0_at + 9 * f0[1] <= 0x10000
    upload = [(LOAD, ring), (ring + 9 * rb, f0_at)]
    return bytes(img[LOAD:end]), {
        "code_end": code_end, "end": end, "samples_end": samples_end,
        "driver": (samples_end, drv_end), "places": places, "delta": delta,
        "dmc": dmc_tab, "dmc_samples": len(dmc_src), "labels": labels,
        "ring": (ring, rb, nb, ring_n), "pace": pace, "stream": bytes(stream),
        "upload": upload, "loader": (ring, len(ld)), "samples": place, "fill0": f0}


def _first_data(prg, bank):
    """Offset in the bank of the driver's first data byte (bank $0F: its songs,
    after the DMC sample $BB; the others from 1)."""
    if bank == 0x0F:
        from tools.snes import nesdbg
        return nesdbg.load().symbols["song_A2_sq2"] & 0x1FFF    # (a PRG offset)
    return 1


def _last_data(prg, bank):
    seg = prg[bank * 0x2000:(bank + 1) * 0x2000]
    return max(i for i in range(0x2000) if seg[i] != 0xFF)


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--nes", default=disasm.NES_ROM)
    ap.add_argument("--cdl", default=disasm.CDL)
    ap.add_argument("--out", default=os.path.join(ROOT, "build", "snes", "apu.bin"))
    args = ap.parse_args(argv)
    image, info = build(args.nes, args.cdl)
    ring, rb, nb, srcn = info["ring"]
    print("driver $%04X-$%04X, banks %s, ring $%04X-$%04X (%d of %d blocks)" % (
        info["driver"][0], info["driver"][1],
        " ".join("$%02X@$%04X" % (b, a) for b, a in sorted(info["places"].items())),
        ring, ring + 9 * rb, rb, nb))
    # the ring's sample as the 65816 sends it, and what the runtime needs
    # to know of the image (tools/snes/layout.py)
    base = os.path.splitext(args.out)[0]
    with open(base + "_stream.bin", "wb") as f:
        f.write(info["stream"])
    import json
    with open(base + "_info.json", "w") as f:
        json.dump({"ring": info["ring"], "upload": info["upload"], "loader": info["loader"],
                   "chunk": FAST_CHUNK, "k": ST_K, "fill0": info["fill0"]}, f, indent=1)
    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    with open(args.out, "wb") as f:
        f.write(image)
    print("%s: $%04X-$%04X (code to $%04X), %d DMC samples, table %s" % (
        args.out, LOAD, info["end"], info["code_end"], info["dmc_samples"], info["dmc"]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
