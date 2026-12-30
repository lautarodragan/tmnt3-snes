; boot.asm -- the SNES port's start-up: native mode, FastROM, every register,
; WRAM, VRAM, CGRAM and OAM cleared, then the runtime starts the game
; (snes/runtime/nmi.asm: rt_boot_game, into the NES reset handler). Also the
; end of bank 31 that every view carries (VIEWTAIL, snes/snes.cfg): the
; interrupt entries, the SNES header and the vectors.
;
; snes_magic holds "SNES" once the start-up is done (tests/test_snes.py).
; Its last step puts the build id in WRAM (snes/runtime/build_id.asm).

.p816
.smart

.include "snes.inc"

.import rt_build_id_boot, rt_nmi, rt_irq


.segment "BSS"
snes_magic:  .res 4      ; $0800: "SNES" when the start-up is done

.segment "RODATA"
zero:
    .byte $00

.segment "CODE"

; Entered from reset_entry (bank 0) in native mode, interrupts off.
.proc boot
    rep #$10
    sep #$20
    .a8
    .i16
    ldx #$1FFF
    txs
    lda #$80
    pha
    plb                     ; data bank $80: registers below $8000, view 0 above
    pea $0000
    pld                     ; direct page 0
    lda #$01
    sta MEMSEL              ; FastROM
    stz NMITIMEN
    lda #$8F
    sta INIDISP             ; forced blank

    ; PPU registers $2101-$2133 to 0 (the scroll registers take two writes)
    ldx #$2101
:   stz $0000,x
    stz $0000,x
    inx
    cpx #$2134
    bne :-
    ; CPU registers $4201-$420C to 0 (not MEMSEL)
    ldx #$4201
:   stz $0000,x
    inx
    cpx #$420D
    bne :-

    ; WRAM: all 128 KB to 0 (the NES RAM starts zeroed, as in the harness).
    ; Inline, not with dma_zero: it clears the stack too.
    stz WMADDL
    stz WMADDM
    stz WMADDH
    lda #$08                ; fixed source, one register
    sta DMAP0
    lda #WMDATA & $FF
    sta BBAD0
    ldx #.loword(zero)
    stx A1T0L
    lda #^zero
    sta A1B0
    ldx #$0000              ; 64 KB, twice
    stx DAS0L
    lda #$01
    sta MDMAEN
    stx DAS0L
    sta MDMAEN
    lda #$08
    ldy #$0000
    ; VRAM: 64 KB to 0
    lda #$80
    sta VMAIN               ; increment after the high byte
    stz VMADDL
    stz VMADDH
    lda #$09                ; fixed source, two registers ($2118/$2119)
    ldx #VMDATAL & $FF
    jsr dma_zero
    ; CGRAM: 512 bytes to 0
    stz CGADD
    lda #$08
    ldx #CGDATA & $FF
    ldy #$0200
    jsr dma_zero
    ; OAM: every object off screen (Y = 240), small, high table 0
    stz OAMADDL
    stz OAMADDH
    ldx #128
:   stz OAMDATA             ; X
    lda #$F0
    sta OAMDATA             ; Y
    stz OAMDATA             ; tile
    stz OAMDATA             ; attributes
    dex
    bne :-
    ldx #32
:   stz OAMDATA
    dex
    bne :-

    rep #$20
    .a16
    lda #'S' | 'N' << 8
    sta snes_magic
    lda #'E' | 'S' << 8
    sta snes_magic + 2
    sep #$20
    .a8
    jml rt_build_id_boot    ; the build id to WRAM, then rt_boot_game
.endproc

; A DMA on channel 0 from the zero byte: A = mode, X = B-bus register (low
; byte), Y = byte count (0: 64 KB).
.proc dma_zero
    .a8
    .i16
    sta DMAP0
    pha
    txa
    sta BBAD0
    pla
    phx
    ldx #.loword(zero)
    stx A1T0L
    plx
    pha
    lda #^zero
    sta A1B0
    sty DAS0L
    lda #$01
    sta MDMAEN
    pla
    rts
.endproc


; BRK, COP, ABORT: red screen, stop.
.proc crash
    sep #$20
    .a8
    lda #$80
    pha
    plb
    lda #$8F
    sta INIDISP
    stz CGADD
    lda #$1F
    sta CGDATA
    stz CGDATA
    lda #$0F
    sta INIDISP
    stp
.endproc

; --- the end of bank 31 in every view (VIEWTAIL; snes/snes.cfg) -----------

.segment "VIEWCODE"
; The reset vector leads here in emulation mode, the native vectors in
; native mode; all of them are in bank 0, which is view 0.
reset_entry:
    sei
    clc
    xce                     ; native mode
    jml boot
nmi_entry:
    jml rt_nmi
crash_entry:
    jml crash
irq_entry:
    jml rt_irq

.segment "HEADER"
    ; $FFC0: title, 21 bytes
    .byte "TMNT3 SNES PORT      "
    .byte $31               ; $FFD5 map mode: HiROM, FastROM
    .byte $00               ; $FFD6 cartridge type: ROM only
    .byte $00               ; $FFD7 ROM size: set by tools/snes/mkrom.py
    .byte $00               ; $FFD8 SRAM: none
    .byte $01               ; $FFD9 region: North America
    .byte $00               ; $FFDA developer ID
    .byte $00               ; $FFDB version
    .word $FFFF             ; $FFDC checksum complement: set by mkrom.py
    .word $0000             ; $FFDE checksum: set by mkrom.py

.segment "VECTORS"
    ; $FF here keeps bank 31's bytes (mkrom.py): $FFF0-$FFF9 is data the game
    ; reads ("MSTR911008"), $FFFA and $FFFE the NES NMI and IRQ vectors.
    .word $FFFF             ; $FFE0
    .word $FFFF             ; $FFE2
    .addr crash_entry       ; $FFE4 native COP
    .addr crash_entry       ; $FFE6 native BRK
    .addr crash_entry       ; $FFE8 native ABORT
    .addr nmi_entry         ; $FFEA native NMI
    .word $FFFF             ; $FFEC
    .addr irq_entry         ; $FFEE native IRQ: the MMC3 IRQ (snes/runtime/irq.asm;
                            ; the SNES build moves the game's byte at $FFEF)
    .word $FFFF, $FFFF      ; $FFF0, $FFF2
    .word $FFFF, $FFFF      ; $FFF4, $FFF6
    .word $FFFF             ; $FFF8
    .word $FFFF             ; $FFFA emulation NMI: the NES one
    .addr reset_entry       ; $FFFC emulation RESET
    .word $FFFF             ; $FFFE emulation IRQ/BRK: the NES one ($00E3)
