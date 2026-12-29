; rt.inc -- the SNES port's runtime (snes/runtime/): conventions, RAM, VRAM.
;
; Calling convention of the entry points the src/hw.inc macros call (JSL):
; the NES code runs in native mode with 8-bit A, X, Y, the data bank on its
; view ($80 + view), the direct page at 0. Every entry point preserves A, X,
; Y, the data bank and P (the store it replaces changes no flag); the read
; entry points return the value in A (or Y for rt_ppu_read_2002_y) with N
; and Z set from it, as the load they replace does.
;
; RAM: the NES RAM is WRAM $0000-$07FF (the game's, untouched). The runtime's
; small variables are in $0800-$1FFF (BSS, snes/snes.cfg), reached with
; absolute addressing from any bank $00-$3F/$80-$BF; its buffers are in
; WRAM $7E:2000 and up, reached with long addressing.

.include "snes.inc"

; --- buffers in WRAM bank $7E (long addressing) ------------------------------
RT_TILEMAP   = $7E2000      ; 2 x 32 x 32 tilemap words: NES nametables 0, 1
RT_ATTR      = $7E3000      ; 2 x 64 attribute bytes, as the NES holds them
RT_OAM       = $7E3100      ; 544 bytes: the SNES OAM to DMA (512 + high table)
RT_APU_LOG   = $7E3400      ; test builds: packets sent (tests/test_snes_runtime.py)
RT_VIEW_LOG  = $7E4F00      ; the last 64 view switches: return address (3 bytes), new bank
RT_SPLITS    = $7E5000      ; 512 records of the frame's mid-frame writes (4 bytes)
RT_HDMA_A    = $7E6000      ; HDMA tables, double-buffered (split.asm)
RT_HDMA_B    = $7E7000

; --- VRAM (byte addresses; docs/snes-port.md 3.4) ----------------------------
VRAM_OBJ     = $0000        ; OBJ image: 256 4bpp tiles, R2-R5 in 4 blocks of 2 KB
VRAM_BG      = $2000        ; BG image: 256 2bpp tiles, R0, R1 in 2 blocks of 2 KB
VRAM_MAP     = $3000        ; BG1 tilemaps: nametable 0 at $3000, 1 at $3800

; PPUCTRL / PPUMASK bits used here
CTRL_INC32   = $04
CTRL_SPR16   = $20
MASK_BG      = $08
MASK_SPR     = $10

; .ifdef RT_TEST: test builds keep extra logs
