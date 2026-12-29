; player.asm -- test driver of the runtime (tools/snes/runtime_test.py): plays
; a trace of the NES's PPU, mapper and APU accesses, recorded from Mesen with
; the write watch (tools/snes/ppu_trace.py), through the runtime's entry
; points, one NES frame per SNES frame, the runtime's vblank flushing each.
; The harness compares VRAM, CGRAM and OAM with the NES's state.
;
; Trace (from the address in the test header), per NES frame, events up to $00:
;   $01-$07 v   a write of v to $2000+n-1 (PPUCTRL ... PPUDATA; not $2002)
;   $03, $08    a read of PPUSTATUS, of PPUDATA
;   $09 + 256   OAM DMA of these 256 bytes (copied to page 2 first)
;   $0A/$0B/$0C v   MMC3 $8000 / $8001 / $A000
;   $0D n + n   n writes to PPUDATA
;   $0E L       the writes that follow take effect at NES line L (mid-frame)
;   $0F L       the same, written after cycle 257 (rt_split_line_late)
;   $10+r v     a write of v to $4000+r
;   $00         end of the frame
;
; RAM for the harness: $0010 go (set it to start), $0012 frames flushed (word),
; $0014 ready (internal), $0016 waiting for go, $0018 trace pointer.

.p816
.smart

.include "rt.inc"

.import rt_init, rt_vblank, rt_frame_end, rt_apu_upload, rt_apu_frame
.import rt_ppu_write_2000, rt_ppu_write_2001, rt_ppu_write_2003, rt_ppu_write_2004
.import rt_ppu_write_2005, rt_ppu_write_2006, rt_ppu_write_2007
.import rt_ppu_read_2002, rt_ppu_read_2007, rt_oam_dma
.import rt_mmc3_select, rt_mmc3_data, rt_mmc3_mirror, rt_split_line, rt_split_line_late
.import rt_apu_w00, rt_apu_w01, rt_apu_w02, rt_apu_w03, rt_apu_w04, rt_apu_w05
.import rt_apu_w06, rt_apu_w07, rt_apu_w08, rt_apu_w09, rt_apu_w0a, rt_apu_w0b
.import rt_apu_w0c, rt_apu_w0d, rt_apu_w0e, rt_apu_w0f, rt_apu_w10, rt_apu_w11
.import rt_apu_w12, rt_apu_w13, rt_apu_w15, rt_apu_w17

GO     = $10
FRAMES = $12
READY  = $14
WAITING = $16
PTR    = $18

.segment "PLAYER"

reset:
    sei
    clc
    xce
    rep #$10
    sep #$20
    .a8
    .i16
    ldx #$1FFF
    txs
    lda #$00
    pha
    plb
    pea $0000
    pld
    lda #$01
    sta MEMSEL
    stz NMITIMEN
    lda #$8F
    sta INIDISP
    ldx #$2101
:   stz $0000,x
    stz $0000,x
    inx
    cpx #$2134
    bne :-
    ldx #$4201
:   stz $0000,x
    inx
    cpx #$420D
    bne :-
    ; WRAM, VRAM, CGRAM to zero
    stz WMADDL
    stz WMADDM
    stz WMADDH
    lda #$08
    sta DMAP0
    lda #<WMDATA
    sta BBAD0
    ldx #.loword(zero)
    stx A1T0L
    lda #^zero
    sta A1B0
    ldx #0
    stx DAS0L
    lda #1
    sta MDMAEN
    stx DAS0L
    sta MDMAEN
    lda #$80
    sta VMAIN
    stz VMADDL
    stz VMADDH
    lda #$09
    sta DMAP0
    lda #<VMDATAL
    sta BBAD0
    stx DAS0L
    lda #1
    sta MDMAEN
    stz CGADD
    lda #$08
    sta DMAP0
    lda #<CGDATA
    sta BBAD0
    ldx #512
    stx DAS0L
    lda #1
    sta MDMAEN

    jsl rt_init
    lda test_flags
    and #$01
    beq :+
    jsl rt_apu_upload
:   ldx test_trace
    stx PTR
    lda test_trace + 2
    sta PTR + 2
    lda #$80
    sta NMITIMEN
    lda #1
    sta WAITING
@wait_go:
    lda GO
    beq @wait_go

@frame:
    jsr get
    cmp #0
    beq @end_of_frame
    jsr event
    bra @frame
@end_of_frame:
    jsl rt_frame_end
    lda #1
    sta READY
:   lda READY
    bne :-
    bra @frame

get:
    lda [PTR]
    rep #$20
    .a16
    inc PTR
    sep #$20
    .a8
    bne :+
    inc PTR + 2
:   rts

; A = the event's code
event:
    cmp #$10
    bcs @apu
    rep #$20
    .a16
    and #$000F
    asl
    tax
    sep #$20
    .a8
    jmp (events,x)
@apu:
    sec
    sbc #$10
    rep #$20
    .a16
    and #$001F
    asl
    tax
    sep #$20
    .a8
    jsr get
    jmp (apu_events,x)

events:
    .addr ev_none, ev_2000, ev_2001, ev_r2002, ev_2003, ev_2005, ev_2006, ev_2007
    .addr ev_r2007, ev_oam, ev_8000, ev_8001, ev_a000, ev_run, ev_split, ev_split_late

ev_none:  rts
ev_2000:  jsr get
          jsl rt_ppu_write_2000
          rts
ev_2001:  jsr get
          jsl rt_ppu_write_2001
          rts
ev_r2002: jsl rt_ppu_read_2002
          rts
ev_2003:  jsr get
          jsl rt_ppu_write_2003
          rts
ev_2005:  jsr get
          jsl rt_ppu_write_2005
          rts
ev_2006:  jsr get
          jsl rt_ppu_write_2006
          rts
ev_2007:  jsr get
          jsl rt_ppu_write_2007
          rts
ev_r2007: jsl rt_ppu_read_2007
          rts
ev_oam:   ldy #0
:         jsr get
          sta $0200,y
          iny
          cpy #256
          bne :-
          lda #$02
          jsl rt_oam_dma
          rts
ev_8000:  jsr get
          jsl rt_mmc3_select
          rts
ev_8001:  jsr get
          jsl rt_mmc3_data
          rts
ev_a000:  jsr get
          jsl rt_mmc3_mirror
          rts
ev_split: jsr get
          jsl rt_split_line
          rts
ev_split_late: jsr get
          jsl rt_split_line_late
          rts
ev_run:   jsr get
          rep #$20
          .a16
          and #$00FF
          tay
          sep #$20
          .a8
:         jsr get
          jsl rt_ppu_write_2007
          dey
          bne :-
          rts

.macro APU_EV name
    .local here
    jsl name
    rts
.endmacro
apu_events:
    .addr a00, a01, a02, a03, a04, a05, a06, a07, a08, a09, a0a, a0b, a0c, a0d, a0e, a0f
    .addr a10, a11, a12, a13, ev_none, a15, ev_none, a17
    .addr ev_none, ev_none, ev_none, ev_none, ev_none, ev_none, ev_none, ev_none
a00: APU_EV rt_apu_w00
a01: APU_EV rt_apu_w01
a02: APU_EV rt_apu_w02
a03: APU_EV rt_apu_w03
a04: APU_EV rt_apu_w04
a05: APU_EV rt_apu_w05
a06: APU_EV rt_apu_w06
a07: APU_EV rt_apu_w07
a08: APU_EV rt_apu_w08
a09: APU_EV rt_apu_w09
a0a: APU_EV rt_apu_w0a
a0b: APU_EV rt_apu_w0b
a0c: APU_EV rt_apu_w0c
a0d: APU_EV rt_apu_w0d
a0e: APU_EV rt_apu_w0e
a0f: APU_EV rt_apu_w0f
a10: APU_EV rt_apu_w10
a11: APU_EV rt_apu_w11
a12: APU_EV rt_apu_w12
a13: APU_EV rt_apu_w13
a15: APU_EV rt_apu_w15
a17: APU_EV rt_apu_w17

nmi:
    rep #$30
    pha
    phx
    phy
    phb
    phd
    sep #$20
    .a8
    lda #$00
    pha
    plb
    pea $0000
    pld
    lda RDNMI
    lda READY
    beq @done
    jsl rt_vblank
    lda test_flags
    and #$01
    beq :+
    jsl rt_apu_frame
:   rep #$20
    .a16
    inc FRAMES
    sep #$20
    .a8
    stz READY
@done:
    rep #$30
    pld
    plb
    ply
    plx
    pla
    rti

crash:
    stp

zero: .byte 0

.segment "TESTHDR"
test_trace: .faraddr 0          ; set by tools/snes/runtime_test.py
test_flags: .byte 0             ; bit 0: upload the sound program, send packets

.segment "HEADER"
    .byte "TMNT3 RUNTIME TEST   "
    .byte $31, $00, $00, $00, $01, $00, $00
    .word $FFFF, $0000
.segment "VECTORS"
    .word $FFFF, $FFFF
    .addr crash, crash, crash, nmi, $FFFF, crash
    .word $FFFF, $FFFF
    .addr crash, crash, crash, nmi, reset, crash
