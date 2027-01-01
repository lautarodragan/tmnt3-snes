# The SNES port's runtime

65816 code that the NES game's hardware accesses call (`src/hw.inc`, the
`-D SNES` build: docs/snes-port.md, 3.3-3.7 and 4.1), and the start-up and
interrupts that run the game on the SNES (`make snes`). The entry points are
tested by replaying the game's own accesses, recorded from the NES emulator,
and comparing the SNES state with the NES state frame by frame
(`tests/test_snes_runtime.py`); the game itself by comparing its RAM and its
pictures with the NES's (`tests/test_snes.py`).

| File | What |
|---|---|
| `rt.inc` | calling convention, RAM and VRAM layout |
| `ppu.asm` | PPUCTRL ... PPUDATA writes, PPUSTATUS / PPUDATA reads, MMC3 CHR registers and mirroring: the 2C02's loopy registers, the nametables as SNES tilemap words (with their attribute bytes), palette RAM, CHR registers |
| `oam.asm` | OAM DMA: the 64 NES sprites as 128 SNES 8x8 objects, same order |
| `vblank.asm` | `rt_frame_end` (after the frame: a queue of DMA transfers within the budget, the palette converted, the HDMA tables) and `rt_vblank` (in the NMI: the queue, the HDMA channels) |
| `split.inc` | the picture as HDMA tables: the frame-start state plus the mid-frame records, line by line; the CHR images in VRAM |
| `apu.asm` | the APU shadow and the per-frame packet to the sound program (`tools/snes/apu_packets.py` in 65816), the IPL upload of `build/snes/apu.bin` |
| `verify.asm` | the VERIFY builds' RNG mailbox |
| `nmi.asm` | the start-up into the NES reset handler; the SNES NMI: the vblank's transfers, then the NES NMI handler |
| `irq.asm` | the MMC3 IRQ: a model of its scanline counter, the SNES timer IRQ that runs the game's IRQ handler at its line, the lines of the handler's writes (`snes/irq_sites.inc`) |
| `hwentry.asm` | the stores of X or Y (to the entry point of A) |
| `init.asm`, `data.asm` | `rt_init`; the tables `tools/snes/layout.py` generates |
| `build_id.asm` | the build id (git commit) at ROM `$C0:7FE0`, copied to WRAM `$7F:0000` at start-up (`docs/snes-native.md` 10) |
| `nes_palette.txt` | the 64 NES colours, measured from Mesen (`tools/snes/nes_palette.py`) |
| `test/player.asm`, `test/test.cfg` | the test ROM's driver: plays a trace through the entry points |

## Calling convention

The NES code runs in native mode, 8-bit A/X/Y, data bank on its view, direct
page 0. A macro replaces each hardware access with a `JSR` (the size of the
instruction it replaces) to a stub in bank 31 (`snes/include/hw_stubs.inc`), which
holds the SNES IRQ off and `JSL`s to an entry point, which keeps A, X, Y,
the data bank and P (a store changes no flag);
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
  both machines; `python3 -m tools.snes.compare --verify` compares the RNG too.

## Mid-frame effects (the IRQ replay's side)

The writes the MMC3 IRQ handlers make in the picture are recorded with the
NES line they take effect at: `rt_split_line` (A = line) before them, or
`rt_split_line_late` when they come after cycle 257 of the line before.
The first call of a frame keeps the frame-start state. `rt_frame_end`
replays the records over it into five HDMA tables (double-buffered in WRAM
`$7E:6000` / `$7E:7000`): BG1HOFS/BG1VOFS, BG1SC (mirroring), BG12NBA and
OBSEL (CHR images), TM (rendering off bands). The rules, each checked
against Mesen's pictures:

* SNES line s shows NES line s + 6; BG1VOFS = row - NES line + 5; OBJ
  y = NES Y - 5.
* PPUSCROLL in a split: fine X from the record's line, coarse X the same
  line, or a line later for a late write (t reaches v at cycle 257).
* PPUADDR in a split restarts the scroll at the record's line; written
  before cycle 256 (not late), the line shows v's row + 1 (the line's Y
  increment comes after the write).
* The vertical wrap: after row 29 the NES goes to row 0 of the other
  nametable, after row 31 to row 0 of the same one; the SNES tilemaps are
  32 rows high, so the scroll table jumps there (also without splits: the
  240-line wrap).
* CHR: each set of R0/R1 used in the frame gets a BG image (5 kept in VRAM:
  `$2000`, `$6000`, `$A000`, `$C000`, `$E000`), each set of R2-R5 an OBJ
  image (3: `$0000`, `$4000`, `$8000`); a set takes the image holding most
  of it and only the missing 2 KB blocks are loaded, so the status bar's
  banks stay loaded and a frame costs nothing unless the playfield changes.
* The left column: window 1 over X 0-7 masks BG1/OBJ where PPUMASK bits
  1/2 hide them.

Where the IRQs fall: `tools/snes/runtime_test.py predict_irqs` clocks an
MMC3 counter once per rendered line from the latch, reload, disable and
enable writes alone; it gives exactly the lines Mesen took in 98% of the
frames (stages 1, 2, 3), which is what the replay needs to tag the
handlers' writes without a PPU.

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

Pictures (`--shots 25`, 157 per play, NES lines 6-229 at 15-bit colour,
the lines where the NES dropped sprites left out): identical in 154-156 of
157 for stages 1, 2, 4-8, the rest being frames where an OBJ image did not
fit in the vblank and arrived a frame late (the intro story); stage 3 in 2
players: 80 identical, 70 differing only right of X = 192 on one or two
lines (the water band's PPUADDR writes land in the visible part of a line,
HDMA applies them from the next), 7 with a late transfer. Nothing else
differs. Stage 2's 13-17 water bands, the status bar, the title's line wave
and stage 3's bands are pixel-exact.

The one memory difference: frame 4, where the NES shows the palette RAM's power-on contents
before the game has written it. Frames with the NES picture off (91 or 96: screen
loads) are not compared. No transfer was deferred, no vblank overran (the
latest flush ended on line 253 of 261), and the 2500 packets of a stage 2
run equal the reference; the sound program received them.

## The game on the SNES (`nmi.asm`, `irq.asm`)

The SNES NMI does the vblank's transfers first, then ends the NES frame
(its IRQs still due, its records into the HDMA tables if they were left for
now) and enters the NES NMI handler as an interrupt would. Its RTI comes
back to the runtime, which prepares the next vblank (`rt_frame_end`), or
leaves that for after the frame's last IRQ.

The MMC3 IRQ: the game's `$C000`-`$E001` writes feed a model of the
scanline counter (clocked once per NES line -1 to 239), which sets the SNES
V timer to the SNES line that shows the NES line of the next IRQ (line s
shows NES line s + 6; NES lines past 214 at SNES line 208, so that the
handler is done before the vblank). The timer IRQ enters the game's IRQ
handler through its JMP in RAM. The handler's picture writes are tagged
with the NES line they act at: the IRQ's line plus the delta that
`snes/irq_sites.inc` gives for the write's site (`tools/snes/irq_sites.py`,
from Mesen: the handlers are straight-line code timed with delay loops), so
when the handler runs only matters to the game's RAM. The NES NMI handler's
writes before the frame's first IRQ count as the vblank's wherever the SNES
runs it. At most 8 IRQs run in a frame (the title's line wave asks for 89).

Reentrancy: the runtime is not reentrant. The stubs hold the SNES IRQ off;
an NMI that comes in the runtime, in the game's IRQ handler or in a lagging
frame's NES NMI handler does only the vblank's transfers and leaves the rest
to an SNES IRQ taken as soon as the runtime is left (or to the handler's
end). The interrupts work on a stack of their own (`$1FFF` down: the game
keeps the sound driver's variables low in page 1), and the game's handlers
run on the game's stack below what they interrupted. An interrupt returns
to code interrupted in a view in the view the banks map now (the NES NMI
handler leaves R7 on the sound bank: the interrupted code is in a fixed
bank). A frame whose queue the vblank has not taken yet is left out.

Results: the first 300 logic frames' RAM equals the NES's (but for the stack
page, the OAM buffer, the IRQ bytes, the RNG and a lag-dependent scratch
byte); the title menu is the NES's picture pixel for pixel. The game lags:
the intro runs at about half speed, the attract demo at a quarter
(`python3 -m tools.snes.profile`: the runtime takes 70-80% of the frame).

Debug builds: `make snes RT_FLAGS=-DVIEW_LOG` (the last 64 view switches at
`$7E:4F00`), `RT_FLAGS=-DTIME_LOG` (events with their beam line at
`$7E:4E00`).

## Not yet

Speed (see above); the IRQ handlers that write at several lines from one
site (`irq_parallax_bands`: 67% agreement in `snes/irq_sites.inc`); mid-frame
PPUDATA writes (they reach VRAM at the next vblank).
