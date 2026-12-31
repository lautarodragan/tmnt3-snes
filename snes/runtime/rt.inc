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
RT_OAM       = $7E17E0      ; 544 bytes: the SNES OAM to DMA (512 + high table); in the
                            ; low WRAM, as its two other buffers (oam.asm): absolute from
                            ; any bank $00-$3F/$80-$BF
RT_APU_LOG   = $7E3400      ; test builds: packets sent (tests/test_snes_runtime.py)
RT_VIEW_LOG  = $7E4F00      ; the last 64 view switches: return address (3 bytes), new bank
RT_SPLITS    = $7E5000      ; 512 records of the frame's mid-frame writes (4 bytes)
RT_HDMA_A    = $7E6000      ; HDMA tables, double-buffered (split.asm)
RT_HDMA_B    = $7E7000
TPL_BAND     = $334         ; split.inc's template signatures (bank $7E, from the signature):
                            ; its band entries (14 bytes; ppu.asm rt_tpl_band_set,
                            ; rt_tpl_bands), 0: none
RT_SITE_HASH = $7E8000      ; 256 x 4 bytes: irq_sites.inc by address hash (irq.asm)
RT_SITE_DIRECT = $7F0000    ; sites at $E000-$FFFF by address: the word delta | late << 8, 0 none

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

; --- a debug log of events with the beam's line (RT_TIME_LOG, 64 x 4 bytes:
; id, frame low byte, line) ---------------------------------------------------
RT_TIME_LOG  = $7E4E00
.global rt_tlog
.macro TLOG id              ; (make snes RT_FLAGS=-DTIME_LOG)
.ifdef TIME_LOG
    php
    sep #$20
    pha
    lda #id
    jsl rt_tlog
    pla
    plp
.endif
.endmacro

; --- the interrupts' own stack ------------------------------------------------
; The game keeps variables low in page 1 (the sound driver's, $0100 and up):
; its stack never comes near them on the NES, but the SNES's interrupts and
; the runtime's frames would take it there. rt_nmi and rt_irq work on a
; stack of their own, from RT_STACK down (rt_priv_sp: where it goes on), and
; the game's handlers they call run on the game's stack, below what they
; interrupted (rt_nes_sp).
RT_STACK     = $1FFF
.global rt_priv_sp, rt_nes_sp

; at an interrupt's entry (any register sizes; ta, ts: words of the entry's
; own for A and S, as an NMI may come in an IRQ's entry): to the own stack
; (unless already on it), there the interrupted S, the outer rt_nes_sp, then
; A, X, Y, DB, D. Leaves 16-bit A, X, Y.
;   offsets: D 1, DB 3, Y 4, X 6, A 8, outer rt_nes_sp 10, interrupted S 12
.macro GLUE_ENTER ta, ts
    rep #$30
    sta f:ta
    tsc
    sta f:ts
    cmp #$0200
    bcs :+                  ; (on the own stack already: interrupted glue code)
    lda f:rt_priv_sp
    tcs
:   lda f:ts
    pha
    lda f:rt_nes_sp
    pha
    lda f:ts
    cmp #$0200
    bcs :+
    sta f:rt_nes_sp         ; the game's code: its handlers go on below it
:   lda f:ta
    pha
    phx
    phy
    phb
    phd
.endmacro

; the end of an interrupt: tx, a word of the exit's own for A
.macro GLUE_LEAVE tx
    rep #$30
    pld
    plb
    ply
    plx
    pla
    sta f:tx
    pla
    sta f:rt_nes_sp
    pla
    tcs
    lda f:tx
    rti
.endmacro

; a game handler, entered as an interrupt enters it, on the game's stack;
; its RTI comes back to label back, on the own stack again. vec: the
; handler's address (3 bytes, for JML []). DB is set by the caller.
.macro CALL_NES vec, back
    rep #$30
    lda f:rt_priv_sp
    pha
    tsc
    sta f:rt_priv_sp
    lda f:rt_nes_sp
    tcs
    sep #$30
    phk
    pea back
    sei
    php
    jml [vec]
back:
    rep #$30
    lda f:rt_priv_sp
    tcs
    pla
    sta f:rt_priv_sp
.endmacro

; at the end of an interrupt (after GLUE_ENTER's frame, 8-bit A, 16-bit
; index): code interrupted in a view goes back to it in the view the banks
; map now (the handler may have switched them, as the NES's NMI handler
; leaves R7 on the sound bank: on the NES the interrupted code, in a fixed
; bank, does not see it; here it would run on in the old view), and its
; data bank with it
.macro VIEW_RETURN
    .a8
    .i16
    ldy #4
    lda (12,s),y            ; the interrupted bank (the interrupt's frame: P, PC, PB)
    bpl :+                  ; ($00-$7F: not a view)
    cmp #$C0
    bcs :+                  ; (the runtime)
    lda f:rt_view_bank
    sta (12,s),y
    lda 3,s                 ; the data bank
    bpl :+
    cmp #$C0
    bcs :+
    lda f:rt_view_bank
    sta 3,s
:
.endmacro

; the sound packet's next chunk, if one is on its way, or the next queued
; packet (apu.asm rt_apu_poll): at the runtime's frequent entry points.
; Keeps everything
.global rt_apu_poll, apu_chunk, apu_queued
.macro APU_POLL
.ifndef RT_TEST
    .local skip
    php
    sep #$20
    pha
    lda f:apu_chunk
    ora f:apu_queued
    beq skip
    jsl rt_apu_poll
skip:
    pla
    plp
.endif
.endmacro
