; boot.asm -- the SNES port's runtime, milestone 0 (docs/snes-port.md, 6):
; start-up in native mode and a test screen. No game code runs yet: the views
; (snes/views.txt) are in the ROM, but nothing jumps into them; the NES reset
; handler is reached once src/hw.inc exists (milestone 0, second half).
;
; The test screen shows the first 256 tiles of CHR bank 0 (converted to the
; SNES 2bpp format by tools/snes/chr.py) in a 16x16 grid on BG1, mode 0. The
; NMI counts frames in snes_frames and keeps pad 1 in snes_pad1; snes_magic
; holds "SNES" once the start-up is done (tests/test_snes.py reads them).

.p816
.smart

.include "snes.inc"

GRID_X     = 8           ; tile column of the grid's left edge
GRID_Y     = 6           ; tile row of its top
BLANK_TILE = $0100       ; a tile past the converted ones: zero after the VRAM clear
TILEMAP    = $1000       ; BG1 tilemap, VRAM word address (BG1SC = TILEMAP >> 8)

.segment "BSS"
snes_frames: .res 2      ; $0800: NMIs since start-up
snes_pad1:   .res 2      ; $0802: pad 1 (auto-joypad read, JOY1L)
snes_magic:  .res 4      ; $0804: "SNES" when the start-up is done

.segment "RODATA"
palette:
    .word $2800, $294A, $56B5, $7FFF    ; dark blue backdrop, grey, light grey, white
zero:
    .byte $00
chr_tiles:
    .incbin "chr_00.2bpp", 0, $1000
view_table:
    ; tools/snes/views.py --table: the view for each $A000/$C000 combination
    ; (index A * 32 + C; bit 7: not seen in the CDL). Unused until the bank
    ; switch routines are replaced (milestone 1).
    .incbin "view_table.bin"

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

    ; tiles to VRAM $0000
    stz VMADDL
    stz VMADDH
    lda #$01                ; increment source, two registers
    sta DMAP0
    lda #VMDATAL & $FF
    sta BBAD0
    ldx #.loword(chr_tiles)
    stx A1T0L
    lda #^chr_tiles
    sta A1B0
    ldx #$1000
    stx DAS0L
    lda #$01
    sta MDMAEN

    ; the tilemap: the 16x16 grid of tiles 0-255, BLANK_TILE around it
    ldx #TILEMAP
    stx VMADDL
    rep #$20
    .a16
    ldy #$0000              ; Y = row * 32 + column
@cell:
    tya
    and #$001F
    sec
    sbc #GRID_X
    cmp #16
    bcs @blank              ; also below GRID_X (borrow wraps)
    sta $00                 ; column in the grid
    tya
    lsr
    lsr
    lsr
    lsr
    lsr
    sec
    sbc #GRID_Y
    cmp #16
    bcs @blank
    asl
    asl
    asl
    asl
    ora $00
    bra @put
@blank:
    lda #BLANK_TILE
@put:
    sta VMDATAL
    iny
    cpy #32 * 32
    bne @cell
    stz $00
    sep #$20
    .a8

    ; palette 0, colours 0-3
    stz CGADD
    ldx #0
:   lda f:palette,x
    sta CGDATA
    inx
    cpx #8
    bne :-

    stz BGMODE              ; mode 0, 8x8 tiles
    lda #TILEMAP >> 8
    sta BG1SC               ; 32x32 at TILEMAP
    stz BG12NBA             ; BG1 tiles at VRAM 0
    lda #$FF
    sta BG1VOFS             ; vertical scroll -1: the first line shows line 0
    stz BG1VOFS
    lda #$01
    sta TM                  ; BG1 on the main screen

    rep #$20
    .a16
    lda #'S' | 'N' << 8
    sta snes_magic
    lda #'E' | 'S' << 8
    sta snes_magic + 2
    sep #$20
    .a8
    lda #$0F
    sta INIDISP             ; screen on, full brightness
    lda #$81
    sta NMITIMEN            ; NMI and auto-joypad read
@idle:
    wai
    bra @idle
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

; Native NMI, entered from nmi_entry (bank 0).
.proc nmi
    rep #$30
    .a16
    .i16
    pha
    phx
    phy
    phb
    phd
    sep #$20
    .a8
    lda #$80
    pha
    plb
    lda RDNMI               ; acknowledge
    rep #$20
    .a16
    inc snes_frames
    sep #$20
    .a8
:   lda HVBJOY
    and #$01
    bne :-                  ; auto-joypad read still running
    rep #$20
    .a16
    lda JOY1L
    sta snes_pad1
    rep #$30
    pld
    plb
    ply
    plx
    pla
    rti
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
    jml nmi
crash_entry:
    jml crash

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
    ; $FF here keeps bank 31's bytes (mkrom.py): $FFEF-$FFF9 is data the game
    ; reads ("\0MSTR911008"), $FFFA and $FFFE the NES NMI and IRQ vectors.
    .word $FFFF             ; $FFE0
    .word $FFFF             ; $FFE2
    .addr crash_entry       ; $FFE4 native COP
    .addr crash_entry       ; $FFE6 native BRK
    .addr crash_entry       ; $FFE8 native ABORT
    .addr nmi_entry         ; $FFEA native NMI
    .word $FFFF             ; $FFEC
    .byte $E3               ; $FFEE native IRQ: $00E3, the game's JMP in RAM,
                            ; as on the NES ($FFEF is the game's $00)
    .byte $FF               ; $FFEF
    .word $FFFF, $FFFF      ; $FFF0, $FFF2
    .word $FFFF, $FFFF      ; $FFF4, $FFF6
    .word $FFFF             ; $FFF8
    .word $FFFF             ; $FFFA emulation NMI: the NES one
    .addr reset_entry       ; $FFFC emulation RESET
    .word $FFFF             ; $FFFE emulation IRQ/BRK: the NES one ($00E3)
