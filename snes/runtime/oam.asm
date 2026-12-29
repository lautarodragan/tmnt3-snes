; oam.asm -- OAM DMA ($4014): the NES sprite page converted to SNES objects
; (docs/snes-port.md 3.5).
;
; NES sprite i becomes SNES objects 2i (top 8x8 half) and 2i+1 (bottom), in
; the same order, so the NES's priority between sprites is kept; the SNES
; draws 32 objects on a line where the NES drew 8, so the per-line dropout
; (the flicker) goes. The game writes OAMADDR = 0 and DMAs page 2 every
; frame (measured with the write watch): no rotation to undo. Its own draw
; order alternation (draw_objects, by frame parity) is in oam_buffer and is
; kept as it is: the runtime changes no order.
;
;   Y       NES Y + 1 is the first line, the SNES draws an object from line
;           y; the SNES picture starts at NES line 6, so y = Y + 1 - 6 = Y - 5
;           (checked against Mesen's pictures, tools/snes/runtime_test.py).
;           Y >= $EF: not drawn (y = $F0, below the 224 lines)
;   tiles   8x16 (PPUCTRL bit 5): T & $FE on top, T | 1 below (swapped when
;           flipped vertically), from the OBJ image, which holds the pattern
;           table at $1000 in NES tile order. 8x8: T on top, no bottom object
;   attr    vertical and horizontal flip as they are, palette p -> OBJ
;           palette p, behind the background -> priority 1, else priority 2
;   X       as it is; the high table (X bit 8, size) stays 0

.p816
.smart

.include "rt.inc"

.export rt_oam_dma, rt_oam_init, rt_oam_dirty
.import rt_ctrl

.segment "BSS"
rt_oam_dirty:   .res 1
oam_attr:       .res 1
oam_top:        .res 1

.segment "CODE"

; A = the page (the game: 2)
.proc rt_oam_dma
    php
    rep #$30
    pha
    phx
    phy
    phb
    sep #$20
    .a8
    .i16
    xba
    lda #0
    xba                     ; A16 = page
    rep #$20
    .a16
    xba                     ; page * 256
    tay
    sep #$20
    .a8
    lda #$80                ; the NES RAM through bank $80 (WRAM $0000-$1FFF)
    pha
    plb
    ldx #0
@sprite:
    lda a:$0000,y           ; Y
    cmp #$EF
    bcc :+
    jmp @hidden
:   sec
    sbc #5
    sta f:RT_OAM + 1,x
    clc
    adc #8
    sta f:RT_OAM + 5,x
    lda a:$0003,y           ; X
    sta f:RT_OAM + 0,x
    sta f:RT_OAM + 4,x
    lda a:$0002,y           ; attributes
    and #$03
    asl
    sta oam_attr
    lda a:$0002,y
    and #$C0
    ora oam_attr
    sta oam_attr
    lda a:$0002,y
    and #$20
    beq :+
    lda #$10                ; behind the background: priority 1
    bra :++
:   lda #$20                ; priority 2
:   ora oam_attr
    sta f:RT_OAM + 3,x
    sta f:RT_OAM + 7,x
    lda rt_ctrl
    and #CTRL_SPR16
    beq @small
    lda a:$0001,y
    and #$FE
    sta oam_top
    lda a:$0002,y
    bmi @vflip
    lda oam_top
    sta f:RT_OAM + 2,x
    inc a
    sta f:RT_OAM + 6,x
    bra @next
@vflip:
    lda oam_top
    sta f:RT_OAM + 6,x
    inc a
    sta f:RT_OAM + 2,x
    bra @next
@small:
    lda a:$0001,y
    sta f:RT_OAM + 2,x
    lda #$F0
    sta f:RT_OAM + 5,x
    bra @next
@hidden:
    lda #$F0
    sta f:RT_OAM + 1,x
    sta f:RT_OAM + 5,x
@next:
    iny
    iny
    iny
    iny
    rep #$20
    .a16
    txa
    clc
    adc #8
    tax
    sep #$20
    .a8
    cpx #512
    beq :+
    jmp @sprite
:   lda #1
    sta rt_oam_dirty
    rep #$30
    plb
    ply
    plx
    pla
    plp
    rtl
.endproc

; every object off screen, the high table 0
.proc rt_oam_init
    php
    sep #$20
    rep #$10
    .a8
    .i16
    ldx #0
:   lda #$F0
    sta f:RT_OAM,x
    inx
    cpx #512
    bne :-
:   lda #0
    sta f:RT_OAM,x
    inx
    cpx #544
    bne :-
    lda #1
    sta rt_oam_dirty
    plp
    rtl
.endproc
