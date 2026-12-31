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

.export rt_oam_dma, rt_oam_init, rt_oam_dirty, rt_oam_src, rt_oam_queued
.export rt_draw_pieces, rt_draw_oam_pieces, rt_hide_rest, rt_hide_to_end
.import rt_ctrl, rt_spr_pair, rt_pair_bank, rt_view_bank, rt_bank_select, rt_prg
.ifndef RT_TEST
.export rt_draw_objects
.endif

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
rt_oam_queued:  .res 2      ; .loword of the objects in the vblank's queue, not sent yet (0: none)
oam_last:       .res 512    ; the page of each buffer's last DMA (direct page)
; the native sprites (docs/snes-native.md 4): the game's drawing writes
; RT_OAM itself, oam_buffer is left alone
oam_native:     .res 1      ; set by the first native write: the DMA takes RT_OAM as it is
dp_var:         .res 1      ; rt_draw_pieces: 0 draw_metasprite, 1 draw_player2_metasprite
dp_y:           .res 1      ; the piece's NES Y, tile, attributes
dp_tile:        .res 1
dp_attr:        .res 2      ; (16 bits: the high byte 0, an index)
dp_big:         .res 1      ; 8x16 sprites (PPUCTRL bit 5)
w_base:         .res 2
.segment "BSS"      ; the buffer the drawing writes: 0 (RT_OAM) or RT_OAM2 - RT_OAM
w_fresh:        .res 1      ; nothing written to it since the DMA took the other
w_dirty:        .res 1      ; written to since
oam_attr_low:   .res 256    ; oam_attr_tab in the low WRAM (any data bank reads it)

.segment "CODE"

; the dirty test of every sprite, unrolled: its 4 bytes against the page of
; two DMAs before (last), 16 bits at a time, absolute; a changed one goes to
; oam_one with X = its offset, Y = its objects in obuf
.macro OAM_PASS last, obuf
.repeat 64, i
    .scope
    lda a:$0200 + 4 * i
    cmp a:.loword(last) + 4 * i
    bne ch
    lda a:$0202 + 4 * i
    cmp a:.loword(last) + 4 * i + 2
    beq nx
ch: ldx #4 * i
    ldy #.loword(obuf) + 8 * i
    jsr oam_one
nx:
    .endscope
.endrepeat
.endmacro

; a changed sprite (X: in the page, Y: its two objects; D: the last page,
; data bank $7E, 16-bit A and index): its new tile or attributes converted
; whole, else its position only
.proc oam_one
    .a16
    .i16
    lda a:$0201,x           ; tile, attributes as they were: only moved
    cmp z:$01,x
    bne oam_conv
    lda a:$0200,x
    sta z:$00,x
    lda a:$0202,x
    sta z:$02,x
    sep #$20
    .a8
    lda a:$0203,x           ; X
    sta a:$0000,y
    sta a:$0004,y
    jsr oam_y
    rep #$20
    .a16
    rts
.endproc

.proc oam_conv
    .a16
    .i16
    lda a:$0200,x
    sta z:$00,x
    lda a:$0202,x
    sta z:$02,x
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
    rts
.endproc

; A = the page (the game DMAs page 2: that page is the one read). The
; sprites alternate between two orders frame by frame (draw_objects), so the
; objects are built in two buffers in turn (RT_OAM, RT_OAM2; rt_oam_src for
; the vblank), each against the page of two DMAs before (oam_last): only the
; sprites that changed since then are converted (all of them when PPUCTRL's
; sprite size changed); the attributes through a table.
RT_OAM2 = $7E1A00               ; (the low WRAM: the second buffer, 544 bytes)
RT_OAM3 = $7E1C20               ; (the third: the native drawing's, while a frame end
                                ; left for the next NMI has queued the other two's)
.assert RT_OAM3 + $220 <= $7E1E40, error, "the OAM buffers below the runtime's stack's room"
.import __BSS_RUN__, __BSS_SIZE__
.assert __BSS_RUN__ + __BSS_SIZE__ <= .loword(RT_OAM), error, "the runtime's RAM below the OAM buffers"
.proc rt_oam_dma
    php
    APU_POLL
    sep #$20
    .a8
    lda f:oam_native
    beq :+
    ; the native sprites: the objects are in RT_OAM already (written by the
    ; game's drawing); the next vblank DMAs them as they are then, as the
    ; NES DMAs oam_buffer as it is when the NMI writes $4014
    ; the buffer drawn since the last DMA goes to the vblank, and the drawing
    ; moves to the other one (nothing drawn: the same buffer again)
    lda f:w_dirty
    beq @same
    lda #0
    sta f:w_dirty
    lda #1
    sta f:w_fresh
    rep #$20
    .a16
    lda f:w_base
    clc
    adc #.loword(RT_OAM)
    pha                     ; the new source: the buffer just drawn
    ; the drawing goes to the old source, unless the vblank's queue still
    ; holds it (a frame end left for the next NMI prepared it just before
    ; this handler): then to a buffer that is neither (the NES shows the
    ; queued page and its CHR banks until the vblank, consistently)
    lda f:rt_oam_src
    cmp f:rt_oam_queued
    bne @take
    lda #.loword(RT_OAM)
    jsr @free
    beq @take
    lda #.loword(RT_OAM2)
    jsr @free
    beq @take
    lda #.loword(RT_OAM3)   ; (three buffers, two excluded: this one is free)
@take:
    sec
    sbc #.loword(RT_OAM)
    sta f:w_base
    pla
    sta f:rt_oam_src
    sep #$20
    .a8
@same:
    lda #1
    sta f:rt_oam_dirty
    plp
    rtl
@free:                      ; Z set if buffer A (16-bit) is neither the new source
    .a16                    ; (3,s: under the return address) nor the queued one
    cmp 3,s
    beq @used
    cmp f:rt_oam_queued
    beq @used
    sep #$02                ; (Z set: free)
    rts
@used:
    rep #$02
    rts
:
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
    lda oam_all
    and #$00FF
    beq :+
    ldx #0                  ; every sprite
all_loop:
    txa
    asl
    clc
    adc oam_obase
    tay
    jsr oam_conv
    inx
    inx
    inx
    inx
    cpx #256
    bne all_loop
    jmp pass_end
:   ldy oam_par - 1
    cpy #$0100
    bcc pass_a
    jmp pass_b
pass_a:
    OAM_PASS oam_last, RT_OAM
    jmp pass_end
pass_b:
    OAM_PASS oam_last + 256, RT_OAM2
pass_end:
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
    stx rt_oam_queued
:   lda #$F0
    sta f:RT_OAM,x
    sta f:RT_OAM2,x
    sta f:RT_OAM3,x
    inx
    cpx #512
    bne :-
:   lda #0
    sta f:RT_OAM,x
    sta f:RT_OAM2,x
    sta f:RT_OAM3,x
    inx
    cpx #544
    bne :-
    lda #1
    sta rt_oam_dirty
    ldx #0
:   lda f:oam_attr_tab,x
    sta f:oam_attr_low,x
    inx
    cpx #256
    bne :-
    lda #0
    sta f:oam_native
    sta f:dp_attr + 1
    sta f:w_dirty
    sta f:w_base
    sta f:w_base + 1
    lda #1
    sta f:w_fresh
    plp
    rtl
.endproc

ZP_08 = $08                 ; the game's scratch (src/ram.inc: zp_08 ...)
ZP_09 = $09
ZP_0A = $0A
ZP_0B = $0B
ZP_0C = $0C
ZP_10 = $10
ZP_11 = $11
ZP_1B = $1B
ZP_1D = $1D
ZP_1E = $1E
ZP_1F = $1F

; --- native sprites (docs/snes-native.md 4) ---------------------------------
; Called by JSL from the game's drawing routines (the SNES build of
; draw_metasprite, draw_player2_metasprite, bank 12's draw_metasprite_oam and
; the two loops that hide the rest), in their place: the same RAM effects
; (zp_09, zp_0B, zp_0C, zp_1B, X and Y as they leave them) but the sprites go
; to RT_OAM as SNES objects (NES sprite i: objects 2i and 2i+1, as oam.asm
; converts them) and oam_buffer is not written. The data bank is the view
; (the metasprite's pair mapped), D = 0, 8-bit A and index on entry.

; the SNES objects of NES sprite X/4 (X: 2 x its NES offset, 16-bit) from
; dp_y, dp_tile, dp_attr and A = its X. 8-bit A
.proc put_objects
    .a8
    .i16
    sta f:RT_OAM,x
    sta f:RT_OAM + 4,x
    lda dp_y
    cmp #$EF
    bcc :+
    lda #$F0                ; (not drawn)
    sta f:RT_OAM + 1,x
    sta f:RT_OAM + 5,x
    bra done
:   sbc #4                  ; (C clear: - 5)
    sta f:RT_OAM + 1,x
    ldy dp_attr
    lda a:oam_attr_low,y
    sta f:RT_OAM + 3,x
    sta f:RT_OAM + 7,x
    lda dp_big
    beq small
    lda dp_y
    clc
    adc #3
    sta f:RT_OAM + 5,x
    lda dp_tile
    and #$FE
    bit dp_attr
    bmi vflip
    sta f:RT_OAM + 2,x
    inc a
    sta f:RT_OAM + 6,x
    bra done
vflip:
    sta f:RT_OAM + 6,x
    inc a
    sta f:RT_OAM + 2,x
    bra done
small:
    lda #$F0
    sta f:RT_OAM + 5,x
    lda dp_tile
    sta f:RT_OAM + 2,x
done:
    rts
.endproc


; a native routine's start, A = the NES offset it starts at (8-bit A, 16-bit
; index): X = its objects in the drawing buffer (offset from RT_OAM). The
; first write since the DMA took the other buffer copies that one first,
; unless it starts at 0 (the game redraws the whole page from 0)
.proc nat_begin
    .a8
    .i16
    pha
    lda #1
    sta oam_native
    sta w_dirty
    lda w_fresh
    beq @go
    stz w_fresh
    lda 1,s
    beq @go
    ; copy the last one handed over into this one
    phb
    rep #$30
    .a16
    phx
    phy
    ldx rt_oam_src          ; (the page of the last DMA)
    lda w_base
    clc
    adc #.loword(RT_OAM)
    tay
    lda #512 - 1
    mvn #$7E, #$7E
    ply
    plx
    sep #$20
    .a8
    plb
@go:
    rep #$20
    .a16
    lda 1,s
    and #$00FF
    asl
    adc w_base              ; (C clear: the ASL of a byte)
    tax
    sep #$20
    .a8
    pla
    rts
.endproc

; X = the objects of NES offset A in the drawing buffer (8-bit A)
.proc nat_x
    .a8
    .i16
    rep #$20
    .a16
    and #$00FF
    asl
    adc w_base
    tax
    sep #$20
    .a8
    rts
.endproc

; draw_metasprite's (A = 0) or draw_player2_metasprite's (A = 1) loop over
; the pieces at (zp_10): C set when the 64 sprites are used up (they then
; return to their caller's caller, zp_1B as it was)
.proc draw_pieces_slow
    php
    sep #$20
    rep #$10
    .a8
    .i16
    phd                     ; (D is 0 already: kept anyway)
    sta dp_var
    lda f:rt_ctrl
    and #CTRL_SPR16
    sta dp_big
    lda ZP_09
    sec
    sbc ZP_1E
    sta ZP_09
    lda (ZP_10)             ; the count
    sta ZP_0B
    lda ZP_1B
    jsr nat_begin           ; X: the objects of NES offset zp_1B
    ldy #0
@piece:
    iny
    lda (ZP_10),y
    clc
    adc ZP_09
    cmp #$C0
    bcs @skip3
    sta dp_y
    bit ZP_1F
    bpl @tile               ; (not clipped)
    lda #$0F
    cmp ZP_1E
    bcc @tile
    lda (ZP_10),y
    cmp #$F0
    bcs @skip3
@tile:                      ; (C clear)
    iny
    lda ZP_1D
    and #$40
    ora (ZP_10),y
    sta dp_tile
    iny
    lda dp_var
    beq @attr
    lda (ZP_10),y           ; player 2: palette bit 0 set where bit 1 is clear,
    lsr                     ; and C = bit 1 from here on (as on the NES)
    lsr
    lda (ZP_10),y
    bcs :+
    ora #$01
:   eor ZP_08
    bra @attr2
@attr:
    lda (ZP_10),y
    eor ZP_08
@attr2:
    sta dp_attr
    iny
    bit ZP_08
    lda (ZP_10),y
    bvc @xo
    eor #$FF
    clc
    adc #$F9
    clc
@xo:
    bpl @right
    adc ZP_0A
    bcs @store
    bra @next
@right:
    adc ZP_0A
    bcs @next
@store:
    phy
    jsr put_objects
    ply
    inx
    inx
    inx
    inx
    inx
    inx
    inx
    inx
    dec ZP_0C
    bmi @full
@next:
    dec ZP_0B
    bne @piece
    rep #$20
    .a16
    txa
    sec
    sbc w_base
    lsr
    sep #$20
    .a8
    sta ZP_1B
    tax                     ; (X: zp_1B, as the NES code leaves it)
    pld
    plp
    clc
    rtl
@skip3:
    iny
    iny
    iny
    bra @next
@full:
    pld
    plp
    sec
    rtl
.endproc

; rt_draw_pieces' fast loop (8x16 sprites, not clipped: every piece the
; game draws during play). The pieces are read from a shadow of their view
; (tools/snes/sprites.py: the same CPU addresses in another SNES bank, one per
; variant: mirrored or not, player 2's palette or not), each piece already
; converted: the tile's bit 0 clear, the SNES attributes, the X offset as the
; NES adds it. The data bank is the shadow; the game's zero page by the
; direct page (0), the objects by long addresses (RT_OAM's bank), the
; loop's own variables absolute (the low WRAM, in every bank the shadows
; are in). The objects are written as words: X and Y, then tile and
; attributes, the bottom object's the same plus 8 lines and tile + 1.
SHADOW_BANK = $80 + 17          ; (sprites.py: SHADOW_FIRST, SHADOWS)
SPR_VIEW_A  = 8                 ; the view of the pair $10/$11 (sets 0, 1)
SPR_VIEW_B  = 9                 ; the view of $12/$13 (sets 2, 3)
OBJ_BANK    = RT_OAM & $FF0000
.assert .loword(RT_OAM) + 3 * $400 < $10000, error, "RT_OAM's buffers in one bank"

.segment "RODATA"
; the shadow of view (data bank & $1F) for variant (player 2) * 2 + (mirrored),
; 32 views each: 0 = none (the general loop)
shadow_tab:
.repeat 4, v
    .repeat 32, i
        .if i = SPR_VIEW_A
            .byte SHADOW_BANK + v
        .elseif i = SPR_VIEW_B && v < 2
            .byte SHADOW_BANK + 4 + v
        .else
            .byte 0
        .endif
    .endrepeat
.endrepeat
.segment "CODE"

.macro SHADOW_LOOP z40, chk
    .local piece, neg, store, vflip, adv, next, full
piece:                          ; Y: the piece, X: its objects (A 8, index 16 bits)
    lda a:0,y                   ; Y offset
    clc
    adc z:ZP_09
    cmp #$C0
    bcs next                    ; (below the picture: skipped)
    sbc #4                      ; (C clear: - 5)
    xba
    lda a:3,y                   ; X offset
    bmi neg
    clc
    adc z:ZP_0A
    bcs next
store:                          ; (C clear)
    rep #$20
    .a16
    sta a:.loword(OBJ_BANK),x            ; X, Y
    adc #$0800
    sta a:.loword(OBJ_BANK) + 4,x
    lda a:1,y                   ; tile, attributes
.if z40
    ora a:nd_z40
.endif
    eor a:nd_k
    bmi vflip
    sta a:.loword(OBJ_BANK) + 2,x
    inc a
    sta a:.loword(OBJ_BANK) + 6,x
adv:
    txa
    clc
    adc #8
    tax
    sep #$20
    .a8
.if chk
    dec z:ZP_0C
    bmi full
.endif
next:
    iny
    iny
    iny
    iny
    dec z:ZP_0B
    bne piece
.if chk
    jmp shadow_done
full:
    jmp shadow_full
.else
    jmp shadow_done_n
.endif
neg:
    clc
    adc z:ZP_0A
    bcc next
    clc
    bra store
vflip:
    .a16
    sta a:.loword(OBJ_BANK) + 6,x
    inc a
    sta a:.loword(OBJ_BANK) + 2,x
    bra adv
    .a8
.endmacro

.segment "BSS"
nd_view:    .res 1
nd_k:       .res 2              ; (high byte) oam_attr_tab[zp_08] ^ $20
nd_z40:     .res 2              ; zp_1D & $40
nd_n:       .res 2              ; hide_n: the object pairs, the buffer's end
nd_end:     .res 2
.segment "CODE"

; draw_metasprite's (A = 0) or draw_player2_metasprite's (A = 1) loop over
; the pieces at (zp_10): C set when the 64 sprites are used up (they then
; return to their caller's caller, zp_1B as it was). D = 0, the data bank
; the view, A and index 8 bits
.proc rt_draw_pieces
    .a8
    .i8
::draw_pieces_gen:            ; (from the native draw_objects, below)
::draw_pieces_p2:
    bit ZP_1F
    bmi @slow               ; (clipped: never during play)
    sta a:dp_var
    lda f:rt_ctrl
    and #CTRL_SPR16
    beq @slow_v
    lda a:rt_spr_pair       ; the pair's view (draw_metasprite leaves its map for
    beq :+                  ; draw_objects' end, src/bank_1E.asm) or the data bank's
    and #$1F
    tax
    lda a:rt_pair_bank,x
    bra :++
:   phb
    pla
:   and #$1F
    sta a:nd_view
    lda a:dp_var
    asl
    bit ZP_08
    bvc :+
    ora #1
:   asl
    asl
    asl
    asl
    asl
    ora a:nd_view
    tax
    lda f:shadow_tab,x
    bne @fast
@slow_v:
    lda a:dp_var
@slow:
    pha
    lda a:rt_spr_pair
    bne @slow_pair
    pla
    jml draw_pieces_slow
@slow_pair:                 ; (the pieces from the pair's view: the data bank)
    phb
    and #$1F
    tax
    lda a:rt_pair_bank,x
    pha
    plb
    lda 2,s                 ; (the variant)
    jsl draw_pieces_slow
    plb
    pla                     ; (C kept)
    rtl
@fast:
    phb                     ; (the view, for the return)
    pha
    plb                     ; the data bank: the shadow
    php
    ldx ZP_08
    lda a:oam_attr_low,x
    eor #$20
    sta a:nd_k + 1
    stz a:nd_k
    lda ZP_09
    sec
    sbc ZP_1E
    sta ZP_09
    lda #1
    sta a:oam_native
    sta a:w_dirty
    rep #$10
    .i16
    lda ZP_1B
    beq :+
    lda a:w_fresh           ; (not from 0: the first write copies, nat_begin)
    beq :+
    lda ZP_1B
    jsr nat_begin
    bra :++
:   stz a:w_fresh
:   rep #$21
    .a16
    lda ZP_1B
    and #$00FF
    asl
    adc a:w_base
    adc #.loword(RT_OAM)
    tax                     ; X: the objects, in OBJ_BANK
    sep #$20
    .a8
    ldy ZP_10
    lda a:0,y               ; the count
    sta ZP_0B
    iny
    bit ZP_0C               ; no more pieces (A) than sprites left (zp_0C, not
    bmi @chk                ; negative: the NES's check stops at the first piece
    cmp ZP_0C               ; then): the loop without the 64-sprite check, zp_0C
    beq :+                  ; counted down at the end
    bcs @chk
:   lda ZP_1D
    and #$40
    bne :+
    jmp loop_n
:   sta a:nd_z40
    stz a:nd_z40 + 1
    jmp loop_nz
@chk:
    lda ZP_1D
    and #$40
    bne :+
    jmp loop_s
:   sta a:nd_z40
    stz a:nd_z40 + 1
    jmp loop_sz
.endproc

loop_s:  SHADOW_LOOP 0, 1
loop_sz: SHADOW_LOOP 1, 1
loop_n:  SHADOW_LOOP 0, 0
loop_nz: SHADOW_LOOP 1, 0

shadow_done_n:              ; (the loop without the check: zp_0C less the pieces drawn)
    .a8
    .i16
    rep #$20
    .a16
    txa
    sec
    sbc #.loword(RT_OAM)
    sbc a:w_base
    lsr
    sep #$20
    .a8
    pha
    sec
    sbc ZP_1B               ; (the pieces drawn * 4)
    lsr
    lsr
    eor #$FF
    sec
    adc ZP_0C
    sta ZP_0C
    pla
    sta ZP_1B
    plp
    .i8
    tax                     ; (X: zp_1B, as the NES code leaves it)
    plb
    clc
    rtl

shadow_done:                ; (zp_0B 0)
    .a8
    .i16
    rep #$20
    .a16
    txa
    sec
    sbc #.loword(RT_OAM)
    sbc a:w_base
    lsr
    sep #$20
    .a8
    sta ZP_1B
    plp
    .i8
    tax                     ; (X: zp_1B, as the NES code leaves it)
    plb
    clc
    rtl
shadow_full:                ; (zp_0B: the pieces left, this one included)
    plp
    plb
    sec
    rtl

;
; --- the native draw_objects (RUNTIME2) ----------------------------------------
; src/bank_1E.asm's draw_objects (the SNES build, snes_draw_objects, unless
; zp_5D is set: never during play) calls rt_draw_objects for all of its work
; but the end (spr_pair_flush, rt_hide_rest): sort_draw_order, the four top
; slots, the two passes over draw_order, the linked slots, every RAM write
; of the NES code in the same order (draw_order's marks, zp_08-zp_1F, the
; loops' counters). Per object draw_metasprite's work (obj_draw): the pointer
; table and its pair (rt_spr_pair, mapped at the end as the SNES build of
; draw_metasprite leaves it), then, when the sprites are 8x16, the object is
; not clipped and not player 2's, every piece is drawn and there are no
; more pieces than sprites left (the tables of
; tools/snes/sprites.py: TABLE_BANK, by mirrored, table and sprite number),
; the pieces unrolled from their bank in the SNES's own form (X | Y less the
; first line, then tile | attributes; a bank with bit 6 of the tiles set for
; zp_1D bit 6), nothing to check or count per piece;
; anything else through rt_draw_pieces' general code (draw_pieces_gen). The
; game's zero page as the NES leaves it: zp_09 less zp_1E, zp_0B 0, zp_0C
; less the pieces, zp_1B 4 on per piece, zp_10/11 the pointer.
;
; The 64 sprites used up (the NES's draw_metasprite returns to its caller's
; caller): in the top slots or draw_order's passes rt_draw_objects returns
; with C set (draw_objects is over: spr_pair_flush only); in the linked
; slots' loops that loop ends, its pair is mapped (spr_pair_flush, here:
; nat_flush) and the other loop and draw_objects' end go on, as on the NES.
NAT_BANK = $80 + 23             ; (sprites.py: NATIVE_FIRST, NATIVES: A n, A h, B n, B h)
NAT_Z40  = 5                    ; (sprites.py: the same with bit 6 of the tiles set, Z40_FIRST)
TAB_BANK = $C0 + 27             ; (sprites.py: TABLE_BANK)
TAB      = TAB_BANK << 16       ; the records: (m * $400 + set * $100 + number) * 16
TAB_PTR  = TAB                  ; the pointer (a word)
TAB_YF   = TAB + 2              ; zp_09's range: first, length
TAB_YL   = TAB + 3
TAB_XF   = TAB + 4              ; zp_0A's
TAB_XL   = TAB + 5
TAB_N    = TAB + 6              ; the pieces
TAB_NB   = TAB + 7              ; their bank (TAB_NBZ: bit 6 of the tiles set)
TAB_N2   = TAB + 8              ; n * 2 (a word), n * 4, the pair, n * 8 (a word)
TAB_N4   = TAB + 10
TAB_PAIR = TAB + 11
TAB_N8   = TAB + 12
TAB_NBZ  = TAB + 14
FAST_MAX = 22                   ; (sprites.py: NATIVE_MAX)

; the game's RAM (src/ram.inc)
G_FLAGS  = $0400                ; obj_flags
G_SPRITE = $041E                ; obj_sprite
G_ATTR   = $043C                ; obj_attr
G_SET    = $045A                ; obj_sprite_set
G_X      = $0478                ; obj_x
G_Y      = $0496                ; obj_y
G_Z      = $04B4                ; obj_z
G_RESUME = $0661                ; enemy_resume_anim (+6: draw_objects' X offsets of slots 2-9)
G_WAVE   = $078D                ; sprite_wave_y
G_ORDER  = $00B0                ; draw_order (draw_order - 1: area_y_min)
G_FRAME  = $23                  ; frame_counter
G_SEL    = $E9                  ; bank_select_copy
ZP_0D = $0D
ZP_18 = $18
ZP_19 = $19
ZP_1A = $1A

.segment "BSS"
nf_z:       .res 1              ; zp_09 less zp_1E
nf_obj:     .res 2              ; the next object's place (.loword, RT_OAM's bank)
nf_k:       .res 2              ; the object's flips: oam_attr_tab[zp_08] ^ $20 in the
                                ; high byte, the low byte 0
nf_base:    .res 2              ; zp_0A | (zp_09 less zp_1E) << 8
nf_jmp:     .res 2              ; the first piece's code (piece n - 1)
nf_ok:      .res 1              ; 8x16 sprites (PPUCTRL)
sc_n:       .res 1              ; the last sort: its count - 1 (0: none), slots found,
sc_slot:    .res 16             ; result and equal neighbours (sc_eq + i: the
sc_out:     .res 16             ; result's i and i + 1)
sc_eq:      .res 16
sn_n2:      .res 1              ; the count * 2 (sort_order's passes)
or_x:       .res 16             ; order's first pass: each slot's zp_0A, off the
or_off:     .res 16             ; screen (bit 7)

.ifndef RT_TEST
.segment "CODE2"

; JSL from snes_draw_objects (bank 30): A, index 8 bits, D = 0, the data bank
; the view. C set: the 64 sprites used up in the top slots or draw_order
.proc rt_draw_objects
    .a8
    .i8
    phb
    lda f:rt_ctrl
    and #CTRL_SPR16
    sta a:nf_ok
    lda #1                  ; (nat_begin from 0, as the first object's draw or
    sta a:oam_native        ; rt_hide_rest does it: draw_objects writes the
    sta a:w_dirty           ; buffer from 0)
    stz a:w_fresh
    stz ZP_1B               ; (draw_objects' zp_1B = 0 below: the objects from the
    jsr nf_obj_set          ; buffer's start)
    jsr sort_order
    lda #$3F
    sta ZP_0C
    lda #$00
    sta ZP_1B
    lda #$03
    sta ZP_19
@loop:
    ldy ZP_19
    lda G_SPRITE+26,y
    beq @next
    lda G_FLAGS+26,y
    bmi @next
    sta ZP_1D
    lda G_Y+26,y
    sta ZP_09
    lda G_Z+26,y
    sec
    sbc G_WAVE
    sta ZP_1E
    lda G_ATTR+26,y
    sta ZP_08
    lda G_X+26,y
    sta ZP_0A
    lda G_SET+26,y
    sta ZP_1F
    lda G_SPRITE+26,y
    jsr obj_draw
    bcs full
@next:
    dec ZP_19
    bpl @loop
    lda ZP_18
    bne order
    jmp linked
::full:
    plb
    lda a:rt_view_bank      ; (the view of the last map: the data bank and the
    sta 3,s                 ; return's bank)
    pha
    plb
    sec
    rtl
.endproc

.proc order
    lda G_FRAME
    ror a
    ror a
    ror a
    and #$40
    sta ZP_1A
    ldx #$00
    stx ZP_0D
@slot_loop:                 ; (the first pass keeps each slot's zp_0A and whether
    ldy G_ORDER,x           ; it is on the screen for the second: or_x, or_off)
    lda G_X,y
    cpy #$02
    bcc @parity
    cpy #$0A
    bcs @parity
    adc G_RESUME+6,y
    sta ZP_0A
    sta a:or_x,x
    ror a
    eor G_RESUME+6,y
    sta a:or_off,x          ; (bit 7: off the screen)
    bmi @next_slot
    lda ZP_0A
    and #$40
    cmp ZP_1A
    bne @next_slot
    beq @draw
@parity:
    sta ZP_0A
    sta a:or_x,x
    stz a:or_off,x
    and #$40
    cmp ZP_1A
    bne @next_slot
@draw:
    ror G_ORDER,x
    jsr slot_vars
    dey
    bne @others
    jsr obj_draw_p2
    bcc @next_slot
    jmp full
@others:
    jsr obj_draw
    bcc @next_slot
    jmp full
@next_slot:
    inc ZP_0D
    ldx ZP_0D
    cpx ZP_18
    bcc @slot_loop
    ldx #$00
    stx ZP_0D
@second_pass:               ; (zp_0A as the first pass computed it)
    ldy G_ORDER,x
    bmi @next2
    lda a:or_x,x
    sta ZP_0A
    lda a:or_off,x
    bmi @next2
    jsr slot_vars
    dey
    bne @others2
    jsr obj_draw_p2
    bcc @next2
    jmp full
@others2:
    jsr obj_draw
    bcc @next2
    jmp full
@next2:
    inc ZP_0D
    ldx ZP_0D
    cpx ZP_18
    bcc @second_pass
.endproc
    ; (on)
.proc linked
    lda G_FRAME
    and #$01
    beq @even_first
    jsr linked_odd
    jsr linked_even
    bra @end
@even_first:
    jsr linked_even
    jsr linked_odd
@end:
    plb
    lda a:rt_view_bank      ; (the view of the last map: the data bank and the
    sta 3,s                 ; return's bank)
    pha
    plb
    clc
    rtl
.endproc

; draw_order's slot Y: zp_09, zp_1E, zp_08, zp_1D, zp_1F; A = obj_sprite
.proc slot_vars
    lda G_Y,y
    sta ZP_09
    lda G_Z,y
    sec
    sbc G_WAVE
    sta ZP_1E
    lda G_ATTR,y
    sta ZP_08
    lda G_FLAGS,y
    sta ZP_1D
    lda G_SET,y
    sta ZP_1F
    lda G_SPRITE,y
    rts
.endproc

; draw_linked_slots_odd and _even: slots 25, 23 ... 17 or 24, 22 ... 16
.proc linked_odd
    lda #$09
    bra linked_loop
.endproc
.proc linked_even
    lda #$08
.endproc
.proc linked_loop
    sta ZP_19
@loop:
    ldy ZP_19
    lda G_SPRITE+16,y
    beq @next
    lda G_FLAGS+16,y
    bmi @next
    sta ZP_1D
    lda G_Y+16,y
    sta ZP_09
    lda G_Z+16,y
    sec
    sbc G_WAVE
    sta ZP_1E
    lda G_ATTR+16,y
    sta ZP_08
    lda G_X+16,y
    sta ZP_0A
    lda G_SET+16,y
    sta ZP_1F
    lda G_SPRITE+16,y
    jsr obj_draw
    bcs nat_flush           ; (the 64 sprites: this loop ends, its pair mapped)
@next:
    dec ZP_19
    dec ZP_19
    bpl @loop
    rts
.endproc

; spr_pair_flush (src/bank_1E.asm): the pair left in rt_spr_pair mapped
; (map_bank_pair: hw_map_pair's stores, the view first), rt_spr_pair 0.
; The data bank and the return's bank follow rt_view_bank at the end
.proc nat_flush
    lda a:rt_spr_pair
    beq @none
    stz a:rt_spr_pair
    tay
    lda a:rt_pair_bank,y
    sta a:rt_view_bank
    lda #$46
    sta G_SEL
    sta a:rt_bank_select
    sty a:rt_prg + 1
    iny
    sty a:rt_prg
@none:
    rts
.endproc

; draw_player2_metasprite: set 0's tables, the pair $10/$11, then the
; general loop's player 2 variant
.proc obj_draw_p2
    xba                     ; the record: set 0, not mirrored
    lda #0
    xba
    rep #$30
    .a16
    .i16
    asl a
    asl a
    asl a
    asl a
    tax
    lda f:TAB_PTR,x
    sta ZP_10
    sep #$30
    .a8
    .i8
    lda #$30                ; PAIR_NUMBER(bank_number_10)
    sta a:rt_spr_pair
    lda #1
    jsl draw_pieces_p2
    jmp nf_obj_set
.endproc

; draw_metasprite, A = the sprite number (A, index 8 bits). C set: the 64
; sprites used up
.proc obj_draw
    .a8
    .i8
    xba                     ; (the number in B)
    ldx ZP_08
    lda a:oam_attr_low,x    ; the object's flips (as the general loop's nd_k)
    eor #$20
    sta a:nf_k + 1
    ldx ZP_1F
    lda f:set_r,x           ; the set (sets above 3: set 0, as the NES's compares)
    bit ZP_08
    bvc :+
    ora #4                  ; (mirrored: m = 1)
:   xba
    rep #$30
    .a16
    .i16
    asl a
    asl a
    asl a
    asl a
    tax                     ; X: the record
    lda f:TAB_PTR,x
    sta ZP_10
    sep #$20
    .a8
    lda f:TAB_PAIR,x
    sta a:rt_spr_pair       ; (mapped at the end: spr_pair_flush)
    ; the fast loop's conditions
    lda a:nf_ok             ; (8x16 sprites)
    beq @gen
    lda ZP_1F               ; (clipped)
    bmi @gen
    lda ZP_09
    sec
    sbc ZP_1E
    sta a:nf_z
    sec
    sbc f:TAB_YF,x
    cmp f:TAB_YL,x
    bcs @gen
    lda ZP_0A
    sec
    sbc f:TAB_XF,x
    cmp f:TAB_XL,x
    bcs @gen
    lda ZP_0C
    bmi @gen
    cmp f:TAB_N,x
    bcs fast
@gen:
    sep #$30
    .i8
    lda #0
    jsl draw_pieces_gen
::nf_obj_set:               ; (zp_1B moved: the objects' place again; C kept)
    php
    rep #$21
    .a16
    lda ZP_1B
    and #$00FF
    asl a
    adc a:w_base
    adc #.loword(RT_OAM)
    sta a:nf_obj
    plp
    rts
.endproc

; (obj_draw) every piece drawn: X = the record (16 bits), A 8 bits
.proc fast
    .a8
    .i16
    lda ZP_0C               ; (the counts as the NES leaves them, first: zp_0C
    sec                     ; less the pieces, zp_1B 4 on per piece)
    sbc f:TAB_N,x
    sta ZP_0C
    lda ZP_1B
    clc
    adc f:TAB_N4,x
    sta ZP_1B
    lda ZP_1D               ; the pieces' bank (bit 6 of zp_1D: the tiles with
    asl a                   ; bit 6 set)
    asl a
    lda f:TAB_NB,x
    bcc :+
    lda f:TAB_NBZ,x
:   pha
    lda a:nf_z
    sta ZP_09
    stz ZP_0B
    rep #$21
    .a16
    lda f:TAB_N8,x          ; the objects' place: on by 8 bytes a piece
    adc a:nf_obj            ; (C clear)
    ldy a:nf_obj
    sta a:nf_obj
    lda f:TAB_N2,x          ; the first piece's code (piece n - 1)
    tax
    lda f:fast_entry - 2,x
    sta a:nf_jmp
    tyx                     ; X: the objects
    ldy ZP_10               ; Y: the pieces
    lda ZP_09               ; zp_09 | zp_0A << 8
    xba
    sta a:nf_base
    plb                     ; the data bank: the pieces
    jmp (nf_jmp)
.endproc

; the set by zp_1F (bit 7 aside; sets above 3: set 0, as the NES's compares)
set_r:
.repeat 256, i
    .if (i & $7F) < 4
        .byte i & $7F
    .else
        .byte 0
    .endif
.endrepeat

.macro FAST_PIECE i
    .local flip, next
    lda a:4 * i + 1,y           ; X | Y
    clc
    adc a:nf_base
    sta a:.loword(OBJ_BANK) + 8 * i,x
    clc
    adc #$0800
    sta a:.loword(OBJ_BANK) + 8 * i + 4,x
    lda a:4 * i + 3,y           ; tile | attributes
    eor a:nf_k
    bmi flip
    sta a:.loword(OBJ_BANK) + 8 * i + 2,x
    inc a
    sta a:.loword(OBJ_BANK) + 8 * i + 6,x
    bra next
flip:
    sta a:.loword(OBJ_BANK) + 8 * i + 6,x
    inc a
    sta a:.loword(OBJ_BANK) + 8 * i + 2,x
next:
.endmacro

fast_entry:                     ; (n pieces: from piece n - 1 down)
.repeat FAST_MAX, n
    .word .loword(.ident(.sprintf("fast_p%d", n)))
.endrepeat
.repeat FAST_MAX, k
    .ident(.sprintf("fast_p%d", FAST_MAX - 1 - k)):
    FAST_PIECE (FAST_MAX - 1 - k)
.endrepeat
fast_done:
    .a16
    .i16
    sep #$30
    .a8
    .i8
    clc
    rts

; sort_draw_order (src/bank_1E.asm), its own code: draw_order = the slots
; 0-15 with a sprite and not hidden, sorted by obj_y (a bubble sort that
; swaps equal ones too: the passes decide their order, so they are kept as
; they are; neither a copy of the keys nor 16-bit entries made it faster).
; Its result is a function of the slots found, in their order, and of the
; outcomes of the comparisons between their obj_y: when the slots are the
; last sort's and the last result is still in order with the same equal
; neighbours (then every comparison comes out as it did), the last result
; is copied (zp_18, zp_19 and zp_1A as the sort leaves them)
.proc sort_order
    .a8
    .i8
    ldy #$00
    ldx #$0F
@loop:
    lda G_SPRITE,x
    beq @next
    lda G_FLAGS,x
    bmi @next
    stx G_ORDER,y
    iny
@next:
    dex
    bpl @loop
    sty ZP_18
    dey
    sty ZP_19
    beq @return             ; (fewer than 2: nothing to sort)
    bmi @return
    cpy a:sc_n              ; (count - 1)
    bne @sort
@cmp:
    lda G_ORDER,y
    cmp a:sc_slot,y
    bne @sort
    dey
    bpl @cmp
    ldy ZP_19               ; the last result: still in order, the same equal ones
    dey
@check:
    ldx a:sc_out + 1,y
    lda G_Y,x
    ldx a:sc_out,y
    cmp G_Y,x               ; (C: the one after is not above it)
    beq @eq
    bcs @sort
    lda a:sc_eq,y
    bne @sort
    dey
    bpl @check
    bra @hit
@eq:
    lda a:sc_eq,y
    beq @sort
    dey
    bpl @check
@hit:
    ldy ZP_19
    sty ZP_1A
:   lda a:sc_out,y
    sta G_ORDER,y
    dey
    bpl :-
    stz ZP_19
@return:
    rts
@sort:
    ldy ZP_19
    sty a:sc_n
:   lda G_ORDER,y
    sta a:sc_slot,y
    dey
    bpl :-
    lda ZP_18               ; the passes (sn_net), for the count
    asl a
    sta a:sn_n2
    tax
    jmp (.loword(sn_start),x)
sn_end:
    lda ZP_19               ; zp_1A count - 1, zp_19 0, as the passes leave them
    sta ZP_1A
    stz ZP_19
    ldy ZP_1A               ; (count - 1) the result, and which neighbours are equal
    lda G_ORDER,y
    sta a:sc_out,y
    dey
@save:
    lda G_ORDER,y
    sta a:sc_out,y
    tax
    lda G_Y,x
    ldx G_ORDER + 1,y
    cmp G_Y,x
    beq @save_eq
    lda #0
    sta a:sc_eq,y
    dey
    bpl @save
    rts
@save_eq:
    lda #1
    sta a:sc_eq,y
    dey
    bpl @save
    rts

; the bubble sort's passes unrolled (pass p: positions x = count - 1 down to
; p + 1, draw_order's x and x - 1 swapped when obj_y at x is not below the
; one at x - 1, as the NES's loop compares them), entered for the count
; (sn_start) at its first comparison; each pass goes on to the next one's
; first comparison for the count (sn_tab_p), the last to sn_end
.macro SN_CMP xx
    .local skip
    ldx G_ORDER + xx
    lda G_Y,x
    ldy G_ORDER + xx - 1
    cmp G_Y,y
    bcc skip
    stx G_ORDER + xx - 1
    sty G_ORDER + xx
skip:
.endmacro
.repeat 15, p
  .repeat 15 - p, k
    .ident(.sprintf("sn_%d_%d", p, 15 - k)):
    SN_CMP (15 - k)
  .endrepeat
    ldx a:sn_n2
    jmp (.loword(.ident(.sprintf("sn_tab_%d", p))),x)
.endrepeat
sn_start:
.repeat 17, n
  .if n >= 2
    .word .loword(.ident(.sprintf("sn_0_%d", n - 1)))
  .else
    .word .loword(sn_end)
  .endif
.endrepeat
.repeat 15, p
.ident(.sprintf("sn_tab_%d", p)):
  .repeat 17, n
    .if p + 1 <= n - 2
      .word .loword(.ident(.sprintf("sn_%d_%d", p + 1, n - 1)))
    .else
      .word .loword(sn_end)
    .endif
  .endrepeat
.endrepeat
.endproc
.segment "CODE"
.endif

; draw_metasprite_oam's loop (bank 12): the pieces at (zp_10) from NES offset
; zp_0C, no clipping; zp_0C = the offset after them
.proc rt_draw_oam_pieces
    php
    sep #$20
    rep #$10
    .a8
    .i16
    lda f:rt_ctrl
    and #CTRL_SPR16
    sta dp_big
    beq @slow
    rep #$20                ; the fast loop: 8x16, not past the page's end
    .a16
    lda (ZP_10)
    and #$00FF
    asl
    asl
    sta a:nd_n
    lda ZP_0C
    and #$00FF
    clc
    adc a:nd_n
    cmp #$0101
    sep #$20
    .a8
    bcs @slow
    jmp oam_pieces_fast
@slow:
    lda (ZP_10)
    sta ZP_0B
    lda ZP_0C
    jsr nat_begin
    ldy #0
@piece:
    iny
    lda (ZP_10),y
    clc
    adc ZP_09
    sta dp_y
    iny
    lda (ZP_10),y
    sta dp_tile
    iny
    lda (ZP_10),y
    eor ZP_08
    sta dp_attr
    iny
    bit ZP_08
    lda (ZP_10),y
    bvc :+
    eor #$FF
    clc
    adc #$F9
:   clc
    adc ZP_0A
    phy
    jsr put_objects
    ply
    lda ZP_0C               ; (the NES offset, wrapping at 256)
    clc
    adc #4
    sta ZP_0C
    jsr nat_x
    dec ZP_0B
    bne @piece
    ldx ZP_0C
    plp
    rtl
.endproc

; rt_draw_oam_pieces' fast loop: as put_objects for 8x16 sprites, the
; objects written as words (A 8 bits, index 16 bits; D = 0, the data bank the
; view: the pieces absolute, Y = zp_10)
.macro OAM_PIECES hflip
    .local piece, hidden, vflip, adv
piece:
    .a8
    lda a:0,y               ; Y
    clc
    adc ZP_09
    cmp #$EF
    bcs hidden
    sbc #4                  ; (C clear: - 5)
    xba
    lda a:3,y               ; X
.if hflip
    eor #$FF
    clc
    adc #$F9
.endif
    clc
    adc ZP_0A
    rep #$21
    .a16
    sta f:OBJ_BANK,x
    adc #$0800
    sta f:OBJ_BANK + 4,x
    lda a:2,y               ; the attributes (the X offset above them)
    eor ZP_08
    and #$00FF
    phx
    tax
    lda a:oam_attr_low - 1,x ; (the SNES attributes in the high byte)
    plx
    and #$FF00
    sta a:nd_k
    lda a:1,y               ; the top tile
    and #$00FE
    ora a:nd_k
    bmi vflip
    sta f:OBJ_BANK + 2,x
    inc a
    sta f:OBJ_BANK + 6,x
adv:
    .a16
    txa
    clc
    adc #8
    tax
    sep #$20
    .a8
    iny
    iny
    iny
    iny
    dec ZP_0B
    bne piece
    jmp oam_pieces_done
vflip:
    .a16
    sta f:OBJ_BANK + 6,x
    inc a
    sta f:OBJ_BANK + 2,x
    bra adv
hidden:
    .a8
    lda a:3,y               ; (not drawn: X, and Y $F0)
.if hflip
    eor #$FF
    clc
    adc #$F9
.endif
    clc
    adc ZP_0A
    sta f:OBJ_BANK,x
    sta f:OBJ_BANK + 4,x
    lda #$F0
    sta f:OBJ_BANK + 1,x
    sta f:OBJ_BANK + 5,x
    rep #$20
    bra adv
    .a8
.endmacro

.proc oam_pieces_fast
    .a8
    .i16
    lda (ZP_10)
    sta ZP_0B
    lda ZP_0C
    jsr nat_begin
    rep #$21
    .a16
    txa
    adc #.loword(RT_OAM)
    tax
    sep #$20
    .a8
    ldy ZP_10
    iny
    bit ZP_08
    bvs :+
    jmp oam_loop_n
:   jmp oam_loop_h
.endproc

oam_loop_n: OAM_PIECES 0
oam_loop_h: OAM_PIECES 1

oam_pieces_done:
    .a8
    .i16
    rep #$20
    .a16
    txa
    sec
    sbc #.loword(RT_OAM)
    sbc a:w_base
    lsr
    sep #$20
    .a8
    sta ZP_0C               ; (the offset after them, wrapping at 256)
    ldx ZP_0C
    plp
    rtl

; draw_objects' end: NES sprites from offset zp_1B on hidden, zp_0C + 1 of
; them (at least one), the offset wrapping at 256; zp_0C ends at $FF and X
; past the last
.proc rt_hide_rest
    php
    sep #$20
    rep #$10
    .a8
    .i16
    lda ZP_1B
    jsr nat_begin
    lda ZP_0C               ; zp_0C + 1 sprites, zp_0C ends at $FF; one if it is
    bpl :+                  ; negative, and one less (the NES loop: DEC, BPL)
    dec ZP_0C
    lda #1
    bra :++
:   inc a
    pha
    lda #$FF
    sta ZP_0C
    pla
:   sta a:nd_n
    stz a:nd_n + 1
    asl
    asl
    clc
    adc ZP_1B
    pha                     ; X at the end: the offset after the last
    rep #$20
    .a16
    jsr hide_n
    sep #$30
    .a8
    .i8
    plx                     ; (X's low byte)
    plp
    lda #$F4
    rtl
.endproc

; nd_n object pairs hidden from X (the drawing buffer's offset), wrapping
; at its end: Y $F0 (and the tile after it: not shown)
.proc hide_n
    .a16
    .i16
    txa
    clc
    adc #.loword(RT_OAM)
    tax
    lda a:w_base
    clc
    adc #.loword(RT_OAM) + 512
    sta a:nd_end
    lda a:nd_n              ; not past the end: unrolled, from block 64 - n
    asl
    asl
    asl
    sta a:nd_k
    txa
    clc
    adc a:nd_k
    cmp a:nd_end
    beq :+
    bcs @loop
:   sec
    sbc #512                ; X so that block 63 is the last pair
    tax
    lda #.loword(hide_blocks) + 8 * 64 - 1
    sec
    sbc a:nd_k
    pha
    lda #$F0F0
    rts                     ; (into hide_blocks)
@loop:
    lda #$F0F0
    sta f:OBJ_BANK + 1,x
    sta f:OBJ_BANK + 5,x
    txa
    clc
    adc #8
    cmp a:nd_end
    bcc :+
    sbc #512
:   tax
    dec a:nd_n
    bne @loop
    rts
.endproc

; hide_n's 64 object pairs, unrolled (A16 = $F0F0)
hide_blocks:
.repeat 64, j
    sta f:OBJ_BANK + 1 + 8 * j,x
    sta f:OBJ_BANK + 5 + 8 * j,x
.endrepeat
    rts

; draw_metasprite_oam's caller's end (bank 12): from NES offset zp_0C to the
; end of the page hidden; X ends at 0
.proc rt_hide_to_end
    php
    sep #$20
    rep #$10
    .a8
    .i16
    lda ZP_0C
    jsr nat_begin
    rep #$20
    .a16
    lda ZP_0C               ; (256 - zp_0C) / 4 sprites, at least one
    and #$00FF
    eor #$00FF
    lsr
    lsr
    inc a
    sta a:nd_n
    jsr hide_n
    plp
    .a8
    .i8
    ldx #0
    lda #$F4
    rtl
    .i16
.endproc
