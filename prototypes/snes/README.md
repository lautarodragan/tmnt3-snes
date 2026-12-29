# SNES port prototypes

Throwaway research code for the SNES port design (`docs/snes-port.md`),
outside the build. Nothing here is part of `make`.

* `measure_hw.py`: plays stages with the scripted plays and the write watch
  of the patched Mesen core, and reports the NES hardware the game uses
  (MMC3 CHR bank changes, IRQ splits, mirroring, PPU queue size, APU use,
  sprites per frame and per line). Needs the core (`make cores`) and the ROM
  (`tools/emu/rom.py`).
