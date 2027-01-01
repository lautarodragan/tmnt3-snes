# An SNES port of TMNT III: technical design

> **Paths since the split (2027-01).** The port now lives in tmnt3-snes
> and builds from a checkout of tmnt3-disassembly (README). `src/...` below is
> the disassembly's source; what this text calls an `.ifdef SNES` block or
> "the SNES build of `src/`" is now a hunk of `snes/patches/` (applied by
> `tools/snes/patch_src.py`), and the SNES half of `src/hw.inc` and
> `src/hw_stubs.inc` are `snes/include/hw.inc` and `snes/include/hw_stubs.inc`.

The goal: the NES game, unchanged, running on a Super Nintendo, without its
slowdown and without its sprite flicker. "Unchanged" means the same game
logic executing the same way for the same inputs, the same graphics
pixel for pixel, the same music and sound effects, the same controls. The
only differences meant to be visible are that no frame lags and that no
sprite disappears because of the NES's 8-sprites-per-line limit.

This page is the design: what prior NES-to-SNES ports teach (section 1),
what TMNT III actually asks of the NES hardware, measured on this codebase
(section 2), how each dependency maps to the SNES and which ones are hard
(section 3), how the port fits in this repository and how it is verified
(sections 4 and 5), the plan and the effort (sections 6 to 8). Nothing of
it is built yet; `prototypes/snes/measure_hw.py` is the throwaway tool that
measured section 2.

## Summary

* **Approach.** Run the game's own 6502 code natively on the SNES's 65816
  (native mode, 8-bit registers), assembled from `src/` with a small set of
  hardware macros, inside an SNES runtime that translates what the game
  writes to the NES PPU, APU and MMC3 into SNES terms. This is the method of
  Rumbleminze's ports and of infidelity's, with one advantage they did not
  have: a relocatable, labelled source, so nothing has to keep its byte
  count and every change is an assembly-time conditional.
* **MMC3 PRG banking** becomes *views*: 32 KB SNES banks that each hold one
  `$A000`/`$C000` combination with copies of the fixed banks 30 and 31; a
  bank switch is a long jump to the same address in another view. The CDL
  shows every code bank runs only in its home window, and its per-context
  window column (M0) gives the exact set: **17 views** (the 14 regular
  pairs and bank 26 with banks 15, 28 and 29) cover all 157 mappings; the
  ROM is 2 MB (HiROM FastROM).
* **CHR banking** becomes *CHR images*: VRAM areas that mirror what the NES
  PPU sees through the MMC3 (one 8 KB OBJ name table for the sprite half,
  one 4 KB BG character area for the background half), refreshed by DMA when
  a bank register changes (about one 2 KB DMA every 10 frames per animated
  player). Mid-frame bank switches (the status bar, stages 1, 3 and 8)
  select another image with HDMA on `BG12NBA`/`OBSEL`.
* **MMC3 raster IRQs** (up to 17 per frame on stage 2) become HDMA tables.
  The original IRQ handlers still run, once per frame at vblank, with their
  register writes captured (*IRQ replay*), so their RAM side effects stay
  identical and the HDMA builder needs no per-effect rewrite.
* **Sprites**: each NES 8x16 sprite becomes two SNES 8x8 objects (64 NES
  sprites = all 128 SNES objects). The SNES draws 32 objects per line
  against the NES's 8, so the per-line flicker goes; it is the flicker of
  98% of the frames of stage 2 in 2 players. The game's own 64-sprite buffer
  stays; it is full in 1.7% of those frames.
* **Sound**: the game's sound driver (bank 26) runs unchanged on the 65816;
  its APU writes go to a shadow, sent each frame to an SPC700 program that
  synthesises the 2A03 channels (pulse, triangle, noise) and plays the DMC
  samples converted to BRR. TMNT III uses the APU simply (constant volume,
  no length counters, no short noise), which makes this accurate.
* **Speed**: removing lag does not change the game's speed: a lagged NES
  frame freezes the logic (`nmi_lagged` skips `run_game_frame`) while the
  music goes on, so an SNES that is never late plays every logic frame at
  the rate the game was designed for. The profile (`docs/profile-stage2.md`)
  gives 68% of a frame at the 99th percentile on stage 2 in 2 players at
  FastROM speed; the port's own work adds an estimated 15-25%.
* **Verification**: the same scripted plays on the NES build and on the
  SNES build, compared frame by frame: RAM after each logic frame, and
  screenshots (the SNES picture against the NES one quantised to 15-bit
  colour). Mesen's "overclock after NMI" gives a lag-free NES reference.
* **Hardest problems**: PRG views versus the 157 MMC3 mappings the CDL saw;
  sprite CHR bank switches against the SNES's vblank DMA budget; replaying
  the raster IRQs exactly; the 2A03 on the SPC700 (no licensed code to
  reuse); the RNG, which the game stirs in its idle loop and therefore
  depends on CPU timing.
* **Estimate**: 13-18 developer-weeks to a complete, verified port (section
  8), in six milestones from "boots to the title" to "every stage, lag-free,
  matching the NES frame by frame".

---

## 1. Prior art

### Rumbleminze's ports

Rumbleminze has ported Double Dragon, Double Dragon II, Life Force,
Castlevania, Blaster Master, Rygar and others to the SNES (the blog also
names Kid Icarus, Chip 'n Dale and Super Dodge Ball; their sources were not
found). The READMEs describe "1:1 ports" on FastROM/HiROM, tested on
Mesen2, MiSTer and real hardware; the sources are on GitHub (without the
game's ROM, which the build splits into banks), and a blog series
describes the method. What this design takes from them:

* **The CPU runs the NES code as is.** The 65816 executes 6502 code. The
  ports switch to native mode at reset (`CLC`/`XCE` in `resetvector.asm`)
  and keep 8-bit registers while NES code runs; interrupts then push the
  program bank, so the NMI can return to whatever bank was running.
* **The NES address space is mostly harmless on the SNES.** NES RAM
  `$0000-$07FF` is SNES WRAM (mirrored in every bank `$00-$3F`/`$80-$BF`);
  writes to the NES PPU registers (`$2000-$2007`), the APU (`$4000-$4015`)
  and the mapper (`$8000-$FFFF`, ROM on the SNES) go nowhere. So the
  unmodified code runs and only misbehaves where it *depends* on hardware;
  the porting loop is "breakpoint on writes to `$2000-$2007`, `$4000-$4017`,
  translate the code there, repeat" (Part 2).
* **PRG banks as SNES banks.** For MMC1/UNROM games, each switchable 16 KB
  bank goes into its own 32 KB SNES bank with a copy of the fixed bank
  after it; a bank switch becomes a `JML` to the same address in another
  SNES bank (`bank_switch_to_x`, Part 1). The ROM is HiROM and the NES banks
  sit in banks `$A1-$A7`, the FastROM mirror, for a free speed-up. For the
  MMC3 of Double Dragon II, which always maps 8 KB pairs, the same layout
  works (post "MMC3 Bank Swapping on the SNES").
* **PPU translation.** `PPUADDR`/`PPUDATA` writes become `VMADDH`/`VMADDL`/
  `VMDATAL`; attribute-table writes (`$23C0-$23FF` …) are caught and
  converted into palette bits of the tilemap (`attributes.asm`); palette
  writes go through a 64-colour lookup table to CGRAM
  (`palette_lookup.asm`); `PPUCTRL`/`PPUMASK` bits are split over
  `NMITIMEN`, `VMAIN`, `TM`, and a window hides the left 8 pixels when
  the NES hides them. CHR is pre-converted to SNES 4bpp at build time.
* **8x16 sprites** become two 8x8 objects (`translate_8_by_16_sprites`),
  converted from the NES OAM page after the NES NMI and DMA'd at the next
  vblank. Blaster Master's README lists the risk: "sprite garbage frames
  from overload of sprites, and being unable to finish translating them
  before NMI occurs".
* **CHR bank switching.** Double Dragon II switches sprite CHR per enemy;
  the port preloads up to 10 enemy sheets in VRAM and selects them through
  the OBJ name base and the second name table (`OBSEL`), remapping the tile
  numbers during the OAM conversion.
* **MMC3 IRQ splits become HDMA.** Double Dragon II's scanline IRQ (a
  status bar) is rebuilt as an HDMA table of scroll values computed during
  the NMI (`scrolling-mmc3.asm`), which also skips the two tile rows the
  SNES tilemap has below the NES's 30 (+16 to the vertical scroll at the
  line where the NES picture would wrap).
* **Sound.** The NES sound engine keeps running on the 65816; its APU
  writes go to a RAM page, sent once per frame to an SPC700 program that
  emulates the 2A03 (the lineage named in the sources: Memblers' 2A03
  emulator, via Project Nested and Total's randomizer; DMC samples
  pre-converted to BRR, "infidelity's play a brr routine"). MSU-1 CD-quality
  tracks are an optional extra.

The repositories carry no licence, so their code is read, not copied: the
port writes its own runtime and SPC700 program.

### infidelity's ports

infidelity ported Mega Man 2, Mega Man 4, The Legend of Zelda, Metroid and
Zelda II, by hand in a hex editor: the NES routines are copied into an
SNES ROM and the hardware parts rewritten (NMI and rendering enables, OAM
DMA to SNES OAM, NES palettes to CGRAM), with FastROM for speed. Slowdown
and flicker go away; the SNES's 32 sprites per line broke one effect that
relied on the NES's 8-per-line limit to hide sprites (Zelda's wall masters
clipping into walls), fixed with a window. The audio uses an SPC700 player
based on Memblers' NES sound emulation, or MSU-1. Background graphics were
converted to 4bpp so that they could be upgraded later.

### What is different here

| | prior ports | this port |
|---|---|---|
| source | ROM split into banks, bytes patched in place, same byte count (`nops`) | relocatable ca65 source with labels; SNES changes are `.ifdef` blocks and macros |
| finding the hardware accesses | breakpoints, play until nothing hits | static: every access is a named register in `src/` (`src/nes.inc`), plus the CDL |
| PRG banking | 8 or 16 KB banks of an MMC1/UNROM-like layout | MMC3, 32 banks of 8 KB, mapped independently at `$A000` and `$C000`: the CDL measures which combinations matter |
| raster effects | one status-bar split | up to 17 splits per frame, scroll, nametable, mirroring and CHR banks changed mid-frame |
| verification | play-testing | the NES build as an oracle: same plays, frame-by-frame RAM and picture comparison |
| graphics | 4bpp conversion (room for upgrades) | 2bpp backgrounds (identical picture, half the VRAM and DMA) |

---

## 2. What the game asks of the NES

Measured with the CDL (`cdl/tmnt3.cdl`, `docs/cdl-format.md`) and with
`prototypes/snes/measure_hw.py`, which plays each stage with the scripted
plays of `tools/emu/plays.py` (5000 game frames per stage, stages 1-8 in
1 player and stage 2 in 2 players, plus 2-player runs of stages 1 and 3)
with the core's write watch on the MMC3, PPU and APU registers.

### CPU and PRG banking

* PRG mode 1 always (`MMC3_BANK_SELECT` values `$40-$47`): bank 30 fixed at
  `$8000`, bank 31 at `$E000`, R7 at `$A000`, R6 at `$C000`
  (book: The cartridge). No PRG RAM.
* **Every code bank runs only in its home window**: in the CDL, banks 0, 2,
  … 14 and 26 execute only at `$A000`, banks 1, 3, … 13, 19 and 21 only at
  `$C000`, and banks 15-18, 20, 22-25 and 27-29 hold no code at all (data
  only).
* **157 different MMC3 mappings** were seen (the CDL's contexts). The 14
  regular pairs (bank 2k at `$A000` and 2k+1 at `$C000`, as
  `push_bank_pair`/`map_bank_pair` map them: the 13 pairs 0/1 … 24/25 and
  26/27) account for 92.4% of the executed instructions. The rest are
  combinations left behind by partial switches: the sound driver maps its
  data banks (27, 28, 29 and 15) at `$C000` per channel under bank 26 and
  does not restore `$C000`; `map_bank_a000` changes `$A000` only;
  `map_bank_a000_and_0f` maps bank 15 at `$C000` under any bank.
* **Cross-bank data reads** (CDL `xdata`): fixed-bank code reads tables in
  switchable banks (85 instructions, mostly the data banks 16-25); the
  sound driver (bank 26) reads banks 27-29 and 15; 13 instructions read the
  other half of their own pair. No other switchable code reads another
  bank.
* Bank switching is done by a handful of fixed-bank routines
  (`push_bank_pair`, `map_bank_pair`, `pop_bank_pair`, `push_bank_a000`,
  `map_bank_a000`, `pop_bank_a000`, `map_bank_a000_and_0f`), by the sound driver in
  bank 26, and by the interrupt handlers, which restore `bank_select_copy`.
* CPU features that differ on a 65816: one `TXS` (reset), 48 `PLP`, no
  `TSX`, no `SED`, no undocumented opcodes in the traced code, two
  `JMP (indirect)` pointers in zero page (`$0A`, `$D2`), none on a page
  boundary.
* **The random number generator is stirred by the idle loop**: the reset
  handler ends in an endless loop that shifts `random_hi`/`random_lo` until
  the next NMI, and the game logic reads them in 14 banks. How many times
  it shifts depends on how long the frame's work took, so the random
  sequence depends on CPU timing.

### Timing

* All the work is done in `nmi_handler`; a frame lags when the work takes
  longer than a frame, and the NMI that arrives meanwhile takes
  `nmi_lagged`, which only refreshes the scroll, CHR banks and IRQ splits
  and runs the sound (`update_sound_lagged`): **the game logic freezes,
  the music doesn't.**
* Lag measured by `docs/lag-report.md` and `docs/profile-stage2.md`: stage 2
  lags 21% of its frames in 2 players. An on-time run uses 77% of the frame
  on average.

### Video

| What | Measured |
|---|---|
| PPU register accesses | `PPUCTRL` 19, `PPUMASK` 8, `PPUSTATUS` 36, `PPUSCROLL` 37, `PPUADDR` 57, `PPUDATA` 50 sites; all in banks 30 and 31 except 10 in bank 12 (`check_tamper_vram`), 2 `PPUCTRL` in banks 9 and 21 |
| VRAM updates during play | through the queue `ppu_queue` and `flush_ppu_queue`: at most 44 bytes a frame, 0.1-1.3 on average. Whole screens are written with rendering off |
| VRAM reads | `check_tamper_vram` reads back 8 nametable bytes at `$226A` and 8 pattern bytes at `$0B70` and compares them with constants |
| Sprite size | 8x16 (`ppu_ctrl_copy` = `$A8`); every sprite tile index is odd, so **all sprites come from the `$1000` half** of the pattern space |
| CHR banks, sprites | R2-R5 (1 KB each at `$1000`-`$1C00`), set by the NMI (`set_chr_banks`). R2 changes in about 10% of the frames (the player's animation banks 0-7, 14, 18 …), R3 in 8% in 2 players (player 2), R4/R5 rarely (enemy sets) |
| CHR banks, background | R0/R1 (2 KB each at `$0000`/`$0800`): one value per stage, never changed by the NMI during play |
| CHR use | 80 of the 256 1 KB banks are drawn as background, 92 as sprites, 10 as both (CDL CHR plane) |
| Sprites on screen | 1 player: average 14-28, maximum 57. 2 players, stage 2: average 51, maximum 64; the 64-entry buffer is full in 1.7% of the frames, 60 or more in 42% |
| Sprites per line | up to 33 on one line. More than 8 (the NES limit) on some line in 11-68% of the frames in 1 player, 98% on stage 2 in 2 players. More than 32 (the SNES limit): 7 frames of 5998 (stage 2, 2 players) |
| Sprite attributes | palettes 0-3 (1 is player 2's); the behind-background bit only on stage 7 |
| Mirroring | set every NMI from `mirroring_copy`, and changed mid-frame by the IRQ handlers (stage 2: vertical for the water, horizontal for the status bar) |
| Left 8 pixels | hidden for both layers (`ppu_mask_copy` = `$18`), shown in some scenes (`ora #$06`) |
| Sprite 0 hit, sprite overflow flag | not used (`PPUSTATUS` is only read for vblank and to reset the address latch) |
| Picture | the status bar is at the bottom; game content spans NES lines 0-229 |

### Raster effects (MMC3 IRQ)

The IRQ vector jumps through `irq_trampoline` to one of 23 handlers
(`tbl_irq_handlers`); `set_irq_split_mode` picks the scheme and its first
line, `start_irq_splits` arms the counter in the NMI. Every stage ends with
the status bar handler `irq_status_bar`: 3 IRQs that switch **all six CHR
registers** to bank `$FE`, select horizontal mirroring and point the scroll
at the status bar's nametable row; about 5 lines later switch the background
to `$F0`/`$F2`; about 31 lines later back to `$FE`.

| Stage | Handler (mode) | IRQs / frame | Mid-frame changes besides the status bar |
|---|---|---:|---|
| 1 | `irq_animated_tiles` (17) | 4 | one band with another background bank in R1 (values `200`-`206`: the waves animate by bank switching) |
| 2 | `irq_scroll_bands` (3) | 17 | the water: 14 bands, each with its own X scroll and nametable bit (`PPUCTRL` `$A8`/`$A9`), vertical mirroring; the first IRQ advances the bands' scroll accumulators in RAM (`ram_0390`, `ram_039E`, `ram_03AC`) |
| 3 | `irq_parallax_bands` (5) | 10 | 4 `PPUADDR` scroll changes per frame and sprite banks R2/R3 changed mid-frame |
| 4-7 | (status bar only) | 3 | — |
| 8 | `irq_nametable_bands` (9) | 6 | 3 `PPUADDR` scroll changes and sprite banks R2/R3 changed mid-frame |
| title, menus | `irq_status_bar` | | the menu's bottom band turns rendering off (`PPUMASK` = 0) and writes VRAM there |

The table has 21 distinct handlers; 12 of them ran in the CDL traces (`irq_status_bar`,
`irq_scroll_bands`, `irq_line_wave`, `irq_parallax_bands`, `irq_nametable_bands`, `sub_1FF151`,
`irq_story_chr`, `sub_1FF2BA`, `irq_animated_tiles`, `sub_1FF466`, `sub_1FF4C6`,
`irq_font_below`); the handlers wait for the end of the scanline with the
delay loop `delay_y` before writing.

### Audio

The sound driver of bank 26 (shared with Tournament Fighters, book: Related
disassemblies) runs once per vblank, lagged or not. Stage 2 in 2 players,
3000 frames:

| Register | Use |
|---|---|
| `$4000`/`$4004`/`$400C` | always constant volume with the length counter halted: the driver makes the envelopes; all four duties |
| `$4001` | the hardware sweep is used on pulse 1 (`$4005`: never) |
| `$4002/3`, `$4006/7` | period every frame or so; `$4003` rewritten in 18% of the frames (phase reset) |
| `$4008` | linear counter, both control values |
| `$400E` | long noise only |
| `$4010-$4013` | 8 sample table entries, 4 samples in bank 31 (`dpcm_sample_b3` …, 1.8 KB), rates 12-14, no loop, no IRQ; `$4011` set before each |
| writes per frame | almost always one per register |

### Input

`read_joypads` reads both pads twice through `JOY1`/`JOY2` (DMC-safe),
ORing bits 0 and 1 (Famicom expansion pads): 873 cycles a frame.

---

## 3. The port, dependency by dependency

### 3.1 CPU: native mode, 8-bit registers

The game code runs in native mode with `M` = `X` = 1. Native mode is
required: in emulation mode an interrupt does not push the program bank
and `RTI` does not restore it, and the program bank *is* the PRG mapping
(3.2). The differences with a 6502 that matter, each with what to do:

| Difference | Where | Fix |
|---|---|---|
| `TXS` with 8-bit X sets S to `$00xx` (stack in zero page) | the reset handler | SNES reset code sets S = `$01FF` |
| `PLP` can clear `M`/`X` (bits 4-5 of P) | 48 sites | audit: each must pull a value pushed by `PHP`; the ones that build P in A must set bits 4-5 |
| zero page indexed (`dp,X`) does not wrap inside page 0 | any `lda zp,x` whose sum passes `$FF` | find by trace: a core patch flags wrapping direct-page accesses on the NES; fix the few with `.ifdef` |
| `(zp),Y` / `(zp,X)` with the pointer at `$FF` read the high byte from `$0100` | — | same trace check |
| an interrupt pushes 4 bytes, not 3 | no code inspects the interrupt frame (no `TSX` at all) | none |
| `abs,X` past `$FFFF` reaches the next bank | — | none expected; same trace check |
| decimal mode is real | no `SED` | none |
| cycle counts differ | the IRQ delay loops (replaced, 3.6) | none |

Direct page is `$0000`, the stack is page 1 as on the NES, and the data bank
register is kept equal to the program bank (3.2) so that absolute reads of
`$A000-$DFFF` see the mapped banks.

### 3.2 PRG banking: views

A *view* is a 32 KB block of the SNES ROM seen at `$8000-$FFFF` of an SNES
bank in `$80-$BF` (HiROM, FastROM): bank 30 at `$8000`, some bank X at
`$A000`, some bank Y at `$C000`, bank 31 at `$E000`. In those banks
`$0000-$1FFF` is WRAM and `$2100-$43FF` the SNES registers, so the NES code
finds its RAM and the port's registers whatever the program bank.

* The bank switch routines (`map_bank_pair` and the others, all in the
  fixed banks) keep R6/R7 in shadows, look the pair up in a 32x32 table,
  and `JML` to their own next instruction in the chosen view, with the data
  bank set to the same view. Fixed-bank code is identical in every view, so
  the `RTS` that follows returns to the caller as on the NES. The sound
  driver's `$C000` switch and the interrupt epilogues do the same.
* The game reads `BANK_NUMBER_A000` to learn which bank is mapped: in a view
  it reads the real bank's first byte, so this works unchanged.
* **Which views (measured in M0: 17, below).** Because code only runs in its home window and only the
  reads listed in section 2 cross banks, a view is needed for each
  combination in which code *or data of both windows* is used: the 13
  code/data pairs, bank 26 with each of 27, 28, 29 and 15, the bank-15
  combinations of `map_bank_a000_and_0f`, and the mixed ones where fixed code reads
  `$C000` data under another `$A000` bank. Combinations in which one window
  is never touched (the leftovers after the sound driver) fall back to the
  pair of the window in use. The exact list comes from one more column in
  the CDL: per mapping context, which windows were fetched as code and
  read as data (`cores/patches/mesen-windows.patch`). Expected:
  20-40 views, 0.6-1.3 MB. A debug build traps on a combination without a
  view.
* **The view set, measured (M0).** `tools/snes/views.py` computes it from
  the CDL's per-context window use into `snes/views.txt` (a full trace of
  all 16 scenarios, merged with the earlier CDL: 157 contexts, 9.98·10⁹
  instructions):

  | Views | Combinations ($A000/$C000) | Instructions run in them |
  |---|---|---|
  | 14 regular pairs | 0/1, 2/3 … 24/25, 26/27 | 95.84% |
  | 3 sound driver | 26/28, 26/29, 26/15 | 4.16% |

  96.76% of the instructions run in a context that has its own view; the
  other 3.24% (140 contexts) run in a context that used only one switchable
  window, served by the view with that bank there: the sound driver's
  leftover `$C000` bank under the next `$A000` bank (12/27, 12/15,
  26/17 …), `map_bank_a000` combinations, and fixed-bank code between the
  two bank writes of a switch (neither window used, e.g. 0/3, 2/1). No
  combination where fixed code reads `$C000` data under a foreign `$A000`
  bank needed a view of its own, nor did `map_bank_a000_and_0f`'s bank-15 mappings.
  One context of the earlier CDL (16/8, 275 instructions) was not seen
  again; its windows are inferred from plane B (bank 8 was never seen
  through `$C000`), so the 16/17 view serves it. The runtime gets the
  32×32 table (`--table`): the CDL's view for every seen combination, a
  fallback with bit 7 set (a debug trap) for the unseen ones. 17 views
  fill 17 of the 64 FastROM banks; the ROM is padded to 2 MB, leaving the
  lower halves of 32 banks (1 MB) for the runtime's data.
* **Room.** HiROM gives 64 views in the FastROM banks `$80-$BF` (the upper
  32 KB of each 64 KB bank); the lower halves, readable in `$C0-$FF`, hold
  the SNES runtime's data (converted CHR, BRR samples, tables). If more
  views were needed, ExHiROM adds 64 SlowROM views in banks `$00-$3F` for
  the rare combinations; the alternative is to make the few cross-window
  readers use long addressing.
* **Interrupts.** The SNES NMI vector (native, bank 0) saves the data bank
  and the view shadows, jumps into `nmi_handler` in the current view, and
  restores both before `RTI` (which restores the program bank by itself).
  On the NES an NMI leaves the sound driver's data bank at `$C000`; the
  game never runs `$C000` code at that moment, and the SNES port restores
  the interrupted view exactly anyway.
* **Vectors and header.** View 0 is the SNES bank `$80`/`$00`; its bank 31
  copy carries the SNES header at `$FFC0` and the native vectors at
  `$FFE4-$FFEF`, which fall in the unused end of bank 31 (`$FF` bytes from
  `$FE9D`, then a zero at `$FFEF`); the emulation-mode reset vector `$FFFC` points to the
  SNES start-up code. M0 found that `$FFEF-$FFF9` (`"\0MSTR911008"`) is
  read by bank 12 (`$A02B`, `$A03B`, `$A329`), so it stays: the native IRQ
  vector `$FFEE-$FFEF` keeps the game's `$00` as its high byte and takes
  `$E3` as its low byte, which makes it `$00E3`, the game's own IRQ
  trampoline in RAM, as on the NES. The interrupt entries (`sei/clc/xce/jml`
  for reset, a `jml` for the native NMI and for BRK/COP/ABORT) sit in
  `$FF00-$FF0F`, also unused. All views carry the same bank 31 copy, so the
  header, the vectors and the checksum are the same in every view (the
  checksum is unaffected by its own copies: each contributes `$1FE`).

### 3.3 Background: tilemaps, attributes, mirroring

* **Mode 0, BG1, 2bpp.** NES background tiles are 2bpp with 4-colour
  palettes; SNES mode 0 BG1 is 2bpp with 4-colour palettes 0-7 in CGRAM
  0-31, and colour 0 of each palette is transparent onto the backdrop, as
  on the NES. The tiles only need their bit planes interleaved per row
  (same size), done at build time. Background priority is low for every
  tile.
* **Nametables.** The port keeps a WRAM shadow of the NES's 2 KB of
  nametable RAM and of the SNES tilemap words. Every write the game makes
  (the queue entries of `flush_ppu_queue`, and the direct `PPUDATA` writes
  of screen loads, made with rendering off) updates the shadow; a tile write
  becomes a tilemap word (tile number, palette from the attribute shadow);
  an attribute write rewrites the palette bits of its 16 tiles; dirty runs
  are DMA'd in vblank. The two NES nametables are two 32x32 SNES tilemaps
  (rows 30-31 unused). `check_tamper_vram`'s reads are answered from the shadow
  and from the NES CHR in ROM.
* **Mirroring** is the tilemap arrangement: with the two tilemaps adjacent
  in VRAM, `BG1SC` size 64x32 is vertical mirroring and size 32x64 is
  horizontal mirroring, without copying anything. A mid-frame mirroring
  change is an HDMA write to `BG1SC`.
* **Scroll.** The SNES scroll registers get the NES scroll (with the
  nametable bits of `PPUCTRL` as bit 8). The NES nametable is 240 lines
  high, the SNES tilemap 256: at the line where the NES picture would wrap
  vertically, HDMA adds 16 to the vertical scroll (Double Dragon II's
  method).
* **Picture.** SNES 224-line mode shows NES lines 6-229, so every line with
  game content is visible (the status bar ends at line 229; NES TVs crop
  about 8 lines at each end). A 239-line overscan mode is a fallback.
* **Left column.** Window 1 over X 0-7, enabled on BG1 and OBJ when
  `PPUMASK` hides the left column, shows the backdrop there as the NES
  does.
* **Palettes.** NES palette writes (`$3F00-$3F1F`, with the `$3F10`/`$3F00`
  mirrors) go through a 64-entry table to CGRAM: background palette p to
  CGRAM 4p-4p+3, sprite palette p to CGRAM 128+16p-128+16p+3. The RGB table
  is the one of the reference emulator (Mesen's default), so that the
  picture can be compared with the NES golden screenshots at 15-bit
  precision.

### 3.4 CHR banking: CHR images

On the NES, the six CHR registers decide what 8 KB of pattern data the PPU
sees. The port keeps that 8 KB in VRAM, in SNES format, and refreshes it
when a register changes:

* **OBJ image** = the sprite half (`$1000-$1FFF`, R2-R5) as one SNES OBJ
  name table: 256 tiles of 4bpp, 8 KB, the four 1 KB NES banks as four
  blocks of 64 tiles in NES order. An NES 8x16 sprite with tile index T
  uses NES tiles T&`$FE` and T|1, which are SNES tiles T&`$FE` and T|1 of
  the image: the OAM conversion needs no tile remapping.
* **BG image** = the background half (`$0000-$0FFF`, R0-R1): 256 tiles of
  2bpp, 4 KB, at a character base (`BG12NBA`, 8 KB steps).
* **A bank register change** = one DMA of the new bank's pre-converted data
  into its block: 2 KB for a sprite bank (1 KB of NES CHR in 4bpp), 2 KB for
  a background bank (2 KB in 2bpp). Measured: R2 changes in about 10% of
  the frames, R3 in 8% in 2 players, R0/R1 not at all during play. The
  vblank DMA budget in 224-line mode is about 6 KB (37 lines of 1364 master
  cycles, 8 per byte), so the worst common case (both players change
  animation bank in the same frame: 4 KB, plus 544 bytes of OAM) fits.
  Stage changes happen with rendering off, where VRAM is free.
* **Mid-frame bank switches** use more images, selected by HDMA: the status
  bar has its own BG images (`$FE`/`$FE` and `$F0`/`$F2`) and OBJ image
  (bank `$FE` in all four blocks), all static; stage 1's wave band gets a BG
  image whose R1 half follows the animation; stages 3 and 8 get a second
  OBJ image for the band below their split. At the line where an IRQ handler switched
  banks, HDMA writes `BG12NBA` (background) or `OBSEL` (sprite name base).
  Sprites are fetched per line on both machines, so a sprite crossing the
  line is split there, as on the NES.
* **VRAM plan** (64 KB). OBJ name bases are 16 KB-aligned, BG character
  bases 8 KB-aligned:

  | VRAM | Content |
  |---|---|
  | `$0000-$1FFF` | OBJ image, playfield |
  | `$2000-$2FFF` | BG image, playfield |
  | `$3000-$3FFF` | BG1 tilemaps (the two NES nametables) |
  | `$4000-$5FFF` | OBJ image, status bar |
  | `$6000-$6FFF` | BG image, status bar 1 |
  | `$8000-$9FFF` | OBJ image, lower band (stages 3, 8) |
  | `$A000-$AFFF` | BG image, status bar 2 |
  | `$C000-$CFFF` | BG image, stage band (stage 1 waves) |
  | rest | spare (24 KB) |

  The fallback, if `OBSEL` changes mid-frame prove unreliable on hardware,
  is Double Dragon II's: one OBJ area with the images side by side and the
  band's tile numbers remapped during the OAM conversion.

### 3.5 Sprites and flicker

* **OAM conversion.** After `draw_objects` has filled `oam_buffer`, the
  runtime converts it into a second SNES OAM buffer (double-buffered: the
  vblank always DMAs a complete one). NES sprite i becomes SNES objects 2i
  and 2i+1 (8x8, top and bottom; swapped when vertically flipped), so the
  NES priority order is kept. Hidden sprites (Y ≥ `$EF`) are moved off
  screen. Palette p → OBJ palette p; the behind-background bit → OBJ
  priority 1 (below BG1, above the backdrop), otherwise priority 2. Both
  machines resolve sprite-against-sprite priority by OAM index before the
  priority against the background, so the NES's "behind-background sprite
  hides a later sprite" behaviour is the same. X needs no ninth bit, so the
  32-byte high table is constant. Cost: about 50 cycles per sprite with
  lookup tables, 3000 cycles a frame.
* **What goes away.** The NES drops sprites beyond 8 on a line; the SNES
  draws 32 objects and 34 8-pixel slivers per line, and an NES sprite is one
  8x8 object on any line. Lines with more than 8 sprites are in 98% of the
  frames of stage 2 in 2 players; lines with more than 32 in 0.1% of them
  (7 of 5998), where the SNES would drop one 8-pixel piece on that line
  (the highest OAM index, so the least important by the game's order).
* **What stays.** `draw_metasprite` stops at 64 sprites, and
  `draw_objects`, to share the loss, draws the objects whose X bit 6
  matches the frame's parity first (and the linked slots odd or even first
  by frame). The buffer is full in
  1.7% of the frames of stage 2 in 2 players (never in the 1-player plays
  nor in 2 players on stages 1 and 3): in those frames some sprite still
  flickers. More than 64 NES sprites do not fit in 128 objects as 8x8 pairs;
  16x16 objects with a blank right half would fit 128 but cost two slivers
  per line (17 sprites per line, while lines with up to 33 occur), so the
  port keeps the 64 limit (the NES's own OAM size) and measures.
* **Effects that relied on the limit.** infidelity's Zelda port lost an
  effect that used the NES's 8-per-line limit to hide sprites. TMNT III never
  reads the sprite-overflow flag, but a game can also rely on the limit
  silently (blank sprites placed to mask others); the picture comparison of
  5.1 is what rules it out; sprites that go below the status bar line are drawn
  there from bank `$FE` on the NES, which the status bar's OBJ image
  reproduces line for line.
* **Priority shimmer.** The parity order also swaps which of two
  overlapping objects is in front every frame; with no per-line limit that
  swap is the only visible effect of it. The SNES build can draw
  `draw_order` in one stable pass when everything fits and fall back to the
  parity passes only when the buffer would overflow. This only changes
  `oam_buffer` and the scratch bits of `draw_order`; it must be checked
  that nothing else reads them (they are left out of the RAM comparison).

### 3.6 Raster effects: IRQ replay into HDMA

The SNES has H/V-IRQs, but 17 interrupts a frame with cycle-timed register
writes is what to avoid; HDMA writes PPU registers at the start of each
chosen line for free. The port does not rewrite each effect by hand:

1. In the NMI, where the NES calls `start_irq_splits`, the runtime replays
   the frame's IRQ chain: it calls the installed handler through
   `irq_trampoline` as an interrupt would, as many times as the handlers
   re-arm, with a virtual scanline counter advanced by each latch value
   (`MMC3_IRQ_LATCH`). The handlers' hardware writes go to a capture
   (macros in the SNES build: `MMC3_IRQ_*`, `PPUSCROLL`, `PPUADDR`,
   `PPUCTRL`, `PPUMASK`, `MMC3_MIRRORING` and the CHR registers), and the
   delay loop `delay_y` does nothing.
2. A small model of the NES scroll registers (the "loopy" t/v/x/w of the
   2C02, which `PPUSCROLL`, `PPUADDR` and `PPUCTRL` writes feed) gives, for
   each split line, the scroll, nametable, mirroring, CHR banks and
   rendering state from that line on.
3. The builder turns that into HDMA tables: `BG1HOFS`/`BG1VOFS` (with the
   240-line wrap), `BG1SC`, `BG12NBA`, `OBSEL`, and `TM`/`INIDISP` for bands
   with rendering off.

The handlers' RAM side effects (`irq_count`, stage 2's scroll accumulators,
`install_irq_handler` chaining the next handler) therefore happen exactly as
on the NES, once per vblank, lagged frame or not. What changes is *when*:
on the NES the IRQs fire while `run_game_frame` is running, so a value the
logic changes may reach the current frame or the next one depending on
timing; the replay always uses the values from before the frame's logic.
That is at worst a one-frame visual difference; the verification checks
that no game logic reads the handlers' variables in between.

The title menu's band with rendering off, where the handler writes VRAM,
becomes forced blank on those lines (`INIDISP` by HDMA) with its VRAM
writes done in the next vblank.

### 3.7 Sound: the 2A03 on the SPC700

* The driver stays on the 65816, unchanged. In the SNES build the APU
  register names of `src/nes.inc` point to a shadow in WRAM, and the
  stores with side effects (`$4003`/`$4007`/`$400B`/`$400F`: phase and
  linear-counter reload; `$4001`/`$4005`: sweep reload; `$4015`: DMC start)
  set flag bits as well, through the hardware macros.
* Once per frame, after `update_sound` (or `update_sound_lagged`), the
  runtime sends the changed shadow bytes and the flags to the SPC700 through
  `$2140-$2143`.
* The SPC700 program (written for the port) drives five DSP voices:
  pulse 1 and 2 from looped BRR waveforms of the four duty cycles, pitch
  from the 11-bit period; the triangle from a looped BRR triangle with the
  linear counter; the noise from the DSP's noise generator (long mode only,
  which is all TMNT III uses) mapped from the 16 NES periods; the DMC from
  BRR conversions of the four samples, made at build time from bank 31 and
  selected by the `$4012` value. A timer clocks the sweep and linear
  counter at the 2A03's 240 Hz frame-sequencer rate; volume is the 4-bit
  constant volume (the driver does the envelopes). Phase resets on `$4003`
  writes are key-ons.
* What is approximated: the 2A03's non-linear mixer (the DMC level
  attenuating triangle and noise), exact noise timbre (15-bit LFSR at the
  NES rates versus the DSP's noise clock), and writes within a frame (only
  the last value of a register reaches the SPC; the driver writes once per
  frame almost always). The comparison is by ear and by recording both
  machines' audio from the harness (`retro.Console(audio=True)`).
* MSU-1 CD audio is out of scope: it would change the game.
* **Built in M3 (the SPC700 side; `snes/sound/README.md`).** As planned,
  with these decisions from building it: the 65816 sends a fixed 27-byte
  packet every frame (all 20 registers, which were written, the channels
  whose length counter runs, a DMC command; since docs/snes-native.md
  9.2 it goes as a wire form of the written registers only), so the order
  of `$4015` and the length loads within a frame is resolved on the 65816
  side; the sweep
  and linear counter are clocked when the packet arrives (two and four
  clocks) instead of by a timer; the DMC samples are five (the driver's
  table has 9 entries: 4 samples in bank 31, one of 4 KB in bank 15, which
  is why the 26/15 view exists), high-passed at 90 Hz at build time so a
  sample climbing from level 0 adds no DC step; each pulse duty and the
  triangle exist at several sample lengths so the DSP plays them at
  16-32 kHz (its Gaussian interpolation then dulls nothing audible), and
  their BRR is exact. The write watch confirmed the driver's use (constant
  volume, halted length counters, long noise; sweep on pulse 1).
  Standalone check (`make snes-sound-test`: stage 2's APU writes recorded
  in Mesen, played through the program in snes9x, 100 s): loudness per
  frame correlates at 0.993, log spectra per frame at 0.988, the spectral
  balance is within ±0.5 dB per octave, steady notes are within 2-3 cents
  (median); bsnes agrees.

### 3.8 Input

The SNES reads both pads by itself (auto-joypad read, `$4218`-`$421B`).
`read_joypads` is replaced in the SNES build by a routine that fills the
same RAM (`p1_buttons`, `p1_buttons_new`, their copies) from those
registers, saving its 873 cycles. Mapping: SNES Y → NES B (attack),
SNES B and A → NES A (jump), Select, Start, D-pad.

### 3.9 Timing, game speed and the frame budget

* **Speed.** NTSC NES and SNES frames are both 262 lines of 341×4 /
  1364 master cycles: 60.1 Hz on both. A lagged NES frame shows the old
  picture and freezes the logic; the music, the water scroll and the IRQ
  splits keep vblank time. On the SNES, with no lag, every vblank runs one
  logic frame: the game plays at its intended speed, faster than a lagging
  NES in heavy scenes and identical elsewhere. The sequence of logic
  frames is the same for the same inputs per logic frame. If the SNES ever
  overran a frame, the same `nmi_busy` mechanism would lag it the same
  way (65816 NMIs nest like the 6502's).
* **Budget.** At FastROM the 65816 executes this code at about 1.7 times
  the NES's speed (cycles of 6 master clocks for ROM and registers, 8 for
  WRAM, against 12 on the NES; the profile's model). From the profile,
  stage 2 in 2 players needs 68% of a frame at the 99th percentile with the
  IRQs and the joypad loop gone. The port adds:

  | Work | Estimate (share of a frame) |
  |---|---|
  | vblank DMA (OAM, bank images, tilemap, CGRAM): CPU stopped | 2% typical, 11% worst |
  | OAM conversion | 5-7% |
  | IRQ replay and HDMA tables (stage 2) | 3-4% |
  | HDMA during the picture | 1-2% |
  | SPC transfer | 2-3% |
  | nametable shadow, palettes, bank switches as `JML` | 1-2% |

  About 85-95% at the 99th percentile in the worst stage and mode. To keep
  a margin, the SNES build applies the optimisations of the profile that do
  not change behaviour (the metasprite loop, skipping a bank switch to the
  bank already mapped, `sort_draw_order` as an insertion sort: about 3000
  NES cycles in a lagged frame), and the measurement is redone on the SNES
  core (5.3). An SA-1 cartridge (10.7 MHz) would be the last resort.
* **RNG.** The idle loop stirs the RNG a number of times that depends on
  how long the frame took, so the SNES's random sequence differs from any
  NES's (as two NES emulators with different timing would). The game is
  the same, its random rolls are not reproducible across machines. For
  verification (5.2) both builds get a `VERIFY` option that takes the RNG
  from a mailbox the harness fills each frame.

---

## 4. In this repository

### 4.0 Since the split

The port left tmnt3-disassembly after its commit 01dad04 (README:
History). The disassembly is now the NES game only, with no trace of the
port: its `src/hw.inc` macros assemble to the NES instructions and nothing
else, and the `.ifdef SNES` blocks described below (4.1, the notes in
`docs/snes-native.md`) are hunks of `snes/patches/`, anchored at labels
and checked against the disassembly's text (`tools/snes/patch_src.py`).
The SNES `hw.inc` is `snes/include/hw.inc`, found ahead of the
disassembly's because the patched copy of `src/` (`build/snes/src`) leaves
the disassembly's out. `make` here builds the `.sfc`; the disassembly's
`make` is its own NES build, which this build uses for the CHR and the
samples. The rest of this section is the design as written before the
split.

### 4.1 Build

`make` stays as it is: `build/tmnt3.nes`, byte-identical, checked by
`tmnt3.sha1` in CI. `make snes` adds:

```
src/*.asm, src/hw.inc   --ca65 -D SNES-->  NES-shaped banks (32 x 8 KB, home windows)
                                           + labels
snes/*.asm (runtime)    --ca65/ld65 ---->  SNES runtime banks, at fixed addresses
                                           (an API table the NES side JSLs to)
tools/snes/mkrom.py     ---------------->  build/tmnt3.sfc: views, converted CHR
                                           (2bpp BG, 4bpp OBJ), BRR samples,
                                           SPC700 program, header, checksum
```

* **What `src/` gets**: `src/hw.inc`, macros for every hardware access
  (`ppu_write`, `apu_write`, `mmc3_bank_write`, `irq_latch_write` …), which
  expand to the same `sta` in the NES build (byte-identical, checked) and to
  the SNES version (shadow store, capture, `JSL` into the runtime) under
  `-D SNES`; `.ifdef SNES` around the few routines that are replaced as a
  whole (the reset handler's stack set-up, `read_joypads`, the bank switch
  routines, `flush_ppu_queue`'s writes, the IRQ delay loop). About 400
  source lines in banks 9, 12, 21, 26, 30 and 31. Banks 0-25 and 27-29,
  which hold the game, are untouched. This waits until the naming of those
  routines settles (developer E's pass), and is coordinated with it: macros
  change instructions, not names. The site list is ready:
  `docs/snes-hw-sites.md` (`python3 -m tools.snes.hw_sites --watch`): 543
  sites (ppu 201, mmc3_bank 205, mmc3_irq 97, apu 29, joy 5,
  mmc3_mirroring 5, oamdma 1), 455 of them in bank 31, 24 inside routines
  replaced whole; every one of the 338 writing instructions the write watch
  saw in the attract mode and four plays is one of them (no store through
  a pointer). The proposed macro is `<class>_<mnemonic> REGISTER[, index]`.
* **What is shared**: all the game logic, the sound driver, the data, the
  CHR (converted by the build), the labels, the RAM map, the CDL, the plays.
* **What is SNES-only**: `snes/` (runtime: start-up, NMI entry, PPU
  translation, CHR images, OAM conversion, IRQ replay and HDMA, APU shadow
  transfer, joypads; the SPC700 program in `snes/spc/`, assembled with
  ca65's SPC700 support or a table of macros), `tools/snes/` (CHR
  conversion, BRR encoder, view table generator from the CDL, ROM
  assembler), `snes/views.txt` (the view list, generated and committed).
* **Why not a translation layer only** (no `src/` changes, the NES binary
  patched): it would repeat the prior ports' byte-count constraint for
  nothing; the source is ours.
* **Why not a second ld65 config only**: ld65 cannot place the fixed banks
  in 20-40 views; the view copies are made by the ROM assembler from the
  NES-shaped bank images.
* **What M0 built.** `make snes` assembles `snes/boot.asm` (`ca65 --cpu
  65816`) and links it with `snes/snes.cfg` into two areas: `RUNTIME`
  (`$C0:0000-$7FFF`, the lower half of SNES bank `$C0`) and `VIEWTAIL`
  (`$FF00-$FFFF` of bank 31: interrupt entries, header, vectors).
  `tools/snes/mkrom.py` lays out the views of `snes/views.txt` from the
  NES-shaped program (for now `build/tmnt3.nes` itself, unchanged) with
  `VIEWTAIL` laid over each bank 31 copy, and refuses any overlay byte
  that would change a byte the game uses; it sets the ROM size and
  checksum. The runtime is a start-up stub: native mode, FastROM, every
  register, WRAM, VRAM, CGRAM and OAM cleared, the first 256 tiles of CHR
  bank 0 (converted by `tools/snes/chr.py`) on BG1, an NMI that counts
  frames and reads pad 1; it already includes the view table. snes9x and
  bsnes show the same picture. `make` is unchanged (byte-identical); the
  `-D SNES` program replaces `build/tmnt3.nes` as mkrom's input once
  `src/hw.inc` exists.

### 4.2 Harness

`tools/emu/retro.py` is NES-specific (Mesen). The SNES side reuses the
contra3 disassembly's harness (`cores/build.sh snes9x` with its CDL patch,
and bsnes as a second opinion for accuracy), wrapped behind the same
`Console` interface: `peek`, `ram`, `hold`, `run`, `image`, save states.
The SNES build's RAM `$0000-$07FF` is the NES RAM, at the same addresses,
so `tools/emu/game.py` works on both.

Built in M0: `tools/snes/emu.py` (`snes.Console`, a `retro.Console` with
WRAM, VRAM, CGRAM, OAM and 65816 registers, NES button names mapped as in
3.8; VRAM/CGRAM/OAM/registers through `cores/patches/snes9x-mem.patch`),
`tools/emu/sync.py` (logic-frame driving: `run_logic`, `press_logic`, a
`start_game` that waits for the title by game state rather than a fixed
emulated frame, `record`, and the machines `nes`, `nes-lagfree`, `snes`,
`snes-bsnes`), `tools/snes/compare.py` (RAM per logic frame of a play on two
machines, first difference), `tests/test_snes.py` and the CI workflow
`snes.yml`.

---

## 5. Verification

### 5.1 What "the same game" is checked as

1. **Logic**: RAM `$0000-$07FF` after every logic frame, NES against SNES,
   for the same plays, with a short exclusion list: the stack page below
   the deepest use, `oam_buffer` and the drawing scratch, the IRQ machinery
   (`irq_count`, `irq_trampoline`), and the RNG in non-`VERIFY` builds.
2. **Picture**: the SNES frame against the NES frame of the same logic
   frame, NES lines 6-229, the NES picture quantised to 15-bit colour
   (palette table shared, 3.3). Expected equal except where the NES dropped
   sprites (the per-line limit).
3. **Sound**: audio of both recorded from the harness, compared by ear and
   by spectrum per channel; the APU shadow at each frame is compared
   exactly.

### 5.2 Making the two machines comparable

* Inputs advance with the game's own frame counter (`plays.py` already
  does this: "a rebuilt ROM whose timing differs plays the same game").
* **RNG**: `VERIFY` builds of both (`make VERIFY=1`, `make snes VERIFY=1`)
  stop stirring the RNG in the idle loop and take it from a mailbox in RAM
  that the harness writes before each frame. They are not the shipped game;
  the default NES build stays the byte-identical reference.
* **Pads**: in the same `VERIFY` builds `read_joypad_bits` takes both pads
  from a second mailbox (NES `$6002-$6003`, SNES `rt_verify_pads`), in the
  bit order of the NES's serial read. The harness (`sync.Feeder`) writes it
  before every emulated frame with the buttons the play held when it first
  wrote them for the next logic frame, and keeps that value until the
  logic frame has started: a logic frame sees the same buttons on every
  machine, however many emulated frames it waits.
* **Lag-free NES reference**: Mesen's `mesen_overclock_type` "After NMI"
  with `mesen_overclock` "Medium" adds 250 scanlines of CPU time to each
  vblank without changing the picture or the frame count: the NES no longer
  lags, so its vblank-rate state (music, stage 2's water accumulators)
  lines up with the SNES's frame for frame and the comparison is per
  vblank, not only per logic frame. The original timing is still used to
  check that lagged frames behave as described. Measured in M0
  (`sync.machine("nes-lagfree")`): 4000 frames of stage 2 in 2 players,
  219 lagged at the original timing, none with it; against the original
  timing the RAM is identical for the first 1205 logic frames of stage 2
  (RNG left out), then the RNG's different stirring shows, as expected
  without `VERIFY`.
* **When a logic frame is sampled**: at the end of the first emulated
  frame in which the frame counter has moved and `nmi_busy` is clear (the
  frame's work is done); a lagged frame is sampled at the end of the frame
  its work finishes in.

### 5.3 Lag-free on the SNES

The SNES core's frame timing (snes9x with a timing patch like the NES
core's, or Mesen-S) checks that every frame of every play is on time, and a
cycle profile of the SNES build gives the remaining margin per stage
(`make snes-lag`, `make snes-profile`), the same reports as
`docs/lag-report.md` and `docs/profile-stage2.md`.

---

## 6. Milestones

| # | Milestone | Exit criterion |
|---|---|---|
| M0 | **Tooling.** `make snes` skeleton (runtime stub, ROM assembler, HiROM FastROM header), the CDL column for windows per mapping context and the view table, the snes9x/bsnes cores in `cores/`, the SNES `Console`, `src/hw.inc` with the NES build still byte-identical | an SNES ROM that boots into the NES reset handler and runs the game blind (no picture), RAM identical to the NES for the first 300 frames of the attract mode. **Done** (first half, without `src/`): CDL column, 17 views, `make snes` with the stub on snes9x and bsnes, SNES `Console`, logic-frame sync, lag-free reference, compare stub. **Left**: `src/hw.inc` and the boot into the NES reset handler, after the naming pass |
| M1 | **Boot to title.** Views and bank switching, NMI entry, nametable shadow and `flush_ppu_queue` translation, BG images, palettes, scroll, left column | title screen and story screens pixel-identical to the NES goldens **Runtime side built and tested without `src/`** (`snes/runtime/README.md`): nametable shadow and `PPUDATA` translation, BG/OBJ images, palettes, scroll registers, OAM conversion, all checked against the NES frame by frame; left: views and bank switching, the NMI entry, `src/hw.inc` |
| M2 | **Sprites and splits.** OAM conversion, OBJ images and bank DMA, IRQ replay with the status bar split, input | stages 4-7 playable, pictures identical except the NES's dropped sprites **Runtime side of the splits built** (`snes/runtime/README.md`): HDMA tables for scroll, mirroring, CHR images, rendering bands from records of the mid-frame writes; the status bar, stage 2's water bands, the title's line wave and stage 3's bands pixel-exact against Mesen; left: running the handlers in the replay (`src/hw.inc`), input |
| M3 | **Sound.** APU shadow and transfer, SPC700 2A03 program, BRR samples | music and effects of the attract mode and stages 1-8 indistinguishable by ear; shadow identical per frame **SPC700 side done** (standalone check against the NES audio, `snes/sound/README.md`); 65816 shadow, packet sender and upload built and tested (`snes/runtime/`); left: the `apu_*` macros in `src/hw.inc`, listening tests |
| M4 | **All effects.** Stage 1 waves, stage 2 water, stages 3 and 8 bands, title menu band, cutscenes, ending, every handler of `tbl_irq_handlers` that runs | every play of `plays.py` runs to its end on the SNES; pictures identical per frame |
| M5 | **Verified and lag-free.** `VERIFY` builds, lag-free NES reference, frame-by-frame comparison in CI, SNES lag and profile reports, flicker policy (3.5), hardware test (FXPak Pro), the 65816 audit list of 3.1 closed | RAM identical every logic frame for every play; zero lagged frames; README section on how to build and play Plumbing ready: the RNG mailboxes (`snes/runtime/verify.asm`), `sync.record(verify=True)`, `tools/snes/compare.py --verify --report` |

M3 can run in parallel with M1-M2 (the SPC700 program only needs the APU
shadow); M0's CDL column can start at once.

## 7. Risks

| Risk | Likelihood | Mitigation |
|---|---|---|
| More PRG combinations matter than 64 views hold | low (code is in home windows only) | ExHiROM SlowROM views for rare ones; long reads at the few cross-window readers |
| Sprite bank DMA over the vblank budget in some frame | medium | measure per frame in M2; a small bank cache (images with spare blocks) for the players' cycling animation banks; spread a change over two frames only with rendering off |
| `OBSEL` changed mid-frame by HDMA misbehaves on hardware | medium | tile remapping in the OAM conversion (Double Dragon II's method) |
| IRQ replay timing races change game state | low | the RAM comparison finds them; an audit of what the handlers write |
| Frame budget tighter than estimated (WRAM-heavy code, DMA) | medium | the profile's optimisations in the SNES build; per-stage SNES profile; SA-1 as a last resort |
| 2A03 emulation audibly different | medium | channel-by-channel comparison with the NES audio; DMC/triangle mixing tweaks |
| A dependency outside the traced paths (a scene no play reaches, the 9 handlers never seen) | medium | CDL coverage report on the SNES build; plays for the remaining scenes; debug traps on unexpected hardware writes |
| 65816 differences (`dp,X` wrap, `PLP`) | low | the trace check of 3.1 |
| Accuracy of emulators for mid-frame PPU writes | low | bsnes as a second opinion, FXPak Pro on real hardware |
| Copyright | — | as for the disassembly: the repository holds code and tools, never the ROM or a built ROM |

## 8. Effort

In developer-weeks of focused work, for someone fluent in the 65816 and the
SNES PPU, with the harness of this repository:

| Milestone | Weeks |
|---|---:|
| M0 tooling | 2 |
| M1 boot to title | 2-3 |
| M2 sprites, splits, input | 2-3 |
| M3 sound | 3-4 |
| M4 all effects and scenes | 2-3 |
| M5 verification, lag, hardware | 2-3 |
| **Total** | **13-18** |

With two or three developers in parallel (sound separate from video, the
verification tooling separate from both), about 6-8 calendar weeks. For
comparison, the prior ports were each a solo, part-time project of months
for games with simpler mappers.

## Sources

* Rumbleminze, *Porting NES Games to SNES*, parts 0-2 and *MMC3 Bank
  Swapping on the SNES* (2024): rumbleminze.github.io —
  `/NES-Ports-Part-0/`, `/NES-Ports-Part-1/`,
  `/Part-2-Getting-to-Title-Screen/`, `/MMC3-Bank-Swapping-on-the-SNES/`.
* Rumbleminze's sources on github.com: `rumbleminze/nes-to-snes-template`,
  `double-dragon-snes`, `double-dragon-ii-snes` (MMC3: `scrolling-mmc3.asm`,
  `sprites.asm`, `tiles.asm`, `attributes.asm`, `palette_lookup.asm`,
  `resetvector.asm`, `hirom.cfg`, `spc/spc.asm`), `lifeforce-snes`,
  `castlevania-snes`, `blastermaster-snes`, `rygar-snes` (no licence: read,
  not copied).
* Wes Fenlon, "How romhacker infidelity ported the NES Zelda to the Super
  Nintendo", Read Only Memo, July 2023 (readonlymemo.com); Time Extension,
  "The original Legend of Zelda has now been ported to SNES", June 2023.
* This repository: `docs/profile-stage2.md`, `docs/lag-report.md`,
  `docs/cdl-format.md`, `cdl/tmnt3.cdl` (contexts, `xdata`, CHR plane),
  `src/`, `tools/emu/`, `prototypes/snes/measure_hw.py`.
* Hardware: nesdev wiki (2C02, MMC3, 2A03), the SNES development manual
  and fullsnes (PPU registers, HDMA, OBJ limits, timing).

## Appendix: what an SNES port would gain (from the NES profile)

(Moved from the disassembly's `docs/profile-stage2.md` at the split; the
scenarios are `tools/profile.py`'s what-ifs there, run with `make profile`
in the disassembly.)

The 65816 runs this kind of 6502 code at about the same cycle counts, but
with cycles of 6 master clocks (3.58 MHz: FastROM, I/O) or 8 (2.68 MHz:
WRAM, SlowROM) against the NES's 1.79 MHz: about 1.4 times the NES's
cycles per frame with SlowROM, about 1.7 times with FastROM (DRAM refresh
taken off). The port would also lose work: the water's raster splits
become HDMA (no IRQs: -2500 cycles a frame), the joypads are read by the
hardware (-873). With 128 sprites and 32 per scanline (8 on the NES), the
64-sprite limit and the sprite flicker go too; drawing more than 64
sprites would cost about 106 cycles more per sprite, which the margin
covers.

| Scenario | 2P lag | 1P lag | demand p99, NES cycles |
|---|---:|---:|---:|
| CPU x1.4, no raster IRQs, no joypad loop | 3 frames (0.03%) | 1 frame | 24719 (2P) |
| CPU x1.7, no raster IRQs, no joypad loop | 0 | 0 | 20357 (2P) |

Even a SlowROM port with the NES code as it is would not lag on stage 2:
the 99th percentile of the work drops to 83% of a frame in 2 players,
68% with FastROM.
