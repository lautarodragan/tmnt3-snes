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

.export rt_oam_dma, rt_oam_init, rt_oam_dirty, rt_oam_src
.import rt_ctrl

.segment "BSS"
rt_oam_dirty:   .res 1
oam_attr:       .res 1
oam_top:        .res 1
oam_page:       .res 2
oam_size:       .res 1      ; PPUCTRL's sprite size at the last DMA
oam_all:        .res 1      ; every sprite to convert (bit 0; bit 1: the next DMA too)
oam_par:        .res 1      ; the buffer of the last DMA
oam_obase:      .res 2
rt_oam_src:     .res 2      ; .loword of the objects for the vblank (bank $7E)
oam_last:       .res 512    ; the page of each buffer's last DMA (direct page)

.segment "CODE"

; A = the page (the game DMAs page 2: that page is the one read). The
; sprites alternate between two orders frame by frame (draw_objects), so the
; objects are built in two buffers in turn (RT_OAM, RT_OAM2; rt_oam_src for
; the vblank), each against the page of two DMAs before (oam_last): only the
; sprites that changed since then are converted (all of them when PPUCTRL's
; sprite size changed); the attributes through a table.
RT_OAM2 = $7EB400               ; (bank $7E: the second buffer, 544 bytes)
.proc rt_oam_dma
    php
    APU_POLL
    rep #$30
    pha
    phx
    phy
    phb
    phd
    sep #$20
    .a8
    .i16
    lda #$7E                ; (data bank $7E: the NES page in the low WRAM and the
    pha                     ; objects absolute)
    plb
    lda oam_par
    eor #1
    sta oam_par
    lda rt_ctrl
    and #CTRL_SPR16
    cmp oam_size
    beq :+
    sta oam_size
    lda #3                  ; (the size changed: every sprite again, in both buffers)
    sta oam_all
:   rep #$30
    .a16
    lda #.loword(oam_last)  ; (direct page: the page of two DMAs before)
    ldx #.loword(RT_OAM)
    ldy oam_par - 1
    cpy #$0100
    bcc :+
    lda #.loword(oam_last) + 256
    ldx #.loword(RT_OAM2)
:   stx oam_obase
    stx rt_oam_src
    tcd
    ldx #0
    lda oam_all
    and #$00FF
    beq @sprite
    jmp @all
@sprite:
    lda a:$0200,x           ; Y, tile as they were
    cmp z:$00,x
    bne @changed
    lda a:$0202,x           ; attributes, X
    cmp z:$02,x
    bne @changed
@skip:
    inx
    inx
    inx
    inx
    cpx #256
    bne @sprite
    jmp @end
@changed:
    lda a:$0201,x           ; tile, attributes as they were: only moved
    cmp z:$01,x
    bne @convert
@move:                      ; only Y or X: the positions
    lda a:$0200,x
    sta z:$00,x
    lda a:$0202,x
    sta z:$02,x
    txa
    asl
    clc
    adc oam_obase
    tay
    sep #$20
    .a8
    lda a:$0203,x           ; X
    sta a:$0000,y
    sta a:$0004,y
    jsr oam_y
    rep #$20
    .a16
    jmp @next
@convert:
    lda a:$0200,x
    sta z:$00,x
    lda a:$0202,x
    sta z:$02,x
    txa
    asl
    clc
    adc oam_obase
    tay                     ; Y = the two SNES objects (8 bytes)
    sep #$20
    .a8
    lda a:$0203,x           ; X
    sta a:$0000,y
    sta a:$0004,y
    rep #$20
    .a16
    lda a:$0202,x           ; attributes
    and #$00FF
    phx
    tax
    sep #$20
    .a8
    lda f:oam_attr_tab,x
    plx
    sta a:$0003,y
    sta a:$0007,y
    lda oam_size
    beq @small
    lda a:$0201,x
    and #$FE
    sta oam_top
    lda a:$0202,x
    bmi @vflip
    lda oam_top
    sta a:$0002,y
    inc a
    sta a:$0006,y
    bra @done
@vflip:
    lda oam_top
    sta a:$0006,y
    inc a
    sta a:$0002,y
    bra @done
@small:
    lda a:$0201,x
    sta a:$0002,y
@done:
    jsr oam_y
    rep #$20
    .a16
@next:
    lda oam_all
    and #$00FF
    bne :+
    jmp @skip
:   inx
    inx
    inx
    inx
    cpx #256
    beq @end
@all:
    jmp @convert
@end:
    sep #$20
    .a8
    lda oam_all             ; (3, 2, 0: the other buffer too)
    lsr
    sta oam_all
    lda #1
    sta rt_oam_dirty
    rep #$30
    pld
    plb
    ply
    plx
    pla
    plp
    rtl
.endproc

; the objects' Y (X = the sprite, Y = its objects, data bank $7E): NES Y - 5,
; the bottom object 8 lines below in 8x16, else none; Y >= $EF: not drawn
.proc oam_y
    .a8
    .i16
    lda a:$0200,x
    cmp #$EF
    bcs @hidden
    sbc #4                  ; (C clear: - 5)
    sta a:$0001,y
    xba
    lda oam_size
    beq @small
    xba
    clc
    adc #8
    sta a:$0005,y
    rts
@small:
    lda #$F0
    sta a:$0005,y
    rts
@hidden:
    lda #$F0
    sta a:$0001,y
    sta a:$0005,y
    rts
.endproc

; NES sprite attributes -> SNES object attributes: flips as they are,
; palette p -> OBJ palette p, behind the background -> priority 1, else 2
oam_attr_tab:
.repeat 256, i
    .byte (i & $C0) | ((i & 3) << 1) | ($20 - ((i & $20) >> 1))
.endrepeat

; every object off screen, the high table 0
.proc rt_oam_init
    php
    sep #$20
    rep #$10
    .a8
    .i16
    lda #3
    sta oam_all             ; (the first DMAs convert every sprite)
    ldx #.loword(RT_OAM)
    stx rt_oam_src
    ldx #0
:   lda #$F0
    sta f:RT_OAM,x
    sta f:RT_OAM2,x
    inx
    cpx #512
    bne :-
:   lda #0
    sta f:RT_OAM,x
    sta f:RT_OAM2,x
    inx
    cpx #544
    bne :-
    lda #1
    sta rt_oam_dirty
    plp
    rtl
.endproc
