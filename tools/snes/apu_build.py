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
        ring, rb, nb, srcn = info["ring"]
        print("driver build: code $%04X-$%04X, banks %s, ring $%04X-$%04X (%d of %d blocks)" % (
            info["driver"][0], info["driver"][1],
            " ".join("$%02X@$%04X" % (b, a) for b, a in sorted(info["places"].items())),
            ring, ring + 9 * rb, rb, nb))
        # the ring's sample as the 65816 sends it, and what the runtime needs
        # to know of the image (tools/snes/layout.py --driver)
        base = os.path.splitext(args.out)[0]
        with open(base + "_stream.bin", "wb") as f:
            f.write(info["stream"])
        import json
        with open(base + "_driver.json", "w") as f:
            json.dump({"ring": info["ring"], "upload": info["upload"], "loader": info["loader"],
                       "chunk": FAST_CHUNK, "k": ST_K, "fill0": info["fill0"], "stream": os.path.relpath(base + "_stream.bin", ROOT)},
                      f, indent=1)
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
# length levels by thresholds (the same levels: 2 KB less); the longest DMC
# sample (the title's "Cowabunga", $BB: 18 KB of BRR at its full rate) plays
# from a ring that the 65816 keeps filled while it plays (STREAM below).
#
# ARAM: $0200 apu.s, the tick and the ring's code, then small samples;
# $0E00 tables; $0EA0 the driver's $07C0-$07FB; $0F00 directory; $1000-$1FFF
# pitch (low, high); $2000 samples; the driver's code; the channel banks, a
# whole page each from the first page of their data: $1D and $0F after the
# driver, $1B at $C000 (its NES address), $1C at $E000; the ring from the end
# of $0F's data up to bank $1A's data (note_periods_low to $BFB7, at its NES
# address).
#
# The upload (snes/runtime/apu.asm rt_apu_upload, SPC_DRIVER): the IPL loads
# only LOADER (into the ring, which is filled later), which then takes the
# rest of the image at three bytes a handshake (the IPL: one); the ring is
# filled by the 65816 while the intro runs (its first "restore", below).
DRV_SAMPLES = 0x2000
DRV_DATA = {0x1A: None, 0x1B: 0xC000, 0x1C: 0xE000, 0x1D: "low", 0x0F: "low"}
DP_THR = 0x80           # [5] words: the period from which each length level starts
DP_TICK = 0x8A          # snd_nreq, snd_rp, snd_p1, snd_p2, lk_hi
DP_ST = 0x90            # the ring's state (STREAM)
IPL = 0xFFC0
RING_MIN = 0x2000       # a DMC sample longer than this (BRR bytes) plays from the ring
ST_PER = 128            # timer 0's divider: 8 kHz / 128, a count every 16 ms
ST_MARGIN = 48          # blocks the ring's writes stay behind the DSP's reads
TICK_PER = 104          # timer 1's divider: a run's apply 13 ms after its message (tick_wait)
FAST_CHUNK = 85         # the loader's transfers to a chunk (255 bytes)
ST_K = 4                # the ring's blocks to a data message
ST_SINK = 0x0E70        # where a data message not asked for goes (36 bytes free in the tables)

TICK = """
; --- the SPC700 driver's messages (tools/snes/apu_build.py, build_driver) ----------
; The wire form: wire+0 the number of items (1-8), wire+1, +2 0, then 3 bytes
; an item, in the game's order (snes/runtime/apu.asm, SPC_DRIVER): 1 id
; (sound_start), 2 (sound_stop_all), 3 id (sound_channel_id+4 := id), 4 (clear
; $07C0-$07FB: clear_game_ram), 5 reg value (an APU store from outside the
; driver), 6 game_paused (a run of sound_frame). The stores go to pkt and its
; written bits, which the packet's apply (tick_apply) then plays: one apply a
; message, a message ending at its run. wire+0 = $40: the header of a message
; of the ring's data (STREAM).
snd_nreq = {t0}
snd_rp = {t1}
snd_p1 = {t2}
snd_p2 = {t3}
lk_hi = {t4}

tick_len:
	mov a, wire+0
	bbs wire+0.6, tick_len_data
	and a, #$0F
	mov y, a
	mov a, !tick_lens+y
	mov wlen, a
	ret
tick_len_data:
	mov wlen, #3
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
	mov snd_sel, #0
	mov snd_ran, #1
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

; the apply of a message with a run at a fixed time after it came (timer 1:
; TICK_PER counts of 8 kHz), not when the driver is done (2-11 ms): the
; audio's latency that of the default build's packets, without the driver's
; time in it; at once if the next message is already coming
snd_ran = $EB
tick_t1:
	mov $F1, #$81           ; (timer 1 off and on: from 0; timer 0 runs on)
	mov $F1, #$83
	mov a, $FE
	mov snd_ran, #0
	ret
; after the items: the echo (sound_channel_id+4, +5), port 1's flags and
; request; ready for the next message (port 1) while the apply waits
tick_post:
	mov a, !$0110
	mov $F6, a
	mov a, !$0111
	mov $F7, a
	call !snd_flags
	call !st_status
	mov a, st_stat
	mov $F5, a
	ret
; (the ring's data messages are taken while it waits: not the apply's time)
tick_wait:
	mov a, snd_ran
	beq tick_wait_out
tick_wait_loop:
	mov a, $F4
	cmp a, tok
	beq tick_wait_t
	mov a, $F5
	cmp a, #$40
	bne tick_wait_out       ; (the next message: the apply now, then that)
	mov a, $F4
	mov tok, a
	mov a, $F5
	mov wire+0, a
	mov a, $F6
	mov wire+1, a
	mov a, $F7
	mov wire+2, a
	mov a, tok
	mov $F4, a
	mov $F5, #0
	call !st_data_sub
	mov a, st_stat
	mov $F5, a
	bra tick_wait_loop
tick_wait_t:
	mov a, $FE
	beq tick_wait_loop
tick_wait_out:
	ret

; after a message's run: port 1's bits for bank_select_copy (snes/runtime/apu.asm
; rt_snd_sel): 3 the run stored $46 there; 5 the next run will (a channel's id
; not 0 after this run, the fade's next step done: 1 stops everything, 2 ends
; channels 2 and 3), if its message starts or stops nothing; 6 the fade at
; those steps
snd_fl = $EA
snd_flags:
	mov snd_fl, #0
	mov a, snd_sel
	beq snd_flags_p
	mov snd_fl, #$08
snd_flags_p:
	mov a, !FADE_STEPS
	beq snd_flags_ids
	cmp a, #3
	bcs snd_flags_ids
	or snd_fl, #$40
snd_flags_ids:
	mov y, a
	cmp y, #1
	beq snd_flags_out
	mov x, #5
snd_flags_loop:
	mov a, !SND_IDS+x
	beq snd_flags_next
	cmp y, #2
	bne snd_flags_any
	cmp x, #2
	beq snd_flags_next
	cmp x, #3
	beq snd_flags_next
snd_flags_any:
	or snd_fl, #$20
	ret
snd_flags_next:
	dec x
	bpl snd_flags_loop
snd_flags_out:
	ret
"""

STREAM = """
; --- the ring (tools/snes/apu_build.py, build_driver) --------------------------------
; The sample RING_SRCN ($BB's BRR, ST_NB blocks) plays from a ring of ST_RB
; blocks at RING: the first ST_RB blocks are there (the last with the loop
; flag: the DSP goes on at RING), and while it plays, the 65816 sends the
; blocks from ST_RB on, each written where the DSP has played the one ST_RB
; before it (by timer 0 since the key-on: ST_PACE blocks a count, ST_MARGIN
; behind). When it ends or another sample takes the voice, the 65816 sends
; the ring's first blocks again ("restore"). At start-up the loader does not
; load the ring nor FILL0 (bank $1C's songs: none plays before the intro's
; music, long after): the 65816 sends them first ("fill": FILL0's ST_F0
; blocks, then the ring's ST_RB). The 65816 sends when port 1 asks for it
; (st_stat): $13 the next ST_K blocks, $14 the first of a restore (block 0),
; $15 the first of a play (block ST_RB), $16 the first of the fill; $12
; nothing (bit 4: ready for a message; bits 3, 5, 6: snd_flags). A data message: a header
; (wire+0 $40, +1, +2 the index of its first block), then ST_XF transfers of
; 3 bytes (ST_K blocks), received here straight into the ring; taken only if
; it is the one asked for (else into ST_SINK).
st_on = {s0}                    ; 0 the ring as it starts, 1 playing, 2 restoring, 3 the fill
st_wrap = {s1}                  ; 1 until the DSP has passed the ring's loop point
st_first = {s2}                 ; 1 until the first message of a play or restore
st_time = {s3}                  ; timer 0's counts since the key-on (at most 255)
st_stat = {s4}                  ; port 1 at main
st_next = {s6}                  ; word: the block the next message starts with
st_wp = {s8}                    ; word: where it goes
st_need = {sa}                  ; word: ring blocks the DSP must have played for it
st_sent = {sc}                  ; word: messages taken in this play
st_left = {se}                  ; word: messages left (the play's, or the restore's)
st_hi = {s10}                   ; word: messages the next restore must send again
st_mrg = {s12}                  ; word: ST_MARGIN
st_dst = {s14}                  ; word: where a data message goes
st_cnt = {s16}                  ; its transfers left
st_rl = {s18}                   ; word: the fill's messages left for FILL0

; every message: the time, then port 1's request
st_status:
	mov a, $FD
	clrc
	adc a, st_time
	bcc st_status_t
	mov a, #$FF
st_status_t:
	mov st_time, a
	mov st_stat, #$12
	movw ya, st_left
	beq st_status_out
	mov a, st_on
	beq st_status_out
	cmp a, #1
	bne st_status_want      ; (a restore: as fast as it comes)
	mov a, st_time
	mov y, #ST_PACE
	mul ya
	subw ya, st_mrg
	bcc st_status_out       ; (the DSP not that far yet)
	cmpw ya, st_need
	bcc st_status_out
st_status_want:
	mov st_stat, #$13
	mov a, st_first
	beq st_status_out
	mov st_stat, #$14
	mov a, st_on
	cmp a, #2
	beq st_status_out
	mov st_stat, #$15
	cmp a, #1
	beq st_status_out
	mov st_stat, #$16
st_status_out:
	mov a, st_stat
	or a, snd_fl
	mov st_stat, a
	ret

; a data message (wire+0 $40: its header received), from main or while an
; apply waits (tick_wait)
st_data:
	call !st_data_sub
	jmp !main
st_data_sub:
	mov st_dst, #<ST_SINK
	mov st_dst+1, #>ST_SINK
	mov a, st_on
	beq st_rx_go
	mov a, wire+1
	cmp a, st_next
	bne st_rx_go
	mov a, wire+2
	cmp a, st_next+1
	bne st_rx_go
	movw ya, st_wp
	movw st_dst, ya
st_rx_go:
	mov y, #0
	mov st_cnt, #ST_XF
st_rx:
	mov a, $F4
	cmp a, tok
	beq st_rx
	mov tok, a
	mov a, $F5
	mov [st_dst]+y, a
	inc y
	mov a, $F6
	mov [st_dst]+y, a
	inc y
	mov a, $F7
	mov [st_dst]+y, a
	inc y
	mov a, tok
	mov $F4, a
	dbnz st_cnt, st_rx
	movw ya, st_dst
	cmpw ya, st_wp
	bne st_data_out         ; (not the one asked for)
	mov a, #ST_KB
	clrc
	adc a, st_wp
	mov st_wp, a
	adc st_wp+1, #0
	mov a, #ST_K
	clrc
	adc a, st_next
	mov st_next, a
	adc st_next+1, #0
	mov st_first, #0
	mov a, st_on
	cmp a, #3
	bne st_data_not_fill
	decw st_rl              ; (the fill: FILL0 done, the ring next)
	bne st_data_restore
	mov st_wp, #<RING
	mov st_wp+1, #>RING
	bra st_data_restore
st_data_not_fill:
	cmp a, #1
	bne st_data_restore
	mov a, #ST_K
	clrc
	adc a, st_need
	mov st_need, a
	adc st_need+1, #0
	incw st_sent
	decw st_left
	bra st_data_out
st_data_restore:
	decw st_left
	bne st_data_out
	mov st_on, #0           ; (the ring as it starts)
	mov st_hi, #0
	mov st_hi+1, #0
st_data_out:
	jmp !st_status

; the DMC voice keyed on with srcn (dmc_found): the ring's sample or another
st_keyon:
	mov a, srcn
	cmp a, #RING_SRCN
	beq st_start
	jmp !st_stop
st_start:
	mov a, st_on
	cmp a, #3
	bne st_start_go
	ret                     ; (the fill not done: the ring as it is, no play)
st_start_go:
	call !st_stop           ; (again while playing: what it wrote, restored after)
	mov st_on, #1
	mov st_wrap, #ST_WRAP
	mov st_first, #1
	mov st_next, #<ST_RB
	mov st_next+1, #>ST_RB
	mov st_wp, #<RING
	mov st_wp+1, #>RING
	mov st_need, #ST_K
	mov st_need+1, #0
	mov st_sent, #0
	mov st_sent+1, #0
	mov st_left, #<ST_MSGS
	mov st_left+1, #>ST_MSGS
	mov a, $FD              ; (the time from now)
	mov st_time, #0
	ret

; the ring's sample is done (its end, a stop, another sample): the restore
st_stop:
	mov a, st_on
	cmp a, #1
	bne st_stop_out
	movw ya, st_sent
	cmpw ya, st_hi
	bcc st_stop_hi
	movw st_hi, ya
st_stop_hi:
	movw ya, st_hi
	movw st_left, ya
	mov st_on, #2
	mov st_first, #1
	mov st_next, #0
	mov st_next+1, #0
	mov st_wp, #<RING
	mov st_wp+1, #>RING
	movw ya, st_left
	bne st_stop_out
	mov st_on, #0           ; (nothing written)
st_stop_out:
	ret

; ENDX had the DMC voice (dmc_play's end): C set if that is the ring's loop
; point, the sample still playing; else the end (the ring's sample keyed off
; too, in case the DSP would loop it)
st_endx:
	mov a, st_on
	cmp a, #1
	bne st_endx_end
	mov a, st_wrap
	beq st_endx_stop
	mov st_wrap, #0
	setc
	ret
st_endx_stop:
	call !st_stop
	or kof, #$10
st_endx_end:
	clrc
	ret
tick_end:
"""

# the loader the IPL loads into the ring (docs: the boot). Port 0 a counter
# (the next value: the IPL's last one + 1), each transfer ports 1-3; a chunk:
# a header (ARAM address, transfers: at most FAST_CHUNK; 0: start the program
# at LOAD), then its transfers of 3 bytes; each echoed on port 0
LOADER = """
	.org {at}
loader:
	mov a, $F4
	mov x, a
	inc x
	mov $F5, #$4C           ; "L": ready
ld_chunk:
	cmp x, $F4
	bne ld_chunk
	mov a, $F5
	mov $00, a
	mov a, $F6
	mov $01, a
	mov a, $F7
	mov $02, a
	mov $F4, x
	inc x
	mov a, $02
	beq ld_start
	mov y, #0
ld_xfer:
	cmp x, $F4
	bne ld_xfer
	mov a, $F5
	mov [$00]+y, a
	inc y
	mov a, $F6
	mov [$00]+y, a
	inc y
	mov a, $F7
	mov [$00]+y, a
	inc y
	mov $F4, x
	inc x
	dbnz $02, ld_xfer
	bra ld_chunk
ld_start:
	jmp !$0200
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
        "\tmov $F5, #0             ; busy with it\n\tbbs wire+0.6, tick_data\n"
        "\tcall !tick_t1\n\tcall !tick\n\tcall !tick_post\n\tcall !tick_wait\n\tjmp !tick_apply\n"
        "tick_data:\n\tjmp !st_data\n")
    sub("main:\n\tmov $F5, #$52", "main:\n\tmov $F5, st_stat")
    sub("\tmov kon, #0\n\tmov kof, #0\n", "tick_apply:\n\tmov kon, #0\n\tmov kof, #0\n")
    sub("no_kon:\n\tjmp !main",
        "no_kon:\n\tjmp !main")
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
    # the ring: all of it to be sent (the IPL does not load it); timer 0
    init += ("\tmov st_mrg, #<ST_MARGIN\n\tmov st_mrg+1, #>ST_MARGIN\n"
             "\tmov st_on, #3\n\tmov st_first, #1\n\tmov st_wp, #<FILL0\n\tmov st_wp+1, #>FILL0\n"
             "\tmov st_left, #<ST_FILL\n\tmov st_left+1, #>ST_FILL\n"
             "\tmov st_rl, #<ST_F0M\n\tmov st_rl+1, #>ST_F0M\n"
             "\tmov $FA, #ST_PER\n\tmov $FB, #TICK_PER\n\tmov $F1, #$81\n\tmov a, $FD\n"
             "\tcall !st_status\n")
    sub("\n\tmov x, #0\ndsp_init_loop:", "\n" + init + "\tmov x, #0\ndsp_init_loop:")
    # the DMC voice: the ring's loop point is not its end; a key-on or a stop
    # tells the ring
    sub("\tmov dmc_play, #0        ; the sample reached its end\n\tmov $F3, #0\n",
        "\tmov $F3, #0\n\tcall !st_endx\n\tbcs dmc_cmd\n"
        "\tmov dmc_play, #0        ; the sample reached its end\n")
    sub("\tmov kof, #$10\n\tmov dmc_play, #0\n", "\tcall !st_stop\n\tmov kof, #$10\n\tmov dmc_play, #0\n")
    sub("\tmov a, !DMC_TAB+2+x\n\tmov srcn, a\n",
        "\tmov a, !DMC_TAB+2+x\n\tmov srcn, a\n\tcall !st_keyon\n\tmov kof, #0\n")
    return s


def _ring_msgs(rb, nb):
    """Data messages of a play."""
    return -(-(nb - rb) // ST_K) if nb > rb else 0


def _ring_consts(ring, rb, nb, srcn, pace, f0):
    return ("FADE_STEPS = $0130\nSND_IDS = $010C\nRING = $%04X\nRING_SRCN = %d\nST_RB = %d\nST_MSGS = %d\nST_FILL = %d\n"
            "ST_WRAP = %d\nST_PACE = %d\nST_MARGIN = %d\nST_PER = %d\nTICK_PER = %d\nST_K = %d\n"
            "ST_KB = %d\nST_XF = %d\nST_SINK = $%04X\nFILL0 = $%04X\nST_F0M = %d\n" % (
                ring, srcn, rb, _ring_msgs(rb, nb), (f0[1] + rb) // ST_K, 1 if nb > rb else 0,
                pace, ST_MARGIN, ST_PER, TICK_PER, ST_K, 9 * ST_K, 3 * ST_K, ST_SINK, f0[0], f0[1] // ST_K))


def build_driver(nes_path, cdl_path, lbl=None):
    """(image, info) of the driver build's sound program. info["ring"]:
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

    # samples (as build())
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

    names = ("snd_nreq", "snd_rp", "snd_p1", "snd_p2", "lk_hi")
    tick = TICK.format(**{"t%d" % i: "$%02X" % (DP_TICK + i) for i in range(len(names))})
    tick += STREAM.format(**{"s%x" % i: "$%02X" % (DP_ST + i) for i in range(0x1A)})
    text = _driver_apu_text(thresholds)
    lo = sound_xlate.data_labels(lbl)[sound_xlate.END]
    t = sound_xlate.Translator(lbl)
    src_path = os.path.join(disasm.BUILD, "apu_driver.s")

    def assemble(consts, samples_end, delta):
        head = text + consts + tick + "\n\t.org $%04X\n" % samples_end
        tail = "snd_bank_delta:\n\t.byte " + ", ".join("$%02X" % d for d in delta) + "\n"
        return sound_xlate.assemble(src_path, t, head, tail)

    # the code's size first (the constants do not change it)
    _, code, labels = assemble(_ring_consts(0x8000, 4, nb, ring_n, pace, (0xE000, 4)), DRV_SAMPLES,
                               [0] * 32)
    code_end = labels["tick_end"]
    drv_len = len(code) - (DRV_SAMPLES - LOAD)
    if code_end > TABLES:
        raise SystemExit("apu.s, the tick and the ring's code reach $%04X, past $%04X" % (code_end, TABLES))

    # samples: the longest first into the room after the code, the rest from DRV_SAMPLES
    place = {}
    low = code_end
    for n in sorted(sources, key=lambda n: (-len(sources[n]), n)):
        if low + len(sources[n]) <= TABLES:
            place[n] = low
            low += len(sources[n])
    at = DRV_SAMPLES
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
        f.write(LOADER.format(at="$%04X" % ring))
    ld_at, ld = spcasm.assemble(ld_path)
    assert ld_at == ring and len(ld) < 9 * rb
    img[ring:ring + len(ld)] = ld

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


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
