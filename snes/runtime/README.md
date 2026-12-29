# The SNES port's runtime

65816 code that the NES game's hardware accesses will call once
`src/hw.inc` exists (docs/snes-port.md, 3.3-3.7 and 4.1). It needs nothing
of `src/`: it is tested by replaying the game's own accesses, recorded from
the NES emulator, and comparing the SNES state with the NES state frame by
frame.

| File | What |
|---|---|
| `rt.inc` | calling convention, RAM and VRAM layout |
| `ppu.asm` | PPUCTRL ... PPUDATA writes, PPUSTATUS / PPUDATA reads, MMC3 CHR registers and mirroring: the 2C02's loopy registers, the nametables as SNES tilemap words (with their attribute bytes), palette RAM, CHR registers |
| `oam.asm` | OAM DMA: the 64 NES sprites as 128 SNES 8x8 objects, same order |
| `vblank.asm` | `rt_frame_end` (after the frame: a queue of DMA transfers within the budget, the palette converted, the PPU register values) and `rt_vblank` (in the NMI: the queue and the registers) |
| `apu.asm` | the APU shadow and the per-frame packet to the sound program (`tools/snes/apu_packets.py` in 65816), the IPL upload of `build/snes/apu.bin` |
| `verify.asm` | the VERIFY builds' RNG mailbox |
| `init.asm`, `data.asm` | `rt_init`; the tables `tools/snes/layout.py` generates |
| `nes_palette.txt` | the 64 NES colours, measured from Mesen (`tools/snes/nes_palette.py`) |
| `test/player.asm`, `test/test.cfg` | the test ROM's driver: plays a trace through the entry points |

## Calling convention

The NES code runs in native mode, 8-bit A/X/Y, data bank on its view, direct
page 0. A macro replaces each hardware access with a `JSL` to an entry
point, which keeps A, X, Y, the data bank and P (a store changes no flag);
the read entry points return the value in A (or Y) with N and Z set from it.
Entry points: `rt_ppu_write_2000`-`2007`, `rt_ppu_read_2002` (`_y`),
`rt_ppu_read_2007`, `rt_mmc3_select`, `rt_mmc3_data`, `rt_mmc3_mirror`,
`rt_oam_dma` (A = page), `rt_apu_w00`-`w13`, `w15`, `w17`, `rt_apu_x00`-`x03`
(register + X, the sound driver's indexed stores). Per frame:
`rt_frame_end` after the game's NMI work, `rt_vblank` at the start of the
SNES NMI, `rt_apu_frame` after the sound driver. At start-up: `rt_init`,
`rt_apu_upload`.

## Decisions

* **Nametables**: kept as tilemap words (4 KB) plus the attribute bytes; a
  tile write sets its word's low byte and its palette from the attribute
  byte, an attribute write rewrites the palette of its 4x4 tiles, both mark
  rows dirty. Physical nametable by the MMC3 mirroring bit; BG1SC 64x32
  (vertical) or 32x64 (horizontal) over the two tilemaps at VRAM `$3000`.
  `PPUDATA` reads use the read buffer as the NES does, the CHR bytes coming
  from the 2bpp copy in ROM.
* **CHR images**: every 1 KB bank exists in ROM in 2bpp (BG) and 4bpp (OBJ):
  768 KB in the lower halves of banks `$C1`-`$D8`; a register change is one
  2 KB DMA. A register switched and switched back within the frame (the
  status bar's IRQ switch) costs nothing: the vblank compares with what
  VRAM holds.
* **OAM**: the game always writes OAMADDR 0 and DMAs page 2 (write watch):
  no rotation to undo. NES sprite i = SNES objects 2i, 2i+1, so the NES's
  order (and the game's own parity alternation of `draw_objects`) is kept
  as it is; stable ordering, if wanted, is a change in `draw_objects` under
  `.ifdef SNES`, not here (docs 3.5).
* **Budget**: `rt_frame_end` queues at most 4.5 KB per vblank (OAM, palette,
  CHR banks, tilemap rows in that order) and leaves the rest dirty; with the
  NES picture off the SNES is in forced blank and everything goes. The
  vblank only runs the queue (8 bytes per transfer).
* **Palette**: NES colour to BGR15 through the measured table; BG palette p
  to CGRAM 4p, sprite palette p to 128 + 16p; the sprite palettes' entry 0
  (transparent, mirrors of the backdrop) is not used.
* **VERIFY**: SNES mailbox `rt_verify_rng` (the label file gives its
  address); NES mailbox `$6000-$6001`, PRG RAM that a VERIFY build declares
  in its iNES header (byte 8 = 1: Mesen maps no PRG RAM for the shipped
  header). In `src/` (with the `hw.inc` pass): `.ifndef VERIFY` around the
  idle loop's stirring in `reset_handler`, and at the start of
  `run_game_frame` a `verify_rng` macro that copies the mailbox into
  `random_hi`/`random_lo` (`jsl rt_verify_take_rng` on the SNES).
  `tools/emu/sync.py` (`record(..., verify=True)`) feeds the same sequence to
  both machines; `python3 -m tools.compare --verify` compares the RNG too.

## Test (`make snes-runtime-test`, `tests/test_snes_runtime.py`)

`tools/snes/runtime_test.py` records from Mesen, from power-on through the
title, the turtle select and a stage, every PPU register access (writes and
the `PPUSTATUS`/`PPUDATA` reads, in order: `retro.Console.watch_reads`),
the MMC3 writes, the APU writes and the OAM of each DMA; plays them through
the entry points in snes9x, one NES frame per SNES frame; and after every
frame compares the SNES VRAM (both tilemaps, BG and OBJ images), CGRAM and
OAM with what Mesen's nametables, palette RAM, OAM and CHR mapping of the
same frame become under the rules above, and the packet the 65816 sent with
`apu_packets.py`'s.

| Play (frames from power-on) | Frames compared | Identical |
|---|---|---|
| stage 1, 1P (3000) | 2904 | all but one |
| stage 2 (1P), stage 3 (2P), stage 8 (4000 each) | 3909 each | all but one |

The one: frame 4, where the NES shows the palette RAM's power-on contents
before the game has written it. Frames with the NES picture off (91 or 96: screen
loads) are not compared. No transfer was deferred, no vblank overran (the
latest flush ended on line 253 of 261), and the 2500 packets of a stage 2
run equal the reference; the sound program received them.

## Not yet

Everything mid-frame (IRQ replay into HDMA: the status bar's CHR and
scroll, stage effects), the 240-line nametable wrap, the left-column mask,
the views' bank switching (`rt_prg` only records R6/R7), the joypads, the
SNES NMI that calls the game's `nmi_handler` — milestones 1, 2 and 4, with
`src/hw.inc`.
