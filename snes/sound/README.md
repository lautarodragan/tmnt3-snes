# The SNES port's sound

The NES APU (2A03) played by the SNES's sound CPU (SPC700) and DSP, from a
register shadow the 65816 sends each frame. Design: `docs/snes-port.md`,
3.7. Status: milestone 3, the SPC700 side done and checked standalone; the
65816 side (the `apu_*` macros of `src/hw.inc`, the upload at start-up, the
packet in the NMI) waits for the `src/hw.inc` pass.

| File | What |
|---|---|
| `snes/sound/apu.s` | the SPC700 program (Sony syntax, `tools/snes/spcasm.py`) |
| `tools/snes/apu_build.py` | its image: program, tables, samples (`make snes-sound` → `build/snes/apu.bin`) |
| `tools/snes/apu_packets.py` | the per-frame packet from the frame's APU writes: the reference for the 65816 side |
| `tools/snes/apu_log.py` | records the APU writes per frame and the NES audio (Mesen) |
| `snes/sound/player.asm`, `player.cfg` | a test ROM: uploads the image, sends recorded packets |
| `tools/snes/apu_test.py`, `apu_compare.py` | plays a recording in snes9x and compares the audio (`make snes-sound-test`) |
| `tools/snes/brr.py` | BRR encoder (new) and decoder (from the contra3 disassembly) |
| `tests/test_snes_sound.py` | unit checks and the standalone comparison |

## Protocol

After the IPL upload (image at `$0200`, started there) the program writes
`"O"`, `"K"` to ports 1 and 2, then `"R"` on port 1 whenever it waits for a
packet (the 65816 starts one only then). A packet goes as transfers of 3
bytes: bytes 3i..3i+2 of its *wire form* to ports 1-3, then a new token
(any value other than the previous one; the 65816 counts up from the value
that started the program) to port 0; the program reads the three bytes and
echoes the token on port 0, and the 65816 waits for the echo before the
next transfer. The program knows the length from the first transfer; after
the last it applies the packet (a few hundred SPC700 cycles) and waits for
the next.

The wire form (`tools/snes/apu_packets.py`, `wire()`): bytes 20, 21 and 22
of the packet below (bit 7 of the third set when bytes 23-25 follow), then
bytes 23-25 if so (the 65816 sends them when the DMC command is not 0 or
bytes 23 or 25 differ from the last ones sent), then the values of the
registers written this frame, in register order. The program keeps the
values of the registers not written and bytes 23 and 25 (the DMC command
is 0 when not sent). A frame that writes 5 registers is 3 transfers.

Packet (`tools/snes/apu_packets.py`):

| Bytes | Content |
|---|---|
| 0-19 | `$4000-$4013`, the last value written |
| 20, 21, 22 | which of `$4000-$4007`, `$4008-$400F`, `$4010-$4013` were written this frame (one bit each) |
| 23 | length counter running, bit 0 pulse 1 .. bit 3 noise (set by a length load while enabled, cleared by `$4015`) |
| 24 | DMC: 0 none, 1 stop, 2 start if idle, 3 restart |
| 25 | debug: mute DSP voices (bit n = voice n) |
| 26 | 0 |

The 65816 side keeps the state the packet needs as the writes happen, in
order (bytes 23-24 depend on it: `$4015` and the length loads come in
either order in the same frame).

## Channels

| NES | DSP | How |
|---|---|---|
| pulse 1, 2 | voices 0, 1 | looped one-period samples of each duty at 6 lengths (8-256 samples a period), the one that keeps the DSP at 16-32 kHz chosen by period (pitch table, 2048 entries); a `$4003`/`$4007` write keys the voice on (the duty sequence restarts, as on the NES); the hardware sweep (with pulse 1's one's-complement negate) and the muting rules (period < 8, target > `$7FF`) are run in the program, two half-frame clocks per packet |
| triangle | voice 2 | looped 32-step samples at 5 lengths, same pitch table; the linear counter is run in the program, four quarter-frame clocks per packet; silent when it or the length counter is zero or the period below 2 |
| noise | voice 3 | the DSP noise generator at the rate nearest the NES period (long mode; TMNT III never uses the short one) |
| DMC | voice 4 | the 5 samples of the driver's table (`dmc_samples`), delta-decoded from their `$4011` level, high-passed at 90 Hz (the NES output's first filter: no DC step while a sample plays), BRR-encoded; pitch from the DMC rate; `ENDX` tells the program when a sample has ended |

TMNT III uses constant volume with the length counters halted (checked with
the write watch: `python3 -m tools.snes.apu_log --stats`), so the volume is
the register's nibble through a table. The tables' levels follow the NES
mixer's linear approximation, scaled so that the overall loudness matches
Mesen's output (`apu_build.py`: `MIX`, `GAIN`).

The waveforms are exact: pulse and triangle samples are BRR filter 0 with
nibbles that are the NES levels (zero-mean), decoded by the DSP without
error. The behaviour of the NES channels follows the NES APU as emulated by
Mesen (read as a description of the hardware); the DSP's as emulated by
snes9x and documented on wiki.superfamicom.org. No code was taken from
either, nor from the earlier NES-to-SNES ports.

## Standalone result (stage 2, `make snes-sound-test`)

100 s recorded from power-on (title, turtle select, stage 2 with its
music and the play's sound effects), snes9x against Mesen:

| Check | Result |
|---|---|
| alignment | the SNES 1 frame (17 ms) early: the test sends the packet at the start of vblank, the NES writes during its NMI |
| loudness per frame | correlation 0.993 |
| log spectrum per frame (1/6 octave, 60 Hz-12 kHz) | correlation 0.988 mean, 0.977 at the 10th percentile |
| spectral balance by octave | within ±0.5 dB from 60 Hz to 12 kHz |
| overall level | -19.6 dB against -18.9 dB |
| pitch, steady notes | median error 2.0 cents (pulse 1, pulse 2), 2.5 (triangle); 90%, 97%, 87% of the windows within 10 cents (the rest: measurement windows at the edge of a note) |
| bsnes | the same figures within 0.03, except the two top octaves (+0.9 dB at 3.8 kHz, +1.9 dB above 7.7 kHz: bsnes outputs 48 kHz) |

## What is approximate

* The sweep's half-frame clocks, the linear counter's quarter-frame clocks
  and the length-counter decisions happen when the packet arrives, not at
  the NES frame counter's moments within the frame (up to a frame early or
  late for a sweep step).
* Key-on: the DSP takes a few samples to start a voice; a pulse restarted
  every frame by `$4003` (18% of the frames) restarts its phase as on the
  NES, but with the DSP's short attack.
* A silent triangle goes to volume 0; the NES holds its last level (a small
  DC step, inaudible after the NES's own high-pass).
* The NES mixer is non-linear (loud channels compress each other, the DMC
  level changes the triangle's and noise's loudness); here the channels add.
* Noise: the DSP's generator is another LFSR, and its 31 rates are coarser
  than the NES's 16 periods at the low end (880 Hz plays at 800 Hz).
* DMC: the sample plays from its table's `$4011` level; a game that changed
  `$4011` between samples or looped them would need more (TMNT III does
  neither).

## Remaining work

* The 65816 side (done: snes/runtime/apu.asm): the `apu_*` macros in
  `src/hw.inc` keep the shadow (`apu_packets.py` in 65816), the runtime
  uploads `apu.bin` at start-up, and each run of the sound driver
  (`update_sound`, `update_sound_lagged`) ends a packet, queued and sent a
  chunk at a time (docs/snes-native.md 9.1, "Sound driver runs").
* Listening tests by a person (`out/sound/stage2_nes.wav` against
  `stage2_snes.wav`, and the per-voice files from `--solo`); the other
  stages' music and every sound effect id.
* The SPC700 program's cycle budget has not been measured (a few hundred
  cycles per packet by reading the code, against 17,000 per frame).
