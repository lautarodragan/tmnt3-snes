# TMNT III: The Manhattan Project — SNES port

A port of *Teenage Mutant Ninja Turtles III: The Manhattan Project* (NES,
USA) to the Super Nintendo that keeps the game exactly as it is, without
its lag and its sprite flicker: the game's own 6502 code, assembled from the
disassembly and run natively by the 65816, inside an SNES runtime that
turns what the game writes to the NES PPU, APU and MMC3 into SNES terms
(views for the bank switching, CHR images, HDMA for the raster effects, the
sound on the SPC700).

The game itself is not here. It comes from the NES disassembly,
[lautarodragan/tmnt3-disassembly](https://github.com/lautarodragan/tmnt3-disassembly),
which rebuilds the original cartridge byte for byte and knows nothing of
this port. This repository holds only what the port adds: the runtime
(`snes/`), its changes to the game's source (`snes/patches/`,
`snes/include/`), the tools (`tools/snes/`), the tests and the design docs.
No ROM is ever committed, NES or SNES.

- [`docs/snes-port.md`](docs/snes-port.md): the design (prior art, what the
  game asks of the NES, the port dependency by dependency, verification)
- [`docs/snes-native.md`](docs/snes-native.md): the native presentation
  layer, the progress notes (§9) and the build id (§10)
- [`docs/snes-hw-sites.md`](docs/snes-hw-sites.md): every NES hardware
  access in the game and its macro

## Building

Requirements: GNU make, Python 3 (`pip install -r requirements.txt`),
[cc65](https://github.com/cc65/cc65) V2.19 (`ca65`, `ld65`; see the
disassembly's README), and a checkout of the disassembly next to this one:

```
git clone https://github.com/lautarodragan/tmnt3-disassembly
git clone https://github.com/lautarodragan/tmnt3-snes
cd tmnt3-snes
git -C ../tmnt3-disassembly checkout $(sed 's/#.*//' disassembly.ref | awk 'NF {print $1; exit}')
make                    # build/tmnt3-snes.sfc
```

Elsewhere: `make TMNT3_DISASM=/path/to/tmnt3-disassembly` (or export
`TMNT3_DISASM`; the Python tools read it too). The build does not need the
original ROM: the NES build it takes the CHR and the sound samples from is
the disassembly's own (`make -C $TMNT3_DISASM`, checked against its SHA-1).

```
make                    # build/tmnt3-snes.sfc (HiROM, FastROM, 2 MB)
make snes-check         # snes/views.txt up to date with the disassembly's CDL
make disasm-check       # the disassembly checkout is disassembly.ref, unchanged
make snes-cores         # the SNES libretro cores (snes9x, bsnes) into build/cores/
make nes-cores          # the disassembly's Mesen core (its build/cores/)
make test               # the pytest suite (tests/; emulator tests skip without cores)
python3 -m tools.snes.romcmp A.sfc B.sfc   # two builds the same but for the build id?
```

Tests that play the NES use the disassembly's harness (`tools/emu/`, its
Mesen core and its byte-identical `build/tmnt3.nes`, or `$TMNT3_ROM`).
`SNES_PARITY=1` turns on the long NES/SNES parity test
(`tests/test_snes_parity.py`).

## `disassembly.ref`

`disassembly.ref` pins the disassembly commit this repository is known to
build from (the full sha, one line; `#` starts a comment). CI
(`.github/workflows/snes.yml`) fetches exactly that commit, shallow, into
`../tmnt3-disassembly`:

```
git init; git remote add origin https://github.com/lautarodragan/tmnt3-disassembly
git fetch --depth 1 origin <sha>; git checkout FETCH_HEAD
```

There is no submodule: locally any checkout works, and the build id says
whether it was the pinned one (below). To move to a newer disassembly:
check it out, `make` and run the tests (a patch that no longer fits stops
the build with the hunk's name: see Patches), fix what needs fixing, then
write its full sha into `disassembly.ref` and commit both together.

## How the build uses the disassembly

`tools/snes/disasm.py` finds the checkout (`$TMNT3_DISASM`, default
`../tmnt3-disassembly`) and is the one place that knows its layout:

1. **The program's source.** `tools/snes/patch_src.py` copies the
   disassembly's `src/` to `build/snes/src/`, leaving out the files
   `snes/include/` replaces (`hw.inc`), and applies `snes/patches/`.
2. **The program.** ca65 assembles `build/snes/src/main.asm` with
   `-I build/snes/src -I snes/include -I build/snes -I snes` (ca65 looks in
   the including file's directory first, then the `-I` directories in
   order), so the game's `.include "hw.inc"` finds the SNES version: every
   hardware access of the game is a macro (`ppu_sta PPUCTRL`, …) that the
   disassembly's `hw.inc` assembles to the instruction itself and this one
   to a call of the runtime, the same size. ld65 links it with
   `snes/program.cfg` in the shape of the cartridge.
3. **The ROM.** `tools/snes/mkrom.py` lays the program's banks out in views
   with the runtime (`snes/`, linked by `snes/snes.cfg`), the CHR images and
   the sound program (`tools/snes/layout.py`, from the disassembly's NES
   build) and the view set (`snes/views.txt`, from the disassembly's CDL).
4. **The harness.** `tools/` has no `__init__.py` in either repository:
   it is a namespace package, and `tools/snes/__init__.py` appends the
   disassembly to `sys.path`, so `tools.emu` (Mesen, the plays, logic-frame
   sync) is the disassembly's and `tools.snes` is this repository's
   (`tools/snes/emu.py`: the SNES console; `tools/snes/sync.py`: the SNES
   machines added to `tools.emu.sync`'s).

The sound: the game's sound driver (bank 26) runs on the SPC700, translated
to SPC700 code (`tools/snes/sound_xlate.py`), and the 65816 only sends it the
sound starts and the runs ([`docs/snes-native.md`](docs/snes-native.md) 6).
The last commit with the earlier path, the driver on the 65816, is 9eaeaa5.

One deliberate difference from the NES's picture: while the screen scrolls,
the NES shows up to 7 pixels of the column entering at the right edge with
wrong tiles or colours (the game writes it when part of it is in the picture
already); the port shows it right from its first pixel
([`docs/snes-native.md`](docs/snes-native.md) 9.4).

The dependency is one way: nothing in the disassembly refers to this
repository.

## Patches

The port's changes to the game's code are in `snes/patches/<file>.patch`,
one per file of `src/` it changes, as hunks anchored at labels:

```
@@ draw_metasprite_oam @@
     beq loc_0CAFCA
     sta zp_0B
-    ldx zp_0C
-@loop:
 …
+    jsl rt_draw_oam_pieces      ; (the SNES build: snes/runtime/oam.asm)
+    rts
+    .res 71 - (* - draw_metasprite_oam), $FF    ; (the NES size: the data after stays where it is)
 loc_0CAFC8:
```

`@@ LABEL @@` names a global label of the file, defined once (`@@ ^ @@`:
the start of the file). The hunk's old text (its ` ` context and `-`
lines) must appear exactly, and exactly once, starting between that label
and the next global label; then it is replaced by the ` ` and `+` lines.
Anything else stops the build with the patch, the hunk and the label, so a
change in the disassembly under a patch never assembles silently into
something else. Hunks apply in order and may not overlap.

The patches are source, not binary: many keep the NES byte count (`.res`
padding to the NES size, as above), but banks 30 and 31 are laid out
differently in the SNES program (the DMC samples' space in bank 31 holds
the SNES-only code; routines there and in bank 30 change size), and the
whole program is reassembled, so every reference follows its label.

To change a patch, edit the patched copy and regenerate:

```
make build/snes/src/main.asm            # the patched copy
cp -r build/snes/src /tmp/edit          # edit /tmp/edit/*.asm
python3 -m tools.snes.patch_src --make /tmp/edit
make && make test
```

`tests/test_patch_src.py` checks the mechanism and that every patch fits
the disassembly checkout.

## The build id

Every build carries `TMNT3SNES:<sha>[+]` at `$C0:7FE0` and, after start-up,
in WRAM at `$7F:0000`: `<sha>` is this repository's commit (short), `+`
when its tree had changes or the disassembly checkout was not
`disassembly.ref` unchanged (`docs/snes-native.md` §10,
`python3 -m tools.snes.build_id ROM|savestate`).

## History

The port was developed inside tmnt3-disassembly up to its commit
[01dad04](https://github.com/lautarodragan/tmnt3-disassembly/commit/01dad04)
and moved here with its history (`git filter-repo` of the port's paths:
`snes/`, `tools/snes/`, the SNES tests, docs and core patches;
`tools/emu/snes.py` became `tools/snes/emu.py`, `tools/compare.py` and
`tools/parity.py` moved under `tools/snes/`, `src/hw.inc`'s SNES half and
`src/hw_stubs.inc` became `snes/include/`). The `.ifdef SNES` blocks the
disassembly had became `snes/patches/`; the first build here is
byte-identical to 01dad04's but for the build id and the header checksum.
Older notes in the docs name paths as they were then (`src/` is the
disassembly's; an `.ifdef SNES` block is now a hunk of `snes/patches/`).
