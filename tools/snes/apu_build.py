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
from tools.snes import disasm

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
    ap.add_argument("--nes", default=disasm.NES_ROM)
    ap.add_argument("--cdl", default=disasm.CDL)
    ap.add_argument("--out", default=os.path.join(ROOT, "build", "snes", "apu.bin"))
    ap.add_argument("--driver", action="store_true", help="the SPC700 driver build (SPC_DRIVER=1)")
    args = ap.parse_args(argv)
    if args.driver:
        image, info = build_driver(args.nes, args.cdl)
        print("driver build: code $%04X-$%04X, banks %s, halved DMC %s" % (
            info["driver"][0], info["driver"][1],
            " ".join("$%02X@$%04X" % (b, a) for b, a in sorted(info["places"].items())),
            info["halved"]))
    else:
        image, info = build(args.nes, args.cdl)
    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    with open(args.out, "wb") as f:
        f.write(image)
    print("%s: $%04X-$%04X (code to $%04X), %d DMC samples, table %s" % (
        args.out, LOAD, info["end"], info["code_end"], info["dmc_samples"], info["dmc"]))
    return 0




# --- the SPC700 sound driver build (docs/snes-native.md 6; SPC_DRIVER=1) -----------
# The sound program with bank 26's driver translated (tools/snes/sound_xlate.py)
# and the driver's data in ARAM. apu.s's text, changed here (the default build
# keeps apu.s as it is): the wire form is a tick (TICK below) instead of a
# packet; the packet's apply runs on what the driver wrote; the pitch table's
# length levels by thresholds (the same levels: 2 KB less); a DMC sample may be
# kept at half its rate (HALF_DMC: its DMC_TAB SRCN's bit 7 halves the pitch).
#
# ARAM: $0200 apu.s and the tick; $0E00 tables; $0EA0 the driver's $07C0-$07FB;
# $0F00 directory; $1000-$1FFF pitch (low, high); $2000 samples; the driver's
# code; the channel banks, a whole page each from the first page of their data:
# $1B at $C000 (its NES address), $1C at $E000, $1D and $0F after the driver;
# bank $1A's data (note_periods_low to $BFB7) at its NES address.
DRV_SAMPLES = 0x2000
DRV_DATA = {0x1A: None, 0x1B: 0xC000, 0x1C: 0xE000, 0x1D: "low", 0x0F: "low"}
HALF_DMC = 0x800        # DMC samples longer than this (bytes): BRR at half the rate
DP_THR = 0x80           # [5] words: the period from which each length level starts
DP_TICK = 0x8A          # snd_nreq, snd_rp, snd_p1, snd_p2, lk_hi
IPL = 0xFFC0

TICK = """
; --- the SPC700 driver's messages (tools/snes/apu_build.py, build_driver) ----------
; The wire form: wire+0 the number of items (1-8), wire+1, +2 0, then 3 bytes
; an item, in the game's order (snes/runtime/apu.asm, SPC_DRIVER): 1 id
; (sound_start), 2 (sound_stop_all), 3 id (sound_channel_id+4 := id), 4 (clear
; $07C0-$07FB: clear_game_ram), 5 reg value (an APU store from outside the
; driver), 6 game_paused (a run of sound_frame). The stores go to pkt and its
; written bits, which the packet's apply (tick_apply) then plays: one apply a
; message, a message ending at its run.
snd_nreq = {t0}
snd_rp = {t1}
snd_p1 = {t2}
snd_p2 = {t3}
lk_hi = {t4}

tick_len:
	mov a, wire+0
	and a, #$0F
	mov y, a
	mov a, !tick_lens+y
	mov wlen, a
	ret
tick_lens:
	.byte 3, 6, 9, 12, 15, 18, 21, 24, 27

tick:
	mov MASK0, #0
	mov MASK1, #0
	mov MASK2, #0
	mov DMCCMD, #0
	mov a, wire+0
	and a, #$0F
	mov snd_nreq, a
	mov snd_rp, #3
tick_next:
	mov a, snd_nreq
	bne tick_req
	ret
tick_req:
	dec snd_nreq
	mov x, snd_rp
	mov a, wire+1+x
	mov snd_p1, a
	mov a, wire+2+x
	mov snd_p2, a
	mov a, wire+x
	push a
	mov a, x
	clrc
	adc a, #3
	mov snd_rp, a
	pop a
	cmp a, #6
	bne tick_not_run
	mov a, snd_p1
	mov snd_paused, a
	call !sound_frame
	jmp !tick_next
tick_not_run:
	cmp a, #1
	bne tick_not_start
	mov a, snd_p1
	call !sound_start
	jmp !tick_next
tick_not_start:
	cmp a, #2
	bne tick_not_stop
	call !sound_stop_all
	jmp !tick_next
tick_not_stop:
	cmp a, #3
	bne tick_not_ch4
	mov a, snd_p1
	mov !$0110, a
	jmp !tick_next
tick_not_ch4:
	cmp a, #4
	bne tick_not_clear
	mov x, #$3B
	mov a, #0
tick_clear:
	mov !SND_RAM7+x, a
	dec x
	bpl tick_clear
	jmp !tick_next
tick_not_clear:
	mov a, snd_p1
	cmp a, #$15
	bne tick_reg
	mov a, snd_p2
	call !snd_w4015
	jmp !tick_next
tick_reg:
	cmp a, #$14
	bcs tick_skip
	mov x, a
	mov a, snd_p2
	call !snd_wx0
tick_skip:
	jmp !tick_next
tick_end:
"""


def _driver_apu_text(thresholds):
    """apu.s for the driver build (the changes above)."""
    s = open(SRC).read()

    def sub(old, new):
        nonlocal s
        if s.count(old) != 1:
            raise SystemExit("apu.s: %r not found once (apu_build.build_driver)" % old)
        s = s.replace(old, new)
    sub("\tcall wire_len           ; (the masks: the length)", "\tcall tick_len")
    sub("\tmov $F5, #0             ; busy with it\n",
        "\tmov $F5, #0             ; busy with it\n\tcall !tick\n\tjmp !tick_apply\n")
    sub("\tmov kon, #0\n\tmov kof, #0\n", "tick_apply:\n\tmov kon, #0\n\tmov kof, #0\n")
    sub("no_kon:\n\tjmp !main",
        "no_kon:\n\tmov a, !$0110          ; (the echo: sound_channel_id+4, +5)\n\tmov $F6, a\n"
        "\tmov a, !$0111\n\tmov $F7, a\n\tjmp !main")
    # the length level from the thresholds (lookup: a = period high, y = low)
    sub("lookup:\n\tclrc\n", "lookup:\n\tmov lk_hi, a\n\tclrc\n")
    lv = ("\tmov a, y\n\tmov y, lk_hi\n\tmov k, #0\n" +
          "".join("\tcmpw ya, $%02X\n\tbcc lookup_lv\n\tinc k\n" % (DP_THR + 2 * i) for i in range(5)) +
          "lookup_lv:\n\tmov y, a\n\tret\n")
    sub("\tmov a, ptr+1\n\tclrc\n\tadc a, #8\n\tmov ptr+1, a\n\tmov a, [ptr]+y\n\tmov k, a\n\tret\n",
        lv)
    init = "".join("\tmov $%02X, #$%02X\n\tmov $%02X, #$%02X\n" % (
        DP_THR + 2 * i, t & 0xFF, DP_THR + 2 * i + 1, t >> 8) for i, t in enumerate(thresholds))
    init += ("\tmov x, #$AE\n\tmov a, #0\nclear_p1:\n\tmov !$00FF+x, a\n\tdec x\n\tbne clear_p1\n"
             "\tmov x, #$3C\nclear_ram7:\n\tmov !SND_RAM7-1+x, a\n\tdec x\n\tbne clear_ram7\n")
    sub("\n\tmov x, #0\ndsp_init_loop:", "\n" + init + "\tmov x, #0\ndsp_init_loop:")
    # a DMC sample at half its rate: bit 7 of its SRCN
    sub("\tmov a, !DMC_PH+y\n\tmov ph, a\n",
        "\tmov a, !DMC_PH+y\n\tmov ph, a\n\tbbc srcn.7, dmc_full\n\tlsr ph\n\tror pl\n"
        "\tand srcn, #$7F\ndmc_full:\n")
    return s


def build_driver(nes_path, cdl_path, lbl=None):
    """(image, info) of the driver build's sound program."""
    from tools.emu.cdl import Cdl
    from tools.snes import nesdbg, sound_xlate
    nes = open(nes_path, "rb").read()
    prg = nes[16:16 + 0x40000]
    levels = [pitch_entry(t)[1] for t in range(2048)]
    assert levels == sorted(levels)
    thresholds = [levels.index(k) if k in levels else 2048 for k in range(1, 6)]

    # samples (as build(), DMC samples over HALF_DMC bytes at half the rate)
    img = bytearray(0x10000)
    sources, halved = {}, set()
    for d in range(4):
        for lv in range(PULSE_LEVELS):
            sources[d * 6 + lv] = pulse_sample(d, lv)
    for lv in range(TRI_LEVELS):
        sources[SRC_TRI + lv] = tri_sample(lv)
    dmc = dmc_samples(nes, nesdbg.load().symbols["dmc_samples"], Cdl.load(cdl_path))
    dmc_src, dmc_tab = {}, []
    for rate, level, addr_v, len_v, off, data in dmc:
        key = (off, len(data), level)
        if key not in dmc_src:
            pcm = highpass([(v - level) * DMC_UNIT for v in dmc_decode(data, level)],
                           CPU / DMC_PERIODS[rate])
            n = SRC_DMC + len(dmc_src)
            if len(data) > HALF_DMC:
                pcm = [(pcm[i] + pcm[i + 1]) // 2 for i in range(0, len(pcm) - 1, 2)]
                halved.add(n)
            dmc_src[key] = n
            sources[n] = brr.encode(pcm)
        if (addr_v, len_v) not in [(a, b) for a, b, _ in dmc_tab]:
            dmc_tab.append((addr_v, len_v, dmc_src[key]))
    at = DRV_SAMPLES
    for n in sorted(sources):
        data = sources[n]
        img[DIR + 4 * n:DIR + 4 * n + 4] = bytes([at & 0xFF, at >> 8, at & 0xFF, at >> 8])
        img[at:at + len(data)] = data
        at += len(data)
    samples_end = at

    # the driver's code after the samples; bank 1D and 0F after it
    lo = sound_xlate.data_labels(lbl)[sound_xlate.END]
    t = sound_xlate.Translator(lbl)
    src_path = os.path.join(disasm.BUILD, "apu_driver.s")
    text = _driver_apu_text(thresholds)
    names = ("snd_nreq", "snd_rp", "snd_p1", "snd_p2", "lk_hi")
    tick = TICK.format(**{"t%d" % i: "$%02X" % (DP_TICK + i) for i in range(len(names))})
    delta = [0] * 32
    places = {}
    for _ in range(2):
        head = text + tick + "\n\t.org $%04X\n" % samples_end
        tail = "snd_bank_delta:\n\t.byte " + ", ".join("$%02X" % d for d in delta) + "\n"
        code_at, code, labels = sound_xlate.assemble(src_path, t, head, tail)
        drv_end = code_at + len(code)
        page = (drv_end + 0xFF) >> 8
        for b in (0x1D, 0x0F):
            first = _first_data(prg, b) >> 8
            places[b] = ((page - first) & 0xFF) << 8     # (the ARAM address of its $C000)
            delta[b] = (page - (0xC0 + first)) & 0xFF
            page += 0x20 - first
        for b in (0x1B, 0x1C):
            places[b] = DRV_DATA[b]
            delta[b] = ((DRV_DATA[b] >> 8) - 0xC0) & 0xFF
        if page > (lo >> 8):
            raise SystemExit("the driver's data: banks $1D and $0F reach $%04X, past bank $1A's "
                             "data at $%04X" % (page << 8, lo))
    if labels["tick_end"] > TABLES:
        raise SystemExit("apu.s and the tick reach $%04X, past $%04X" % (labels["tick_end"], TABLES))
    img[LOAD:labels["tick_end"]] = code[:labels["tick_end"] - LOAD]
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

    # pitch (low, high), volumes, DMC tables as build()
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
    for i, (a, b, n) in enumerate(dmc_tab):
        img[TABLES + 0x60 + 3 * i:TABLES + 0x63 + 3 * i] = bytes([a, b, n | (0x80 if n in halved else 0)])
    return bytes(img[LOAD:end]), {
        "code_end": labels["tick_end"], "end": end, "samples_end": samples_end,
        "driver": (samples_end, drv_end), "places": places, "delta": delta,
        "dmc": dmc_tab, "dmc_samples": len(dmc_src), "halved": sorted(halved), "labels": labels}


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


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
