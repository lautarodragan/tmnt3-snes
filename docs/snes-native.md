# A native SNES presentation layer: inventory and design

> **Paths since the split (2027-01).** The port now lives in tmnt3-snes
> and builds from a checkout of tmnt3-disassembly (README). `src/...` below is
> the disassembly's source; what this text calls an `.ifdef SNES` block or
> "the SNES build of `src/`" is now a hunk of `snes/patches/` (applied by
> `tools/snes/patch_src.py`), and the SNES half of `src/hw.inc` and
> `src/hw_stubs.inc` are `snes/include/hw.inc` and `snes/include/hw_stubs.inc`.

The SNES build so far runs the NES game code unchanged and translates the
NES hardware at runtime (docs/snes-port.md): MMC3 views, a PPU model, the
IRQ chain replayed into HDMA, OAM converted every frame. Stage 2 in 2
players then costs about 130% of an SNES frame per game frame (lag-free,
tools/snes/bench.py): 55% game code and 75% translation.

This document plans the next step: keep the game logic (NES code, NES RAM),
replace the translation with native SNES code that draws the same picture.
The SNES code need not look like the NES code; what must hold is:

* **Logic parity.** Under `VERIFY` the logic RAM is identical to the NES,
  frame by frame (the 300-frame RAM test, and a long stage-2 comparison).
  RAM that only the presentation reads (`oam_buffer`, scratch the drawing
  code leaves behind) may differ if nothing in the logic reads it; every
  such exclusion is listed in the comparison with the reason.
* **Picture parity.** The picture equals Mesen's pixel for pixel, except
  sprite flicker, which goes away.

## 1. Inventory: mid-frame effects

Measured on the NES (Mesen core, `watch_events`: every MMC3/PPU write with
its scanline, and the IRQs): the attract sequence from power-on (6000
frames: intro, story, title, title menu, demo) and the scripted plays of
`tools/emu/plays.py` (3000 game frames of each of stages 1-8 in 1 player,
stage 2 in 2 players). Lines are NES scanlines (0-239). "ADDR" is a
`PPUADDR` pair (the scroll/nametable through the loopy registers), "SCROLL"
a `PPUSCROLL` write, "CTRL" a `PPUCTRL` write (nametable bit, so the 9th
bit of the X scroll), "MIRR" a mirroring change, Rn a CHR register.

### 1.1 Seen

| Scene | Handler (mode) | IRQs | Lines and what changes |
|---|---|---:|---|
| every stage (the status bar) | `irq_status_bar` (1) | 3 | 190: horizontal mirroring, R0-R5 = `$FE`, ADDR to `hud_vram_addr`, X scroll 0; 196: R0/R1 = `$F0`/`$F2`; 228: R0/R1 = `$FE` |
| stage 1 | `irq_animated_tiles` ($11) | 4 | 158: R1 = one of `$CA`-`$CE` (the waves: the bank steps every 32 frames), then the status bar |
| stage 2 (and the attract demo) | `irq_scroll_bands` (3) | 17 | 2: vertical mirroring, CTRL, X scroll (and the RAM accumulators); 38, 63, 67, 73, 80, 88, 97, 107, 118, 130, 143, 157, 172: CTRL (nametable bit) and X scroll per band; then the status bar at 190 |
| stage 3 | `irq_parallax_bands` (5) | 10 | 47-56: ADDR + SCROLL (a band's scroll; the line bobs); 170-179: ADDR + SCROLL and R2/R3 = `$FE` (sprites below drawn from `$FE`); two more ADDR bands to 184-185; then the status bar at 189 |
| stages 4-7 | `irq_status_bar` | 3 | status bar only |
| stage 8 | `irq_nametable_bands` (9), 2/3 of the frames | 6 | 54 and 80: ADDR (the lower nametable `$2800`, then `$2140`); 156: ADDR and R2/R3 = `$FE`; then the status bar |
| intro and story scenes | `irq_story_chr` ($0C) | 2 | 30: R0-R5 = the picture's banks (`ram_0388`-`ram_038D`); 202: R0-R5 = `$FE` (the text) |
| title logo, before each demo | `irq_line_wave` (4) | 90 | an IRQ every 2 lines from line 10 to 188: X scroll = `ram_0390` + (line & 15) |
| title menu | `irq_font_below` ($16) | 1 | 147: R1 = `$F2` (the menu font) |

Frames with the IRQs off (no split): the power-on screens and the frames
around scene changes.

### 1.2 Not reached by these runs (from the code; docs/snes-port.md 2)

| Handler | Where | What it does |
|---|---|---|
| `irq_top_band_scroll` (2) | stage 4, the road with the truck | a band from line `$3F` with its own X scroll and nametable, back to `scroll_x` `$1D` lines lower, then the status bar |
| `sub_1FEEF1` (6) | never ran in the CDL traces | CHR `$FE` at a variable line, a band at `ram_0392` with R0/R1 = `$1C`/`$F2`, back at line `$65` |
| `sub_1FEE89` (8) | never ran | X scroll `ram_0390` at line `$5D`, then `scroll_x` with a shake |
| `sub_1FF151` ($0A) | a scene | R1 = `$F2` and ADDR `$22A2` at one line |
| `sub_1FF181` ($0B) | never ran | an IRQ every line for `$2F` lines alternating R2/R3 between `$FE` and the sprite banks |
| `irq_fix_scroll_below` ($0D) | stage 6, the subway | from line `$1F` scroll 0 (only the band above follows `scroll_x`) |
| `sub_1FF2BA` ($0E) | the demo of stage 5 | ADDR `$2800` with X scroll `ram_0390` for `$40 - ram_0391` lines |
| `sub_1FF300` ($0F) | never ran | R1 = `$AC` with its own X scroll at line `$38`, R1 = `$AE` at `$85` |
| `irq_chr_bands` ($10) | area 8 (after stage 8) | R2-R5 = `$FE` from line `$3E`, back `$60` lines lower, then R1 = `$F2` |
| `sub_1FF466` ($12) | a scene | R1 = `$F6` at line `$60`, `$F2` at the next split |
| `sub_1FF4A7` ($13) | never ran | R0 = `$22` at one line |
| `sub_1FF4C6` ($14) | a scene | ADDR `$2860`, R0 = `$FC` `$42` lines lower, ADDR `$2200` |

Every effect is one of four kinds:

1. **a scroll change at a line** (X, Y, nametable; by `PPUSCROLL`,
   `PPUADDR` or `PPUCTRL`);
2. **a BG CHR change at a line** (R0/R1);
3. **a sprite CHR change at a line** (R2-R5: the band below draws its
   sprites from other tiles);
4. **a mirroring change at a line** (stage 2: vertical above the status
   bar, horizontal in it).

None writes VRAM mid-frame during play (the title menu's band with
rendering off is the exception noted in docs/snes-port.md 3.6), and none
reads anything back.

## 2. Inventory: CHR banks

| Register | Use | Changes |
|---|---|---|
| R0/R1 (BG `$0000`/`$0800`, 2 KB each) | one pair per stage: stage 1 `$B8`/`$B4`, 2 `$AC`/`$00`, 3 `$B0`/`$B2`, 4 `$A8`/`$AA`, 5 `$9C`/`$9E`, 6 `$A2`/`$A6`, 7 and 8 `$98`/`$9A`; title `$F8`/`$FA` | never by the NMI during play; mid-frame only as in 1.1 (status bar, stage 1's waves, story, title) |
| R2 (OBJ `$1000`) | player 1's animation: banks 0-7, 14, 18 (stage 3: 23) | in about 10% of the frames |
| R3 (OBJ `$1400`) | player 2's animation in 2 players (0-4, 8, 9, 13-15), bank 4 in 1 player | 9% of the frames in 2 players |
| R4/R5 (OBJ `$1800`/`$1C00`) | the enemy sets of the area (`$29`, `$38`/`$3E`, `$59`/`$61` ...) | a few times per stage |
| status bar | BG `$FE`/`$FE`, then `$F0`/`$F2`, then `$FE`; OBJ `$FE` in all four | constant |

The only animation by bank switching is stage 1's waves (R1 below line 158
steps through five banks, one step per 32 frames). The water of stage 2 is
animated by scroll, not by CHR. 80 of the 256 1 KB banks are drawn as
background, 92 as sprites (CDL).

**Plan.**

* **BG.** Each layer has a char base (`BG12NBA`/`BG34NBA`). The playfield
  image (R0+R1, 256 tiles of 2bpp, 4 KB) is loaded when the stage's R0/R1
  change (rendering off, or a 4 KB DMA). Stage 1's wave band: a second
  image whose R1 half is refreshed by a 2 KB DMA when the bank steps (every
  32 frames), selected from line 158 by HDMA on `BG12NBA`. The story
  pictures and the title: the same, an image per band.
* **OBJ.** 92 sprite banks are 184 KB in 4bpp, more than VRAM: the OBJ
  image keeps four 64-tile blocks, and a register change DMAs one 2 KB
  block in vblank (as today: about 10% of the frames, both players in the
  same frame 4 KB). A second OBJ image holds bank `$FE` four times, for the
  lines below the status bar line (and the R2/R3 = `$FE` bands of stages 3
  and 8): `OBSEL` by HDMA.
* No lookups at run time: everything is converted at build time from the
  ROM (tools/snes/layout.py already does the 2bpp/4bpp conversion).

## 3. Layers

**Mode 0**: four 2bpp layers, each with its own eight 4-colour palettes
(CGRAM 0-31, 32-63, 64-95, 96-127) and char base; OBJ in CGRAM 128-255.
NES palettes map one to one (background palette p of the NES to palette p
of the layer; the same 4 colours copied into each layer that uses them).
Mode 1 is not needed: no effect needs 4bpp backgrounds.

| Layer | Content | Scroll | Char base |
|---|---|---|---|
| BG1 | the playfield: the two NES nametables as two 32x32 tilemaps (`BG1SC` 64x32 or 32x64 for the mirroring) | the frame's scroll; HDMA on `BG1HOFS`/`BG1VOFS` where the game splits it (stage 2's 14 bands, stage 3's parallax, stage 8's nametable bands, the title wave) | the stage image; HDMA on `BG12NBA` for stage 1's wave band and the story scenes |
| BG2 | the status bar | fixed: its rows at lines 190-229 | HUD image 1 (`$FE`/`$FE`), and at line 196 HUD image 2 (`$F0`/`$F2`), back at 228: a constant HDMA table |
| BG3, BG4 | free (a scene with a second picture band, if one needs it) | | |

* **The status bar on its own layer.** The NES draws it from a nametable
  row (`hud_vram_addr`, written through the PPU queue like the rest). In
  the SNES build the queue's writes to the HUD rows go to BG2's tilemap as
  well; BG1 is cut at line 190 by `TM` (an HDMA table with two entries,
  constant), BG2 shown only from line 190. The status bar then costs
  nothing per frame. Stage 3 starts it at line 189: the table is chosen per
  handler, not rebuilt.
* **Mirroring mid-frame** disappears: the HUD is on its own layer, so BG1
  keeps the playfield's mirroring.
* **224 lines of 240.** The SNES shows 224 lines: NES lines 6-229 (the
  status bar ends at 229; NES TVs hide about 8 lines at each end). Every
  layer's vertical scroll is offset by 6 and every HDMA line is NES line −
  6 (an effect above line 6 goes into the table's first entry). The NES
  picture wraps vertically at 240 lines and the tilemap at 256: at the line
  where the NES would wrap, HDMA adds 16 to `BG1VOFS` (as today).

## 4. Sprites

Today: the game's `draw_objects`/`draw_metasprite` write NES OAM, the
runtime converts it (14% of a frame in stage 2 2P, plus 10% in
`draw_metasprite` itself).

**Plan.**

* **Metasprites converted at build time.** The metasprite tables (banks
  `$10`/`$12`: `ptrs_metasprites_0`-`_3`, 4 bytes per piece: Y, tile,
  attributes, X) become SNES records per piece: the two 8x8 objects' Y
  offsets (top and bottom), tile numbers (T&`$FE`, T|1, swapped when
  V-flipped), the SNES attribute byte (palette, flips, priority) and the X
  offset, plus a mirrored X for the H-flipped draw. Generated from the ROM
  by a build tool, never committed.
* **A native `draw_metasprite`** (65816, under `.ifdef SNES`) writes the SNES
  OAM buffer directly: per piece, Y and X added in 16-bit, the clip tests
  of the NES code (Y ≥ `$C0`, X carry), the facing EOR, the `$40` bit of
  `zp_1D`. No per-frame conversion, no `oam_buffer`.
* **Logic-visible state kept.** Everything `draw_objects` leaves in RAM is
  kept identical: `draw_order` (its bits are rotated by the passes),
  `zp_08`-`zp_1F` (the last object's values), `zp_0C` (the sprites left).
  Only `oam_buffer` (`$0200`-`$02FF`) differs: nothing but the OAM DMA reads
  it (the writers are `draw_metasprite`, `draw_player2_metasprite`,
  `draw_metasprite_oam` in bank 12 and the clear in bank 31; the `bank_0B`
  accesses at `oam_buffer+220`… are the PPU queue at `$0300`, an alias of
  the disassembly). It is left out of the RAM comparison.
* **Flicker.** The NES draws `draw_order` in two passes, objects whose X
  bit 6 matches the frame's parity first, so that above 64 sprites (or 8
  per line) the loss alternates. The SNES has 128 objects and 32 per line:
  an NES sprite is two 8x8 objects, 64 NES sprites fill 128, the same
  total as the NES. The native drawing draws in one stable order (no
  priority shimmer) when everything fits, and falls back to the parity
  order only when it would overflow (1.7% of the frames of stage 2 2P).
  `frame_counter` is only read. The passes' RAM side effects are computed
  as the NES code would leave them.
* **Sprite CHR.** The OBJ image as in 2; tile numbers need no remap (NES
  tile T of the `$1000` half = SNES tile T).

## 5. Bank switching

Today: views (one SNES bank per regular pair, bank 30 and 31 in every
view); a remap is a view switch (`hw_map_pair`, 10% of a frame in stage 2
2P: 32 remaps per game frame, 22 of them real switches; about 450 master
cycles a call since AA's round, 9.2).

**Plan.** The far calls go through few routines: `push_bank_pair` (9
callers), `map_bank_pair` (9), `pop_bank_pair` (9), the `far_*` veneers of
banks 30/31 (60), `map_bank_a000` (4), `map_bank_a000_and_0f` (2), and 28
`lda #PAIR_NUMBER(...)` sites. In the SNES build each veneer becomes a
`JSL` to its routine in that pair's SNES bank, with the data bank set, and
the game RAM the NES routines maintain (`bank_stack`,
`bank_stack_depth`, `bank_select_copy`) is still written, so the logic
sees the same values. Code in the switchable banks still calls banks 30/31
by `JSR`, so those stay in every SNES bank (the views remain as a layout);
what goes away is the switching cost. The sound driver's partial switches
(bank 26 mapping 27-29/15 at `$C000`) become long reads.

## 6. Sound

**The driver runs on the SPC700** (below, "Status (SP)" and SP2's rounds):
the 65816 sends the sound starts and the runs, the sound program runs bank
26's driver translated to SPC700 code and applies its APU writes. The last
commit with the old path (the driver on the 65816, `SPC_DRIVER=0`) is 9eaeaa5;
the notes below compare the two and name the option as it was then.

**Backlog milestone: the sound driver on the SPC700.** Port the game's 6502
sound driver (bank 26, `sound_frame` and `sound_start`, shared with
Tournament Fighters) and its music data (banks 27-29 and 15) to the
SPC700, which then runs it on its own timer: the music never freezes
during loads or lag, an improvement over the NES, so behind an option (the
default stays the NES's behaviour, holds included). It also takes the
driver and the packets off the 65816, about 5-8% of a frame (sound_frame,
the APU shadow stores, rt_apu_frame and the polls). The 65816 would send
only the sound starts and the pause/fade commands. Open questions:

* ARAM: the sound program, its tables and the DMC samples take about
  37 KB of the 64 KB; the driver (bank 26's code, rewritten for the SPC700) and
  the music and effect data (up to four 8 KB banks, not all used: measure with
  the CDL) must fit beside them, or the data be streamed per song.
* Whether the game logic reads sound-driver state (`sound_channel_id`,
  `fade_out_steps`, `sound_call_busy`, the RAM at $0100-$01A0) that would
  then have to be mirrored back to the 65816 in step: find the reads
  outside bank 26 with the CDL's readers before starting.
* The RNG and the parity tests: the driver's RAM is part of the RAM the
  parity test compares; it would be excluded or mirrored.

Escalation rule (the user's): if audio parity through the 65816 path
starts to cost significant effort, this milestone moves up in priority.

**What the driver costs now** (AF; scratch AF/sndshare.py: AD/lfdtop.py's
run with the work of every frame classified, the sound being bank 26's
code, hw_sound_bank, the APU stores, rt_apu_frame, rt_apu_poll,
rt_apu_pump, rt_sound_take, play_sound and update_sound). stage2_wave, 449
logic frames: 6.9% of a frame on average, 8.7 in the frames above 100%,
12-18 in the frames where notes or effects start (logic frame 132, the
worst one: 14.1 of its 123.3; frame 420: 18.7); the polls of the packet's
chunks alone are 0.9 on average and up to 2.0. With the sound's work taken
away, the frames above 100% would be 11 instead of 46, none above 110%
(7), the peak 109-110% instead of 123. That is the largest single item
left in the waves (the sprite path's 20 points are many routines; the
runtime's fixed part is the vblank's DMAs and the records), so by the
escalation rule this milestone comes before the remaining generic cuts.

**Design: the NES driver on the SPC700, the 65816 sending requests.**
* What moves: bank 26's code (sound_frame, update_channel and the channel
  loop, the stream interpreter, the effect code, sound_start,
  stop_all_sounds, fade_out_music, play_sample's start) as SPC700 code,
  translated instruction by instruction (the SPC700 has the 6502's
  registers and most of its addressing modes; tools/snes/spcasm.py
  assembles it), its RAM ($00D0-$00DA, $0100-$0195) in the SPC's direct
  page 1, its tables and the channel data of banks $0F, $1A-$1D ($1B: the
  effects) in ARAM. The APU writes it makes go to the sound program's
  existing register shadow (snes/sound/apu.s) directly, so the NES APU
  emulation there is unchanged: same registers, same per-run packet
  semantics (one apply per run of the driver, its two half-frame clocks).
* What the 65816 keeps: play_sound and stop_all_sounds become a queue of
  requests (the id; in the order the game makes them), and update_sound /
  update_sound_lagged (with sound_call_busy, rt_sound_owed and the runs owed
  by held-up NMIs, exactly as now) send one *tick* each: the requests made
  since the last tick, then "run sound_frame once". The SPC runs
  sound_start for each request and then sound_frame, in that order: the
  order in which the NES runs them, so the APU writes are the NES's, run
  for run. A tick is one or two transfers (a few hundred master cycles),
  in place of sound_frame, the stores, the packet and its chunks.
* The game's reads of the driver's RAM: outside bank 26 only
  sound_channel_id+4/+5 (bank 8's area_clear_step_1 waits for the effect
  channels' ids $7C, $92, $93 to end) and one write of sound_channel_id+4
  (bank 5's dirtbag_cart_start), both by name and neither run in the CDL
  traces (to be confirmed with the CDL's readers of $0100-$0195 before
  starting). The SPC answers each tick with
  those two bytes (port 2-3, with the tick's echo); the 65816 writes them
  to its RAM when the tick is acknowledged, before the logic of that frame
  reads them (a wait only if the SPC has not answered by then: the tick
  goes at the NMI's start, the logic reads them much later). Bank 5's
  write becomes a request ("set channel 4's id").
* RAM parity: the rest of the driver's RAM is no longer written by the
  65816; the parity test excludes $00D0-$00DA and $0100-$0195 but for the
  two mirrored bytes, and a VERIFY build can ask the SPC for a dump of its
  page 1 (a slow transfer, tests only) to compare it with the NES's RAM at
  the same runs.
* ARAM: the sound program, its tables and the DMC samples take about
  37 KB; the code about 3-4 KB more; the data must be measured with the CDL
  (the effects' bank $1B resident, the current song's bank(s) uploaded at
  sound_start of a song, while the game is in a load or a transition; the
  upload a few ms by the IPL-style loop). If it does not fit, the pulse
  samples' 6 lengths or the pitch table are the first to shrink.
* Time on the SPC: the driver is about 3500 65816 cycles a run now
  (stubs included); the SPC700 runs at 1.024 MHz, so about 2-3 ms a run,
  10-15% of its frame, next to the APU emulation's work.
* Tests: test_snes_sound.py's standalone comparison feeds recorded
  requests and ticks (tools/snes/apu_log.py records the play_sound ids and
  the driver runs per frame besides the APU writes) and compares the SPC's
  register writes per run with the NES's, then the audio as now; the
  in-game tests (the sound runs per vblank, rt_sound_owed, the intro's
  timing) stay as they are, since the ticks are sent where sound_frame ran.
* Gain (estimated from the measurement above): about 6.5 of the 6.9 points
  on average and 8 of the 8.7 in the frames above 100%; with no other
  change the waves' peak about 110%, 11 frames above 100%.
* The option "the music never freezes" (the SPC ticking on its own timer)
  comes for free afterwards, off by default.

**Status (SP, 2027-01): what the driver touches, the translation, its
standalone test.**
* The driver's RAM is $00D0-$00DF (sound_channel_flags is 6 bytes,
  $DA-$DF), $0100-$01AD and $07C0-$07FB (sound_ptr, the loops, the
  returns). Outside bank 26, every instruction the CDL marks as code with
  an operand there (scratch SP/ramreaders.py), and every access in Mesen
  runs with the read and write watch on those ranges (SP/dynreaders.py,
  stage 8 to the ending, 20000 frames): bank 8's area_clear_step_1 reads
  sound_channel_id+5 and +4 (run in the stage 8 play); bank 5's
  dirtbag_cart_start writes 0 to sound_channel_id+4; bank 31's reset clears
  all of it (the SPC starts cleared too); and **bank 30's clear_game_ram /
  clear_stage_ram zero $0400-$07FF, the driver's $07C0-$07FB included**
  (4 times in the stage 8 play): a request of its own ("clear the stream
  state"). The driver reads one byte of the game's, game_paused ($45: sent
  with each tick), and writes bank_select_copy and the MMC3 (sound_frame's
  map of each channel's bank: the NES-visible side stays with the 65816).
* The data: bank $1A's from note_periods_low ($AEF2-$BFB7, 4.3 KB: the
  tables, the effect and song headers, the envelopes, songs $AF-$B2),
  $1B ($C001-$DFDE: the effects and songs $A9-$AE), $1C ($C001-$DFAE, songs
  $95-$9A), $1D ($C001-$DFBC, $9B-$A1) and $0F's songs ($CFC0-$DFFF,
  $A2-$A8; $C000-$CFC0 is the DMC sample $BB, which the sound program has as
  BRR): 32.9 KB. Each song read alone in the SPC700 model (SP/extents.py,
  4000 runs) reads 0.1-1.8 KB of its bank over 2-9 pages; every song's
  data is read by some song (1D's songs $9D-$9F, $A1 and 0F's $A2-$A5 are
  not in the CDL's traces, but the game names them).
* ARAM: the sound program now takes $0200-$953B (its code to $061B, the
  tables, the pitch table $1000-$27FF, the samples $2800-$953B: the DMC
  sample $BB alone 18.1 KB of BRR, played at each game start: the story's
  first sound). With the driver's code (4.3 KB) and all the data resident it
  is about 71 KB; with the pitch table's length levels by thresholds
  instead of a table (2 KB, the same levels) about 69 KB. **It does not fit
  in 64 KB without a change to the audio or uploads**. The options were (a)
  $BB's BRR at half its rate (12.4 kHz, 9 KB less), (b) song data uploaded
  per song, (c) $BB uploaded when it is asked for. The owner's decision: no
  quality lowered anywhere, a general or a specific solution both fine.
  **Chosen: $BB played from a ring the 65816 keeps filled** (SP2, below,
  "The ring"): everything else resident, $BB at its full rate, its start
  and its sound exactly the default build's.
* **The ring (SP2).** The sound program (tools/snes/apu_build.py
  build_driver, STREAM and LOADER): apu.s, the tick and the ring's code
  $0200-$08B6, then small samples to $0E00; the tables, the pitch table
  $1000-$1FFF; the samples from $2000; the driver's code ($410C-$51EA); bank
  $1D's data at $5200, $0F's to $82FF; **the ring $8300-$AEE0** (1248 of
  $BB's 2017 BRR blocks); bank $1A's data at $AEF2-$BFB7, $1B's at $C000,
  $1C's at $E000-$FFAE. At rest the ring holds $BB's first 1248 blocks, the
  last with the loop flag (the DSP goes on at the ring's start). From $BB's
  key-on, timer 0 (16 ms a count) says how far the DSP has played; port 1
  asks the 65816 for the next blocks ($53; $55 the first of a play) as soon
  as the DSP has played the ring positions they go to (23 blocks a count
  against the DSP's 24.9, 48 behind), and the 65816 sends them in data
  messages (a header: $40 and the block's index; then 12 transfers, 4
  blocks, received straight into the ring). So block 1248 + p goes where
  block p was, after the DSP has played block p and long before it plays
  block 1248 + p (the window is 0.8 s; measured from the title's Start:
  22-1073 blocks of margin, every one of the 769 in it). The ring's loop
  point sets ENDX: not the end (st_endx); at the end, at a stop or when
  another sample takes the voice, the 65816 sends the ring's first blocks
  again ("restore", $54, as fast as it goes: done 24 frames after the end).
  The 65816's side (snes/runtime/apu.asm rt_snd_feed) runs in the game's
  idle loop (bank 31's reset_handler, `jsl rt_snd_feed`), a message at a time
  under SEI when the wire is free and the beam at least 16 lines from the
  vblank and from the next IRQ (an NMI in it is the runtime's, nmi.asm: its
  NES NMI handler waits the few hundred microseconds); its data:
  rt_apu_stream in RUNTIME2 (the sample as the ring has it, 18 KB). Audio
  from power-on through the title's Start (snes9x): the key-on at the
  same frame as the default build's (1309), and per 100 ms window the
  correlation with the default build's full-rate $BB 1.000 over the whole
  sample.
* **The upload (SP2)**: the IPL loads only the loader (62 bytes, into the
  ring), which takes the image but the ring and bank $1C's data ($E000-$FFAE)
  at three bytes a handshake (ports 1-3, port 0 a counter; the 65816 writes
  port 3 and port 0 with one 16-bit store at $2143, whose high byte is $2144,
  port 0's mirror, and reads the next transfer while the loader takes the
  last): 53 KB. The 65816 then sends bank $1C's data ("fill", $56) and the
  ring's first blocks from the idle loop, done by frame 124 (no song of
  bank $1C, songs $95-$9A, plays before the intro's music; $BB not before the
  title). The first picture at frame 70 (the default build: 71; the driver
  build before: 111).
* The tick's message (SP2): rt_snd_tick pushes its own message's chunks as
  the echoes come (the polls of the runtime came too late: a message left
  for the next vblank's polls, which kept the wire busy in the idle loop);
  the idle loop goes on with any message on its way (a run rt_snd_tick
  could not start); rt_apu_poll runs under SEI in the driver build (an IRQ
  whose deferred NMI handler polled inside another poll sent a chunk twice).
* The translation (tools/snes/sound_xlate.py): bank 26's source from
  sound_start to note_periods_low, instruction by instruction, from the
  disassembly's own file (so it follows the disassembly like the patches:
  an instruction it has no translation for stops the build with its line).
  4.3 KB of SPC700 code, one long branch. Kept exactly: A, X, Y, the flags
  and the memory of every instruction; where the SPC700 has no such
  instruction (inc/dec/shifts abs,X; PLA's flags; the inline jump tables
  after a JSR, whose return address is one less on the 6502; jmp (ind)) a
  short sequence with the same effect. The APU stores go to the sound
  program's packet (pkt, its written bits, the running length counters and
  the DMC command by apu_store's rules); the stream reads through an ARAM
  copy of sound_stream whose high byte goes through the mapped bank's
  offset (snd_map, at sound_frame's map of the channel's bank); bank $1A's
  data stays at its NES addresses.
* The standalone test (tools/snes/sound_harness.py, tests/
  test_snes_spc_driver.py): Mesen plays the NES ROM with the write and read
  watch on the APU and the driver's entry points and records, per run of
  sound_frame, the requests since the last run (sound_start ids from
  play_sound, stop_all_sounds, bank 5's store, bank 30's clear, APU stores
  from outside the driver), game_paused and the APU writes of its packet;
  the translated driver runs in a Python SPC700 model (tools/snes/spc_cpu.py)
  with the same requests and ticks. **Every run the same APU writes in the
  same order**: stage 1, 2, 2_wave, 3, 3_2p, 4, 5, 6, 7 (12000 runs each)
  and 8 (20000), from power-on (title, menus, the story, the stages, the
  bosses). (The IRQs come in the runs: a run ends at update_sound's store of
  sound_call_busy or update_sound_lagged's of bank_select_copy.)
* The SPC700's time (the model's cycle count, by the manual's table):
  2300-2700 cycles a run on average, 6700-6900 at the 99th percentile,
  10600-11100 at the most (a song's start: start_song's loops, set_note_length's
  and scale_by_timer's loops, up to 256 adds: the SPC700's MUL would cut
  them), of about 17000 a frame; the packet's apply (apu.s) adds a few
  hundred.
* **The driver build** (`make SPC_DRIVER=1`: an assemble-time option, off
  by default; build/snes/options.txt rebuilds what it changes). The 65816
  sends *items* in the game's order (snes/runtime/apu.asm, SPC_DRIVER): 1
  id (play_sound's sound_start), 2 (stop_all_sounds), 3 id (bank 5's store
  to sound_channel_id+4), 4 (clear_game_ram / clear_stage_ram), 5 reg value
  (init_apu's stores), 6 game_paused (a run: sound_frames, from
  update_sound, update_sound_lagged and the runs owed, exactly where
  sound_frame ran: sound_call_busy, rt_sound_owed and rt_nmi_lost as
  before). They wait in a ring of 32 and go in the packets' queue and wire
  protocol (3 bytes a transfer), at most 8 to a message, a message ending at
  its run; a run that comes in the NMI while the game's thread appends an
  item is appended after it (snd_late). The sound program (apu_build.py
  build_driver: apu.s with the tick, TICK) runs each message's items, then
  the packet's apply on what the driver wrote (one apply a run, as one
  packet a run before), then puts sound_channel_id+4 and +5 on ports 2 and
  3. Bank 8's area_clear_step_1 reads them through hw_snd_sync_ids
  (rt_snd_sync: every item sent and played, then the two bytes into the
  game's RAM). The game's other code is unchanged (the hunks of banks 5, 8,
  30 and 31 are `.ifdef SPC_DRIVER`: banks 5, 8 and 30 call veneers in bank
  31, their sizes kept but for one byte of bank 30, its last free one).
  Not emulated on the 65816: sound_frame's bank_select_copy = $46 and R6
  (the last channel's bank) after a run, which the game overwrites at its
  next map (its data is never read through that map); the parity test
  excludes the driver's RAM already (tools/snes/parity.py SOUND and the
  stack page).
* Results of the driver build: the runs per vblank
  (tools/snes/sound_ticks.py `--driver`: the NES's runs and play_sound's
  starts against the items the 65816 sends) the same as the NES's at every
  one of the 236 sound starts of the intro and the story (the default
  build: within 2); the audio against Mesen from power-on (scratch
  SP/avsync.py, 1800 frames): per 2 s window the envelope correlation 0.30,
  0.60, 0.61, 0.66, 0.72, 0.80, 0.87, 0.98 against the default build's 0.37,
  0.63, 0.73, 0.55, 0.58, 0.67, 0.87, 0.98, the audio 10 ms earlier against
  the picture than the default's (the apply comes when the SPC700 has run the
  driver, not at the packet's end); the IPL upload of 64 KB instead of 37 KB
  makes the boot 40 frames later (the picture's offset from Mesen 102 frames
  instead of 62). Bench (lag-free, against AG's round): intro 53.4 to 53.6,
  attract 57.1 to 57.0, stage 2 66.6 to 61.8, stage 2 2P 72.8 to 67.2,
  stage 3 62.0 to 57.0, stage2_wave 73.6 to 70.5 (its lag 1.1% to 0.1%).
  The waves gain 3 points, not the 6.5 the share measured (AF/sndshare.py's
  share counted rt_apu_frame, the stores and the chunks' polls, of which
  the messages' polls remain; not analysed further yet).
* **The parity test on the driver build** (`SNES_PARITY=1`, bench.verify_roms
  now builds the VERIFY program with SPC_DRIVER when the last `make snes`
  had it; the driver's RAM was already excluded): the game reads the
  registers sound_frame leaves after update_sound. X first: 6 from the
  channel loop, or kept where a pause starts (silence_apu); rt_snd_tick now
  returns that (with sound_paused_last followed on the 65816), which took
  out zp_F1 (stop_all_sounds keeps the caller's X there: 329 frames from
  power-on) and the stage events' zero-page and object differences. The rest
  (SP2) was not Y: **the driver build's parity is clean** (5 of 5; stage 2,
  stage 2 2P, stage 1, stage 3, 4150-4220 logic frames each). Three causes:
  * $0008 from logic frame 259 (NES $6F, SNES $70): load_area_map's pointer
    to its area's map, one byte later in the SNES program: clear_stage_ram's
    hunk (`jsr hw_snd_clear7` for `lda #$00`) made bank 30 one byte longer
    from there on, and its data moved with it. Now the hunk keeps the size:
    clear_game_ram's last loop and its `rts` go to hw_snd_clear7 in bank 31
    (`jmp`, padded to the NES size), which clears, sends the request and
    returns as the loop did (A 0, X 0, Z set, C from the loop's cpx); bank 30
    is now laid out exactly as in the default build.
  * $0008-$000A at the stages' events (1680 ...): dispatch_jump_table's
    return address and target, code addresses of bank 31, whose layout the
    driver build changes: the parity test's code map was the default build's.
    tools/snes/bench.py build_options() now gives the options of the last
    `make snes` to the test's and parity.py's code maps as to the VERIFY
    ROM, so they are classified as code addresses like the default build's.
  * $00E9 (one frame of stage 1): bank_select_copy, which sound_frame sets to
    $46 (and the bank select with it) when its channel loop finds a channel
    playing, where the driver build left update_sound's $47. The sound
    program sends, after each run, whether it stored it (port 1 bit 3),
    whether the next run will find a channel playing if its message starts
    or stops nothing (bit 5: an id not 0 after the fade's next step) and
    whether the fade is at its last two steps (bit 6). update_sound
    (sound_frames_sel, bank 31) then calls rt_snd_sel: from the run's items
    (snd_hints: a song or effect start, one plays; a stop, none; a DMC
    sample, no change; id 0, a fade, bank 5's store: not known) and port 1
    before the run it sets bank_select_copy and rt_bank_select to $46 where
    the NES does (stage 2: 3242 of 3247 calls). Where that does not tell
    (runs owed, a hint not known, the fade's last steps) it leaves a mark in
    both, $4F (the bank select $47 to the MMC3 and the runtime: bits 3-5 are
    not used), which the answer replaces at the next run (snd_tick_pre) or
    before the logic frame ends (rt_snd_sel_end, from nmi_handler), where
    nothing wrote them since: every write of bank_select_copy in the game
    goes with a bank select write, and its readers (the IRQ handlers' exits,
    update_sound_lagged, nmi_lagged) only copy it to the bank select, the
    mark with it. (Waiting for the answer at update_sound instead made the 2P
    stages lag on: a lagging frame's update_sound carries a run owed, whose
    wait for the sound program's two runs made the next frame lag too: stage
    3 2P drifted +38.) Not emulated: R6 mapped to the last channel's bank
    (never read through, as before).
  The registers sound_frame leaves: X as before (rt_snd_tick); A is
  overwritten by run_game_frame's first load; C is update_sound's in the
  default build too (rt_sound_take's clc, not sound_frame's cpx); Y (the
  last channel's update's on the NES, update_sound's $47 here) is not known
  to be read: not proven by reading every path, but no difference in the
  16,700 logic frames of the parity plays.
* **The apply's latency (SP2).** The sound program ran the driver as the
  tick came and applied the packet when done: the audio 10 ms earlier
  against the picture than the default build's (avsync), and with the
  driver's time in it (2-11 ms). Now a message with a run is applied at a
  fixed time after it came, 13 ms (timer 1, TICK_PER = 104 counts of
  8 kHz; a song's start, the longest run, is done by then), or at once
  when the next message comes first (runs owed); port 1 says ready before
  the wait (tick_post: the echo, the flags, the request), and the ring's
  data messages are taken during it without the apply (tick_wait). Audio
  against Mesen from power-on (SP/avsync.py, 2 s windows from NES frame
  300): the SNES's audio behind its picture, relative to the NES, +1, -1,
  -11, +1, -4, -5, -3, 0 ms (the default build 0, -2, -12, 0, -1, -2, -2,
  0; before, -9 to -13 in most windows), envelope correlation 0.97, 0.45,
  0.62, 0.59, 0.65, 0.74, 0.85, 0.89 (the default 0.97, 0.37, 0.63, 0.73,
  0.55, 0.58, 0.67, 0.87). Title to stage 1 (power-on, sync.start_game):
  $BB's audio the default build's (correlation 1.000 per 100 ms window).
* **Gates on the driver build (SP2)**: `make snes SPC_DRIVER=1`; tests 60
  passed, 4 skipped (the drift test included); SNES_PARITY=1 5 passed;
  introcmp 1210/1210 (P/introcmp_split.py, at offset 2 as the default);
  stagecmp stage 3 1832, stage 2 1949, stage 3 2P 1827 (the default's);
  first picture at frame 70 (default 71). tools/snes/runtime_test.py no longer
  writes build/snes/apu.bin and layout.* (its test ROM's are in
  build/snes/rt_test): a test run left the default build's sound program
  there, and the driver build's VERIFY ROMs built after it (the story and
  drift tests) hung at the upload.
* **Bench (SP2, the driver build, lag-free)**: intro 53.2, attract 59.5,
  stage 2 62.6, stage 2 2P 68.4, stage 3 59.4, stage2_wave 71.7 (the
  default build, 9.2: 53.4, 57.1, 66.6, 72.8, 62.0, 73.6). tools/snes/
  bench.py and lagfree_profile.py count rt_snd_feed as the idle loop it runs
  in (it works only in the time the game leaves; counted as work it made the
  driver build look 20-30 points slower), and profile.py's labels follow the
  last build's options (the driver build's runtime and bank 31 differ).
* **The waves' remaining cost (SP2, not fixed).** The sound's work left on
  the 65816 in stage 2's waves (profile.py --play stage2 1850 2300, the
  driver build's labels): snd_send 0.7% of a frame (a message built item by
  item, about 100 instructions a run), rt_apu_poll 0.7% (most of it
  rt_snd_tick pushing its message: it waits for two echoes, about 0.1 ms),
  rt_snd_tick 0.4%, rt_snd_sel with snd_tick_pre, snd_hints and
  rt_snd_sel_end 0.5% (bank_select_copy's emulation), snd_put 0.2%, the
  rest 0.3%: about 2.8% against the default build's 6.9% (AF/sndshare.py).
  The bench gains 1.9 points there, not 4: not analysed further. The cheap
  candidates: a run's message written straight to the wire when nothing is
  queued (no fifo slot, no item loop), and rt_snd_tick not waiting for the
  echoes (the wire freed by the idle loop's polls instead).
* Done by SP2: the ARAM ($BB at its full rate through the ring), the boot
  (the loader and the fill), the parity, the apply's latency, the gates on
  the driver build; **the driver build is the default** (`SPC_DRIVER=0`: the
  old path).

## 7. The IRQ replay, handler by handler

The replay stays as the fallback. Each handler with a native equivalent is
dispatched to it instead: the native code does the handler's RAM side
effects exactly (stage 2's accumulators, `irq_count`, the chaining by
`install_irq_handler`), at the point where the replay runs today, and
fills the HDMA tables directly:

| Handler | Native equivalent |
|---|---|
| `irq_status_bar` | nothing per frame: BG2 + constant `TM`/`BG34NBA`/`OBSEL` tables (3) |
| `irq_scroll_bands` | 14 `BG1HOFS` entries from `ram_039E`/`ram_03AC` (the nametable bit as bit 8) |
| `irq_animated_tiles` | one `BG12NBA` entry at line 158, the 2 KB DMA when R1 steps |
| `irq_parallax_bands` | 4-7 `BG1HOFS`/`BG1VOFS` entries and an `OBSEL` entry |
| `irq_nametable_bands` | 3 `BG1VOFS`/`BG1HOFS` entries and an `OBSEL` entry |
| `irq_line_wave` | 90 `BG1HOFS` entries (16 values repeated) |
| `irq_story_chr`, `irq_font_below` | `BG12NBA`/`OBSEL` entries |
| the rest (1.2) | the replay, until each is seen in a run |

## 8. Budget and order

From the stage 2 2P profile (lag-free, % of an SNES frame per game frame):

| Piece | Today | After |
|---|---:|---:|
| game code (unchanged) | 55 | 55 |
| OAM conversion | 14 | 0 |
| `draw_metasprite` and its callers | 16 | ~12 (16-bit adds, no per-piece branches on flips) |
| IRQ replay, templates, handler stubs, mid-frame CHR writes | ~40 | ~3 (14 HOFS entries; the status bar constant) |
| bank switching | 10 | ~3 |
| PPU register writes (queue, scroll), NMI, sound | ~18 | ~12 |
| **total** | **~130** | **~85** |

Order (each step measured with bench.py lag-free and checked with the
300-frame RAM test, a long stage-2 RAM comparison against the NES and
pixel comparisons, then committed):

1. native sprites (sections 4 and 2's OBJ image);
2. the status bar layer (3);
3. the water: native `irq_scroll_bands` into HDMA (7);
4. the other handlers of 1.1 (7);
5. flat far calls (5).

Risks: the stage-2 water's RAM accumulators are updated by the first IRQ
on the NES, while the logic runs; the replay already moves that to the NMI
and the RAM tests pass, and the native code keeps the replay's timing. The
handlers of 1.2 have not been seen; they keep the replay until a run shows
them.

## 9. Progress (phase B)

Lag-free work per game frame (tools/snes/bench.py, % of an SNES frame):

| Step | Commit | intro | attract | stage 2 | stage 2 2P |
|---|---|---:|---:|---:|---:|
| before phase B | c557a9b | 125 | 100 | 126 | 128 |
| native sprites | 20a9b88 | 128 | 100 | 123 | 136 (*) |
| status bar without records | 433f521 | 128 | 96 | 113 | 122 |
| template patches, sprite images, bands | 707b889 | 127 | 93 | 108 | 118 |
| CHR registers, remaps, rows | 9af701b | 125 | 92 | 104 | 116 |
| joypads | 1093256 | 124 | 91 | 105 | 116 |
| native `draw_vram_screen` | 887e4b6 | 86 | 86 | 103 | 115 |
| sprite loop's direct page aligned; lag-frame OAM | (this) | 85 | 86 | 101 | 107 |
| objects and CHR of one frame; `hw_map_pair` without the second write (**) | 811221f | 85 | 85 | 98 | 110 |
| status bar on BG2, no known picture (**) | 8415991 | 88 | 88 | 103 | 113 |
| the same on the new figure (***) | 8415991 | 88.1 | 88.7 | 106.8 | 115.3 |
| sound driver runs per vblank, a packet per run (***) | 75e77db | 89.3 | 90.0 | 108.3 | 116.4 |
| sprite loop on pre-converted shadows, word stores (9.2) | e899dc6 | 89.3 | 87.7 | 103.7 | 109.7 |
| leaner `rt_bands`; the template's scroll entries as code (9.2) | 83d9cbe | 89.1 | 87.7 | 100.5 | 106.5 |
| bank 12's sprite loop, the hiding loops, screen loads (9.2) | 0645c70 | 83.0 | 83.3 | 97.9 | 105.5 |
| native `flush_ppu_queue` (9.2) | 473558e | 80.8 | 83.2 | 97.4 | 106.0 |
| the start's vertical scroll patched; IRQ CHR writes in one call; the row scan and `row_palettes` (9.2) | (a-c) | 72.6 | 78.4 | 93.7 | 102.3 |
| direct site table, `rt_story_chr`, `colours`, the late flush (9.2) | 76e707b | 70.2 | 77.4 | 93.7 | 102.6 |
| an NMI in the template code; OBJ blocks first; loads in the NES's time; palette strings, DMA runs (9.2) | 34a7a0e | 68.4 | 77.4 | 93.8 | 102.4 |
| the queue's rows and attribute bytes (9.2) | db81c5d | 66.8 | 77.1 | 93.8 | 102.5 |
| PPUSCROLL and PPUADDR leaner; the lost vblanks counted by rt_nmi (9.2) | 58dbbff | 64.9 | 75.4 | 92.1 | 100.6 |
| the sprite pair mapped once per draw_objects; leaner remaps, APU stores, sound bank maps, sprite loop (9.2) | 4d5e15f | 64.0 | 74.2 | 89.4 | 96.4 |
| map_bank_pair and pop_bank_pair jump to hw_map_pair (9.2) | 4f35b29 | 63.9 | 73.2 | 88.5 | 95.5 |
| APU packets of the written registers; rt_bands' headers kept; split_rec, the IRQ registers and the X/Y PPU entries leaner (9.2) | ade621f | 59.9 | 68.0 | 81.7 | 88.9 |
| rt_frame_end's window, rows' palettes kept (9.2) | c2e80ef | 60.0 | 68.0 | 82.1 | 89.4 |
| the frame end's partial updates: OBJ images, colours, palette columns, idle palettes, the late flush's estimate (9.2) | c57a36c | 59.7 | 67.9 | 81.0 | 88.3 |
| the window runs a waiting NMI's handler during a full build; the IRQ handlers' sites, clocks, MMC3 IRQ stubs, delay_y (9.2) | b05686e | 59.3 | 67.6 | 79.9 | 87.2 |
| the IRQ handlers' PPUSCROLL/PPUADDR writes fused with their sites; the other buffer's template; the IRQ chain, the NMI's IRQ registers (9.2) | (this) | 57.0 | 64.7 | 76.7 | 83.9 |

(***) From here the lag-free figure is the one below ("The lag-free
figure"); 8415991 on it: intro 88.1, attract 88.7, stage 2 106.8, stage 2
2P 115.3.

**The lag-free figure** (tools/snes/bench.py). It counts each instruction's
runs per logic frame on an overclocked run that does not lag and charges
each the cycles it takes on the normal run. Two parts of it moved with the
normal run's lag, and are changed:

* the counts were capped at the normal run's, to take out the wait loops
  the faster CPU spins in. But a lagging normal run drops frames' pictures,
  so it runs the per-frame work (rt_frame_end, tpl_apply, row_bit, the
  vblank's transfers) less often per logic frame than a lag-free one: the
  cap undercounted that work, more the more the run lagged. Now only an
  instruction that runs more than twice as often as on the normal run is
  capped (a wait loop: hundreds of times as often).
* the DMA starts (the two `STA MDMAEN` of rt_vblank's queue) were charged
  the normal run's average, which grows with the transfers a lagging frame
  piles up. Now they are charged what the overclocked run's own transfers
  take: snes9x's "max" overclock costs 3 master cycles for every CPU cycle
  and every DMA byte, so its cycles times 8/3 are the real DMA's 8 a byte.

Checked by adding a known cost: a loop of 1000 and 3000 iterations in
rt_frame_end (once per logic frame; 9.1 points per 1000 on stage 2 2P), the
normal run's lag going from 41.6% to 42.6% and 46.3% (stage 2 2P) and from
5% to 37% (attract). The figure rose by the loop's cost within 0.1 and
0.0 points on stage 2 2P (the old one: +1.2 and -1.0), 0.4 on stage 2 and
0.7 on the attract (old: 0.9 and 0.3). Two builds with the code moved by a
few bytes (no other change) read within 0.3. The old figure read low by
about 2 (stage 2 2P) to 4 (stage 2, lag 28%) points; `--cap-all` still
gives it.

(**) Stage 2 2P's lag-free figure moves with the lag of the normal run
(its DMA instructions are charged the normal run's average cycles, which
grow with the transfers a lagging frame piles up): 107 at f791e9a had a
normal run lagging 27% of its frames; the same build with only the
`hw_map_pair` change below (two instructions fewer) lags 39% and reads
113. `lagfree_profile --procs` shows the difference in rt_vblank,
rt_frame_end, tpl_apply and row_bit, the per-frame work.

(*) The sprite drawing and conversion went from 27% to 20% of a frame,
but that run lagged more (49% of its frames against 31%), and the IRQ
replay, which runs in every SNES frame, cost more with it. The lag-free
figure moves with the lag of the normal run by a few points.

What was done differently from sections 4 and 7:

* **Sprites**: the game's drawing routines write the SNES objects directly
  (oam.asm: a fast loop per facing and player-2 variant, the general one
  for clipped or 8x8 drawing), without build-time metasprite records: the
  attribute conversion is one table lookup per piece and the records would
  only save that. The flicker order is kept for now: the pictures stay
  comparable frame by frame with the previous builds and with Mesen; the
  stable order is a separate change.
* **Status bar**: not a layer of its own yet. Its splits are the same in
  every frame, so a frame whose records so far match the template of the
  buffer it goes into skips the status bar's records and the template
  comparison (the known picture, split.inc: rt_np_hud, np_build; since
  replaced by the status bar on BG2, 9.1). The water's bands still go through rt_bands' records and the template patch,
  now compiled per buffer.

Where stage 2 2P's 116% goes now (lag-free profile): game code 37%;
sprite drawing 21%; bank-pair remaps 9.5%; the water and the template
patch 10%; the IRQ glue (timer IRQs, the chain, the sites, the MMC3 IRQ
registers) about 6%; the NMI's PPU writes (scroll, the PPU queue) about
6%; the vblank 3.4%; sound 4%.

What is left to reach 100%, with estimates: the water's HOFS written
straight into the HDMA buffer by a native band routine, no records and no
patch (about 6); the sprite loop with the objects on the direct page and
the attribute lookup indexed by X (about 2.5) and a cheaper call setup
(about 1); the remap without the second shadow write and the boot check
(about 1.5); the first split's PPU writes and set_scroll as runtime calls
without stubs (about 1.5); the NMI's PPU queue flush (about 2). Together
about 15 points: just under 100%, with no margin. Flat far calls
(section 5) do not save more than the remap itself costs, because an NMI
in the called code must still return into the right view.

### 9.1 Loads, parity (phase C)

* **Screen loads.** `draw_vram_screen`'s RLE is decoded by the runtime
  (`rt_vram_screen`, ppu.asm): the tiles go into the tilemap shadow in
  tight loops (a run about 15 cycles a byte, a literal about 25), the
  attribute bytes straight into `RT_ATTR`, the nametables' rows marked
  dirty once; the PPU writes for the address, palette and anything outside
  the nametables go the old way. The overclocked SNES now draws the intro's
  two-screen frames in about one frame, as the lag-free NES (the normal NES
  lags there too); the intro's lag-free work went from 124% to 86%.
* **VERIFY pads.** Both VERIFY builds take the pads from a mailbox the
  harness writes per logic frame (docs/snes-port.md 5.2).
* **A real difference found by the parity test**: `init_enemy_type` adds
  the bytes of `nmi_handler` (code read as data) to `random_hi`; the SNES
  build's `nmi_handler` calls the runtime where the NES's reads PPUSTATUS,
  so enemies entered from the other side. The SNES build reads a copy of
  the NES's 8 bytes (`nmi_handler_nes_bytes`, bank 31). The CDL shows no
  other code read as data in the bytes the SNES build changes.
* **The long parity test** (tools/snes/parity.py; opt-in
  `SNES_PARITY=1 pytest tests/test_snes_parity.py`): lag-free NES against
  lag-free SNES, 2400 logic frames of play of stage 2 (1 and 2 players),
  stage 1 and stage 3. It looks for a constant offset per segment (cut at
  the transitions) and for drift (the best offset of 200-frame windows),
  and classifies the residual differences. At 887e4b6 + the fix above:
  no offset anywhere, no drift, no unexplained difference; the classified
  ones are code addresses left in scratch (`dispatch_jump_table`'s
  pointers, the same label in both builds), stage 2's water band 4 for 3
  frames (a logic write to it and the first split's move in the other
  order) and stage 3's sprite wave (`irq_parallax_bands`' first split sets
  `sprite_wave_y` before `draw_objects` on the SNES, after it on the
  lag-free NES).
* **Sound dropouts at the intro's loads** (reported on 780a476): the
  sound driver runs in the NES NMI, which is off while a screen loads, so
  the music holds its last packet (the SPC700 program sustains it, checked
  by stalling the packets for 30 frames mid-song); the loads took 12-18
  frames on the SNES and the hold fell on quiet notes. With the native
  decoder they take 3-4 frames (the NES: 1-2).
* **Sound driver runs** (reported on 917a371: the intro's notes held or
  cut short, extra silences, the last three hits at 16.3-16.9 s off time).
  The music holds for each vblank without a run of the driver
  (sound_frame), so the port must run it in the same vblanks as the NES:
  every one except those with the game's NMIs off. tools/snes/sound_ticks.py
  counts the runs per vblank on both machines from power-on, lined up by the
  sound starts. At 8415991 the SNES had missed 51 vblanks more than the NES
  by the end of the intro (17 in its first scene, then 3-4 per screen
  load), and between the last hits 19, 19 and 25 frames against the NES's
  16, 16 and 24. Four SNES-only causes, each fixed:
  * an NMI that comes while one already waits for the runtime (a long
    rt_frame_end after a screen load) stands for a vblank whose NES NMI
    handler never runs;
  * an NMI in update_sound's sound_frame (the NES NMI handler starts late in
    the SNES frame, after the runtime's frame end and a slow PPU queue
    flush): nmi_lagged's update_sound_lagged sees `sound_call_busy` and
    skips;
  * a vblank in the NES NMI handler's own start, with its NMIs off from its
    first PPUCTRL write to set_scroll's (`rt_nmi_prologue`): the NES is
    never that slow there;
  * a deferred NMI ran the NES NMI handler if the game's NMIs were on when
    it ran, not at its vblank (now `nmi_pend_state`: an NMI held back past
    its vblank is lost, as on the NES).

  Each of the first three owes a run (`rt_sound_owed`, nmi.asm), done right
  after the next run (`sound_frames`, bank 31), as a lagging NES frame would
  have done it in its vblank. And the packets: rt_apu_frame was called once
  per NES NMI handler, at its end, so the run of a lagging frame's
  nmi_lagged and the frame's own went out as one packet (two frames of
  writes merged, a key-on or a volume step lost) and the next packet was
  empty. Now each run of the driver ends its packet (`sound_frames`), the
  packets wait in a queue of 4 (apu.asm) and go out one at a time as the
  sound program takes them; the NMI (rt_apu_pump) and the runtime's entry
  points (APU_POLL) move them on.

  Result (tests/test_snes_sound.py, the intro and the game-start story):
  through the intro the vblanks without a run differ from the NES's by at
  most 2 at any sound start (the NES misses one at each of its two-screen
  loads, the SNES at some of them none, at others two), the hits 16, 16, 24
  frames apart as on the NES; in the story at most one vblank more per
  sound start. The audio from power-on, against Mesen's, keeps one lag
  (80-83 frames, the SNES's later boot) through 16.6 s; at 8415991 it
  drifted from 1.38 to 1.58 s and back.

  Left: (1) the two-screen loads with the NMIs off take 2-3 SNES frames
  against the NES's 1-2 (`rt_vram_screen`'s decode, 0.7-1.2 frames per
  screen against 127-177 NES lines; the tilemap rows then take more), one
  more missed vblank per load in the story; matching the NES exactly would
  need the NES's time for each load (its cycles per RLE command) or loads
  well under a frame. (2) The plain build lags in the intro (its first
  scene, frames 490-860 from power-on: one logic frame in two; the NES none),
  so the SNES reaches the title menu ~370 frames later; the music is not
  affected (it runs per vblank), the picture's timing is. The cause is the
  frame's phase: the NES NMI handler starts 5-60 lines after the vblank,
  behind the runtime's frame end, and its update_sound 90 lines later
  (flush_ppu_queue and set_scroll through the runtime), so an 85-90% frame
  overruns. (3) The packets reach the sound program 100-150 lines after
  the vblank, ±25 lines (the NES: 16 lines, ±3); an owed run's packet
  follows its predecessor within the frame.
* **The island scene's line** (reported on 780a476): `sub_1FF4C6` (the
  island lifted out of the sea) was missing from snes/irq_sites.inc, whose
  plays never reached the game-start story; its R0 write then took effect a
  line early (SNES line 57 in the sky colour above the TV). tools/snes/
  irq_sites.py now plays the story too ("story"); tests/test_snes_story.py
  compares the whole story with the NES picture by picture.
* **Sprite jitter and broken poses in lag frames** (reported on 780a476:
  Leo's and the enemies' jumps going a frame ahead and back while the game
  lags; Leo's jump pose drawn with the standing pose's tiles for a frame): a
  frame end left for the next NMI (`end_pending`: the frame's IRQs not yet
  run) prepared the vblank's queue right before the next NES NMI handler,
  whose `$4014` then handed that queue's object buffer to the drawing; the
  next vblank sent the new frame's objects (half or fully drawn) with the
  CHR banks of the queue's frame, then the older objects again. Now the
  drawing goes to a third buffer (RT_OAM3) while the queue holds the one it
  would take (`rt_oam_queued`), so each vblank sends one frame's objects
  and CHR banks together, as the NES shows its last `$4014`'s page with
  that frame's banks. tests/test_snes_oam.py checks every frame of a
  lagging stage-1 play (fails on 780a476).

  Two more ways a frame showed the objects of one NES frame with the
  sprite banks of another, found by tests/test_snes_oam_chr.py (per
  emulated frame, the OAM shown and the banks in the OBJ image of the
  picture's top must be one NMI's pair: its `$4014` page and the R2-R5 its
  `set_chr_banks` wrote, `chr_banks_1000_lag`; only the blocks the visible
  objects draw from count; stage 1 1P and stage 2 2P, lagging):
  * the queue had no room for two OBJ blocks with the objects (2 x 2048 +
    544 bytes against a budget of 4608): both players' poses, or an enemy
    set, changing in one NMI drew one of them a frame late. The OAM's high
    table never changes after the first transfer: the vblank sends the
    512 bytes of the low table only, and the two blocks fit.
  * a frame whose status-bar template no longer matched the buffer it went
    into (np_build: an SNES vblank between the status bar's IRQ and the
    frame end swaps the buffers) showed the last picture again, its HDMA
    tables and CHR images, but its objects and palette went out new.
    rt_frame_end now reserves their budget, builds the picture, and queues
    them after it, or not at all when it keeps the last picture (the known
    picture is gone since, with the status bar on BG2, below).

  The VERIFY build with the third buffer hung in the story (L's report:
  bench stalled at logic frame ~1340). The cause was older and only
  uncovered by the new timing: an NMI between `hw_map_pair`'s write of
  `rt_prg` and its view switch, whose `update_sound_lagged` maps the same
  bank ($3A, the sound driver), found `rt_prg` already holding it and took
  the "same bank again" exit of `rt_mmc3_data`, so `sound_frame` ran in the
  old view (bank 14's code at `$A1A1`, an endless loop). `hw_map_pair` now
  sets bit 7 of `rt_bank_select` for its whole remap and `rt_nmi` leaves
  the NES NMI handler for after it (as for an NMI in the runtime); its
  second write of `rt_prg` went with it (no NMI handler runs in between
  any more). The "same bank" exit stays as it was: it is hot.
* **The status bar on BG2** (reported on 917a371: during stage 1's
  downward scroll the status bar drawn 40-55 lines too high, or missing
  with the nametables' attribute rows as garbage in its place). The
  status bar was BG1 from the split's line, scrolled by the split's
  `PPUADDR` record (`hud_vram_addr`: one of three places in the
  nametables that move with the vertical scroll) and kept in the
  pictures as records or as the known picture (`rt_np_hud`, `np_build`).
  Now it is BG2 (mode 0), a second view of the same tilemaps (BG2SC
  32x64: the NES's horizontal mirroring in the status bar), its scroll a
  register from `hud_vram_addr` (`rt_hud`, ppu.asm); TM shows BG2 instead
  of BG1 from the split's line; BG12NBA gives both layers the line's
  image, so the status bar's CHR images are the ones of its bands; BG2's
  palettes are BG1's (CGRAM 32-47). `status_bar_batch` (bank 31) leaves
  one record per split (kind 7) and none of the splits' PPU writes; the
  known-picture code is gone. A split line out of 186-196 (an IRQ model
  off in a lagging frame) takes the last good one, and a frame whose
  records were dropped while the splits are on keeps the last picture
  (its objects and palette wait with it). Without the known picture,
  `tpl_check` compares a hash of the records' shape kept as they are
  written (ppu.asm `hash_word`; rt_bands and rt_wave add their count and
  first line once) instead of every record. tests/test_snes_hud.py
  compares the status bar with the NES through stage 1's vertical part,
  lag-free and lagging (snes9x and bsnes did not show the reported
  pictures, Mesen did: the two fallbacks are the guesses at its cause).
* **Black frames at the status bar's redraw** (reported on b0c1169: 5
  black frames on stage 1's dock, holes in the floor and enemies jumping
  out). When the vertical scroll takes the camera into another HUD zone,
  `irq_status_bar`'s last split redraws the status bar in its new place a
  row a frame (`hud_draw_step`, 5 frames), with rendering off from below
  the picture to the NMI, which turns it back on: the NES shows every
  picture. `rt_frame_end` decided the frame's forced blank from the mask
  at the frame's end, after that IRQ. Now, in a frame with splits, from
  the frame-start mask ORed with the splits' PPUMASK writes
  (`rt_split_masks`); the lines with rendering off are the HDMA tables'
  (TM). tests/test_snes_hud.py starts a redraw at stage 1's start.

* **The sound driver on the SPC700** (SP, 2027-01; section 6, "Status
  (SP)"): bank 26's code translated to SPC700 code (tools/snes/
  sound_xlate.py), the same APU writes as the NES's in every run of stages
  1-8 in the standalone test (tools/snes/sound_harness.py); in the game
  behind `make SPC_DRIVER=1`, where the runs per vblank match the NES's at
  every sound start of the intro and the story (sound_ticks.py `--driver`).
  Not the default: the ARAM does not hold the driver's data and the sound
  program's samples as they are (the driver build halves the rate of the
  DMC sample $BB for now), and the gates have not all been run on it.

### 9.2 The frame budget (phase D)

* **The sprite loop on shadows** (`rt_draw_pieces`, oam.asm;
  tools/snes/sprites.py). The four loops per variant (mirrored or not,
  player 2 or not) are one loop that reads the pieces from a *shadow* of
  their view: the same CPU addresses in another SNES bank (banks $91-$96,
  the upper halves of 64 KB banks 17-22), one per variant, each piece
  already converted at build time: the tile's bit 0 clear, the SNES
  attributes (oam_attr_tab, with player 2's palette for p and ph), the X
  offset as the NES adds it (mirrored: $F8 - X; player 2: plus the
  attribute's bit 1, the carry the NES's LSRs leave). The attribute table
  is affine (T(a ^ b) = T(a) ^ T(b) ^ $20), so zp_08's flips go in with
  one EOR of T(zp_08) ^ $20 per call. The loop switches only the data
  bank, reads the pieces absolute (`lda a:n,y`, Y = zp_10), the game's
  zero page with D = 0, and writes each object pair as four words (X|Y,
  tile|attributes, and the bottom's: Y + 8, tile + 1). The metasprites are
  the `metasprite_*` labels of the program's debug file (make snes builds
  it with `-g`; 886 of them, no byte read in two roles, every pointer of
  the four sets' tables that points into the pair is one of them); a view
  or variant without a shadow (draw_player2 in sets 2-3 never happens),
  8x8 sprites and clipping take the general loop. Per drawn piece about
  790 master cycles, from about 1190. The objects shown are the same as
  before in every frame of 1500 logic frames of stage 1, 1 (2P), 2 (2P),
  3, 5 and the attract (overclocked VERIFY runs, old against new).
* **The water's bands** (`rt_bands`, ppu.asm): the per-band loop
  keeps the records (a full build needs them) but takes the latches from a
  copy of `scroll_band_lines` (copied when the table's address changes)
  and builds both values from one load (the all-new value x | nametable,
  the first one that & $0107 | the old coarse X): 5.6% to 4.1% of a frame.
  **The template's scroll entries** (tpl_compile, tpl_apply, split.inc):
  the kind 1 entries of a buffer's patch list are compiled into code in
  bank $7E (TPL_CODE_A/B: `lda value; and #$03FF; sta HOFS` per entry,
  then RTL) that tpl_apply calls: 3.1% to 0.5%. The pictures are the same
  as before in every frame (overclocked VERIFY runs of stage 1, 2 (2P), 3
  and the attract, old against new).
  Not done: the bands as HDMA values with no records at all (the records'
  long stores are most of what is left: about 900 master cycles a band);
  that needs the full build to take the bands from another place.
  `tpl_apply_obj`'s copy of 32 bytes unrolled (or by MVN) makes
  tests/test_snes_oam_chr.py fail in stage 2 2P (frames whose first OBSEL
  entry has the status bar's banks: the NES NMI handler's `set_chr_banks`
  lands below the picture's first line, the frame phase of item (2) above;
  the objects shown are right in those frames), so it stays a loop until
  the phase is fixed.
* **Bank 12's sprites and the hiding loops** (oam.asm): `rt_draw_oam_pieces`
  (draw_metasprite_oam: the intro, the story, the title) has a fast loop
  for 8x16 sprites that stay below the page's end (word stores, as the
  shadow loop, but from the game's data: the attributes by the table);
  `rt_hide_rest` and `rt_hide_to_end` no longer call nat_x per sprite: one
  `hide_n` that jumps into 64 unrolled pairs of stores (or loops when the
  run wraps at the buffer's end). The hidden objects' tile byte is now
  $F0 too (not shown). The intro's first scene (logic frames 520-700)
  went from 99.1% to 92.8% lag-free.
* **Screen loads** (`rt_vram_screen`, ppu.asm): the RLE commands that
  stay in one nametable's tiles with increment 1 go straight to unrolled
  loops (`emit_fast`: the tilemap offset and the tiles left kept from one
  command to the next; runs and literals 32 stores at a time, entered
  Duff-style for the rest), and attribute bytes straight to RT_ATTR; the
  rest goes through `emit` as before. The intro's two-screen loads take
  about one SNES frame with the NMIs off (from about 1.45). Through the
  intro the SNES now misses 1-2 vblanks *fewer* than the NES at some loads
  (tests/test_snes_sound.py: within its 2), the story's steps 0 or 1.
  Without the attribute path the sound test failed (3 more); the faster
  sprite code alone made it fail too: these timing tests move with any
  change of speed, so a speed-up is checked against them each time.
* **flush_ppu_queue** (bank 30) calls `rt_flush_queue` (ppu.asm): per
  entry the same PPUCTRL and PPUADDR writes through the runtime's entry
  points, then the data bytes of an entry that stays in one nametable's
  tiles (along a row with increment 1, or down a column with 32) straight
  into the tilemap shadow, their rows marked dirty once; any other byte
  through rt_ppu_write_2007. The intro's first scene: 92.8% to 89.3%.
* **Where it stands** (473558e, stage 2 2P lag-free 106.0%): game code
  37%; the shadow sprite loop 11.3% (`loop_s` 9.0, `loop_sz` 2.3: about
  790 master cycles a piece, the four word stores and three ROM loads are
  most of it) and its call setup 2.7%; `hw_map_pair` 7.0% (about 22 calls
  a logic frame, nearly all of them real pair switches: draw_metasprite's
  push, map and pop per object, so a "same pair" fast exit saves nothing;
  what would is mapping the sprite pair once per draw_objects pass, with
  the bank stack left as the NES leaves it); `rt_bands` 4.1%;
  `rt_ppu_write_2006` 3.8% and `_2005` 1.4% (set_scroll, the queue's
  addresses, the split writes); the APU path about 5% (`rt_apu_poll` 2.7,
  `apu_store` 1.5, `rt_apu_frame` 0.8: a packet is 9 handshakes of 3
  bytes); `rt_vblank` 3.5%; `split_rec` 2.6%; `rt_frame_end` 2.5%;
  `row_bit` 1.9%; `mmc3_data` 1.8%; `tpl_apply_obj` 1.6%.
* **The intro's first scene still lags** (the rain, frames 490-860 from
  power-on: 211 logic frames of 370 in the plain build, 202 before this
  phase; the title menu at frame 1556, the NES's 1246 plus about 76 of
  later boot). Its lag-free work is 89% now (logic frames 520-700, VERIFY),
  but in the plain build every frame's picture is a full build: the scene
  sets a different vertical scroll every frame (rt_split_start's t: $1300,
  $0340, $7360, ... ; tpl_check's start comparison fails, TLOG), and a full
  build with its 12 CHR records costs about 4000 instructions (100 lines),
  so rt_frame_end, called from the last IRQ at line 233, ends 80-100 lines
  into the next frame, and the NES NMI handler waits for it (TLOG 3/4/13).
  Fixes, in order of value: (a) a patch for a frame whose only difference
  from the buffer's template is the start's vertical scroll and that has
  no scroll records: rebuild the scroll channel (CH_SCROLL, its own region
  of the buffer) and keep the other four; (b) the CHR writes of the
  scene's IRQs (12 a frame through `mmc3_data` and `rt_site`, about 2400
  master cycles each, 8% of a frame); (c) a cheaper full build. Measure
  with a TIME_LOG build (`make snes RT_FLAGS=-DTIME_LOG`, assembles again)
  and the scratch tl.py (events per frame: 1 NMI, 3/4 frame end from the
  last IRQ, 13 NES NMI handler start, 2 its end).
* **The intro's first scene, phase D's first step** (P). Measured with
  TLOG on the plain build (the frame end's parts: 14 the template check,
  17 after build_picture, 18/19 around the rows): the full build was not
  the only cost. The frame end there (from the last IRQ) was the template
  check, then about 20 lines of `tpl_apply_obj`, then **40-50 lines of
  tilemap rows** (the row loop called `row_dirty`/`row_bit` for each of the
  60 rows, rows 30-31's bits are never cleaned so the last byte always
  looked dirty, and `row_palettes` cost about 6400 master cycles a row), and
  each IRQ CHR write cost about 4400 master cycles (`rt_site`,
  `rt_split_line`, `mmc3_data`, `split_rec`, two `hash_word`), 12 a frame.
  Done:
  * (a) **the start's vertical scroll** (split.inc, `tpl_vscroll`): a frame
    whose start differs from the buffer's template only in t & $7BE0, with
    the same records' hash and a template with no scroll entry from a
    record (`TPL_SCROLLS` in the signature, set by `tpl_compile`), gets
    its scroll channel written anew (the start's entry and one per
    vertical wrap, entries of at most 127 lines, as build_picture writes
    them), with its patch list and compiled lists (all from the start);
    the other four channels stay. About 11 lines, then 5.
  * (b) **the IRQ CHR writes** (`rt_mmc3_data_irq`, ppu.asm; the stubs
    `HW_STUB_SITE_CHR`, src/hw.inc): one call does rt_site's lookup, the
    split line, the register and its record with the hash, for a CHR
    register in a split above line 230 with no status bar; anything else
    goes the old way (rt_split_line, mmc3_data). About 2450 master cycles a
    write.
  * (c) **the rows**: the frame end shifts each nametable's 30 bits out
    once (16 clean rows at a time), cleans the done rows with one mask
    (`rows_keep`); `row_palettes` is unrolled with the data bank on $7E
    (about 3000 master cycles a row). These help every stretch (stage 2
    2P 106.0 to 102.3).

  * (d) the sites at $E000-$FFFF (all of irq_sites.inc's) also in a
    direct table (`RT_SITE_DIRECT`, bank $7F, a byte per address: delta,
    $80 if late; cleared by a DMA in rt_irq_init): about 2140 master
    cycles a write.
  * (e) **irq_story_chr** (the intro's and the story's IRQ handler) has an
    SNES version of the same size (src/bank_1F.asm): each split's six CHR
    writes are one call, `rt_story_chr` (ppu.asm), with the lines of the
    old sites (irq_cur + 2 for R0/R1 and the text split's R2, + 3 for the
    rest; `story_delta`), recorded by `chr_rec` as rt_mmc3_data_irq does.
    The IRQ went from 26-31 lines to 13.
  * (f) the palette's 32 colours unrolled (`colours`).
  * (g) **the late flush** (`late_flush`, vblank.asm): a frame end that
    runs past the vblank's start (its NMI found no frame ready) does the
    vblank's transfers itself when the rest of the vblank holds the queue
    (its bytes at 128 a line, plus 6 lines, before line 261). The intro's
    box scenes (logic frames ~880-1150: the frame end starts at line 214,
    after the last IRQ, and ends at 238) showed every other picture a frame
    late and dropped the next (`frame_ready` still set); now every picture
    goes out in its vblank.

  The rain's frame end went from about 85 lines to about 40 (TLOG); the
  plain build's title menu from frame 1556 to 1350 (the NES 1246 + ~76
  boot); the rain runs 46-50 logic frames per 50 (was 25), the box scenes
  ~47. Against the NES (nes-lagfree vs snes-lagfree, a picture per logic
  frame from power-on; checked at (a)-(c)): before, 1032 of 1210 NES
  pictures had an equal SNES one within 0-3 frames (the overclocked SNES
  itself dropped every other picture of the rain: its full builds ended
  after the vblank); after, 1186, 1161 of them at a constant offset of 2.
  Left unmatched: 24 (a picture at some scene starts, the overclocked run
  dropping one in a scene's first frames; the old build dropped another
  one there). TLOG ids added: 14 the vertical-scroll patch, 15 a full
  build, 16 a patched template, 20 after tpl_vscroll, 17 after
  build_picture, 18/19 the rows.

  At this state two tests failed: tests/test_snes_sound.py's driver runs
  (3 vblanks more than the NES at three sound starts late in the intro, the
  limit 2) and tests/test_snes_oam_chr.py (stage 2 2P; stage 1 with the
  late flush). Q's fixes, below.
* **An NMI in the template code** (nmi.asm). The kind 1 entries compiled by
  `tpl_compile` run in bank $7E (TPL_CODE_A/B, called from rt_frame_end);
  rt_nmi took an NMI there for one outside the runtime (its bank test was
  for $C0 only) and ran the NES NMI handler inside rt_frame_end: that
  handler and every one after it ran nested (depth 2: no frame end) until
  one of them ended before a vblank. In stage 2 2P the picture stood still
  for 16 frames, then a frame end built from dropped records showed the
  status bar's banks ($FE) at the picture's top with new objects (the
  "first OBSEL entry with the status bar's banks" failure). Bank $7E is
  the runtime too now.
* **The OBJ blocks first** (split.inc, build_picture): the OBJ sets'
  images are assigned before the BG sets', so a budget too short for every
  CHR block a frame needs leaves a BG block for the next vblank, not an OBJ
  block that goes with the objects (stage 1: a BG block and the objects took
  the budget and R5's new block waited a frame; the stage 1 failure). And
  BUDGET is 4800 (was 4608): two OBJ blocks, the objects' low table and the
  palette (4096 + 512 + 192); the longest flush measured ends at line 256
  (stage 2 2P, from line 226: 30 lines). tests/test_snes_oam_chr.py passes in
  both plays.
* **Screen loads take the NES's time** (ppu.asm, rt_vram_screen). The sound
  test counts the vblanks without a sound driver run; on the NES those are
  the vblanks that come while `draw_vram_screen` has the NMIs off. The NES
  NMI handler draws its screens 26-59 lines after its vblank (Mesen,
  through the intro: 36 typical) and each takes 175-177 lines (a single
  screen: no vblank lost) or 177 + 127 (the two-screen loads: one lost);
  the SNES started them 100-135 lines after its vblank (the frame end, the
  NES NMI handler's prologue through the runtime) and drew them faster, so
  which vblanks it lost was a matter of phase: one more in every box scene
  (a single screen running past the next vblank) at 76e707b, one fewer at
  the two-screen loads once the loads got faster. Now rt_vram_screen adds
  up the NES loop's CPU cycles per command (its code: a run 9n + 65, a
  literal 19n + 61, a sequence 17n + 81, a new address 103, the rest 245)
  from 36 lines into the NES NMI handler (`vs_nes_t`, set where rt_nmi
  starts a handler that is not nested; a second screen in the same handler
  goes on from the first's end), and counts the frame boundaries passed:
  the vblanks the NES loses. The SNES's own are counted by rt_nmi
  (`rt_nmi_lost`: a vblank whose NES NMI handler does not run because the
  game's NMIs are off), from the PPUCTRL write that turns them off (noted
  before rt_ctrl changes: an NMI just before the write finds them on and
  owes its run instead). If the SNES lost fewer during the screen, it
  waits for the next vblank with the game's NMIs still off; if it lost
  more, each extra one owes a sound driver run (rt_sound_owe), as for the
  other SNES-only causes (9.1). Through the intro and the story the driver
  runs now match the NES at every sound start but two (one fewer, at the
  story's loads; sound_ticks: 335 of 337 at +0).
* **Faster loads and palette strings** (ppu.asm): `fill_run` writes runs
  of 32 tiles or more by DMA (a fixed source, `fill_bytes` + value, to
  WMDATA: both bytes of each tilemap word, the high byte is row_palettes'
  for the rows the screen marks dirty; at most 128 tiles a DMA, so an NMI
  waits 1.5 lines at most): the box scenes' two-nametable screen from 147
  lines to 115. `fq_put` (flush_ppu_queue) writes a string to the palette
  in a tight loop (pal_dst: the mirrors of $3F10/14/18/1C) instead of a
  call of rt_ppu_write_2007 per byte: the box scenes' 32 palette bytes from
  about 35 lines to 9.

* **PPUSCROLL and PPUADDR** (ppu.asm, rt_ppu_write_2005 and _2006): A kept
  alone, X and Y saved only in a split (where a record is written), the
  APU poll inline: the rain's prologue from 66 lines to 60.
* **The queue's rows and attributes** (ppu.asm, `fq_put`): a string along
  a row goes into the tilemap shadow in a 7-instruction loop (a run in 5),
  and attribute bytes with increment 1 straight into RT_ATTR with the rows
  of their blocks marked once (they took the slow path, rt_ppu_write_2007 and
  nt_write's four `mark_row` calls a byte). The rain's NES NMI handler
  prologue (two rows of 32 tiles and 8 attribute bytes a frame) went from
  107 lines to 66, and the rain runs 50 logic frames per 50 (was 48-49).

  The plain build reaches the title menu at frame 1334 (76e707b: 1350; the
  NES 1246 + about 76 of later boot; 1330 at db81c5d, before the lost
  vblanks were counted by rt_nmi). Left: the box scenes still lag (46-48
  logic frames per 50: their frame end starts at line 212, after the last
  IRQ, and runs to 231-236, then the late flush, so the NES NMI handler
  starts at 241-248, and its prologue through the runtime takes 30-65 lines
  against the NES's 7-14), and the intro's scenes come about 4 frames later
  per scene than on the NES (a drift the lag-free comparison does not see).
* **The sprite pair once per draw_objects** (src/bank_1E.asm, R). The NES's
  draw_metasprite maps pair $10 or $12 for every object (its pointer tables
  at $A000, its pieces); the SNES build reads the tables from that pair's
  view by long addressing (`spr_lda`: banks $88 and $89, the views of
  snes/views.txt that oam.asm's SPR_VIEW_A/B name), leaves the pair in
  `rt_spr_pair` and maps it once at draw_objects' end (`spr_pair_flush`,
  also before a full OAM's early return and before the unused $A000-only
  map), so the bank registers, `bank_select_copy` and the bank stack end as
  the NES leaves them. `rt_draw_pieces` takes the shadow from that pair's
  view, and its general loop reads the pieces with the data bank on it
  (restored before it returns). An NMI's push_bank_pair in between reads
  BANK_NUMBER_A000 of the view mapped before and its pop maps that again.
  `hw_map_pair` itself lost four instructions, and writes `bank_select_copy`
  before the IRQs are on again (an IRQ handler writes it back to the bank
  select: after `plp` it could leave the select on R7). Stage 2 2P: from 34
  remaps a logic frame to about 25, `hw_map_pair` 6.9% to 5.2%. Then
  map_bank_pair and pop_bank_pair jump to it in place of their writes (the
  NES size kept): their first bank select ($47) and the return into them
  are gone, 5 instructions a remap (4.8%; the far calls' push/pop pairs are
  most of the 25: far_get_bg_collision, the enemy dispatch, far_update_*).
* **APU stores** (apu.asm): each `rt_apu_wNN` stores its value and written
  bit directly (and the running bit of a length load), each `rt_apu_xNN`
  by tables indexed by X; only $4015 and an index past $4013 go through
  `apu_store`. About 5 stores a logic frame in stage 2 2P: 1.5% (apu_store) to
  0.7% (the stores).
* **The sound driver's bank maps** (bank $1A's channel loop, `hw_sound_bank`
  in bank 31): the select and data writes of each channel's data bank at
  $C000 in one call (the view from the runtime's table, `hw_map_pair`'s
  guard), not two runtime calls (rt_mmc3_data about 990 master cycles each,
  5 a frame); the channel loop keeps the NES size.
* **The sprite loop without the 64-sprite check** (oam.asm, `loop_n` and
  `loop_nz`): an object with no more pieces than sprites left (zp_0C not
  negative) is drawn without the per-piece `dec zp_0C; bmi`, zp_0C counted
  down once at the end. The parity test caught a first version that took
  zp_0C as unsigned: a negative zp_0C (the NES stops at the first piece) drew
  the whole object (stage 2 2P, logic frame 4179: zero page $08-$1F).
  Pictures old against new (overclocked VERIFY, 1500 logic frames of stage
  1, 2 (2P), 3, 5, the attract, the intro): the OAM the same in every frame;
  the title logo's wave differs in three pictures (the old build dropped one
  of them) and stage 3 in 12 single frames, the parallax bands one pixel on
  (the old build showed the previous frame's band scroll there: the NES NMI
  handler, now faster, writes it before the first split; not checked against
  the NES). NES against SNES (introcmp): 1207 of 1210 as before.
* **Where it stands** (R, stage 2 2P lag-free 95.5%): the shadow sprite loop
  10.6% (`loop_n` 8.4, `loop_nz` 2.2: about 41 pieces a logic frame, the four
  long word stores are 170 of the ~790 master cycles a piece) and its call
  setup 3.0% (7.6 calls, ~1400 master cycles each); `hw_map_pair` 4.8% (25
  calls, ~550 each); `rt_bands` 4.1% (13 bands, ~1000 each: four long
  stores of the records and the line arithmetic); `rt_vblank` 3.5%;
  `rt_apu_poll` 2.4-2.9% (it moves with the SNES-SPC phase between runs:
  ~11 polls a frame, 9 of them a chunk; the APU_POLL checks at the entry
  points are only 0.8% in all); `rt_ppu_write_2006` 2.4% (14 writes);
  `split_rec` 2.4% (16 records); game code 34%. Measured: the sound driver
  writes only about 5 APU registers a logic frame in stage 2, so packets of
  the written registers only (a 6-byte header, then the values) would take
  about 4 handshakes instead of 9 (the SPC program and snes/sound/player.asm
  would both change); a synchronous burst saves little (the SPC700 needs
  ~35-47 of its cycles a chunk, ~700-1000 master cycles, about what the
  asynchronous poll costs the CPU).
* **The APU packets carry the written registers only** (S; apu.asm,
  snes/sound/apu.s, snes/sound/README.md; tools/snes/apu_packets.py
  `wire()`). The 27-byte packet (9 handshakes of 3 bytes) goes out in a
  *wire form*: the three written masks, bit 7 of the third set when the
  running, DMC and mute bytes follow (sent when the DMC command is not 0 or
  the other two changed), then the values of the written registers in
  register order. The sound program keeps the registers' last values and
  the running and mute bytes (pkt as before), counts the bytes to come from
  the masks (a nibble popcount table) and scatters the values. Stage 2's
  packets are 2-3 transfers (about 5 registers a frame). rt_apu_frame packs
  the wire form straight into a queue slot (8 slots of 32 bytes: 4 queued
  and one on its way at most), so neither MVN of the 27 bytes is left;
  rt_apu_poll sends from the slot (apu_chunk, apu_end: offsets in the
  queue). The shadow (rt_apu_packet) is as before, and so is what the RT_TEST
  log records; player.asm (the standalone test) sends the wire form that
  tools/snes/apu_test.py makes from the recorded packets (with the three
  bytes always, the mute at byte 5). Stage 2 2P: `rt_apu_poll` 2.9% to 0.8%
  (18 polls a logic frame to about 6), the queue's copies 0.8% to 0. Sound
  tests pass; through the intro the packets now reach the sound program
  about a frame earlier than before (a packet was on its way at nearly
  every frame end of the boot, its 9 transfers waiting for the runtime's
  entry points): against Mesen's audio from power-on (4 ms envelopes, 4 s
  windows, 6-20 s) the SNES's lag went from 64.7-65.4 frames (69.5 at 20 s)
  to 63.5-64.2 (64.7 at 20 s): less latency and less wander.
* **rt_bands keeps its headers** (ppu.asm): a frame whose bands start at the
  same record, band, line and table as the last frame's (`split_epoch`,
  counted by split_line_common, one more than the last call's: no other
  record was written in between) writes only the two values of each band;
  the headers (line, kind) are the last frame's, and the end state (Y,
  irq_cur, band_last, the next record) is taken from then (`bc_*`).
  `rt_bands` 4.1% to 2.9%. The records are the same as before byte for byte
  (the pictures of the old-against-new runs: below).
* **split_rec** writes the record as two words and hashes inline (no
  hash_word calls); rt_set_chr and rt_ppu_write_2001 call it only in a
  split; rt_ppu_write_2000 and 2001 save A only (X and Y are kept by
  split_rec). 2.4% + 0.7% (hash_word) to 2.1%.
* **The MMC3 IRQ registers in the game's IRQ handler** (irq.asm,
  `IRQ_FAST`): $C000/$C001/$E000/$E001 written in the handler (bit 7 of
  rt_in_irq: the counter is at its line, the timer is set after it) change
  only the register's state, without IRQ_ENTER/IRQ_LEAVE (about 510 master
  cycles of 700); outside the handler they go the old way. About 10 of the
  15 writes a logic frame in stage 2 2P: 2.8% to 1.7%.
* **PPUSCROLL and PPUADDR from X or Y** (`rt_ppu_write_2005_x`, `_2006_x`,
  `_2006_y`, ppu.asm): entries of their own into the store's code instead
  of hwentry.asm's FROM_X/FROM_Y wrappers (a JSL, P and A saved twice).
* **Pictures** (overclocked VERIFY runs, 1500 logic frames, 4f35b29 against
  this): the visible objects (Y < 224 or > 240; hidden objects keep stale X
  bytes that depend on which of the three OAM buffers a frame draws into)
  are the same sequence in stage 1, the attract and the intro; stage 2 2P
  and stage 5 differ by one picture at the stage's start (logic frames 214
  and 145: an object shown one emulated frame earlier); stage 3 by 14-17
  intermediate pictures (the sprite wave of 9.1: draw_objects now often
  runs before irq_parallax_bands' first split, as on the NES). The pictures
  differ in the title's three (as at R's round) and stage 3's. Against the
  NES (lag-free NES and SNES, a picture per logic frame, scratch
  stagecmp.py): stage 3, 1806 of 3248 NES pictures have an equal SNES one
  at an offset of -1..4 at 4f35b29 (1804 before R's round: R's one-pixel
  parallax frames are closer to the NES), 1819 now; stage 2, 1943 and 1948.
  (The rest differ in every build: the NES's eight sprites per line and its
  flicker, which the SNES does not have.) Intro (introcmp): 1209 of 1210
  within 0-3 frames (1207 at 4f35b29). The long
  parity test: the same report (stage 3: 128 frames of sprite wave, as at
  4f35b29).
* **Where it stands** (S, stage 2 2P lag-free 88.9%): the shadow sprite loop
  10.5% (`loop_n` 8.3, `loop_nz` 2.2), its call setup 3.0% and end 0.9%;
  `hw_map_pair` 4.9% (about 28 calls a logic frame, 24 real switches; the
  far calls' push/map/pop: far_get_bg_collision, loc_1E84CE,
  far_update_enemy_common 2 a frame each, nine more once); `rt_vblank` 3.5%
  (mostly its DMA); `rt_bands` 2.9%; `split_rec` 2.1%; `rt_ppu_write_2006`
  1.9%; `tpl_apply_obj` 1.6%; game code 34.9%.
* **The intro** (power-on to the title menu: the bench's VERIFY run 1318
  SNES frames, 1330 at 4f35b29; the plain build reaches the title menu at
  frame 1322, 1334 at 4f35b29; the NES 1246). Per logic frame of the plain
  build, the SNES's emulated frame less the NES's: 59 after the boot (the SNES's later start), 60 from logic frame
  300 (the rain), then about +2 at each box scene and +6 in the last
  stretch: 75 at the title menu (87 at 4f35b29). The NES itself lags a
  frame in some of the box scenes' windows. What costs the frames
  (TIME_LOG, the tpl_check exits logged): each screen change starts a chain
  of full builds. The new screen's frame end (rows: all 60 dirty after the
  load, row_palettes about 2100 master cycles a row) runs 130-170 lines,
  past the next vblank, so the next NES NMI handler starts 100-115 lines
  late. Then four frames in a row need a full build, each for a reason of
  its own: the other buffer's template has the old screen's record count
  (tpl_check: count), then its img_epoch is older (the first full build
  assigned images anew), then the frame start's mask or banks differ (the
  scene fades in); each full build starts at line 214 (after the last IRQ,
  211) and ends 85-100 lines later, past the vblank (the NMI's transfers run
  inside it), so the next frame's records are dropped (frame_ready still
  set) and its NES NMI handler starts at lines 40-60. Making row_palettes
  free (an experiment, wrong pictures) saves 4 of the 16 frames; the rest
  is the full builds' chain.
* **Checked** (C of R's list): Q's 36 lines of `rt_vram_screen`'s model on
  the stage loads: on the NES (Mesen, `render_off_frames` = 5 against the
  NMI) the stage loads after the story start 26 and 36 lines into the NMI
  handler, the first screen of stages 2 and 3 19 lines in (intro: 25-60);
  the single screens take 175-188 lines, so no vblank is lost either way,
  and the long stage load (26 + 506 lines) passes the same vblank at 36 as
  at 26 (8 lines past it). `fill_run`'s run value in the tilemap's high
  bytes: no frame of the plain build (the intro, 1400 frames; stage 1 and
  stage 3 plays from power-on, 3500-3700 frames) has a BG1 tilemap word in
  VRAM with high-byte bits outside the palette's ($0C; row_palettes writes
  the whole byte before every row's upload, which is the only way rows reach
  VRAM).
* **The intro without lag** (T). Measured on the plain build per emulated
  frame (scratch tools: snes9x's profiler one frame at a time, by part of
  the frame end; whether `hdma_front` moved, a new picture; the logic frames
  where the drift against the NES changes; its instruction trace for a
  stretch of a frame), then with TLOG. Three causes:
  * (a) **rt_frame_end's window** (vblank.asm `fe_open`, `fe_close`;
    split.inc `rec_copy`). The frame end first takes what it reads of the
    frame: the objects' queue entry (and `rt_oam_queued`), the palette
    converted into cg_stage, BG2's palettes, `rt_hud_vofs`, the dirty rows
    (out of rt_rows into `vb_rows`), and for a full build the start state
    and the records, copied to `RT_SPLITS_C` ($7ED000; build_picture's
    record pass and tpl_compile read the copy, the compiled code still
    reads RT_SPLITS); then it clears rt_split_on and hud_frame and opens the
    window (`cli`): the rest of the build (records, assign_images,
    tpl_done, fix_table) and the rows run with the IRQs on. An NMI meanwhile
    does the vblank (no frame ready) and leaves the NES NMI handler to the
    timer IRQ (rt_irq_soon), which runs it in the window, on time, instead
    of after the frame end: from `FE_LATE` (irq.asm: 30 lines after the
    vblank's start, line 255; until then the frame end may still end first
    and late_flush send its picture; a V-timer at line 261 never fires in
    snes9x). A frame end called in the window (that handler's, from its IRQs
    or from nmi_body) is left out, as when frame_ready is still set
    (`fe_win`); nmi_body calls rt_frame_end with rt_nmi_depth one less, so
    the handler that comes in is not taken for a nested (lagging) one.
    `fe_close` (`sei`) gives the rows not sent back to rt_rows. A long
    frame end's picture comes a frame later and the next one is dropped,
    as before when a frame end ran past the vblank, but the logic frames go
    on: after a screen load the chain of full builds (S's four) and the 60
    rows no longer hold the NES NMI handler back.
  * (b) **Rows and palettes** (ppu.asm, vblank.asm). `rt_pal_ok`, a bit per
    row as rt_rows: set when row_palettes computes the row (`pal_need`),
    cleared by an attribute byte that changes (`mark_row_pal`) and by every
    screen load (fill_run writes the high bytes too); a row sent again with
    the same attributes keeps its palettes. Attribute and palette bytes
    written with the value they have change nothing (fq_put, nt_write,
    pal_write: no row marked, no palette converted and sent; the rain
    writes the same attribute bytes in most frames: row_palettes from 3.6
    calls a frame to 0.55). rt_vram_screen's wait for a vblank the NES
    loses computes rows' palettes meanwhile (`pal_ahead`). TLOG ids added: 24 rt_vram_screen's start, 27/28
    rt_flush_queue's start and end.

  * (c) **A deferred CHR block and the template** (split.inc, bg_block and
    obj_block): a block left for the next vblank (the budget) marked its
    image as holding nothing, but the picture built then became its
    buffer's template with the new img_epoch, and a template patched assigns
    no image: the block was never loaded (seen with (d) below: the rain's
    city missing for 140 frames). Such a build is no template now
    (`tpl_abort`): the next frame builds anew and loads it.
  * (d) **Tried, not kept: the MMC3 counter with the picture off.** On the
    NES, with background and sprites off, A12 does not rise and the counter
    stands still: Mesen shows no IRQ in a screen load's frames from
    draw_vram_screen's PPUMASK write on (NES line 15 in the box scenes),
    where the model runs the box scenes' IRQs (13 lines each) after the
    SNES's later draw (its NES NMI handler's prologue through the runtime
    puts the screen 128 lines after the vblank, against 36). Stopping the
    clocks from such a write to the frame's end took the remaining +1 of a
    box scene away (title menu at 1307, or 1306 with the frames that start
    with the picture off unclocked too), but the first picture after each
    two-screen load then came later than the NES's (introcmp 1203 of 1210),
    and stopping them in the frames that start with the picture off leaves
    their IRQ handlers' CHR banks out of the forced blank's unlimited
    budget (19 blocks deferred into the first pictures, which showed them
    missing). Not done; a model of A12 that keeps the pictures is left.

  The plain build reaches the title menu at frame 1308 (1322 before; the
  NES 1246 plus the SNES's 60 frames of later boot): per logic frame the
  SNES's emulated frame less the NES's (scratch lagdrift.py) is 59 from
  logic frame 50, 60 from 300 (as before: the load at logic frame 262), 61
  from 950 (one box scene's +1, logic frame 917: the IRQs of (d)) to the
  title menu (was 59, 60, then +2 at each box scene and +6 in the last
  stretch: 75). The window alone took the box scenes' chains and the last
  stretch's +6 away. Pictures: 1137 new pictures in the 1248 frames from
  frame 60 to the title menu (1162 in 1262 before): the rain shows every
  other picture in two stretches (frames 478-532, 580-605; before
  500-570), where its frame end (from line 213: the vertical scroll's
  patch, tpl_apply_obj, the rows, about 45 lines) ends just past what
  late_flush can still send.
  tools/snes/bench.py (lag-free): intro 60.0%, attract 68.0, stage 2 82.1,
  stage 2 2P 89.4 (59.9, 68.0, 81.7, 88.9 before: the copies of the rows,
  rt_pal_ok, the records' copy of a full build); the bench's VERIFY intro
  run reaches the title menu at 1308 frames (1318).
* **The rain at a picture a frame** (U). The rain's frame end (from line
  214, after its last IRQ at 211) ended at 243-250 and the late flush's
  estimate (bytes at 128 a line, + 6 lines) put the transfers past line
  261 by a line or two; in the other frames its rows' palettes ran into
  the window's NES NMI handler (line 255). Then the next frame end found
  the picture still waiting (frame_ready) and was left out: a new picture
  every other frame. Measured per part with the instruction trace (scratch
  U/fetr.py: the routines between rt_frame_end's entry and late_flush, by
  line): prologue 3 lines, tpl_check 2.5, tpl_vscroll 5.4, tpl_apply_obj
  5 + assign_obj 1.8, the rows' scan 4.3, four row_palettes 8.7 (a
  vertical scroll's new rows: the attribute rows are written whole), the
  rows' queue 1.3. Changed (all generic, none of it the rain's):
  * **late_flush's estimate** (vblank.asm): the queue's bytes at 8 master
    cycles (bytes >> 7 less bytes >> 9, a line of 170), half a line per
    entry, 3 lines for the rest and one of margin, against bytes / 128 + 6.
    The tests' rt_vblank_maxline <= 261 and no overruns hold.
  * **The rows' scan** skips 8 clean rows at once (it went bit by bit
    within a word: 4.3 lines for 60 rows).
  * **tpl_apply_obj** copies the template's n_obj sets only (it copied 32
    bytes with long loads: 2 lines), and the template keeps the OBJ sets'
    images its OBSEL entries have (`TPL_OBJIMG`, stored by tpl_done and by
    the entries' pass): when assign_obj gives the same images (most
    frames) the entries are not written again (2.6 lines for 5 entries).
  * **colours** converts the palette bytes that changed only
    (`rt_pal_chg`, a byte per palette RAM byte set by pal_write, fq_put's
    palette strings and its single bytes), by pairs: a frame that changes
    one colour (the backdrop's flashes) converts two instead of 32 (3.7
    lines). The transfer stays the whole palette (160 bytes of DMA).
  * **A row's palettes by attribute column** (`rt_pal_col`, ppu.asm,
    `mark_row_col`; vblank.asm `take_cols`, `row_palettes_cols`): an
    attribute byte that changes marks its four rows with its column's bit;
    a row whose palettes were right gets only those columns computed again
    (a row already to compute whole stays whole; screen loads clear the
    columns: whole rows). fq_put's attribute strings mark the columns of
    the bytes that changed (a column more in a string of two attribute
    rows). The rain's rows are new rows written whole (all eight columns),
    so this does not help there; it does where a single attribute byte
    changes.
  * **The palettes in the idle time** (`rt_pal_idle`, vblank.asm, from
    nmi_body after the NES NMI handler when the frame's IRQs are still to
    come): the dirty rows' palettes are computed then, a row at a time
    (pal_ahead, under SEI) while the next IRQ's NES line (rt_irq_line) is
    at least PAL_ROOM (5) lines below the beam's, not in the frame end's
    window (fe_win), so the frame end finds them done (rt_pal_ok). That
    time came from the game's idle loop (it stirs the random number there:
    the plain build's numbers change with any timing change, as before).
  The plain build (scratch U/flips.py): 1176 new pictures in the 1250
  frames from frame 60 to frame 1310 (1139 before, counted the same way);
  every rain frame
  has its picture; the frames without one are the screen loads (the
  picture off), the chains of full builds after them (".|.|.|", item 2
  below) and the title's. The title menu at frame 1308 as before; the
  drift per logic frame as before (lagdrift: 59, 60, 61; the box scene's
  +1 moves between scenes with the timing: it is the post-load vblank, see
  below). VERIFY pictures (introcmp) 1208 of 1210, stagecmp 1947 / 1818,
  as at c2e80ef.
* **Checked** (U): the backdrop's flashes and other palette-only frames
  build no picture: the 44 full builds of the intro (TLOG 15) are the
  screen loads' four each; the palette is not in a template's signature.
  Stage plays, VERIFY NES against VERIFY SNES, per logic frame the
  emulated frame (scratch U/stagedrift.py, from power-on): stage 1 +66
  and stage 2 +64 at the end (of which 62 at the start, the boot), stage
  2 2P +49 (the NES lags more there), stage 3 +273: the SNES lags about
  14 frames per 100 logic frames in stage 3 (bench: lag 11.7%, lag-free
  90.7%, work per logic frame 100.9%), 280 at c2e80ef. Stage 3's lag is
  timing, not the CPU's total (the lag-free figure is under 91): left.
* **The pads from the auto-joypad read** (U; ppu.asm `rt_read_pads`,
  nmi.asm turns NMITIMEN bit 0 on). The NES loop's 8 serial reads through
  JOYSER0/1 cost about 3400 master cycles a call (two calls a logic frame,
  the game compares them: 5 lines); JOY1H and JOY2H hold the same 8 bits
  in the same order (B, Y, Select, Start, Up, Down, Left, Right: the NES's
  A = B, B = Y), latched at the vblank's start, waited for while HVBJOY
  says the read is in progress (its first 3 lines). zp_0C/zp_0D as the
  VERIFY build leaves them ($40 | bit 0). VERIFY builds read the mailbox
  as before (the bench and the parity tests do not see it); the plain
  build's stage 2 2P play (bench --no-verify): lag 7.6% to 2.5%, work per
  logic frame 93.6% to 89.0% (the plays differ: the RNG follows the
  timing). The intro: the box scene's +1 moved to logic frame 1029; the
  title menu at 1308 as before.
* **Tried, not kept: the transfers of a forced blank at once.** A frame
  end whose picture is a forced blank after one (`shown_blank`, rt_vblank's
  last INIDISP) ran rt_vblank right away instead of in the next vblank
  (the post-load CHR blocks and rows hold that vblank's NES NMI handler
  back 37 lines: 10@227, 13@2): the title menu came 2 frames later (1310;
  +3 at logic frame 980), not looked into further.
* **Stage 3's lag** (V). The stage drift (scratch U/stagedrift.py: VERIFY
  NES against VERIFY SNES from power-on, normal speed) grew 14 frames per
  100 logic frames from the stage's start. Measured per emulated frame
  with a TIME_LOG build (the tpl_check exits logged) and then without one
  (scratch V/evtr.py: the events read from snes9x's instruction trace, no
  TLOG cost): every lost logic frame was a frame with a *full build*. The
  parallax bands' heights bob (irq_parallax_bands: ram_0398, ram_0399), so
  every few frames all the bands' split lines move by one; the records'
  shape hash then differs from the buffer's template (150 template changes
  in 1470 frames, 48 shapes, an LRU cache of 16 would have hit 40 of them)
  and the picture is built anew: about 95 lines of CPU (set_channel,
  write_entries, build_picture, tpl_compile, assign_images, ...; heavy
  frames in the per-logic-frame lag-free distribution: median 88%, 90th
  percentile 107%, the top 12% are the full builds at 125-130%). The frame
  end's window (T's (a)) should have let the next NES NMI handler in
  meanwhile, through the timer IRQ rt_irq_soon sets at the NMI. In stage 3
  the NMI comes in the parallax chain's last handler (the bottom bands'
  IRQs run 213-224, into the vblank) and the status bar's IRQ follows at
  235-243: the chain's `schedule` then finds no IRQ left in the frame and
  turns the V-timer off, so the NMI that waited (nmi_pending) ran its NES
  NMI handler only after the whole frame end, at lines 135-145, and that
  logic frame was lost (188 full builds, 174 lost frames in 1490 logic
  frames). Now `fe_open` arms the timer itself when an NMI waits
  (irq.asm `rt_irq_window`: the next line, or FE_LATE if that is still to
  come): the handler runs in the window and the build goes on in the time
  the frames leave it (it ends one to three frames later; the frame ends
  called meanwhile are left out, fe_win, so those pictures are not
  shown, as with any frame end that runs past the vblank). Stage 3's drift
  from +273 to +74 (frames lost now at 9 logic frames: a patched frame end
  after a long vblank, 20 lines of CHR blocks, so the NES NMI handler started
  at line 14 and its logic ran past the next NMI).
* **The IRQ handlers' writes** (V; stage 3's eight IRQs a frame were 37% of
  its lag-free frame). Measured per instruction (scratch V/irqtr.py) for one
  pair of parallax handlers (23 lines):
  * `rt_site` (irq.asm) took 1500 master cycles a site: the hashed table
    (site_hash, the probe loop), then rt_split_line by JSL. The sites at
    $E000 and up (bank 31, the IRQ handlers' own: every site of
    snes/irq_sites.inc has a delta of 2 or more, so the direct table's 0
    means "none" safely) now come from RT_SITE_DIRECT, as rt_mmc3_data_irq's
    do, and split_line_common's work is inline but for the frame's first
    record (its start state): about 840 a site.
  * `run_handler` clocks the counter to the IRQ's line without `advance`
    (its division) when the line is the one the counter state gives (the
    first clock's line + c1, what next_line computed: after those clocks
    the counter is 0, the reload done); else advance as before.
  * The MMC3 IRQ registers ($C000/$C001/$E000/$E001) in the game's IRQ
    handler: the stub itself changes the register's state (src/hw.inc
    `HW_STUB_IRQ`, tools/snes/hw_sites.py), as irq.asm's IRQ_FAST did after
    the JSL (about 400 master cycles to 120; 24 writes a frame in stage 3).
    `rt_irq_cnt` is irq_cnt's name for the program's rt_symbols.inc.
  * `delay_y` (bank 31, 40 sites in the IRQ handlers: busy waits to the end
    of the NES scanline) returns at once in the SNES build, Y = $FF and the
    flags as its loop leaves them (the CDL shows no data read of its bytes):
    the writes carry their own lines.
  Stage 3's lag-free work 90.7% to 84.7% (bench, 1500 logic frames: lag
  11.7% to 0.0%), stage 2 2P 88.3% to 87.2% (the table above).
* **Stage drift** (VERIFY NES against VERIFY SNES at normal speed, from
  power-on through 1500 logic frames of play; per logic frame the SNES's
  emulated frame less the NES's, against logic frame 0; the boot's offset
  is +62 at logic frame 100; tests/test_snes_drift.py):

  | play | f52e2a0 | now |
  |---|---:|---:|
  | stage 1 | +66 | +65 |
  | stage 2 | +64 | +63 |
  | stage 2 2P | +49 | +22 (the NES lags more there) |
  | stage 3 | +273 | +65 |
  | stage 3 2P | +748 | +315 |
  | stages 4, 5, 6, 7 | | +65 each |

  (W, below: stage 3 2P, the test's own figure from logic frame 300
  (where the offset is +60): +238 at b05686e, +126 now.)

  Stage 3 in two players is still behind: its last part (logic frames
  ~2800-3300, both players and many enemies) takes 102% of a frame lag-free
  (lagfree_profile stage3_2p --frames 1700: hw_map_pair 5.0%, split_rec 4.7,
  rt_site 3.6, rt_ppu_write_2006 3.5, rt_vblank 3.4, rt_ppu_write_2005 2.8,
  run_handler 2.6 ...): the SNES lags every other frame there, the NES not.
  It is a CPU total, not the timing: the test keeps it as an expected
  failure (strict: it fails once it passes). The intro: the title menu at
  frame 1307 (1308): per logic frame the drift against the NES (scratch
  V/drift.py) changes at the boot, at the rain's load (262) and by
  single-frame -1/+1 pairs at the box scenes as before, but the box scene's
  +1 (at 1029) is gone: the chains of full builds after the loads run in
  the window too; 72 frames without a new picture
  from frame 60 to 1310 (111 before: scratch U/flips.py). bench.py's default
  stretches include stage 3.
* **Stage 3 in two players** (W). Measured over its last part only
  (scratch W/lfwin.py: lagfree_profile's method counting logic frames
  1180-1500 of the 1500-frame stretch, the idle loop left out): 119.2% of a
  frame at b05686e (the whole stretch 102.4%, as V measured), and per logic
  frame (V/lfdist.py) a mean of 106% over logic frames 1180-1350 and 115%
  over 1350-1500 now, the median 111%: the last 150 logic frames (both
  players, five or six enemies) are over a frame on average, not in spikes.
  Against stage 3 1P's same stretch (85%) the extra is the game's own work
  (+20 points: banks 1E, 01, 03), the far calls' remaps (`hw_map_pair` +5:
  46 calls a frame, 41 of them switch the view, about 630 master cycles
  each, about the NES's own cost of map_bank_pair at the SNES's speed) and
  the sprites (+8). The runtime's IRQ work was 39% of that frame (33% the
  runtime's, 6% the handlers' own code). snes9x's "light" overclock (WRAM
  at 6 master cycles) still drifts +66 there; "compatible" is flat. Changed
  (all generic):
  * **The IRQ handlers' PPUSCROLL and PPUADDR writes** (ppu.asm
    `rt_ppu_write_2005_irq`, `_2006_irq` and their _x/_y; src/hw.inc
    `HW_STUB_SITE_CHR`, tools/snes/hw_sites.py): in the game's IRQ handler
    the stub makes one call, which looks the site up only for the writes
    that keep a record (the second PPUADDR write, the first PPUSCROLL
    write) and writes the records itself (`rec_k`, `rec_2`: split_rec's
    checks, record and hash inline); the first PPUADDR write and the
    second PPUSCROLL write change t only. A frame's first write in a split
    (rt_split_on clear: its start state) goes the general way (rt_site's
    work, `site_first`, then the entry point). Per band of stage 3's
    parallax (a PPUSTATUS read, two PPUADDR and two PPUSCROLL writes, the
    stubs included) from about 14700 master cycles to about 8000
    (V/irqtr.py). `rt_ppu_read_2002` without ENTER/LEAVE.
  * **The site table** (irq.asm `site_line`; rt_irq_init): the direct
    table's entries are words (delta | late << 8; sites are 3 bytes apart
    at least), the line computed in 8 bits; rt_site, the fused writes and
    rt_mmc3_data_irq share it.
  * **The IRQ chain** (irq.asm `run_handler`): after a handler, the next
    IRQ's line is computed inline; a chained IRQ (within CHAIN_GAP) skips
    run_handler's check of the counter (next_line computed the line from
    the state), and irq_vec's address is set once (rt_irq_init).
  * **The MMC3 IRQ registers in the NES NMI handler's vblank part**
    (irq.asm `IRQ_FAST`): there the slow way's catch_up clocks nothing
    (irq_clk -2) and its schedule turns the timer off; when the timer is off
    already, the writes only change the register's state, as in an IRQ
    handler (eight writes a frame in stage 3, about 1.6% of a frame).
  * **The other buffer's template** (split.inc `tpl_other`, called from
    tpl_check's @new): when a frame's shape is not its buffer's template
    but is the other buffer's (a new shape is built into one buffer; the
    next frame goes into the other: stage 3's band heights bob every few
    frames), that template is copied in instead of a full build: the five
    tables as far as they are used (`TPL_CHLEN`, the channels' ends kept
    by tpl_done and tpl_vscroll, checked against each channel's room), the
    signature's header and tail, the patch and OBSEL lists (offsets from the
    buffer), the compiled slow list as it is and the compiled code with its
    HOFS addresses moved to this buffer; then it is patched as any template.
    Full builds in stage 3 2P's last part from 0.10 to 0.05 a logic frame.
  * `hw_map_pair` and `hw_sound_bank` without the rt_views_on test (the
    views are on before the game starts).
  Stage 3 2P's last part from 119.2% to 107.4% (lag-free, W/lfwin.py), the
  whole stretch from 98.9% to 89.1% (bench stage3_2p: lag 16.8% to 11.2%);
  the test's drift from +238 to +126 (bsnes +127), flat now to logic frame
  ~3000 (+2), the rest in the last 300 logic frames. Still an expected
  failure: the last 150 logic frames need about 15 points more. The other
  stretches (bench, lag-free): intro 59.3 to 57.0, attract 67.6 to 64.7,
  stage 2 79.9 to 76.7, stage 2 2P 87.2 to 83.9, stage 3 84.7 to 75.1.
  Pictures: introcmp 1210 of 1210 (1208: 1202 and 1205 are matched now),
  stagecmp stage 3 1822 (1819; no NES picture matched before is lost),
  stage 2 1947 (two pictures at logic frames 1644 and 1653 come a frame
  later, two of the intro's are matched now), stage 3 2P 1821 (1820); the
  plain build's intro has 63 frames without a new picture from frame 60 to
  1310 (72). Old against new (O/imgcmp, oamcmp; overclocked VERIFY):
  more distinct pictures in every stretch (a picture a frame earlier where
  the old build repeated one) and single frames that differ: one checked
  in stage 3 (frame 2595) and one in stage 3 2P (1971) show the deck at
  another scroll in one picture, as the frame end now ends at another time;
  the OAM sequences differ from frame 63 on in the OBJ images the sets get
  (a copied template's OBSEL entries go through tpl_apply_obj, as any
  patch; the pictures are the same there). The intro's title menu at frame
  1307 (bsnes 1308). The "replace at index 545" every stretch showed old
  against new (V): frame 1271, the title's wave, where pairs of rows every
  16 lines are at one wave phase or the next depending on when the frame
  end takes the records (timing, not a wrong record); introcmp matches
  all 1210 NES pictures with the new build.
* **Stage 3's parallax in one batch** (X). In stage 3 2P's overloaded
  window (logic frames 1180-1500, W/lfwin.py) the seven parallax splits
  cost 33 lines a frame (12.6%): about 12000 master cycles a band for three
  records, the stubs' entry and exit, the site lookups and run_handler per
  IRQ, while the game's own work there is spread thin (draw_objects 1.8%,
  sort_draw_order 1.7, update_enemy_shadow 1.1, nothing above 2%: no single
  routine worth a native rewrite yet). Now the SNES build's
  irq_parallax_bands (bank 31, at its @split, by JSR in the room of a
  redundant `lda #$01`: every site keeps its offset) calls
  `parallax_batch`, which on the common path (irq_count 0, ram_03A6 and
  ram_078F 0) has the runtime (ppu.asm `rt_parallax`) do the seven splits
  in one call: the game's RAM as the handler leaves it after each split,
  t, v, w and fine X, R2/R3, the records with their keys and the hash as
  rt_ppu_write_2005_irq, rt_ppu_write_2006_irq and rt_mmc3_data_irq make
  them (each at its site's line from RT_SITE_DIRECT, the sites passed in
  `parallax_sites`; the frame's first write the general way, site_first),
  the MMC3 counter at the last split's line, the IRQs counted; then the
  handler's end (@last to @exit, the same code in parallax_batch).
  * **When**: the bands read scroll_x and scroll_dx, which the game's logic
    sets during the frame. Run at split 0's IRQ (line ~47) the batch read
    them before the logic and stage 3's parity failed (the bands at
    $039D-$039F off for 1600 frames). So split 0's IRQ only sets the
    counter for a later IRQ (each split's latch is known at split 0: only
    the handler's end changes ram_0398/ram_0399): the status bar's when the
    seven splits and it come before line 240 (px_lines), and then the
    batch runs at the start of that IRQ and enters irq_status_bar as its
    IRQ would (the counter clocked to its line); else the last split's
    IRQ. A deferral that does not come (another frame, another line) is
    dropped (px_defer_n, px_last). Stage 3's parity is clean: the splits'
    RAM work now comes no earlier than the NES's last split.
  * Cost: 26 lines a frame for the first version (a call per write), about
    20 now (inline lines and records, t computed once from the last
    PPUSCROLL value, the APU polled once a split); the IRQs a frame from
    eight to two.
  * Tried and left out: the template's slow list kinds 2 and 6 compiled as
    helper calls (TPL_HELP in bank $7E; checked against tpl_hx at every
    entry: equal) saved 0.9 points but moved the title wave's picture
    1203 (introcmp 1209 of 1210) and a stage 3 picture a frame later: the
    wave's rows depend on when the frame end takes the records.
  * Tried and left out: the title wave's batch (rt_wave) deferred the same
    way, to the IRQ of its last line (its lines read ram_0390, which the
    game's logic writes): introcmp 1207 of 1210 (1202, 1204 and 1206 lost),
    so there the NES reads the table before the logic writes it; the wave's
    pictures stay timing-sensitive (any change in the frame end's speed can
    move picture 1203), which is what holds back speed-ups of the shared
    paths (the templates, hw_map_pair) more than their gain.
  Stage 3 2P's window (W/lfwin.py, the idle loop left out) from 108.8% to
  101.2%; per logic frame (V/lfdist.py) the last 150 from 115% to 107%;
  bench lag-free stage 3 75.1 to 67.6, stage 3 2P 89.1 to 81.5 (lag 11.2%
  to 5.0%), the others the same (intro 57.1, attract 64.7, stage 2 76.7,
  stage 2 2P 83.9). The drift test's stage 3 2P from +126 to +17: still an
  expected failure. Per 100 logic frames (W/sdrift.py) it is +2 to logic
  frame 3100, then +13 in 3100-3200 (both players, five or six enemies:
  the burst the rest of the work has to go). stagecmp stage 3 1832 (1822), stage 3 2P 1827 (1823),
  stage 2 1947; introcmp 1210 of 1210. Old against new (O/imgcmp,
  oamcmp): stages 1, 2 2P, 5, attract and the intro identical; stage 3
  and 3 2P show about 50 fewer distinct pictures in 1500 frames (the bands'
  intermediate scrolls the per-split IRQs gave, which the NES pictures do
  not have: stagecmp matches more). The boot is one frame later (the drift
  test's offset +61, U/flips.py 64 frames without a new picture from 60 to
  1310, the same sequence shifted by one).
* **The title wave's records after the logic; the boot's lost vblank** (Y).
  * **What the NES shows**: on the lag-free NES (Mesen's 250 extra lines
    after the NMI) the NES NMI handler, whose logic (`loc_0EA294`, bank 14,
    called through update_palette_fade while fade_mode is set) writes the
    wave's table `ram_0390`-`ram_039F`, is done before the wave's first
    IRQ at line 10 in every frame (traced: the 16 writes at lines 260-285,
    the IRQs from line 10), so every line shows the table as that logic
    frame left it. On the SNES the NES NMI handler often starts late (after
    a long frame end, from FE_LATE) and the wave's first IRQ (line 5-23)
    came in the middle of its loop: rt_wave then read a half-written table
    (pairs of rows every 16 lines one phase behind). Whether it did
    depended on the frame end's speed: the template helpers below moved the
    loop's start from line 260 to 261 and lost picture 1203.
  * **Now** (ppu.asm `rt_wave`, `wave_recs`, `rt_wave_fix`; nmi.asm
    `rt_nes_nmi`): rt_wave does the IRQs' state at once (the counter, the
    PPU, the records' places and the shape's hash) and writes the records'
    values from the table at once only outside the NES NMI handler; in it,
    they are written when the handler returns (nmi_body), or by the frame
    end if it takes the records first (rt_frame_end calls rt_wave_fix
    before anything else). Records already taken or dropped (another
    split_epoch, fewer records) are left alone. The cost is moved, not
    doubled (a first version that wrote them twice cost 10 lines in those
    frames and lost three pictures of the plain build's intro).
  * Checked: introcmp 1210 of 1210 with the template helpers in too (they
    were 1209); the picture choice no longer depends on when the frame end
    takes the wave's records. The one place the frame end's speed still
    picks a picture is a full build that ends near the vblank's end: the
    late flush sends it if the transfers fit before line 261, else it comes
    a frame later and the next is dropped (stage 3, logic frame 1726: a
    full build from line 199 to 253, sent at 253; the template helpers end
    it at 254 and lose five stage 3 pictures, stagecmp 1827). That is a
    real deadline, not a timing artefact: speed-ups that shorten full
    builds only gain pictures; the helpers stay out until full builds have
    margin.
  * **The boot's lost vblank** (ppu.asm `rt_ppu_read_2002`,
    `rt_ppu_read_2002_y`, `status`): the read loaded rt_vbl, then cleared
    it; an NMI between the two (the NMI in the runtime: rt_vblank sets the
    flag and defers the rest) set the flag for nothing, and the reset
    handler's vblank wait lost that vblank. The parallax batch's commit
    changed how long the read takes, so the boot's second vblank wait hit
    the window: the boot one frame later (+61). Now bit 7 is read and
    cleared by one TRB. The boot back at +60 (the second logic frame at
    emulated frame 64 again), U/flips.py 63.
  Gates: make compare, make snes, the SNES tests (27 passed, 4 skipped, 1
  xfailed), parity 5 passed, bench unchanged (intro 57.1, attract 64.9,
  stage 2 76.8, stage 2 2P 84.1, stage 3 67.7, stage 3 2P 81.7), introcmp
  1210/1210, stagecmp stage 3 1832, stage 2 1948 (1947), stage 3 2P 1827;
  old against new (O/imgcmp, oamcmp) identical but for one more distinct
  title-wave picture in the stage 2 2P and stage 5 plays; stage 3 2P drift
  +15 (bsnes +15), still an expected failure.
* **Stage 2's surfing waves** (Y; the owner's report: a picture every
  two frames for runs of about 60 frames when foot soldiers jump out of the
  water). Reproduced by a new play, `stage2_wave` (plays.py: stage 2, one
  player, aim on, seed 24): from about 1850 logic frames into the play the
  waves bring up to 12 enemies and their splashes. The NES lags there too,
  and more: per 100 logic frames NES 37/37/43/32 lagged frames where the
  SNES has 34/35/28/32 (drift -3 to -228 over the play: the SNES ahead).
  So the report matches the NES itself; the target stays the lag-free NES,
  which does not lag there. Lag-free per logic frame (V/lfdist.py) the
  waves are 110-143% (stretches of 30-50 logic frames above 100%); in a
  window inside a wave (W/lfwin.py, logic frames 1966-2000 of the play)
  about 115% without the idle loop: the sprite loop `loop_n` 12.7,
  `hw_map_pair` 9.9 (+ push/pop 2.1), `rt_draw_pieces` 5.5, sort_draw_order
  3.6, rt_vblank 2.9, rt_bands 2.9, draw_objects 2.9, draw_metasprite 1.8,
  update_enemy_shadow 1.7, shadow_done_n 1.6. Covered now: bench.py's
  `stage2_wave` stretch (counted from 1850 logic frames in, bench.SKIP;
  `--frames 450`: lag-free 86.3% on average, the peaks above) and the
  drift test (passes: the SNES lags less than the NES). Getting the waves
  under 100% needs about 40 points at the peaks: the sprite path (per
  piece about 30 instructions in loop_n) and the far calls (47 remaps a
  frame in stage 3 2P, about 590 master cycles each) are where the time is.
* **The native draw_objects** (AA; snes/runtime/oam.asm `rt_draw_objects`,
  tools/snes/sprites.py, src/bank_1E.asm `snes_draw_objects`). Measured in
  a wave (W/lfwin.py, logic frames 1966-2000 of stage2_wave, the idle loop
  left out): the sprite path was 28.7% of a frame (draw_objects 2.9,
  sort_draw_order 3.6, draw_metasprite 1.8, rt_draw_pieces' setup 5.5,
  `loop_n` 12.7 at about 750 master cycles a piece, shadow_done 1.6, about
  14 objects and 60 pieces a logic frame). Now draw_objects' `jsr
  sort_draw_order` calls snes_draw_objects, which (unless zp_5D is set: set
  0 at $A000 only, never during play; then the NES code) calls
  rt_draw_objects for everything up to draw_objects' end (spr_pair_flush,
  rt_hide_rest, still the game's): sort_draw_order, the top slots, both
  passes over draw_order, the linked slots, each a transcript of the NES
  code with every RAM write in its order (draw_order's marks, zp_08-zp_1F,
  the counters). Per object (`obj_draw`, draw_metasprite's work): the set's
  pointer table and pair from tables, zp_10/11 and rt_spr_pair set as the
  SNES draw_metasprite sets them; then, for 8x16 sprites, not clipped, not
  player 2, every piece drawn and no more pieces than sprites left (zp_0C),
  the pieces are written by an unrolled loop entered by the count (Duff's
  device: piece i to the objects 8 i bytes on, nothing checked or counted
  per piece, about 380 master cycles a piece), anything else goes through
  rt_draw_pieces' general code as before. The data, built by sprites.py:
  * the pieces in the SNES's own form, at the metasprite's own CPU address
    (a metasprite's bytes are its own: no byte is read in two roles), in
    banks $97-$9A (view A or B, mirrored or not) and $9C-$9F (the same with
    bit 6 of the tiles set, for zp_1D bit 6): per piece the word X | Y << 8
    that the loop adds zp_0A | zp_09 << 8 to (Y less 5, the SNES's first
    line, and less 1 when X is negative: the carry out of X that every
    drawn piece with a negative offset has), then tile | attributes;
  * one 64 KB bank, $DB (TABLE_BANK, the whole of ROM bank 27), indexed by
    mirrored, table (set * 2 + the half) and sprite number * 2, all of what
    draw_metasprite reads or decides per object: the pointer (set 2's low
    table at ptrs_metasprites_2 - 2), the count, the pieces' bank, and the
    ranges of zp_09 (mod 256) and zp_0A for which every piece is drawn
    (zeros for a pointer that is no metasprite: never fast). (AD: one
    16-byte record per mirrored, set and number, below.)
  The 64 sprites used up: in the top slots and the passes rt_draw_objects
  returns with C set and snes_draw_objects ends as draw_metasprite's early
  return did (spr_pair_flush); in a linked loop that loop ends and its pair
  is mapped (`nat_flush`, hw_map_pair's stores), as on the NES. At the
  end the data bank and the JSL's return bank are rt_view_bank (a map in
  the loops changes the view). RUNTIME2 counts as the runtime for rt_nmi
  (an NMI there waits, as in bank $C0).
  * **sort_draw_order**: its bubble sort swaps equal entries too, so the
    order of equal obj_y depends on the passes (no stable sort or insertion
    order reproduces it: checked against random inputs); the transcript is
    as fast as the NES code (a copy of the keys or 16-bit entries made it
    slower: half the comparisons swap). But the result is a function of the
    slots found, in their order, and of the comparisons' outcomes: when the
    slots are the last sort's and the last result is still in descending
    order with the same equal neighbours, every comparison comes out as it
    did, and the last result is copied (sc_n, sc_slot, sc_out, sc_eq).
  * nat_begin's flags (oam_native, w_dirty, w_fresh) once per call: the
    buffer is drawn from 0, as the first object's draw or rt_hide_rest
    would set them. The next object's place in the buffer is kept
    (nf_obj, set again after the general code), and zp_0C and zp_1B are
    counted before the pieces are written.
  * **RUNTIME2** (snes/snes.cfg, tools/snes/mkrom.py): the runtime's bank
    $C0 had 600 bytes left; a second code area, segment CODE2, is the lower
    half of bank $DF (ROM offset $1F0000; runtime.bin is RUNTIME, VIEWTAIL,
    then RUNTIME2; bench.dma_starts and profile.runtime_labels know it).
    The ROM stays 2048 KB (banks 23-31 were free).
  OAM: the visible objects the same as before in every frame of every
  stretch of the old-against-new runs (O/oamcmp, imgcmp: stage 1, 2 2P, 3,
  3 2P, 5, the attract and the intro), but stage 5, where one more
  intermediate picture is shown (timing); in one OAM state of stage 2 2P
  and one of stage 5 the hidden objects' stale X bytes differ (the buffer
  a frame draws into: not shown). introcmp 1210 of 1210, stagecmp stage 3
  1832, stage 2 1949 (1948), stage 3 2P 1827, U/flips.py 63.
* **hw_map_pair without the NMI hold** (src/bank_1F.asm). The view
  (rt_view_bank) is written first, in one store, then R7/R6 (rt_prg): an
  interrupt returns into rt_view_bank with the data bank on it
  (VIEW_RETURN) and runs its handler there, so from that store on it sees
  the new view, before it the old one (this code is in bank 31, the same
  in every view); the NES NMI handler of a lagging frame, the only one
  that comes inside the game's logic, reads BANK_NUMBER_A000 of that view
  and maps it again at its end (update_sound_lagged), leaving rt_prg as the
  view says, and the stores after it write the same values. So no PHP/SEI
  and no bit 7 in rt_bank_select (hw_sound_bank keeps its own); the view
  comes from a 256-entry rt_pair_bank by R7 (no AND); bank_select_copy is
  written before rt_bank_select (an IRQ handler writes the copy back to the
  select). push_bank_pair jumps to `hw_push_pair` (the push in bank 31, then
  hw_map_pair; B is used as a scratch register there). About 450 master
  cycles a call (from 600): in a wave 59 calls a logic frame, 9.9% to
  7.6%, and the push 1.3% to 1.2%. Tried in thought and left: a far call
  through the runtime with inline parameters (the target and the pair after
  a JSR in the veneer, the pop as the callee's return address) saves the
  veneer's own steps only (about 200 master cycles a call, 1.5 points in a
  wave), and the view switch itself (the PB change for the RTS) and the
  NES-visible bookkeeping (bank_stack, rt_prg, bank_select_copy) are most
  of what is left: 40% of the far calls in a wave are dispatch_enemy and
  update_enemy_common from bank 1 to bank 2/3 and back, two round trips per
  enemy with nothing in between that a lazy view could skip (the caller's
  code is in the pair window).
* **Where it stands** (AA): bench lag-free, intro 57.1 to 57.2, attract
  65.0 to 62.3, stage 2 76.8 to 73.0, stage 2 2P 84.1 to 79.3, stage 3
  67.7 to 66.4, stage 3 2P 81.7 to 79.7, stage2_wave (450 logic frames)
  86.3 to 80.9. In the wave's window (W/lfwin.py, 1966-2000) 115.2% to
  106.0%; per logic frame over the stretch (V/lfdist.py) the peak from
  143.4% to 136.2%, the highest 10-frame mean from 128 to 115, frames above
  100%: 153 of 449 to 118, above 110%: 113 to 43. Stage 3 2P's burst
  (logic frames 1300-1500 of its stretch, lfwin) 105.7% to 100.6%. The
  drift test's stage 3 2P passes now (at most +3, its tolerance, at logic
  frame 3082 before the sort's cache; W/sdrift.py -1 at 3200 where it was
  +14, bsnes the same): no longer an expected failure. The waves are still
  above 100% at their peaks: of the 106.0% in the window, the sprite path is
  now about 20 (obj_draw and its fast part 7.2, the pieces 6, the NES loops'
  transcript 3.7, the sort 2.7: the cache hits few frames in a wave, where
  the enemies' order changes), the far calls about 9.6, the runtime's PPU,
  IRQ and vblank work about 25 and the game's own logic (banks 1, 3, $0E
  ...) about 35; what is left at the peaks grows with the enemies' count in
  the game's own code.
* **The enemies' far calls** (AB; src/bank_1E.asm, in draw_metasprite's
  spare NES space). Counted per logic frame over stage2_wave's stretch
  (AA/cnt.py): 58 hw_map_pair calls, 27 push/pop pairs; dispatch_enemy and
  far_update_enemy_common 6.7 round trips each to banks 2/3, far_get_bg_collision
  5.8 to the map's pair. Two of them go now without a view switch:
  * `snes_enemy_handlers`: update_enemies' `jsr dispatch_enemy` ... `jsr
    far_update_enemy_common` (bank 1, 22 bytes) is one call; for types 1-$4F
    (but state 0 of types 5 and up, start_enemy_entrance in banks 0/1)
    banks 2/3 are pushed once, the handler runs, bank 1's test is done in
    bank 30, update_enemy_common runs, one pop. The NES pops after the
    handler and pushes again for the common part: the same RAM in the end
    (the second push writes bank_stack the same byte, bank_select_copy $46
    either way); A, Y and the flags at both calls and at the end as the NES
    leaves them (Y $46, A = R7 + 1 with the ADC's flags; the skip path A 0,
    C set). Other types go through the NES code as before.
  * `snes_far_bg_collision`: get_bg_collision and what it calls are bank 30
    code that reads the map pair only by (zp),Y (map_screens, the block
    grid, map_blocks, map_tile_collision). So the data bank is set to the
    map pair's view mirrored in banks $00-$3F (HiROM: the same ROM; VIEW_RETURN
    leaves a data bank below $80 alone, so an interrupt in between does not
    put it back on rt_view_bank), the view stays, and bank_stack,
    bank_stack_depth and the registers are as the NES push and pop leave
    them (the pop is the NES's, a view switch to the same view). One
    difference: a lagging frame's NMI handler inside reads BANK_NUMBER_A000
    of the caller's pair into zp_F0 (a scratch byte it then maps back),
    as for spr_pair_flush. In the waves the map has no collision map
    (bg_collision_no_map), so the call was almost all far-call cost.
  Now 30 hw_map_pair calls a logic frame over the stretch. stage2_wave
  (V/lfdist.py, 449 logic frames): mean 83.1 to 81.7, peak 136.2% to
  132.2%, frames above 100%: 118 to 104, above 110%: 43 to 26, the highest
  10-frame mean 115 to 111; bench (lagfree_profile) 80.9 to 79.4. Parity:
  the 5 tests pass; stage3_2p and stage2_wave at 3000 frames the same as
  before (stage3_2p's two residuals, $0009/$001E from 3480, are there
  without this change too). Stage 3 2P's drift: with the enemy part alone
  +5 at logic frame 3198 (one more lagged frame at 3098: the burst sits at
  100% lag-free, where a shift of the frame's phase picks the frames that
  lag; the logic is the same), with both -2 at 3200 (W/sdrift.py, at most
  +1; bsnes the same). Bench lag-free: intro 57.2, attract 62.3 to 61.5,
  stage 2 73.0 to 72.1, stage 2 2P 79.3 to 78.3, stage 3 66.4, stage 3 2P
  79.7 to 79.4, stage2_wave 80.9 to 79.4. Pictures and OAM against the
  last round's (O/imgcmp, oamcmp, 7 plays) identical; introcmp 1210/1210,
  stagecmp 1832/1949/1827, U/flips.py 63.
* **The enemies' loop without a view switch per enemy** (AC;
  src/bank_1F.asm `snes_enemy_loop`, snes/runtime/enemy.asm). update_enemies'
  loop over the slots 7-0 runs from bank 31 (bank 1 jumps there after its
  first part; bank 1's slot code ends at its rts, once per slot, in the
  SNES build). Banks 2/3 are pushed for the first slot whose handler runs
  (types 1-$4F, not state 0 of types 5 and up: snes_enemy_handlers' fast
  part) and stay mapped across the slots, with bank_stack and
  bank_stack_depth as the NES push leaves them (during a handler they are
  the NES's exactly), until a slot needs bank 1's own code (a boss: bank
  1's far_update_boss, update_boss_flash, update_enemy_shadow, loc_01DA82;
  types $C0 and up: loc_01DB7F; the NES dispatch, types $50-$BF or state
  0: snes_enemy_handlers, update_enemy_shadow, loc_01DA4E) or the loop
  ends: then the NES pop (registers kept). Bank 1's work around the handler
  (the timers and the type's checks; update_enemy_shadow and loc_01DA4E to
  the slot's end) is the runtime's transcript (RUNTIME2: rt_enemy_pre,
  rt_enemy_post), every RAM write in its order. tbl_enemy_types is bank 1's
  data: with banks 2/3 mapped it is read in bank 1's view mirrored in banks
  $00-$3F (the first try read bank 3's bytes there: parity caught it at
  stage 2's logic frame 2036). One difference in between, as for
  snes_far_bg_collision: a lagging frame's NMI handler between two slots
  reads BANK_NUMBER_A000 of banks 2/3's view (zp_F0). tools/snes/profile.py
  knows the module. Measured: stage2_wave (V/lfdist.py, 449 logic frames)
  peak 132.2% to 130.9%, frames above 100%: 104 to 96, above 110%: 26 to
  21, the highest 10-frame mean 111 to 110, mean 81.7 to 81.6; bench
  lag-free: stage2_wave 79.4 (the same), and a little more elsewhere, where
  few slots run a handler and the per-slot calls cost more than the switches
  saved: attract 61.5 to 61.8, stage 2 72.1 to 72.2, stage 2 2P 78.3 to
  78.5, stage 3 66.4 to 66.7, stage 3 2P 79.4 to 79.8 (its drift test
  passes: W/sdrift.py at most +1, -1 at 3200, bsnes the same). In the
  window of logic frames 115-150 (W/lfwin.py, a first version with one more
  JSR per slot) the work less the idle loop 102.0 to 101.3. Small: the view
  switches saved (hw_map_pair 3.7% to 3.2% over the stretch, the push and
  the pop) are about what the transcripts cost more than bank 1's code (a
  JSL and RTL each, the class's dispatch in bank 31).
  **A transcript is no faster than the NES code it copies**: the views and
  RUNTIME2 are both FastROM, the RAM the same WRAM, so a native routine
  pays only where it does less (16-bit work, skipped checks, no remaps).
  Bank 3's movement set (compute_enemy_next_x/y, apply_enemy_z_velocity,
  set_enemy_attack_box: 3.4 points in the window, 30-40 instructions a
  call, 8-bit adds of bytes 8 apart) and bank 1's per-slot checks (now
  about 2.8 points: rt_enemy_pre 1.5, shadow 1.5 less, tail 1.1, in the
  window) have little of that to offer: rewritten at their best they would
  give perhaps 2-3 points of the 30 the peaks need. In the window the
  runtime is 61 of 101 points (the sprite path about 20, the bands, PPU
  writes, IRQ and vblank work about 25): that is where the peaks are.
* **Stage 3 2P's residual** (`$0009`, `$001E` from logic frame 3480,
  SNES_PARITY_PLAYS=stage3_2p): one logic frame only (AC/pdiff2.py, 3478-3484:
  only 3480 differs), the last object's zp_09 and zp_1E as draw_objects
  leaves them: NES $8C/$FA, SNES $8D/$F9; their sum (obj_y, $86) the same,
  zp_1E = obj_z - sprite_wave_y one less: another object of the same obj_y
  drawn last, or the same one cut off at another point (the 64 sprites used
  up). No RAM but these two scratch bytes differs, before or after; the
  objects drawn in that frame are not compared (OAM is not RAM). Not found
  yet: a trace of rt_draw_objects at that frame against the NES
  draw_objects' (slot by slot, zp_0C) would say which.
* **The waves' peaks, measured per logic frame** (AD; scratch AD/lfdtop.py:
  V/lfdist's overclocked run with the work charged per instruction, summed
  over the logic frames above 100% and printed per frame for the worst).
  At 564ae57 stage2_wave's 96 frames above 100% averaged 106.7%: the
  runtime 62.3 points, the game 44. What the peak frames add to an average
  one is the sprite path (about +9: the sort, obj_draw and its fast part,
  order) and the game's enemy code; about 30 points of the runtime are the
  same in every frame of the stage (the vblank's DMAs, the bands, the
  NMI handler's PPU writes, split_rec, the frame end, the far calls, the
  APU), so a cut there lowers the peaks as much as the average. Calls per
  logic frame (AD/calls.py: the JSR/JSL sites counted into given labels):
  start_irq_splits makes 15 runtime calls a frame (10 PPUADDR writes for
  the MMC3's A12, which the model does not clock by), set_scroll 7,
  disable_nmi_and_rendering 4, each about 500 master cycles with its stub.
* **start_irq_splits and disable_nmi_and_rendering in one call each**
  (ppu.asm `rt_start_splits`, `rt_disable_nmi_rendering`; src/bank_1F.asm,
  the SNES build). When none of the writes would keep a record (no split,
  not in the game's IRQ handler) and the IRQ registers would take their
  IRQ_FAST way, the runtime's state is set as the writes leave it: t, v and
  the toggle 0, fine X 0, the vblank flag read and cleared, the counter's
  latch irq_first_line with its reload asked; the PPUADDR writes' APU polls
  are kept (once each, only when a packet is on its way: at the NMI's start
  the last frame's packet often is). Z clear: the NES code makes the writes
  as before. The registers and flags as the NES code leaves them (X 0, Y
  $10, A irq_first_line and its N/Z; Y 0, A ppu_mask_copy & $E7). The
  same for set_scroll was tried and left out: S/stagecmp's stage 2 lost one
  picture (logic frame 1653, a lag frame of the overclocked run at 1654),
  though bench, introcmp and the drift test were fine with it (0.5 points
  more in the waves).
* **The sprites' records** (tools/snes/sprites.py `table_bank`, oam.asm
  obj_draw, fast): TABLE_BANK holds one 16-byte record per (mirrored, set,
  sprite number): the pointer, both visible ranges, the count, both pieces'
  banks, n * 2, n * 4, the pair and n * 8, at (m * $400 + set * $100 +
  number) * 16, so obj_draw makes one index (16 bits, by set_r and the
  number) and the fast part reads what it adds instead of working it out.
  The three OAM buffers are in the low WRAM now ($7E:17E0, $1A00, $1C20;
  RT_OAM's .assert: above the runtime's RAM, also the test build's, and
  below the private stack's room: at most about 100 bytes of it are used
  in the plays): the fast pieces (FAST_PIECE) and the shadow loops write
  them absolute from the pieces' banks, 4 bytes fewer a piece. Small:
  most of an object's cost is the NES's own state (zp_08-zp_1F, the
  counts, the pair) that must end as the NES leaves it.
* **sort_order's passes unrolled** (oam.asm `sn_net`): the bubble sort's
  comparisons at fixed positions of draw_order (zero page), entered for the
  count, each pass jumping to the next one's first comparison (sn_tab_p):
  no loop counters, and a swap is two stores (the slots are in X and Y for
  the compare). The result must be the NES's exactly, and with equal obj_y
  it depends on every comparison (from 9 objects on every wave frame has
  equal ones: AD/ties.py), so the comparisons stay. About 40% of the
  sort's loop; at the worst frame still 4 points (14 objects, 91
  comparisons).
* **order's second pass** (oam.asm): the first pass keeps each slot's zp_0A
  and whether it is on the screen (or_x, or_off); the second takes them
  (zp_0A still written for every slot it looks at, as the NES's).
  **The bands' values unrolled** (ppu.asm bands_values, BV_BAND): one block
  per band, entered by the records' count, no loop counters.
* **Where it stands** (AD): stage2_wave per logic frame (AD/lfdtop.py, 449
  frames) mean 81.6 to 77.2, peak 130.9% to 124.5%, frames above 100%: 96
  to 50, above 110%: 21 to 7. Bench lag-free: intro 57.2 to 53.9, attract
  61.8 to 57.6, stage 2 72.2 to 68.0, stage 2 2P 78.5 to 74.3,
  stage 3 66.7 to 62.7, stage 3 2P 79.8 to 75.7, stage2_wave 79.4 to
  75.0. The worst frame (logic frame 132 of the stretch, 124.5%) is a
  spawn: hw_map_pair 5.2 points (about 40 view switches), the sort 4.1, the
  OBJ CHR blocks of the new enemies (obj_set, obj_block, mmc3_data,
  obj_score about 5), objects through the general loop (loop_n,
  rt_draw_pieces 2.6). Still not below 100% at the peaks: the drift test
  does not assert the waves' lag-free behaviour yet. Pictures against
  AC's round (O/imgcmp, 7 plays) identical; OAM the same visible objects
  (stage 2 2P and stage 5: one more intermediate OAM state, its hidden
  objects' stale bytes); introcmp 1210/1210, stagecmp 1832/1949/1827,
  U/flips.py 62; the drift test's stage 3 2P at most +1 (snes9x and bsnes;
  from 3100 the SNES lags less than the NES: -7 at 3200).
* **The bubble sort's order of equal obj_y, exactly** (AE; scratch
  AE/b2.py, b3.py). sort_draw_order makes n - 1 passes p = 0 .. n - 2, each
  comparing x = n - 1 down to p + 1 and swapping when obj_y at x is not
  below the one at x - 1. Each pass carries to position p the rightmost of
  the largest keys, and an element moves right only when the largest key
  to its right jumps over it, one per pass; from that:
  * the order of the elements of a key v depends only on the elements of
    keys >= v (those below never jump over them);
  * the result is what this gives: take the input from its end to its
    start; put each element after the others of its key, and turn every
    group of a lower key by one (its first element to its end). So the
    highest key comes out in the reverse of the input order, and a lower
    key's group turns once for every higher element to the left of its
    members;
  * two equal keys (a2 the higher slot, the earlier of the two in the
    input, which is the slots from 15 down; c the elements above them):
    with L the elements of the c whose slot is above a2's, a2 comes first
    when L is odd, else the other one.
  Checked against the NES's loop (a transcript in Python) on 4 million
  random inputs with ties (none differ), and an implementation of it
  (keys obj_y << 8 | slot kept sorted from call to call by insertion, the
  pairs put in order, three equal by the NES's passes) against sn_net on
  random inputs in the runtime itself (a test build with `-D
  SORT_SELFTEST`, scratch AE/st2.py and AE/oam_v3.asm: about 1.1 million
  over three versions of it, none differ).
  Not kept: in stage2_wave sort_order cost 1.27% of a frame (its find
  loop over the 16 slots alone is about 0.6, the last result reused in
  264 of 449 calls, the passes 0.32) and the new one 1.54. The slots found
  change in about 100 calls (spawns, objects shown or hidden): there the
  passes (55 comparisons for 11 objects, about 1100 CPU cycles) are about
  what an insertion from the last order and the pairs' counts cost, and
  less where many objects are new at once (logic frame 36 of the stretch:
  5.3 points by insertion, the passes' worst case is better than an
  insertion's from the slots' order). The model stays useful for a sort
  that must reproduce the NES's order (an O(n log n) sort plus the pairs'
  rule) where the comparisons cost more than here.
* **The OBJ sets' images** (split.inc obj_set; AE): the scores of the
  three images and the four blocks' checks inline (no obj_score and no
  obj_block call for a block the image holds already: obj_block only
  loads), and first the free image that holds all four blocks, which is
  the one the scores pick (the first best), with nothing to load. The
  images, the queue and obj_block's scratch bytes are left as before
  (test_snes_oam_chr). Small: a spawn's new set needs its blocks loaded,
  the scores are computed then; at stage2_wave's worst frame (logic frame
  132) obj_set, obj_score and obj_block 3.6 points to 1.95. row_dirty,
  row_clean and row_bit (vblank.asm, called from nowhere) removed for the
  room in bank $C0. assign_obj's test of every frame (the same sets as
  its last full pass, each whole in its image) no longer reads the images:
  only obj_set's passes change obj_slot and the OBJ sets' cfg_slot, so a
  pass that deferred no block (ao_ok, cleared by obj_block's deferral but
  for bank $FF, whose mark the old test took for the bank) leaves them
  whole until the next one: 0.55% of a frame to 0.34 in stage2_wave.
* **The drift test from its lowest point** (tests/test_snes_drift.py):
  besides the growth since the boot, the drift may not grow by more than
  TOLERANCE from its lowest point so far, so that where the NES lags more
  than the SNES (stage 2 in two players: -109 by the end of its 1500 logic
  frames, the waves -373, stage 3 in two players -54) the SNES cannot lose
  those frames back where the NES does not lag. At 859b162 every play is
  at most +2 from its lowest (the stage start's load, logic frame 1381 or
  1394).
* **Where it stands** (AE): stage2_wave per logic frame (AD/lfdtop.py,
  449 frames) mean 77.2 to 76.9, peak 124.5% to 123.3% (logic frame 132,
  the spawn), frames above 100%: 50 to 46, above 110%: 7. Bench lag-free:
  intro 53.9 to 53.6, attract 57.6 to 57.4, stage 2 68.0 to 67.7, stage 2
  2P 74.3 to 73.9, stage 3 62.7 to 62.2, stage 3 2P 75.7 to 75.1,
  stage2_wave 75.0 to 74.7. Pictures and OAM against AD's round
  (O/imgcmp, oamcmp, 7 plays) identical; introcmp 1210/1210, stagecmp
  1832/1949/1827, U/flips.py 62; the drift test's stage 3 2P at most +1
  (snes9x, bsnes).
  The waves' peaks stay above 100%: of frame 132's 123 points the
  runtime's per-frame work (the vblank, the bands and their records, the
  NMI handler's writes, the frame end, the APU) is about 30, the far calls
  5, the sprite path about 20 (the sort 4: the find over 16 slots and the
  NES's passes after a spawn), the game's own code about 45.
* **The sound driver's share** (AF; scratch AF/sndshare.py, section 6):
  6.9% of a frame on average in stage2_wave, 8.7 in the frames above 100%,
  14.1 of logic frame 132's 123.3 (notes and effects starting; frame
  420: 18.7). Without it 11 frames would be above 100% instead of 46, none
  above 110%, the peak about 109%: the SPC700 driver (section 6, its design)
  is now the largest single cut left, ahead of the generic ones below.
* **The sound driver's multiplications** (src/bank_1A.asm set_note_length,
  scale_by_timer, the SNES build; snes/runtime/apu.asm rt_note_length,
  rt_scale_by_timer): the length loop (one add per unit, up to 16) and
  scale_by_timer's (up to 256) by the multiplier, under SEI (the IRQ
  handler's division shares RDMPY), the RAM as the loops leave it
  (sound_temp 0, sound_save_x the product's high byte >> 4; 0 as 256).
  The NES sizes kept (bank 26's addresses the same). Small: at logic frame
  132 1.55 points to about 0.9 (the JSL and the SEI cost back part of it);
  stage2_wave peak 123.3% to 122.8%, frames above 100%: 46 to 44, above
  110%: 7, mean 76.9 to 76.8. Bench lag-free: intro 53.6, attract 57.4,
  stage 2 67.7 to 67.6, stage 2 2P 73.9 to 73.8, stage 3 62.2 to 62.1,
  stage 3 2P 75.1, stage2_wave 74.7 to 74.6. Pictures and OAM against AE's
  round (O/imgcmp, oamcmp, 7 plays) identical; introcmp 1210/1210,
  stagecmp 1832/1949/1827, U/flips.py 62; the drift test's stage 3 2P the
  same as AE's (snes9x, bsnes); the parity tests pass.
  Tried and left out: hw_sound_bank's view through a table per R6 kept for
  the last R7 (0.80 to 0.77 points: the JSL costs what the index's
  arithmetic did; most of the routine is its fast path, 5 calls a frame);
  `hide_blocks` only between the old and the new count: 0.68 points on
  average but 0.04 in the frames above 100% (the peaks draw most objects),
  so no help where it is needed. rt_bands in the waves, measured per
  instruction: 2.8 points, of which bands_values' 13-14 blocks about 1.9
  (0.13 a band) and the PPU state at the end about 0.5; the bands as HDMA
  values with no records would save most of the 1.9 and tpl_apply's band
  entries (about 0.5), not more: about 2 points, for a change of the
  template's entries (kind 1 values from the band state, not from records)
  and of the full build's input.
* **The water bands as HDMA values** (AG; ppu.asm `bands_defer`,
  `rt_bands_flush`, `rt_tpl_bands`, `rt_tpl_band_set`, `rt_bands_keep`;
  split.inc `tpl_band_run`). When rt_bands reuses the last frame's
  headers (its fast path), it no longer writes the records' values: it
  keeps the band state the bands' writes read, $039E-$03B9 (X and PPUCTRL
  of the 14 bands, 14 word copies) and the PPU's coarse X before the first
  band (bd_snap), and marks the values deferred (bd_pend, bd_epoch: this
  frame's split_epoch). A template whose band records are each the source
  of one scroll entry, in their order, 5 bytes apart (tpl_band_run, at the
  compile after a full build, from the frame's bands as rt_bands_keep saw
  them before the build's window lets the next frame's IRQs in) keeps them
  out of its compiled code (TPL_CODE) and in TPL_BAND (records, a key of
  the first record and band, where its entries end, the block to enter):
  tpl_apply writes their HOFS from the kept state, two values per band in
  one unrolled block (8-bit: the nametable bit to both entries' high bytes,
  X to the second's low byte, its fine X over the coarse X before it to the
  first's), when the frame's bands are the template's (bc_key, bc_n);
  otherwise from the records, as the compiled code did. Whatever else reads
  the records gets their values first (rt_bands_flush, from the kept
  state): a full build (tpl_check's @new after tpl_other, @new_bad), a
  template without band entries (its code reads them), a kind 6 entry after
  the bands (tpl_hx reads back; bd_pend tested first, so the scenes with
  many kind 2 and 6 entries pay one load), a second rt_bands call in the
  frame. The state is kept, not read at the frame's end, because other
  code writes it after the bands' IRQ in the same frame (the area's end in
  bank 8 clears $0390-$03BF; banks 4, $0A, $0B, $0E use parts of it). The
  template's other kind 1 entries keep their compiled code.
  Also: bands_done's t from a table (bt_t: X's bits from both PPUSCROLL
  writes); tpl_start_bytes's three words inline in a split.
  Measured per instruction (AG/pcsave.py, stage2_wave): the bands' work
  3.4 points to 2.6 (the values and the WRAM code 2.5 to 1.8; the state's
  copy 0.4 of it), the template's start check 0.5 to 0.2. stage2_wave per
  logic frame (AD/lfdtop.py, 449 frames) mean 76.8 to 75.8, peak 122.7% to
  121.8%, frames above 100%: 44 to 36, above 110%: 7 to 5. Bench lag-free:
  intro 53.6 to 53.4, attract 57.4 to 57.1, stage 2 67.6 to 66.6, stage 2
  2P 73.8 to 72.8, stage 3 62.1 to 62.0, stage 3 2P 75.1 to 74.9,
  stage2_wave 74.6 to 73.6. Pictures and OAM against AF's round
  (O/imgcmp, oamcmp, 7 plays) identical, and
  stage2_wave's pictures per emulated frame (450 logic frames) identical;
  introcmp 1210/1210, stagecmp 1832/1949/1827, U/flips.py 62; the drift
  test's stage 3 2P the same as AF's (snes9x, bsnes).
  Tried and left out:
  * `tpl_apply_obj` without its work when nothing changed (the template's
    last apply at the same assign_obj full pass, ao_ok, the start's R2-R5
    the same: 0.52% of a frame to 0.29 on average, 0.42 in the frames
    above 100%, where spawns change the sets): S/stagecmp's stage 2 lost
    the picture of logic frame 1653 (the "SCENE" card's last fade step,
    shown for one frame), the one set_scroll's version lost in AD's round:
    with the frame's end a little faster the overclocked SNES shows logic
    frame 1654's objects at that vblank and keeps the last HDMA buffer
    (AG/scdump.py: the OBJ state the same, the OAM one frame ahead). A
    timing point any speed-up of the frame's end can move; not understood
    yet.
  * A combined far call (push, map, call, pop, map in one runtime call,
    the target and the pair inline after a JSR): reading the parameters
    ((1,s),y twice, the return address rewritten for the target's RTS)
    costs more than the stubs it saves (push_bank_pair_NN's LDA/BNE and
    JMP, pop_bank_pair's JMP: about 10 CPU cycles a round trip). Veneers
    calling hw_push_pair and a bank-31 pop directly save those 10 cycles
    (about 0.2 points for the 9 round trips every frame makes:
    update_players, update_hud, update_aux_objects, spawn_stage_objects,
    dispatch_stage_object, check_object_hits, animate_enemies,
    update_enemy_common, sub_1E858D), but need 11 bytes where the NES
    veneers have 9. hw_map_pair itself is about 70 CPU cycles: the view
    switch (PHA, PLB, PHA, PEA, RTL: 21) and the NES-visible state
    (bank_select_copy, the MMC3 shadows, A and the flags as the NES's ADC
    leaves them) are most of it.
* **Where it stands** (AG): stage2_wave per logic frame mean 75.8, peak
  121.8% (logic frame 132, the spawn), 36 frames above 100%, 5 above 110%;
  without the sound driver (AF/sndshare.py) 9 frames would be above 100%,
  none above 110%, the peak about 108%. In the frames above 100% the
  runtime is about 61 points: the sprite path (obj_draw, fast and its
  pieces, order, the sort: about 15), the vblank's transfers (3.9), the far
  calls (hw_map_pair and the push and pop, 5), the enemies' loop and
  transcripts (5), split_rec (1.5), the frame end (1.4), the bands (2.6).
* **Next** (not done): the chains of full builds after a screen load
  (T's (a) and (b): the other buffer's template copied, the start's mask
  and CHR as partial paths); the post-load vblank (60 rows, about 3840
  bytes, so rt_vblank runs about 28 lines and the NES NMI handler starts
  at line 2: the box scenes' +1 comes from there, at 917 or at 1029
  depending on the timing; in a forced blank the rows could go at once);
  the NES NMI handler's prologue through the runtime (the box scenes'
  queue: 26 lines for two palette strings and four empty strings, fq_put's
  palette loop ~270 master cycles a byte, and rt_ppu_write_2000/2006 for
  every entry). Stage 3 in two players
  (about 101% lag-free in its burst since AA's round: the far calls' remaps
  (6%), the slow template list's kinds 2 and 6 (tpl_hx: a
  scan back per kind 6 entry, about 1700 master cycles an entry: compiled
  as the kind 1 entries are), split_rec for rt_set_chr's records, the band
  lines' moves as a patch of the line counts (the full builds left: 0.05 a
  frame, about 30% of a frame each)). Stage 2 2P and the waves (AD's numbers,
  at their worst frame): the spawn frames' OBJ CHR blocks (about 5 points:
  obj_set, obj_block, mmc3_data, obj_score), the far calls (hw_map_pair 3.7
  on average in the peaks, 5.2 at the worst; about 10 far calls a frame are
  the same in every frame: update_players, update_hud, update_aux_objects,
  spawn_stage_objects, check_object_hits, animate_enemies ...), the sort's
  comparisons (an exact model of the bubble sort's order of equal obj_y
  without comparing every pair would cut most of its 4 points), the
  bands' values (done in AG's round: their remaining 2.6 points are the
  state's copy, the blocks and rt_bands' end), the per-object state of draw_objects
  (obj_draw, fast, order, slot_vars: about 1100 master cycles an object
  besides the pieces), the game's own enemy logic (banks 1 and 3);
  set_scroll's writes in one call (above: its picture at stage 2's 1653
  first). Then
  bsnes against snes9x at lines 190-191. (The right-edge scroll column: done,
  9.4.)

### 9.3 The split (2027-01)

The port moved from tmnt3-disassembly (up to 01dad04) to its own
repository, tmnt3-snes, with its history; the disassembly keeps no SNES
code. Its 59 SNES conditionals (`.ifdef`/`.ifndef SNES`, and one
`.elseif .defined(SNES)` in a VERIFY chain) in banks 0, 1, 12, 26, 30 and
31, `main.asm` and `nes.inc` became the 45 label-anchored hunks of
`snes/patches/`, and `hw.inc`'s SNES half `snes/include/hw.inc` (README:
Patches). The first
build from a hook-free disassembly was compared with 01dad04's
(`tools/snes/romcmp.py`): the same 2 MB but for the build id at
`$7FE0-$7FFF` (now this repository's commit) and the header checksum
words (`$FFDC-$FFDF` of each of the 17 views' banks), which follow from
it. So every gate passed at 01dad04 holds for it.

### 9.4 The right-edge scroll column: a deliberate difference from the NES

**What the NES shows.** While a stage scrolls, a strip up to 7 pixels wide at
the right edge has wrong tiles, then wrong colours. Between two tiles the
picture needs 33 columns and the nametable has 32 (horizontal mirroring: the
second nametable is below), so the column entering at the right is the one
leaving at the left, which the game hides (PPUMASK bits 1 and 2). Two causes,
both the original's, by the camera's X:

| X mod 16 | the entering column | why |
|---|---|---|
| 1-3, 9-11 | the tiles of the column 256 pixels to the left | `draw_map_column` is asked for when X mod 8 reaches 4 (`scroll_camera`, `map_edge_offsets`: X + 252) |
| 4-7 | its tiles, in the palettes of that other column | the attribute bytes (blocks of 16 pixels) are asked for at X mod 16 = 8 (X + 256) |
| 8, 12-15, 0 | right | |

`tools/snes/edge.py` reads what the picture was drawn from in every emulated
frame (the scroll in the HDMA tables and the tilemap in VRAM; the nametables
in Mesen) and compares the edge with the area's map (`map_screens`,
`map_blocks`, `map_block_attrs`). In 40-85% of the frames between two tiles
of every stage that scrolls, the NES's edge has a wrong cell, and the port's had
the same ones in the same columns: nothing of it was the port's (no column a
frame late, at normal speed or overclocked). Which scenes scroll:

* stages 1 and 3-8 and the attract demo: to the right, one pixel a frame.
  Nothing in the game scrolls to the left but the debug pause menu's free
  scroll (`debug_free_scroll`, 4 pixels a frame in every direction), which has
  the same strip.
* stage 2 and its waves: the camera stands still, `irq_scroll_bands` scrolls
  bands of a picture that is all in the nametable and repeats every 256
  pixels: no column is written. The same for stage 3's parallax bands, the
  intro's sliding pictures, the area intros.
* vertically: a new row enters below the status bar's split (204 lines
  under the top), and at the top under the 6 lines the SNES's picture
  leaves out: nothing shows.

**The fix** (`snes/runtime/edge.asm`; `edge_queue`, vblank.asm). The map is
known long before, and a SNES tilemap word has its own palette. Once a frame
`update_map_drawing` (bank 30, with the map's banks mapped) calls `rt_edge`:
it keeps the column of the picture's last pixel for the camera the next NMI
will show, at least 28 tilemap words (tile and palette) from the top row,
built from the map, and builds the next one ahead, one block (4 rows) a frame. `rt_frame_end` queues
the column after the tilemap rows (28 words down the tilemap, VMAIN $81, in
two transfers when it crosses the nametables), when it is new, when the top
row moved, and when rows were sent this frame (they come from the nametable
shadow, where the column is still the NES's). The words go to the place of
the column the window hides, so nothing else in the picture changes, and no
wider tilemap is needed. It works in any direction and for any scroll below 8
pixels a frame.

The game does not see it: RAM, the nametable shadow (`RT_TILEMAP`, `RT_ATTR`),
PPUDATA reads and every write are the NES's. Once the game has written the
column, the shadow holds the same words; if it drew something else over the
column meanwhile (`draw_map_block`, a broken wall: `e_alt`, set by
`rt_flush_queue`), or the camera went left (the place is then the column that
enters at the left), the rows that differ are sent again when the column
leaves the edge (`edge_left`). Until then, for the 7 pixels of entering, such
a change is not seen; that is the one thing it can show late.
A frame with the picture off ends it until a map is scrolled again, so no
other scene is touched.

It is not an option of the build: the port's picture differs from the NES's
here on purpose, in the last 8 pixels of a scrolling stage and nowhere else
(a comparison with the NES's pictures has to leave those columns out).

**What it saves.** The game's own writes of the column used to send all 28
rows (1792 bytes of DMA, 4% of a frame) for 28 tiles, and as many again, with
their palettes computed, for its attribute bytes, every 16 pixels. When VRAM
has the column already, `rt_flush_queue` takes the tiles and the attributes
into the shadow without sending a row (`fq_edge`, `edge_attr`): only for the
map's 28 tiles at the place and the row the column was sent to (`e_sent`,
`e_sent_at`), and for an attribute byte of which only the column's pair
changes. Any other write sends its rows as before.

**Checked** against 9eaeaa5 (the build before), VERIFY builds, overclocked,
logic frame by logic frame: the RAM the same but for the stack page (stages 1
and 3, the waves: 10500 frames); the pictures the same in X 0-247 (the intro
and attract, stages 1-8, stages 2 and 3 in two players: 43000 frames) but for
two frames of stage 3 in two players (one picture shown a frame later); in X
248-255, 5100 frames differ. Against the NES, as many pictures match in X 0-247
as before. The edge's cells are the map's in every frame of every play of the
scan, and in the debug free scroll in every direction (the rest of its
pictures the same too). `tests/test_snes_edge.py` keeps it: three plays, the
attract demo, the free scroll, a tile drawn over the entering column.

Cost (bench.py, lag-free, which reads within 0.3): stage 2 62.6% to 62.7%, its
waves 71.7% both, stage 3 59.4% both, stage 5 (which scrolls the most) 51.3%
to 51.6%. At normal speed stage 3 shows 1272 new pictures in 1948 frames (1265
before), in two players 1021 in 1769 (1003). Nothing of it runs while the
camera stands on a tile.

### 9.5 No lag in one player (LAG, 2027-01)

**The census** (`tools/snes/lag.py`): every 1P play of tools/emu/plays.py from
power-on (stages 1, 2, 3 and 6 to the next stage, 4, 5, 7 and 8 as long as the
play; then those four longer, below), the
VERIFY SNES at normal speed against the NES without lag, one script of pads
and pokes replayed on every machine. *Lag* is what Mesen counts: an emulated
frame in which the game does not read the pads. *Real* lag leaves out what the
original has by design (the boot, the intro's screen loads with the NMIs off:
6 frames in every play). *Late* is a vblank of the play that showed the last
picture again. At 9eaeaa5 (before) and now:

| play | logic frames | NES lag | real lag in the play | late pictures | load, mean | load, 99% |
|---|---|---|---|---|---|---|
| attract | 12000 | 22 | 0 → 0 | 48 → 0 | 53% → 49% | 100% → 100% |
| stage1 | 41224 | 25 | 0 → 0 | 444 → 1 | 52% → 47% | 79% → 77% |
| stage2 | 29467 | 1204 | 12 → 0 | 12 → 0 | 61% → 58% | 92% → 89% |
| stage2_wave | 9996 | 859 | 10 → 0 | 10 → 4 | 64% → 60% | 97% → 94% |
| stage3 | 36090 | 672 | 34 → 0 | 6070 → 88 | 70% → 64% | 100% → 98% |
| stage4 | 41747 | 56 | 0 → 0 | 59 → 1 | 50% → 45% | 75% → 68% |
| stage5 | 42108 | 16 | 0 → 0 | 96 → 0 | 50% → 45% | 71% → 67% |
| stage6 | 27160 | 6 | 0 → 0 | 3 → 0 | 57% → 51% | 76% → 70% |
| stage7 | 41731 | 20 | 0 → 0 | 125 → 1 | 57% → 52% | 84% → 79% |
| stage8 | 61747 | 80 | 0 → 0 | 110 → 1 | 57% → 51% | 76% → 71% |

(attract: 12000 logic frames from power-on without input, the intro and the
demos. The one frame left outside the play is the stage's load, logic frame 1380: two
screens drawn in one logic frame, two frames' work, on a black screen. The
loads' `real` was 2 before.) Where the lag was: stage 2's waves at spawn index
8, 21 and 25 (7 or 8 enemies, 2 to 6 aux objects: 12 frames, one at a time, in
7 places; the owner's 10 in Mesen), stage 3 (34: full builds of the picture, or
the race below). The late pictures were mostly not about the load: 444 in
stage 1 at 50-70% of a frame, one each 32 frames.

The whole game: stages 4, 5 and 7 played on to the next stage (55383, 71438 and
57417 logic frames), stage 8 for 111747 (into the last area, spawn index 39) and
the ending (scratch LAG/ending.py: GAME_MODE 7 poked, 9000 logic frames, back to
the intro): no real lag in the play in any. On bsnes, stage2_wave and stage 3
(4047 logic frames each): the same 7 lag frames as on snes9x, none in the play.

The work with no lag (`--load`, percent of a frame per logic frame of the play;
before: this census's tools on the code before it, with 9.4):

| play | mean | 99% | worst frame | frames over 100% |
|---|---|---|---|---|
| stage1 | 53 → 48 | 80 → 76 | 106 → 106 | 15 → 5 of 38770 |
| stage2 | 61 → 59 | 90 → 88 | 110 → 107 | 15 → 10 of 27129 |
| stage3 | 73 → 66 | 106 → 97 | 133 → 149 | 812 → 199 of 33200 |
| stage4 | 51 → 45 | 74 → 67 | 134 → 126 | 4 → 2 of 40001 |
| stage5 | 51 → 45 | 72 → 66 | 106 → 91 | 4 → 0 of 40001 |
| stage6 | 58 → 52 | 75 → 69 | 122 → 143 | 1 → 1 of 24826 |
| stage7 | 58 → 52 | 85 → 79 | 117 → 105 | 28 → 2 of 40001 |
| stage8 | 57 → 52 | 77 → 71 | 93 → 101 | 0 → 1 of 59415 |

(The worst frame of stages 3 and 6 is heavier than before: a full build, which
now also keeps what tpl_line_patch needs, about 2% of a frame, and in stage 6 one
frame in 24826; neither frame lags.)

In two players, not the goal: stage 2, 26 real lag frames in 17331 to 0; stage 3,
97 in 30384 to 0 (late pictures in both, too: 6982 to 175 in stage 3, the screens outside the play included).

**What took them out**, in order of effect:

* **A logic frame that runs past the vblank delays the next one instead of
  losing it** (nmi.asm `rt_late`). The NES's NMI that finds the last frame's
  logic running (`nmi_busy`) takes `nmi_lagged`: the frame is lost, whether the
  logic is 1% or 90% over. Here the next NES NMI handler waits for the end of
  the running one (nmi_pending, as for an NMI in the runtime) and runs then,
  late: it takes its time from the next frames' idle part. So an average under
  100% is enough, not a peak under it. One vblank only: a handler that meets a
  second one (a screen load with the NMIs on) lags as on the NES, the sound
  driver's run of the first one owed. The RAM is the lag-free NES's.
* **The frame's IRQs after its logic** (irq.asm `rt_irq_rest`). Their writes
  carry their own lines, so they need not wait for the beam: with the logic
  done they all run at once, and the frame end after them, with the rest of the
  frame for it. Before, it started after the last IRQ (the status bar's, line
  208 and on), and a picture built anew (100 lines) missed its vblank: stage
  3's bobbing bands lost one picture in six. While the logic runs no IRQ comes
  (but in a late frame): the order of the lag-free NES, whose logic ends before
  the first one (stage 3's play was not the NES's game from logic frame 9053 on
  for it; now every play is, to its end).
* **Pictures patched, not built anew** (split.inc): `tpl_bg_patch`, when only
  the start's R0/R1 changed (animate_bg_chr's tiles: a new block into the same
  image); `tpl_line_patch`, when the same records are at other lines (the
  parallax bands' heights): each table entry's count from where its record is
  now (TPL_LSRC: the record of every entry, kept at the build), the vertical
  offsets less their record's move. About 8% of a frame for 40.
* **A race**: an NMI in rt_irq, between its check for a waiting NMI and its
  `schedule`, had its timer turned off by it: the NES NMI handler waited a whole
  idle frame. `schedule` asks for it again.
* **The sound driver's run in one transfer** (apu.asm `rt_snd_tick`, tick.s:
  $20, or $21 with one sound start): no queue, no wait for echoes: 2.8% of a
  frame to 0.6 (and the gap of section 6: the messages' items and the two
  echoes' wait were most of what was left).
* Fewer view switches: `snes_far_bg_collision`'s pop, the two useless maps
  between the hit test, the HUD and the background's palettes (1% of a frame);
  rt_nmi_deferred's fast exit.
* Found on the way: `tpl_vscroll` wrote its patch list's offsets with
  `sta a:$0000 - 2,x`, which is in the next bank: after a vertical scroll that
  ended on three entries, the next patch put a 0 over the first count, and one
  buffer's picture lost its top band (an intro scene, every other frame, when
  the timing chose that path). tests/test_snes_lag.py compares every picture
  shown at normal speed with the overclocked run's now.

Tried and left out: the bubble sort's passes with the moved slot kept in a
register (4.47% to 4.10 in the worst frames, for 3.5 KB).

**What is left**: stage 2's worst frames are at 106% (lag-free work), made up
for by the next frame and on time in practice (late_flush); stage 3's full
builds where a band's height reaches 0 (its entries vanish) or the records'
number changes: 88 late pictures. The loads' frame at 1380.

**The sounds of stages 3 to 8** (scratch LAG/sndcmp.py, the same plays; the
requests the 65816 sends against the NES's): every sound start the same id in the
same logic frame, every run of the driver, stage by stage: 2704, 2110, 1532, 1997, 1699 and 3271 starts. And the
translated driver's APU writes against the NES driver's, run for run
(tools/snes/sound_harness.py, `--rom-layout`): 40000 runs of each of the six stages, none differs.

## 10. Build id

Every SNES build carries the git commit it was built from, so a ROM or a
savestate (Mesen 2 `.mss`, whose file name can't be trusted) says which
build it came from. The tag is ASCII, zero-terminated, in a 32-byte
zero-filled field:

    TMNT3SNES:<sha>[+]

`<sha>` is `git rev-parse --short=7 HEAD` of **this repository,
tmnt3-snes** (since the split from the disassembly; before it, of
tmnt3-disassembly, where the port lived up to its commit 01dad04), the same
as in the ROM file names (`tmnt3-snes-<sha>.sfc`); `+` means the tree had
uncommitted changes to tracked files, or the disassembly checkout the build
took its source from (`$TMNT3_DISASM`, `tools/snes/disasm.py`) was not the
commit `disassembly.ref` pins, unchanged; without git (no `.git`) the id is
`unknown`. A tmnt3-snes commit names the disassembly commit too: its
`disassembly.ref`.

* **ROM:** `$C0:7FE0-$7FFF` (file offset `$7FE0`), the end of RUNTIME
  (segment BUILDID, `snes/snes.cfg`, `$C0:7FC0-$7FFF`: the copy code, then
  the tag). `make snes` writes `build/snes/build_id.inc`
  (`tools/snes/build_id.py --inc`, rewritten only when the id changes) for
  `snes/runtime/build_id.asm`. The VERIFY and bench builds carry it too.
* **WRAM:** `$7F:0000-$001F`. The start-up's last step (`snes/boot.asm`,
  after WRAM is cleared, before `rt_boot_game` and the game) copies the
  field there. Nothing else uses bank `$7F` below `$E000` (`RT_SITE_DIRECT`
  is `$7F:E000-$FFFF`) and the game's RAM clears are of the NES RAM
  (`$0000-$07FF`), so it stays put through play
  (`tests/test_snes_build_id.py`). The code before the game is unchanged
  in size and place: only `boot`'s `JML` target differs.

Reading it:

    python3 -m tools.snes.build_id build/tmnt3-snes.sfc state.mss
    build/tmnt3-snes.sfc: 1a2b3c4
    state.mss: 1a2b3c4

The tool searches the file, and for a `.mss` (`MSS`, version words, then
zlib streams: the screenshot, the ROM's name, the state) every
decompressed stream, for the tag. In Mesen's memory viewer: WRAM at
`$10000` (`$7F:0000`), or the ROM at `$7FE0`.
