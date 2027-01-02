# The SNES port's sound

The game's sound driver (bank 26) and the NES APU (2A03) it writes, both on
the SNES's sound CPU (SPC700) and DSP. The 65816 sends the driver's requests
and its runs; the sound program runs the driver, translated to SPC700 code,
and plays what it writes. Design: `docs/snes-native.md` 6 (the driver),
`docs/snes-port.md` 3.7 (the APU).

| File | What |
|---|---|
| `apu.s` | the sound program: the messages' receiver, the NES APU on the DSP (Sony syntax, `tools/snes/spcasm.py`) |
| `tick.s` | the messages: requests and runs of the driver, the apply's time, the flags for `bank_select_copy` |
| `ring.s` | the longest DMC sample ($BB) from a ring the 65816 keeps filled |
| `loader.s` | the upload's second stage |
| `tools/snes/sound_xlate.py` | bank 26's code to SPC700 code |
| `tools/snes/apu_build.py` | the image: program, driver, tables, samples, the driver's data (`make snes-sound`: `build/snes/apu.bin`) |
| `tools/snes/sound_harness.py` | the translated driver against the NES's: the same requests, the APU writes run for run |
| `tools/snes/apu_log.py` | records the APU writes per frame and the NES audio (Mesen) |
| `player.asm`, `player.cfg` | a test ROM: uploads the image, sends recorded messages |
| `tools/snes/apu_test.py`, `apu_compare.py` | plays a recording in snes9x and compares the audio (`make snes-sound-test`) |
| `tools/snes/apu_packets.py` | the APU registers' state per frame, for the expected pitches |
| `tools/snes/brr.py` | BRR encoder and decoder (the decoder from the contra3 disassembly) |
| `tests/test_snes_sound.py`, `test_snes_spc_driver.py` | unit checks, the standalone comparisons, the runs per vblank |

## Protocol

After the upload the program writes `"O"`, `"K"` to ports 1 and 2; then port 1
says when it waits for a message (bit 4), what it asks for (`ring.s`) and
`tick.s`'s flags. A message goes as transfers of 3 bytes to ports 1-3, each
announced by a new token on port 0 (the 65816 counts up) and echoed there by
the program; its first transfer says its length (`tick.s`: items of 3 bytes,
at most 8, a run the last; or a header for the ring's data). After a run
ports 2 and 3 hold `sound_channel_id`+4 and +5.

The driver's writes to `$4000-$4015` go to the registers' copy (`pkt`), the
mask of those written and the channels' running lengths; the apply turns them
into DSP settings once a run, 13 ms after its message.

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

* Listening tests by a person (`out/sound/stage2_nes.wav` against
  `stage2_snes.wav`, and the per-voice files from `--solo`); the other
  stages' music and every sound effect id.
* The SPC700 program's cycle budget has not been measured (a few hundred
  cycles per packet by reading the code, against 17,000 per frame).
