; edge.asm -- the right-edge scroll column (docs/snes-native.md 9.4): the map's column entering the picture, tiles and palettes, in VRAM
; before its first pixel shows.
;
; The NES has 32 columns of nametable for the 33 the picture needs between
; two tiles: the column entering at the right is the one leaving at the
; left (which the game hides, PPUMASK bits 1, 2). The game writes it when 4
; of its pixels are in the picture, and its palettes, by blocks of 16
; pixels, when 8 are. The map is known long before, and a SNES tilemap word
; has its own palette: the words of the entering column are built from the
; map here and go to VRAM over the nametable's. Nothing else changes: the
; game's RAM, its writes and the nametable shadow (RT_TILEMAP, RT_ATTR) are
; the NES's.
;
;   rt_edge      from the game's update_map_drawing (bank 30), in the frames
;                that move the camera, with the map's banks in the view: the
;                column of the camera the next NMI shows, built ahead a block
;                (4 rows) a frame
;   edge_take    rt_frame_end: the scroll its picture starts with
;   edge_queue   rt_frame_end, after the tilemap rows: the column over them,
;                when it is new or rows were sent under it
;
; Three buffers in turn: the camera's column (e_cur), the one before it (the
; picture being prepared may still show it: e_old), the one being built.

.p816
.smart

.include "rt.inc"


.export rt_edge, rt_edge_init, rt_edge_x, rt_edge_y, e_on, e_vc, e_alt, e_cur, e_old, e_check, e_sent, e_sent_row, e_sent_at, e_buf
.exportzp EB_COL, EB_BASE, EB_DATA, EDGE_KEEP

CAMERA_X   = $7B            ; the game's (src/ram.inc)
CAMERA_Y   = $7D
MAP_SCREENS = $86
MAP_BLOCKS = $88
MAP_ATTRS  = $8A
MAP_WIDTH  = $8E            ; (the screens in a row, minus 1)

ROWS       = 31             ; rows built, from a block's first row (28 from any of its 4)

EDGE_KEEP  = 8              ; frames of rt_frame_end's part with the camera on a tile

EB_COL     = 0              ; a buffer: the map's column
EB_Y       = 2              ; the camera's block row (camera_y & $FFE0)
EB_MAP     = 4              ; map_screens
EB_BASE    = 6              ; its first row, of the two nametables' 60
EB_DATA    = 8              ; the tilemap words (ROWS, up to 3 more)
EB_SIZE    = EB_DATA + 2 * (ROWS + 4)

.segment "BSS"
e_on:       .res 2          ; a map's camera is between two tiles, or was a few frames
                            ; ago (0: nothing to do; the picture off: 0)
e_cur:      .res 2          ; the buffers, as addresses
e_old:      .res 2
e_next:     .res 2
e_left:     .res 2          ; e_next is not finished
e_dir:      .res 2          ; the column built ahead: 1 right, -1 left
e_vc:       .res 2          ; e_cur's column (bits 0-4: the tilemap's)
e_alt:      .res 2          ; the game drew over e_cur's column (ppu.asm, rt_flush_queue)
e_check:    .res 2          ; the buffer whose column has left the edge (0: none, 1:
                            ; lost count; edge_queue)
e_sent:     .res 2          ; the buffer VRAM has (0: none) and the first row sent
e_sent_row: .res 2
e_sent_at:  .res 2          ;   and its place in the tilemaps (the first word)
rt_edge_x:  .res 1          ; the camera (low bytes) rt_edge last saw: while it stands
rt_edge_y:  .res 1          ;   still it is not called (snes_edge_bank_pair, bank 30)
e_c:        .res 2          ; rt_edge: the column, the block row
e_y:        .res 2
e_scr:      .res 2          ; the build (begin, block): the screen's pointer
e_grid:     .res 2          ;   the next block, in the screen's grid
e_row:      .res 2          ;   its row there (0-7)
e_bcol:     .res 2          ;   and its column
e_tiles:    .res 2          ;   map_blocks + the column in the block
e_half:     .res 2          ;   bit 1 of it: the block's right pair
e_out:      .res 2          ;   the next word
e_n:        .res 2          ;   (the screens in a row)
e_attr:     .res 2          ;   the block's attributes, a pair of rows' palette
e_pal:      .res 2
e_buf:      .res 3 * EB_SIZE

.segment "CODE2"

.proc rt_edge_init          ; (DB 0 or $80)
    php
    rep #$30
    .a16
    .i16
    stz e_on
    lda z:CAMERA_X          ; (rt_edge_x is not the camera: rt_edge is called)
    eor #$0080
    sta rt_edge_x
    stz e_left
    stz e_alt
    stz e_check
    stz e_sent
    lda #.loword(e_buf)
    sta e_cur
    lda #.loword(e_buf) + EB_SIZE
    sta e_old
    lda #.loword(e_buf) + 2 * EB_SIZE
    sta e_next
    lda #1
    sta e_dir
    lda #$FFFF
    sta e_buf + EB_COL
    sta e_buf + EB_SIZE + EB_COL
    sta e_buf + 2 * EB_SIZE + EB_COL
    plp
    rtl
.endproc

; the data bank a view with the map's banks, D = 0, the SNES IRQ held off.
; A, X, Y not kept
.proc rt_edge
    php
    rep #$10
    .i16
    sep #$20
    .a8
    lda z:CAMERA_Y
    sta rt_edge_y
    rep #$20
    .a16
    lda z:CAMERA_X
    sep #$20
    sta rt_edge_x
    rep #$20
    clc
    adc #255                ; the column of the picture's last pixel
    lsr
    lsr
    lsr
    sta e_c
    lda z:CAMERA_Y
    and #$FFE0
    sta e_y
    lda #EDGE_KEEP
    sta e_on
    ldx e_cur
    jsr same
    bne @change
    lda e_left              ; the next column, a block a frame
    beq @out
    jsr block
@out:
    plp
    rtl
@change:
    ldx e_next              ; the one built ahead, or another
    jsr same
    beq @rest
    lda e_c
    jsr begin
@rest:
    lda e_left
    beq @built
    jsr block
    bra @rest
@built:
    lda e_check             ; (one waits still, no frame end since the last turn:
    beq :+                  ; its buffer goes, every row then)
    lda #1
    sta e_check
:   ldx e_cur
    lda e_c
    sec
    sbc a:EB_COL,x          ; the column moved by
    beq @turn
    bmi @left
    lda #1
    sta e_dir
    lda e_alt               ; the game drew something else over the old one: its
    beq @turn               ; nametable's words again (edge_queue)
    bra @check
@left:
    lda #$FFFF              ; (leftwards its place in the tilemap is the column
    sta e_dir               ; that enters at the left: always)
@check:
    lda e_check
    bne @turn
    stx e_check
@turn:
    stz e_alt
    lda e_old               ; the buffers in turn
    ldy e_next
    sta e_next
    stx e_old
    sty e_cur
    cpy e_sent              ; (what VRAM has is not in it any more)
    bne :+
    stz e_sent
:   lda e_c
    sta e_vc
    clc
    adc e_dir
    ldx e_next
    jsr begin
    plp
    rtl
.endproc

; Z: buffer X holds (or will, e_left) column e_c from block row e_y of the map
.proc same
    .a16
    .i16
    lda a:EB_COL,x
    cmp e_c
    bne :+
    lda a:EB_Y,x
    cmp e_y
    bne :+
    lda a:EB_MAP,x
    cmp z:MAP_SCREENS
:   rts
.endproc

; starts column A from block row e_y in buffer X (e_next)
.proc begin
    .a16
    .i16
    sta a:EB_COL,x
    and #$0002
    sta e_half
    lda z:MAP_SCREENS
    sta a:EB_MAP,x
    txa
    clc
    adc #EB_DATA
    sta e_out
    lda e_y
    sta a:EB_Y,x
    and #$00E0              ; the first row: 4 a block row, 30 a screen
    lsr
    lsr
    sta e_grid              ; (8 blocks a row of the grid)
    lsr
    sta a:EB_BASE,x
    lsr
    lsr
    sta e_row
    lda e_y
    and #$0100
    beq :+
    lda a:EB_BASE,x
    clc
    adc #30
    sta a:EB_BASE,x
:   lda a:EB_COL,x          ; the screen: the camera's row of screens, and X
    lsr
    lsr
    lsr
    lsr
    lsr
    sta e_scr
    lda e_y
    xba
    and #$00FF
    beq @screen
    tay
    lda z:MAP_WIDTH
    and #$00FF
    inc a
    sta e_n
    lda e_scr
:   clc
    adc e_n
    dey
    bne :-
    sta e_scr
@screen:
    lda e_scr
    asl
    clc
    adc z:MAP_SCREENS
    sta e_scr
    lda a:EB_COL,x
    lsr
    lsr
    and #$0007
    sta e_bcol
    ora e_grid
    ldy e_scr
    clc
    adc a:0,y
    sta e_grid
    lda a:EB_COL,x
    and #$0003
    clc
    adc z:MAP_BLOCKS
    sta e_tiles
    lda #ROWS
    sta e_n
    sta e_left
    rts
.endproc

; the next block of e_next's column: four words, or the two of a screen's
; last block row (30 rows a screen)
.proc block
    .a16
    .i16
    ldy e_grid
    lda a:0,y
    and #$00FF
    pha
    clc
    adc z:MAP_ATTRS
    tax
    lda a:0,x               ; its attribute byte: bits 0-1, 2-3 the left and right
    xba                     ; pair of the upper two rows, 4-5, 6-7 of the lower; the
    ldx e_half              ; column's to bits 10-11 (the word's palette) and 14-15
    bne :+
    asl
    asl
:   sta e_attr
    and #$0C00
    sta e_pal
    pla
    asl
    asl
    asl
    asl
    clc
    adc e_tiles
    tax                     ; its first tile in the column (4 apart)
    ldy e_out
    lda a:0,x
    and #$00FF
    ora e_pal
    sta a:0,y
    lda a:4,x
    and #$00FF
    ora e_pal
    sta a:2,y
    lda e_row
    inc a
    cmp #8
    bcs @screen             ; (the screen's last)
    sta e_row
    lda e_attr
    lsr
    lsr
    lsr
    lsr
    and #$0C00
    sta e_pal
    lda a:8,x
    and #$00FF
    ora e_pal
    sta a:4,y
    lda a:12,x
    and #$00FF
    ora e_pal
    sta a:6,y
    lda e_grid
    clc
    adc #8
    sta e_grid
    tya
    adc #8
    sta e_out
    lda e_left
    sec
    sbc #4
    bra @left
@screen:
    lda z:MAP_WIDTH         ; the screen below
    and #$00FF
    inc a
    asl
    adc e_scr
    sta e_scr
    tax
    lda a:0,x
    clc
    adc e_bcol
    sta e_grid
    stz e_row
    tya
    clc
    adc #4
    sta e_out
    lda e_left
    sec
    sbc #2
@left:
    bpl :+
    lda #0
:   sta e_left
    rts
.endproc

