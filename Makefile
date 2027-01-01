# TMNT III: The Manhattan Project -- the SNES port, built from the NES
# disassembly (lautarodragan/tmnt3-disassembly; README).
#
#   make            build/tmnt3-snes.sfc (HiROM FastROM)
#   make snes       the same
#   make snes-check snes/views.txt up to date with the disassembly's CDL
#   make snes-cores the SNES libretro cores (snes9x with CDL and memory API, bsnes)
#   make nes-cores  the disassembly's Mesen core (for the tests that play the NES)
#   make disasm-check  the disassembly checkout is disassembly.ref, unchanged
#   make test       the pytest suite
#   make clean
#
# The disassembly: $(TMNT3_DISASM), default ../tmnt3-disassembly. This
# repository takes its src/ and assets/ (copied to build/snes/src with
# snes/patches/ applied), its NES build (`make -C $(TMNT3_DISASM)`), its CDL
# and its tools/emu/ harness; the disassembly knows nothing of this one.

TMNT3_DISASM ?= ../tmnt3-disassembly
export TMNT3_DISASM
D := $(TMNT3_DISASM)

CA65   ?= ca65
LD65   ?= ld65
PYTHON ?= python3

.DEFAULT_GOAL := snes
.DELETE_ON_ERROR:

snes_rom := build/tmnt3-snes.sfc
nes_rom  := $(D)/build/tmnt3.nes
d_src    := $(shell find $(D)/src -type f 2>/dev/null)
d_assets := $(shell find $(D)/assets -type f 2>/dev/null)
patches  := $(wildcard snes/patches/*.patch)
includes := $(wildcard snes/include/*.inc)

ifeq ($(wildcard $(D)/src/main.asm),)
$(error no disassembly at $(D): clone lautarodragan/tmnt3-disassembly there or set TMNT3_DISASM (README))
endif

.PHONY: snes snes-check snes-cores nes-cores disasm-check test clean snes-sound snes-sound-test snes-runtime-test

snes: $(snes_rom)

build/snes:
	mkdir -p build/snes

# The NES ROM, the disassembly's own byte-identical build (its `make`
# checks it against its tmnt3.sha1): the CHR and the sound program's
# samples are taken from it.
$(nes_rom): $(d_src) $(d_assets)
	$(MAKE) -C $(D) compare

# The SNES program's source: the disassembly's src/ with snes/patches/
# applied (tools/snes/patch_src.py; README: Patches), without the files
# snes/include/ replaces (hw.inc).
build/snes/src/main.asm: $(d_src) $(patches) $(includes) tools/snes/patch_src.py | build/snes
	$(PYTHON) -m tools.snes.patch_src --out build/snes/src

# ca65 looks for an include in the including file's directory first, then
# in the -I directories in order: build/snes/src (the patched copy), then
# snes/include (hw.inc, hw_stubs.inc), build/snes (rt_symbols.inc), snes
# (irq_sites.inc).
SNES_CA65FLAGS := --cpu 65816 -I snes --bin-include-dir build/snes
PROGRAM_CA65FLAGS := -g -I build/snes/src -I snes/include -I build/snes -I snes --bin-include-dir $(D)/assets

# SPC_DRIVER=1 (the default): the sound driver (bank 26) on the SPC700, the
# 65816 sending it requests and runs (docs/snes-native.md 6). SPC_DRIVER=0:
# the driver on the 65816 and a packet of APU writes per run, as before (kept
# for comparison). An assemble-time option; build/snes/options.txt keeps the
# options of the last build, so that changing one rebuilds what it changes.
SPC_DRIVER ?= 1
ifeq ($(SPC_DRIVER),1)
RT_FLAGS += -D SPC_DRIVER
PROGRAM_CA65FLAGS += -D SPC_DRIVER
APU_FLAGS := --driver
LAYOUT_FLAGS := --driver build/snes/apu_driver.json
endif

build/snes/options.txt: FORCE | build/snes
	@echo "SPC_DRIVER=$(SPC_DRIVER)" | cmp -s - $@ || echo "SPC_DRIVER=$(SPC_DRIVER)" > $@

# build/tmnt3-snes.sfc: HiROM FastROM. The runtime (snes/*.asm, linked by
# snes/snes.cfg) plus the views of snes/views.txt, laid out by
# tools/snes/mkrom.py from the NES-shaped program.
snes_src := $(wildcard snes/*.asm snes/*.inc)

build/snes/view_table.bin: snes/views.txt tools/snes/views.py | build/snes
	$(PYTHON) -m tools.snes.views --views snes/views.txt --table $@

build/snes/runtime.o: $(snes_src) | build/snes
	$(CA65) $(SNES_CA65FLAGS) -o $@ snes/boot.asm

# The runtime (snes/runtime/*.asm, linked with the start-up stub) and its
# data: the CHR images and the sound program, placed by tools/snes/layout.py
# in the lower halves of banks $C1 and up (build/snes/layout.inc, .json).
rt_modules := ppu oam vblank apu data verify init hwentry nmi irq build_id enemy
rt_objs    := $(patsubst %,build/snes/rt_%.o,$(rt_modules))
rt_src     := $(wildcard snes/runtime/*.asm snes/runtime/*.inc)

build/snes/layout.inc: $(nes_rom) build/snes/apu.bin snes/runtime/nes_palette.txt tools/snes/layout.py build/snes/options.txt | build/snes
	$(PYTHON) -m tools.snes.layout --nes $(nes_rom) --apu build/snes/apu.bin $(LAYOUT_FLAGS)

build/snes/rt_%.o: snes/runtime/%.asm $(rt_src) snes/snes.inc build/snes/layout.inc build/snes/view_table.bin build/snes/src/main.asm build/snes/options.txt | build/snes
	$(CA65) $(SNES_CA65FLAGS) $(RT_FLAGS) -I snes/runtime -I build/snes -I build/snes/src -o $@ $<

# The build id (snes/runtime/build_id.asm, docs/snes-native.md): this
# repository's git commit, "+" when its tree has changes or the disassembly
# checkout is not disassembly.ref unchanged; rewritten only when it changes.
build/snes/build_id.inc: FORCE | build/snes
	$(PYTHON) -m tools.snes.build_id --inc $@

build/snes/rt_build_id.o: build/snes/build_id.inc

.PHONY: FORCE
FORCE:

build/snes/runtime.bin: build/snes/runtime.o $(rt_objs) snes/snes.cfg
	$(LD65) -C snes/snes.cfg -m build/tmnt3-snes.map -Ln build/tmnt3-snes.lbl -o $@ build/snes/runtime.o $(rt_objs)

# The program: the patched src/ (snes/include/hw.inc calls the runtime,
# whose addresses build/snes/rt_symbols.inc gives), linked in the shape of
# the cartridge by snes/program.cfg: the banks the views are made of.
build/snes/rt_symbols.inc: build/snes/runtime.bin
	sed -n 's/^al \([0-9A-F]*\) \.\(rt_[A-Za-z0-9_]*\)$$/\2 = $$\1/p' build/tmnt3-snes.lbl > $@

build/snes/program.o: build/snes/src/main.asm $(includes) $(d_assets) build/snes/rt_symbols.inc snes/irq_sites.inc build/snes/options.txt | build/snes
	$(CA65) $(PROGRAM_CA65FLAGS) -o $@ build/snes/src/main.asm

build/snes/program.nes: build/snes/program.o snes/program.cfg
	$(LD65) -C snes/program.cfg -m build/snes/program.map -Ln build/snes/program.lbl \
	    --dbgfile build/snes/program.dbg -o $@ build/snes/program.o

$(snes_rom): build/snes/program.nes build/snes/runtime.bin build/snes/layout.inc snes/views.txt tools/snes/mkrom.py tools/snes/views.py tools/snes/sprites.py
	$(PYTHON) -m tools.snes.mkrom --prg build/snes/program.nes --views snes/views.txt \
	    --sprites build/snes/program.dbg \
	    --runtime build/snes/runtime.bin --layout build/snes/layout.json \
	    --out $@ --map build/tmnt3-snes.views

# The runtime against the NES (tools/snes/runtime_test.py): a trace of the
# game's PPU, mapper and APU accesses played through it in snes9x, VRAM,
# CGRAM, OAM and the sound packets compared after every frame.
snes-runtime-test: $(nes_rom)
	$(PYTHON) -m tools.snes.runtime_test --play stage2 --frames 4000 --apu

snes-check:
	$(PYTHON) -m tools.snes.views --check

snes-cores:
	cores/build.sh snes9x
	cores/build.sh bsnes

nes-cores:
	$(MAKE) -C $(D) cores

disasm-check:
	$(PYTHON) -m tools.snes.disasm --check

# The sound program (snes/sound/, docs/snes-port.md 3.7): build/snes/apu.bin,
# the SPC700 image the runtime will upload. snes-sound-test records stage 2's
# APU writes from the NES (Mesen), plays them through the program in snes9x
# and compares the audio (out/sound/stage2_{nes,snes}.wav, report on stdout).
snes-sound: build/snes/apu.bin

build/snes/apu.bin: $(nes_rom) snes/sound/apu.s $(D)/cdl/tmnt3.cdl tools/snes/apu_build.py tools/snes/brr.py tools/snes/spcasm.py tools/snes/sound_xlate.py build/snes/options.txt | build/snes
	$(PYTHON) -m tools.snes.apu_build --nes $(nes_rom) --out $@ $(APU_FLAGS)

snes-sound-test: $(nes_rom)
	$(PYTHON) -m tools.snes.apu_log stage2 --frames 6000
	$(PYTHON) -m tools.snes.apu_test --solo

TESTS ?= tests
test: $(snes_rom)
	$(PYTHON) -m pytest -ra $(TESTS)

clean:
	rm -rf build/snes out
	rm -f $(snes_rom) build/tmnt3-snes.views build/tmnt3-snes.map build/tmnt3-snes.lbl
