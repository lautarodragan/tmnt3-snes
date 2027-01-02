; vblank.asm -- what the game changed in a frame goes into VRAM, CGRAM and
; OAM (docs/snes-port.md 3.3-3.5), in two steps:
;
;   rt_frame_end   after the frame's work (outside the vblank): decides what
;                  to transfer within the vblank's budget, converts the
;                  palette, computes the PPU register values, and leaves a
;                  queue of DMA transfers
;   rt_vblank      at the start of the SNES NMI: runs the queue and writes
;                  the registers, nothing else (the vblank is short)
;
; Budget: about 6 KB of DMA fit in the vblank of the 224-line mode at best;
; the queue takes BUDGET bytes (the rest of the vblank is the transfers'
; set-up, the registers and the NMI's entry): two OBJ blocks, the objects'
; low table and the palette (4096 + 512 + 192), a flush of about 30 lines
; from line 226. Order: OAM, palette, the CHR blocks (2 KB each: the OBJ
; sets' first, they go with the objects), tilemap rows (64 bytes each; runs
; of rows in one transfer); what does not fit stays dirty for the next
; frame. With the NES picture off (PPUMASK bits 3, 4 clear: screen loads)
; the SNES is in forced blank, VRAM is free and everything goes (the
; picture is black where the NES shows its backdrop colour).
;
; Registers: BG mode 0; BG1 tilemaps at VRAM $3000, 64x32 for vertical
; mirroring and 32x64 for horizontal (the two nametables side by side or
; stacked, docs 3.3), its tiles at $2000; OBJ 8x8 tiles at $0000; scroll
; from the loopy t and fine x, the vertical + 5 (SNES line 0 shows NES line
; 6, and the SNES BG starts a line late). Not yet: the left-column mask, the
; 240-line nametable wrap and every mid-frame change (milestone 2, HDMA).

.p816
.smart

.include "rt.inc"

.export rt_frame_end, rt_vblank, rt_vblank_init
.export rt_vblank_deferred, rt_vblank_overruns, rt_vblank_maxline
.export eq_t, eq_row, eq_fine
.export bg_slot, obj_slot, n_bg, n_obj, cfg_slot, bg_cfg, obj_cfg, b_buf, queue, img_epoch, tpl_n
.export hdma_front, frame_ready, pal_ahead, fe_win
.ifndef RT_TEST
.export rt_pal_idle
.endif
.import rt_wave_fix
.import rt_mask, rt_vbl, rt_t, rt_fine_x, rt_mirror, rt_chr, rt_chr_dirty
.import rt_split_on, rt_split_count, rt_split_start, rt_w, rt_v, hud_frame, rt_hud_vofs, rt_split_hash
.import rt_split_masks
.ifdef RT_TEST
irq_cur = 0                 ; (no IRQ model in the tests)
.else
.import irq_cur, rt_irq_line, rt_irq_window, nmi_pending
.import rt_bands_flush, rt_tpl_bands, rt_tpl_band_set, rt_bands_keep, split_epoch, bc_x, bc_xend, bc_y0, bc_epoch, bk_n, bk_x0, bd_pend
.endif
.import rt_pal_ok, rt_pal_col, rt_pal, rt_pal_dirty, rt_pal_chg, rt_rows, rt_oam_dirty, rt_oam_src, rt_oam_queued
.import rt_chr_bg, rt_chr_obj, rt_nes_palette

BUDGET  = 4800
.import e_on, e_cur, e_old, e_check, e_sent, e_sent_row, e_sent_at, rt_edge_x
.importzp EB_COL, EB_BASE, EB_DATA, EDGE_KEEP
EDGE_ROWS = 28              ; the rows the game writes (24 or 25 over the status bar)
IRQ_SPLIT_ON = $00E1        ; the game's irq_split_on (src/ram.inc): its splits armed
Q_VRAM  = 1
Q_OAM   = 2
Q_CGRAM = 3
Q_COL   = 4                 ; VRAM, down a column of the tilemap (edge_send)
Q_SIZE  = 8                 ; kind, destination (word), source (3 bytes), size (word)
Q_MAX   = 72

.segment "BSS"
vb_cols:    .res 2          ; row_palettes_cols: the columns (rt_pal_col)
vb_m:       .res 4          ; rt_frame_end: a nametable's dirty rows still to look at
vb_rows:    .res 8          ;   the rows it sends (taken from rt_rows)
fe_win:     .res 1          ;   in its window (fe_open)
queue:      .res Q_SIZE * Q_MAX + 1
q_end:      .res 2
q_src:      .res 3
budget:     .res 2
reg_tmw:    .res 1
frame_ready: .res 1         ; rt_frame_end has prepared the queue and tables
oam_high:   .res 1          ; the OAM's high table still to send (start-up)
want_oam:   .res 2          ; rt_frame_end: the objects' size, the palette's (0: none)
want_pal:   .res 2
want_bg2:   .res 2
bg2_stale:  .res 1          ; BG2's palettes (the status bar) behind BG1's
reg_bg2v:   .res 2          ; BG2VOFS: the status bar (ppu.asm, rt_hud)
last_hud:   .res 1          ; the last picture built had the status bar
reg_inidisp: .res 1
vb_tmp:     .res 2
vb_row:     .res 2
vb_nt:      .res 2
vb_run:     .res 2
eq_t:       .res 2          ; the scroll the picture starts with: t, fine X
eq_fine:    .res 2
eq_on:      .res 2          ; e_on, before the rows
eq_qend:    .res 2          ; q_end before the rows
eq_row:     .res 2
eq_n:       .res 2
eq_nt:      .res 2
eq_mirror:  .res 2
cg_stage:   .res 160        ; BG colours 0-15 (32 bytes), OBJ colours 128-191 (128)
rt_vblank_deferred: .res 2  ; frames that left something for the next one (tests)
rt_vblank_overruns: .res 2  ; flushes that ended after the vblank (tests)
rt_vblank_maxline:  .res 2  ; the latest line a flush ended on, within the vblank

.segment "CODE"

.proc rt_vblank_init
    php
    sep #$20
    rep #$10
    .a8
    .i16
    stz BGMODE
    lda #(VRAM_MAP >> 9) | 1
    sta BG1SC
    lda #(VRAM_MAP >> 9) | 2  ; BG2, the status bar: the two nametables stacked (the
    sta BG2SC               ; NES's horizontal mirroring in the status bar)
    stz BG2HOFS
    stz BG2HOFS
    lda #VRAM_BG >> 13
    sta BG12NBA
    stz OBSEL
    lda #$80
    sta WRIO                ; I/O bit 7 set: SLHV latches the beam position
    sta reg_inidisp
    ldx #0
:   stz rt_vblank_deferred,x
    inx
    cpx #6
    bne :-
    stz queue
    lda #1
    sta oam_high
    sta bg2_stale
    stz WH0                 ; window 1: X 0-7 (the left column)
    lda #7
    sta WH1
    lda #$22
    sta W12SEL              ; window 1 on BG1 and BG2 (the status bar)
    lda #$02
    sta WOBJSEL             ; and on OBJ
    stz WBGLOG
    stz WOBJLOG
    stz TMW
    jsr split_init
    plp
    rtl
.endproc

; --- the queue ----------------------------------------------------------------------

; adds an entry: A8 = kind, vb_tmp = destination, X = size, q_src = source;
; takes the size off the budget
.proc q_add
    .a8
    .i16
    phx
    ldy q_end
    sta queue,y
    rep #$20
    .a16
    lda vb_tmp
    sta queue + 1,y
    lda q_src
    sta queue + 3,y
    txa
    sta queue + 6,y
    sep #$20
    .a8
    lda q_src + 2
    sta queue + 5,y
    rep #$20
    .a16
    tya
    clc
    adc #Q_SIZE
    sta q_end
    tay
    sep #$20
    .a8
    lda #0
    sta queue,y             ; the end mark
    rep #$20
    .a16
    pla                     ; budget -= size
    sta vb_tmp
    lda budget
    sec
    sbc vb_tmp
    sta budget
    sep #$20
    .a8
    rts
.endproc

; budget -= X / budget += X (X: 16-bit)
.proc reserve
    .a8
    .i16
    rep #$21
    .a16
    txa
    eor #$FFFF
    sec
    adc budget
    sta budget
    sep #$20
    .a8
    rts
.endproc

.proc unreserve
    .a8
    .i16
    rep #$21
    .a16
    txa
    adc budget
    sta budget
    sep #$20
    .a8
    rts
.endproc

.proc rt_frame_end
    php
    APU_POLL
    rep #$30
    pha
    phx
    phy
    phb
    sep #$20
    .a8
    .i16
    lda #$80
    pha
    plb
    TLOG 11
    jsl rt_wave_fix         ; (rt_wave's records left for after the NES NMI handler)
    lda fe_win              ; (one in its window below this: rt_frame_end is
    bne @left_out           ; not reentrant, this frame is left out)
    lda frame_ready
    beq :+
@left_out:
    ; the last frame's queue has not been used (no vblank since): it stays,
    ; and this frame is left out (its changes are still marked for the next
    ; one; only its mid-frame records are dropped)
    TLOG 12
    stz rt_split_on
    stz hud_frame
    ldx #0
    stx rt_split_count
    rep #$30
    plb
    ply
    plx
    pla
    plp
    rtl
    .a8
    .i16
:   stz frame_ready         ; (a vblank meanwhile leaves the queue alone)
    ldx #0
    stx q_end
    stz queue
    ; the NES picture is off if rendering was off from its start to its end:
    ; with splits, the frame-start mask and their PPUMASK writes (a frame
    ; whose last IRQ turns rendering off below the picture, as the status
    ; bar's redraw does, shows its picture on the NES; the HDMA tables turn
    ; off the lines that are off, split.inc)
    lda rt_split_on
    beq :+
    lda rt_split_masks
    bra :++
:   lda rt_mask
:   and #MASK_BG | MASK_SPR
    bne @on
    lda #$80
    sta reg_inidisp         ; NES picture off: forced blank, no budget
    ldx #$7FFF
    bra @budget
@on:
    lda #$0F
    sta reg_inidisp
    ldx #BUDGET
@budget:
    stx budget

    ; the objects and the palette: their budget first, queued after the
    ; picture's CHR images (all of them go with the picture: the NES state of
    ; one frame)
    ldx #0
    lda rt_oam_dirty
    beq :++
    ldx #512                ; the low table only: the high table (X bit 8,
    lda oam_high            ; size) stays 0 after the first transfer, and 32
    beq :+                  ; bytes less lets two OBJ blocks (both players'
    ldx #544                ; poses, an enemy set) go with the objects
:   jsr reserve
:   stx want_oam
    ldx #0
    lda rt_pal_dirty
    beq :+
    ldx #160
    jsr reserve
:   stx want_pal
    ldx #0                  ; BG2's palettes (the status bar): in the frames that
    lda hud_frame           ; show it, when the palette changed since
    beq :+
    lda rt_pal_dirty
    ora bg2_stale
    beq :+
    ldx #32
    jsr reserve
:   stx want_bg2

    ; the picture: HDMA tables from the frame-start state and the splits,
    ; and the CHR images they need (split.inc). A frame without the records
    ; of its splits while the game has them on and the last picture had the
    ; status bar (the records of a lagging frame dropped, nmi.asm) keeps the
    ; last picture: without them it would be the playfield down to line 240
    ; (the nametables' attribute rows where the status bar should be); its
    ; objects and palette wait with it
    sep #$20
    .a8
    lda rt_split_on
    bne @build
    lda last_hud
    beq @build
    lda a:IRQ_SPLIT_ON
    beq @build
    lda rt_mask
    and #MASK_BG | MASK_SPR
    beq @build
    ldx hdma_front
    stx b_buf
    ldx want_oam            ; (the budget back, for the rows)
    jsr unreserve
    ldx want_pal
    jsr unreserve
    ldx want_bg2
    jsr unreserve
    jsr fe_take_rows
    jsr fe_open
    jmp @rows
@build:
    lda hud_frame
    sta last_hud
    ldx rt_hud_vofs         ; (BG2: the status bar, from its last split)
    stx reg_bg2v

    ; OAM
    ldx want_oam
    beq @no_oam
    jsr unreserve
    stz rt_oam_dirty
    stz oam_high
    ldx rt_oam_src          ; (oam.asm's buffer of the last DMA)
    stx q_src
    stx rt_oam_queued       ; (oam.asm draws elsewhere until the vblank has sent it)
    lda #^RT_OAM
    sta q_src + 2
    ldx #0
    stx vb_tmp
    ldx want_oam
    lda #Q_OAM
    jsr q_add
@no_oam:

    ; palette: converted into cg_stage, two transfers
    ldx want_pal
    beq @no_pal
    jsr unreserve
    stz rt_pal_dirty
    jsr colours
    ldx #.loword(cg_stage)
    stx q_src
    lda #$7E
    sta q_src + 2
    ldx #0
    stx vb_tmp
    ldx #32
    lda #Q_CGRAM
    jsr q_add
    ldx #.loword(cg_stage + 32)
    stx q_src
    ldx #128
    stx vb_tmp
    ldx #128
    lda #Q_CGRAM
    jsr q_add
    lda #1
    sta bg2_stale
@no_pal:
    ldx want_bg2
    beq @no_bg2
    jsr unreserve
    stz bg2_stale
    ldx #.loword(cg_stage)  ; (BG2's palettes: the same colours, for the status bar)
    stx q_src
    lda #$7E
    sta q_src + 2
    ldx #32
    stx vb_tmp
    ldx #32
    lda #Q_CGRAM
    jsr q_add
@no_bg2:
    ; the objects and the palette are this frame's (and queued before the
    ; picture's CHR blocks: the vblank sends them all). The rows to send are
    ; taken out of rt_rows, then the picture: from the state the frame ends
    ; with, kept by build_picture before it opens the window (fe_open: the
    ; rest of the build and the rows with the IRQs on, the next frame's NES
    ; NMI handler free to run; a template patched opens it after)
    jsr fe_take_rows
    lda e_on
    beq :+
    jsl edge_take
:
    jsr build_picture
    TLOG 17
    jsr fe_open
@rows:

    ; tilemap rows, a run of dirty rows in one transfer
    TLOG 18
    rep #$20
    .a16
    lda e_on
    sta eq_on
    beq :+
    lda q_end
    sta eq_qend
    lda budget              ; (the edge column's room)
    sec
    sbc #64
    sta budget
:
    lda vb_rows             ; (none dirty: most frames)
    ora vb_rows + 2
    ora vb_rows + 4
    ora vb_rows + 6
    bne :+
    jmp @nt_done
:   stz vb_nt
@nt:
    ; this nametable's rows 0-29 (bits 30, 31 are not rows), shifted out
    ; one by one into the carry; vb_row the row of the next bit
    lda vb_nt
    asl
    asl
    tax
    lda vb_rows,x
    sta vb_m
    lda vb_rows + 2,x
    and #$3FFF
    sta vb_m + 2
    stz vb_row
@scan:
    lda vb_m
    bne @byte
    lda vb_m + 2            ; 16 clean rows at once
    beq @all                ; (none left)
    sta vb_m
    stz vb_m + 2
    lda vb_row
    clc
    adc #16
    sta vb_row
    lda vb_m
@byte:
    bit #$00FF              ; 8 clean rows at once
    bne @bit
    xba                     ; (the low byte is 0: vb_m >> 8)
    sta vb_m
    lda vb_m + 2
    xba
    tax
    and #$FF00
    tsb vb_m
    txa
    and #$00FF
    sta vb_m + 2
    lda vb_row
    clc
    adc #8
    sta vb_row
    bra @scan
@bit:
    lsr vb_m + 2
    ror vb_m
    bcs @dirty
    inc vb_row
    bra @scan
@dirty:
    lda vb_row
    sta vb_run
@run:
    lda budget
    cmp #64
    bcc @out
    sbc #64
    sta budget
    inc vb_row
    lsr vb_m + 2
    ror vb_m
    bcs @run
    jsr rows_queue          ; rows vb_run .. vb_row - 1
    inc vb_row              ; (the clean row after them)
    bra @scan
@out:
    jsr rows_queue          ; the budget is spent: the rest stays dirty
    jsr defer
    lda vb_row
    bra @clean
@all:
    lda #30
@clean:
    asl                     ; rows below A done: clean
    asl
    tax
    lda vb_nt
    asl
    asl
    tay
    lda vb_rows,y
    and f:rows_keep,x
    sta vb_rows,y
    lda vb_rows + 2,y
    and f:rows_keep + 2,x
    sta vb_rows + 2,y
    lda vb_nt
    bne @nt_done
    inc vb_nt
    jmp @nt
@nt_done:
    lda eq_on
    beq :+
    jsl edge_queue
:
    TLOG 19

    ; the left-column mask: window 1 (X 0-7) on BG1 / OBJ where PPUMASK
    ; bits 1 / 2 hide them (as the frame starts)
    sep #$20
    .a8
    lda b_mask
    eor #$FF
    and #$06
    sta vb_tmp
    and #$02
    lsr                     ; bit 1 (BG left hidden) -> BG1, bit 0, and BG2 (the
    sta reg_tmw             ; status bar), bit 1
    asl
    ora reg_tmw
    sta reg_tmw
    lda vb_tmp
    and #$04
    asl
    asl                     ; bit 2 (sprites left hidden) -> OBJ, bit 4
    ora reg_tmw
    sta reg_tmw
    jsr fe_close
    lda #1
    sta frame_ready
    jsr late_flush

    rep #$30
    plb
    ply
    plx
    pla
    plp
    rtl
.endproc

; rt_frame_end's window: from the build's records on, the frame end reads
; only what it has taken (the records' copy, the start state, the objects'
; buffer, the palette converted, the rows to send in vb_rows), so the IRQs
; may come in: an NMI meanwhile leaves the NES NMI handler to the timer IRQ
; it sets (nmi.asm, rt_irq_soon), which then runs it in the window, on time,
; instead of after the frame end. A frame end in that handler's frame is left
; out (fe_win). Opened once (8-bit A), closed by fe_close
.proc fe_open
    .a8
    lda fe_win
    bne @out
    stz rt_split_on         ; (the next frame's records from now on)
    stz hud_frame
    inc fe_win
.ifndef RT_TEST             ; (nmi.asm's, irq.asm's: not in the tests)
    lda f:nmi_pending       ; (an NMI waits: its NES NMI handler in the window,
    beq :+                  ; irq.asm)
    jsl rt_irq_window
:
.endif
    cli
@out:
    rts
.endproc

.proc fe_close
    .a8
    .i16
    sei
    stz fe_win
    rep #$20                ; the rows left (the budget): dirty again, with
    .a16                    ; those the next frame marked meanwhile
.repeat 4, k
    lda vb_rows + 2 * k
    ora rt_rows + 2 * k
    sta rt_rows + 2 * k
.endrepeat
    sep #$20
    .a8
    rts
.endproc

.segment "CODE2"                ; (no room in the runtime's bank)
; the scroll at the picture's start, before the window (with splits, kept by
; the first of them; 8-bit A)
.proc edge_take
    .a8
    .i16
    lda rt_mirror
    sta eq_mirror
    ldx rt_t
    lda rt_fine_x
    ldy rt_split_on - 1     ; (the high byte)
    cpy #$0100
    bcc :+
    ldx rt_split_start
    lda rt_split_start + 4
    sta eq_mirror
    lda rt_split_start + 2
:   stx eq_t
    sta eq_fine
    stz eq_fine + 1
    rtl
.endproc

; the right-edge column (edge.asm) over the rows: between two tiles, the 33rd
; column of the picture, in the place in the tilemap of the one the window
; hides at the left (docs/snes-native.md 9.4). Sent when VRAM does not have
; it: a new one, new rows at the top, or rows sent this frame (from the
; nametable, where the game has not written it yet). 16-bit A
.proc edge_queue
    .a16
    .i16
    lda budget
    clc
    adc #64
    sta budget
    php
    sei                     ; (the window: the next frame's rt_edge)
    lda reg_inidisp
    bit #$0080
    beq :+
    stz e_on                ; picture off: no map until the game scrolls one
    stz eq_fine
    lda rt_edge_x           ; (not the camera: rt_edge is called next time)
    eor #$0080
    sta rt_edge_x
    stz e_sent
    stz e_check
    bra @done
:   lda q_end
    cmp eq_qend
    beq :+
    stz e_sent
:   ldx e_check
    beq :+
    jsr edge_left
:   lda eq_fine
    beq @still
    lda #EDGE_KEEP
    sta e_on
    lda eq_mirror           ; (the two nametables one below the other)
    and #$0001
    beq @done
    lda eq_t                ; the row of the two nametables' 60 at the top
    lsr
    lsr
    lsr
    lsr
    lsr
    and #$001F
    sta eq_row
    lda eq_t
    and #$0800
    beq :+
    lda eq_row
    clc
    adc #30
    sta eq_row
:   ldx e_cur
    jsr edge_holds
    bcs :+
    ldx e_old
    jsr edge_holds
    bcc @done
:   cpx e_sent
    bne :+
    lda eq_row
    cmp e_sent_row
    beq @done
:   stx e_sent
    lda eq_row
    sta e_sent_row
    jsr edge_send
@done:
    plp
    rtl
@still:
    dec e_on                ; (the camera on a tile: after a few frames nothing of
    bne @done               ; this runs until it moves, rt_edge)
    stz e_sent
    bra @done
.endproc

; C: buffer X is the picture's column and has its rows; Y = the first one's
; word. The column at the right is the left one's place in the tilemap
.proc edge_holds
    .a16
    .i16
    lda a:EB_COL,x
    eor eq_t
    and #$001F
    bne @no
    lda eq_row
    sec
    sbc a:EB_BASE,x
    bcs :+
    adc #60
:   cmp #4                  ; (up to 3 rows in: 31 built, 28 sent)
    bcs @no
    asl
    stx vb_tmp
    adc vb_tmp
    adc #EB_DATA
    tay
    sec
    rts
@no:
    clc
    rts
.endproc

; queues the EDGE_ROWS words at Y from row eq_row down (the nametables one
; below the other)
.proc edge_send
    .a16
    .i16
    sty q_src
    stz eq_nt
    lda eq_row
    ldx #VRAM_MAP >> 1
    cmp #30
    bcc :+
    sbc #30
    ldx #(VRAM_MAP >> 1) + $400
    stx eq_nt
:   sta eq_row              ; (the row in its nametable)
    stx vb_tmp
    lda #30
    sec
    sbc eq_row
    cmp #EDGE_ROWS
    bcc :+
    lda #EDGE_ROWS
:   sta eq_n
    lda eq_row
    asl
    asl
    asl
    asl
    asl
    adc vb_tmp
    sta vb_tmp
    jsr add
    lda queue + 1 - Q_SIZE,y    ; (the entry just added)
    sec
    sbc #VRAM_MAP >> 1
    sta e_sent_at
    lda #EDGE_ROWS          ; the rest from the other nametable's first row
    sec
    sbc eq_n
    beq @out
    ldy eq_n
    sta eq_n
    tya
    asl
    adc q_src
    sta q_src
    lda #(VRAM_MAP >> 1) + $400
    ldx eq_nt
    beq :+
    lda #VRAM_MAP >> 1
:   sta vb_tmp
    jsr add
@out:
    rts
add:
    lda eq_t
    and #$001F
    ora vb_tmp
    ldx q_end               ; (q_add)
    sta queue + 1,x
    lda q_src
    sta queue + 3,x
    lda eq_n
    asl
    sta queue + 6,x
    eor #$FFFF
    sec
    adc budget
    sta budget
    txa
    clc
    adc #Q_SIZE
    sta q_end
    sep #$20
    .a8
    stz queue + 5,x         ; (the low WRAM)
    lda #Q_COL
    sta queue,x
    stz queue + Q_SIZE,x    ; the end mark
    ldy q_end
    rep #$20
    .a16
    rts
.endproc

; buffer X's column is not the edge any more, and the nametable may have
; something else for it (edge.asm, e_check): the rows where it has, dirty
; (for the next frame: vb_rows, merged into rt_rows by fe_close)
.proc edge_left
    .a16
    .i16
    stz e_check
    cpx #1
    bne :+
    lda #$FFFF
    sta vb_rows
    sta vb_rows + 2
    sta vb_rows + 4
    sta vb_rows + 6
    rts
:   lda a:EB_COL,x
    and #$001F
    asl
    sta eq_n                ; (its byte in a row)
    lda a:EB_BASE,x
    sta eq_row
    txa
    clc
    adc #EB_DATA
    tay
    lda #28
@row:
    pha
    lda eq_row
    cmp #30
    bcc :+
    adc #1                  ; (+ 2: the second nametable from row 32)
:   pha
    xba
    lsr
    lsr                     ; (64 bytes a row)
    ora eq_n
    tax
    lda f:RT_TILEMAP,x
    cmp a:0,y
    beq @same
    lda 1,s
    lsr
    lsr
    lsr
    tax                     ; (rt_rows' byte: 4 a nametable)
    lda 1,s
    phy
    and #$0007
    tay
    sep #$20
    .a8
    lda #0
    sec
:   rol
    dey
    bpl :-
    ora vb_rows,x
    sta vb_rows,x
    rep #$20
    .a16
    ply
@same:
    pla
    iny
    iny
    lda eq_row
    inc a
    cmp #60
    bcc :+
    lda #0
:   sta eq_row
    pla
    dec a
    bne @row
    rts
.endproc
.segment "CODE"

; the dirty rows into vb_rows (rt_rows cleared), before the window
.proc fe_take_rows
    .a8
    .i16
    rep #$20
    .a16
.repeat 4, k
    lda rt_rows + 2 * k
    sta vb_rows + 2 * k
    stz rt_rows + 2 * k
.endrepeat
    sep #$20
    .a8
    rts
.endproc

; a frame end that ran into the vblank (its NMI found no frame ready, the
; picture would wait a frame): the transfers now, if the rest of the vblank
; holds them. rt_vblank's time: the queue's bytes at 8 master cycles each
; (170 a line: bytes >> 7 less bytes >> 9, bytes / 170.7), about
; 600 master cycles an entry (counted as half a line), and 3 lines for the
; rest (the HDMA channels, the registers), plus a line of margin
.proc late_flush
    .a8
    .i16
    lda STAT78
    lda SLHV
    lda OPVCT
    xba
    lda OPVCT
    and #$01
    xba
    rep #$20
    .a16
    cmp #225
    bcc @out
    sta vb_tmp
    lda #BUDGET
    sec
    sbc budget
    bcc @out                ; (forced blank: no budget, no late flush)
    lsr
    lsr
    lsr
    lsr
    lsr
    lsr
    lsr
    pha
    lsr
    lsr
    eor #$FFFF
    sec
    adc 1,s                 ; bytes >> 7 - bytes >> 9
    sta 1,s
    lda q_end               ; entries / 2: q_end / Q_SIZE / 2
    lsr
    lsr
    lsr
    lsr
    clc
    adc 1,s
    plx
    adc #4
    adc vb_tmp
    cmp #261
    bcs @out
    sep #$20
    .a8
    jsl rt_vblank
@out:
    sep #$20
    .a8
    rts
.endproc

.proc defer
    php
    rep #$20
    .a16
    inc rt_vblank_deferred
    plp
    rts
.endproc

; palette RAM byte Y -> its CGRAM word in cg_stage (BG: 2y; OBJ y >= 16:
; 32 + 2 (16p + k) for palette p = (y - 16) >> 2, colour k = y & 3)
.proc colour
    .a8
    .i16
    lda rt_pal,y
    rep #$20
    .a16
    and #$003F
    asl
    tax
    lda f:rt_nes_palette,x
    pha
    tya
    cmp #16
    bcc :+
    sec
    sbc #16                 ; 4p + k -> 16p + k, + 16 words (BG part)
    pha
    and #$000C
    asl
    asl
    sta vb_tmp
    pla
    and #$0003
    ora vb_tmp
    clc
    adc #16
:   asl
    tax
    pla
    sta cg_stage,x
    sep #$20
    .a8
    rts
.endproc

; the palette RAM bytes that changed (rt_pal_chg) into cg_stage, as colour
; does one (unrolled, by pairs: a frame that changes one colour, the
; backdrop's flash, converts two)
.proc colours
    .a8
    .i16
    rep #$20
    .a16
.repeat 16, p
  .scope
    lda rt_pal_chg + 2 * p
    beq skip
    stz rt_pal_chg + 2 * p
  .repeat 2, k
    n .set 2 * p + k
    lda rt_pal + n
    and #$003F
    asl
    tax
    lda f:rt_nes_palette,x
    .if n < 16
    sta cg_stage + 2 * n
    .else
    sta cg_stage + 2 * (16 + 16 * ((n - 16) >> 2) + ((n - 16) & 3))
    .endif
  .endrepeat
skip:
  .endscope
.endrepeat
    sep #$20
    .a8
    rts
.endproc

; queues CHR register X (0-5) into its block
.proc chr_bank
    .a8
    .i16
    lda rt_chr,x
    cpx #2
    bcs @obj
    and #$FE
    rep #$20
    .a16
    and #$00FF
    sta vb_tmp
    asl
    adc vb_tmp
    tay                     ; 3 * bank
    txa
    xba
    asl
    asl                     ; R0: 0, R1: $400 words
    clc
    adc #VRAM_BG >> 1
    sta vb_tmp
    tyx
    lda f:rt_chr_bg,x
    sta q_src
    sep #$20
    .a8
    lda f:rt_chr_bg + 2,x
    bra @add
@obj:
    rep #$20
    .a16
    and #$00FF
    sta vb_tmp
    asl
    adc vb_tmp
    tay
    txa
    sec
    sbc #2
    xba
    asl
    asl                     ; (r - 2) * $400 words
    clc
    adc #VRAM_OBJ >> 1
    sta vb_tmp
    tyx
    lda f:rt_chr_obj,x
    sta q_src
    sep #$20
    .a8
    lda f:rt_chr_obj + 2,x
@add:
    sta q_src + 2
    ldx #2048
    lda #Q_VRAM
    jmp q_add
.endproc


;  rows_keep: per row count n, the bits of rt_rows to keep (rows n and up)
.segment "CODE2"
rows_keep:
.repeat 31, n
    .dword ($FFFFFFFF << n) & $FFFFFFFF
.endrepeat
.segment "CODE"

; A16 = a row of nametable vb_nt: its palettes, unless rt_pal_ok has them
; (ppu.asm: cleared by attribute writes and screen loads)
.proc pal_need
    .a16
    .i16
    phx
    phy
    pha
    and #$0007
    tax
    lda 1,s
    lsr
    lsr
    lsr
    ldy vb_nt
    beq :+
    ora #4
:   tay
    sep #$20
    .a8
    lda f:bits,x
    and rt_pal_ok,y
    bne @kept
    php                     ; (the window: an attribute write may come in)
    sei
    lda f:bits,x
    ora rt_pal_ok,y
    sta rt_pal_ok,y
    rep #$20
    .a16
    lda 2,s                 ; (the row)
    jsr take_cols
    plp
    rep #$20
    .a16
    pla
    jsr row_palettes_cols
    ply
    plx
    rts
@kept:
    rep #$20
    .a16
    pla
    ply
    plx
    rts
.endproc

; after the NES NMI handler, when the frame's IRQs are still to come (its
; frame end waits for the last one): the palettes of the dirty rows now,
; one row at a time while the next IRQ is at least ROOM lines away, so
; that the frame end has them (the rows the NES draws, a vertical scroll's
; new rows: about 2 lines each). Not in rt_frame_end's window (it may be
; computing one), nor in a nested NMI
.ifndef RT_TEST             ; (nmi.asm's: not in the tests)
PAL_ROOM = 5
.proc rt_pal_idle
    php
    sep #$20
    .a8
    .i16
    lda fe_win
    bne @out
@row:
    sei
    lda STAT78
    lda SLHV
    lda OPVCT
    xba
    lda OPVCT
    and #$01
    xba
    rep #$20
    .a16
    clc
    adc #PAL_ROOM + 6       ; (the NES line the beam shows, ROOM lines later)
    cmp f:rt_irq_line       ; (NONE: $7FFF)
    bcs @out
    jsr pal_ahead
    bcc @out
    sep #$20
    .a8
    cli
    bra @row
@out:
    plp
    rtl
.endproc
.endif

; from rt_vram_screen's wait for a vblank: the palettes of one dirty row that
; rt_pal_ok does not have, if any (C set: one done). Keeps every register
.proc pal_ahead
    php
    rep #$30
    .a16
    .i16
    pha
    phx
    phy
    lda vb_nt
    pha
    lda vb_cols             ; (a row_palettes_cols it came in is using it)
    pha
    sep #$20
    .a8
    ldy #0
@scan:
    lda rt_pal_ok,y
    eor #$FF
    and rt_rows,y
    cpy #3
    beq @top
    cpy #7
    bne :+
@top:
    and #$3F                ; (rows 30, 31 do not exist)
:   cmp #0
    bne @found
    iny
    cpy #8
    bne @scan
    rep #$20
    .a16
    pla
    sta vb_cols
    pla
    sta vb_nt
    ply
    plx
    pla
    plp
    clc
    rts
@found:
    .a8
    ldx #0
:   lsr
    bcs :+
    inx
    bra :-
:   lda f:bits,x
    ora rt_pal_ok,y
    sta rt_pal_ok,y
    rep #$20
    .a16
    tya
    and #$0004
    lsr
    lsr
    sta vb_nt
    phx
    tya
    and #$0003
    asl
    asl
    asl
    ora 1,s
    plx
    jsr take_cols
    jsr row_palettes_cols
    pla
    sta vb_cols
    pla
    sta vb_nt
    ply
    plx
    pla
    plp
    sec
    rts
.endproc

; A16 = a row of nametable vb_nt (kept): its columns to compute
; (rt_pal_col) into vb_cols, rt_pal_col's cleared (with rt_pal_ok's bit set:
; under SEI, or in the NES's own code)
.proc take_cols
    .a16
    .i16
    pha
    ldx vb_nt
    beq :+
    ora #32
:   tax
    lda rt_pal_col,x
    and #$00FF
    sta vb_cols
    sep #$20
    .a8
    stz rt_pal_col,x
    rep #$20
    .a16
    pla
    rts
.endproc

; A16 = a row of nametable vb_nt: its palettes, the columns in vb_cols
; (0: all of them, row_palettes)
.proc row_palettes_cols
    .a16
    .i16
    ldx vb_cols
    bne :+
    jmp row_palettes
:   phx
    phy
    phb
    pha
    and #$001C
    asl                     ; (row >> 2) * 8: the attribute row
    ldx vb_nt
    beq :+
    ora #$0040
:   clc
    adc #.loword(RT_ATTR)
    tay                     ; Y = the first attribute byte (bank $7E)
    lda 1,s
    xba
    lsr
    lsr                     ; row * 64: bytes in a nametable
    ldx vb_nt
    beq :+
    ora #$0800
:   tax                     ; X = the row's first word in RT_TILEMAP
    lda 1,s
    sep #$20
    .a8
    pha
    lda #^RT_TILEMAP
    pha
    plb
    pla
    and #$02                ; quadrant: rows 2, 3 of a block take bits 4-7
    beq :+
    jmp @high
:
.repeat 8, k
    lsr a:vb_cols
    bcc :+
    lda a:k,y               ; the palette of the left pair: bits 0-1
    asl
    asl
    and #$0C
    sta a:.loword(RT_TILEMAP) + 8 * k + 1,x
    sta a:.loword(RT_TILEMAP) + 8 * k + 3,x
    lda a:k,y               ; the right pair: bits 2-3
    and #$0C
    sta a:.loword(RT_TILEMAP) + 8 * k + 5,x
    sta a:.loword(RT_TILEMAP) + 8 * k + 7,x
:
.endrepeat
    jmp @done
@high:
.repeat 8, k
    lsr a:vb_cols
    bcc :+
    lda a:k,y               ; bits 4-5
    lsr
    lsr
    and #$0C
    sta a:.loword(RT_TILEMAP) + 8 * k + 1,x
    sta a:.loword(RT_TILEMAP) + 8 * k + 3,x
    lda a:k,y               ; bits 6-7
    lsr
    lsr
    lsr
    lsr
    and #$0C
    sta a:.loword(RT_TILEMAP) + 8 * k + 5,x
    sta a:.loword(RT_TILEMAP) + 8 * k + 7,x
:
.endrepeat
@done:
    rep #$20
    .a16
    pla
    plb
    ply
    plx
    rts
.endproc

; queues rows vb_run .. vb_row - 1 of nametable vb_nt
; A16 = a row (0-29) of nametable vb_nt: its tilemap words' high bytes, the
; palettes, from the attribute bytes (the NES writes only keep the tile
; numbers and mark the row, ppu.asm nt_write). Unrolled, data bank $7E
.proc row_palettes
    .a16
    .i16
    phx
    phy
    phb
    pha
    and #$001C
    asl                     ; (row >> 2) * 8: the attribute row
    ldx vb_nt
    beq :+
    ora #$0040
:   clc
    adc #.loword(RT_ATTR)
    tay                     ; Y = the first attribute byte (bank $7E)
    lda 1,s
    xba
    lsr
    lsr                     ; row * 64: bytes in a nametable
    ldx vb_nt
    beq :+
    ora #$0800
:   tax                     ; X = the row's first word in RT_TILEMAP
    lda 1,s
    sep #$20
    .a8
    pha
    lda #^RT_TILEMAP
    pha
    plb
    pla
    and #$02                ; quadrant: rows 2, 3 of a block take bits 4-7
    beq :+
    jmp @high
:
.repeat 8, k
    lda a:k,y               ; the palette of the left pair: bits 0-1
    asl
    asl
    and #$0C
    sta a:.loword(RT_TILEMAP) + 8 * k + 1,x
    sta a:.loword(RT_TILEMAP) + 8 * k + 3,x
    lda a:k,y               ; the right pair: bits 2-3
    and #$0C
    sta a:.loword(RT_TILEMAP) + 8 * k + 5,x
    sta a:.loword(RT_TILEMAP) + 8 * k + 7,x
.endrepeat
    jmp @done
@high:
.repeat 8, k
    lda a:k,y               ; bits 4-5
    lsr
    lsr
    and #$0C
    sta a:.loword(RT_TILEMAP) + 8 * k + 1,x
    sta a:.loword(RT_TILEMAP) + 8 * k + 3,x
    lda a:k,y               ; bits 6-7
    lsr
    lsr
    lsr
    lsr
    and #$0C
    sta a:.loword(RT_TILEMAP) + 8 * k + 5,x
    sta a:.loword(RT_TILEMAP) + 8 * k + 7,x
.endrepeat
@done:
    rep #$20
    .a16
    pla
    plb
    ply
    plx
    rts
.endproc

.proc rows_queue
    .a16
    lda vb_run              ; the rows' palettes from the attributes first
:   cmp vb_row
    bcs :+
    pha
    jsr pal_need
    pla
    inc a
    bra :-
:   lda vb_row
    sec
    sbc vb_run
    beq @none
    xba
    lsr
    lsr                     ; rows * 64
    pha
    lda vb_run
    xba
    lsr
    lsr
    lsr                     ; row * 32 words
    ldx vb_nt
    beq :+
    ora #$0400
:   pha
    clc
    adc #VRAM_MAP >> 1
    sta vb_tmp
    pla
    asl                     ; bytes in RT_TILEMAP
    clc
    adc #.loword(RT_TILEMAP)
    sta q_src
    plx                     ; size
    sep #$20
    .a8
    lda #^RT_TILEMAP
    sta q_src + 2
    lda budget + 1          ; (q_add takes the size off the budget: the row
    pha                     ; loop has done it already)
    lda budget
    pha
    lda #Q_VRAM
    jsr q_add
    pla
    sta budget
    pla
    sta budget + 1
    rep #$20
    .a16
@none:
    rts
.endproc

; --- the vblank ------------------------------------------------------------------------
.proc rt_vblank
    php
    rep #$30
    pha
    phx
    phy
    phb
    phd
    sep #$20
    .a8
    .i16
    lda #$80
    pha
    plb
    lda #$80
    sta rt_vbl              ; (PPUSTATUS bit 7 for the game's vblank waits)
    lda frame_ready
    bne :+
    jmp @not_ready          ; no frame prepared (start-up, or still preparing)
:   stz frame_ready
    TLOG 10
    lda reg_inidisp
    bpl :+
    sta INIDISP             ; forced blank before the transfers
:   lda #$80
    sta VMAIN
    lda #1
    sta DMAP0 + $10         ; channel 1: VRAM, two registers
    lda #<VMDATAL
    sta BBAD0 + $10
    stz DMAP0 + $20         ; channel 2: OAM / CGRAM, one register
    ldx #0
@next:
    lda queue,x
    beq @done
    cmp #Q_VRAM
    bne @not_vram
@vram:
    ldy queue + 1,x
    sty VMADDL
    ldy queue + 3,x
    sty A1T0L + $10
    lda queue + 5,x
    sta A1B0 + $10
    ldy queue + 6,x
    sty DAS0L + $10
    lda #$02
    sta MDMAEN
    bra @advance
@not_vram:
    cmp #Q_COL              ; (down a column: + 32 words; the queue's last)
    bne @not_col
    lda #$81
    sta VMAIN
    bra @vram
@not_col:
    cmp #Q_OAM
    bne @cgram
    stz OAMADDL
    stz OAMADDH
    lda #<OAMDATA
    bra @chan2
@cgram:
    lda queue + 1,x
    sta CGADD
    lda #<CGDATA
@chan2:
    sta BBAD0 + $20
    ldy queue + 3,x
    sty A1T0L + $20
    lda queue + 5,x
    sta A1B0 + $20
    ldy queue + 6,x
    sty DAS0L + $20
    lda #$04
    sta MDMAEN
@advance:
    rep #$20
    .a16
    txa
    clc
    adc #Q_SIZE
    tax
    sep #$20
    .a8
    bra @next
@done:
    stz queue
    stz rt_oam_queued
    stz rt_oam_queued + 1
    ; the frame's HDMA tables (split.inc): channels 3-7
    ldx b_buf
    stx hdma_front
    lda #$03                ; BG1HOFS, BG1VOFS: 2 x 2 bytes
    sta DMAP0 + $30
    lda #<BG1HOFS
    sta BBAD0 + $30
    stz DMAP0 + $40
    lda #<BG1SC
    sta BBAD0 + $40
    stz DMAP0 + $50
    lda #<BG12NBA
    sta BBAD0 + $50
    stz DMAP0 + $60
    lda #<OBSEL
    sta BBAD0 + $60
    stz DMAP0 + $70
    lda #<TM
    sta BBAD0 + $70
    ldy #0
:   tyx
    rep #$20
    .a16
    lda f:ch_base,x
    clc
    adc b_buf
    pha
    tya
    asl
    asl
    asl                     ; channel (3 + y/2) * $10
    clc
    adc #$30
    tax
    pla
    sta A1T0L,x
    sep #$20
    .a8
    lda #$7E
    sta A1B0,x
    iny
    iny
    cpy #10
    bne :-
    lda #$F8
    sta HDMAEN
    lda reg_tmw
    sta TMW
    lda reg_bg2v
    sta BG2VOFS
    lda reg_bg2v + 1
    sta BG2VOFS
    lda reg_inidisp
    sta INIDISP
    lda #$80
    sta rt_vbl
    ; where the beam is now: past line 224 is still in the vblank; an
    ; earlier line means the flush overran into the picture (tests count it)
    lda STAT78
    lda SLHV
    lda OPVCT
    xba
    lda OPVCT
    and #$01
    xba
    rep #$20
    .a16
    cmp #225
    bcs :+
    bit reg_inidisp - 1     ; (bit 15: forced blank, where it does not matter)
    bmi :++
    inc rt_vblank_overruns
    bra :++
:   cmp rt_vblank_maxline
    bcc :+
    sta rt_vblank_maxline
:
@not_ready:
    rep #$30
    pld
    plb
    ply
    plx
    pla
    plp
    rtl
.endproc

bits: .byte $01, $02, $04, $08, $10, $20, $40, $80

.include "split.inc"
