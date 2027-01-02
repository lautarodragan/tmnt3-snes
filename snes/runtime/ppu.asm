; ppu.asm -- the NES PPU as the game writes it, translated to the SNES PPU
; (docs/snes-port.md 3.3-3.5). The src/hw.inc macros call these entry points
; in place of the PPU register accesses; they only update the shadows in
; RAM; rt_vblank (vblank.asm) moves what changed into VRAM, CGRAM and OAM.
;
;   rt_ppu_write_2000 .. rt_ppu_write_2007   PPUCTRL ... PPUDATA writes (A)
;   rt_ppu_read_2002, rt_ppu_read_2002_y     PPUSTATUS (into A, or Y)
;   rt_ppu_read_2007                         PPUDATA (buffered, as the NES)
;   rt_mmc3_select, rt_mmc3_data             MMC3 $8000/$8001: CHR R0-R5 here
;   rt_mmc3_mirror                           MMC3 $A000
;
; State: the loopy registers of the 2C02 (v, t, fine x, w) as the NES PPU
; keeps them; the two nametables as SNES tilemap words (RT_TILEMAP: tile
; number, palette bits from the attribute byte) plus the attribute bytes
; (RT_ATTR); dirty rows; the 32 bytes of palette RAM; the six CHR registers.
; NES behaviour (address increments, $3F10 mirrors, the read buffer, scroll
; registers) as Mesen emulates it.

.p816
.smart

.include "rt.inc"

.export rt_ppu_write_2000, rt_ppu_write_2001, rt_ppu_write_2003, rt_ppu_write_2004
.export rt_ppu_write_2005, rt_ppu_write_2006, rt_ppu_write_2005_x, rt_ppu_write_2006_x, rt_ppu_write_2006_y, rt_ppu_write_2007, rt_flush_queue
.export rt_ppu_read_2002, rt_ppu_read_2002_y, rt_ppu_read_2007
.ifndef RT_TEST
.export rt_ppu_write_2005_irq, rt_ppu_write_2005_x_irq, rt_ppu_write_2006_irq, rt_ppu_write_2006_x_irq, rt_ppu_write_2006_y_irq
.export rt_parallax, rt_px_then
.endif
.export rt_mmc3_select, rt_mmc3_data, rt_mmc3_data_x, rt_mmc3_data_y, rt_mmc3_mirror
.ifndef RT_TEST
.export rt_mmc3_data_irq, rt_mmc3_data_x_irq, rt_mmc3_data_y_irq, rt_story_chr
.endif
.export rt_hud, rt_hud2, rt_hud3, rt_hud_vofs
.export rt_views_on, rt_view_bank, rt_vlog, rt_nmitimen, rt_bank_select
.import rt_view_table, rt_pair_view
.ifndef RT_TEST
.import rt_nmi_lost, rt_nmi_depth, rt_sound_owe, pal_ahead, rt_nes_nmi
.endif
.export rt_ppu_init, rt_split_line, rt_split_line_late, rt_split_cur, rt_split_late, rt_split_on, rt_split_count, rt_split_start, rt_split_hash
.export rt_split_masks
.export rt_ctrl, rt_mask, rt_vbl, rt_t, rt_fine_x, rt_mirror, rt_chr, rt_chr_dirty
.export rt_pal_ok, rt_pal_col, rt_pal, rt_pal_dirty, rt_pal_chg, rt_rows, rt_prg, rt_val, rt_w, rt_v, hud_frame, rt_pair_bank, rt_spr_pair
.import rt_chr_bg
.export rt_nmi_prologue

.segment "BSS"
rt_ctrl:        .res 1
rt_nmi_prologue: .res 1     ; in the NES NMI handler before it turns its NMIs back on (nmi.asm)
rt_mask:        .res 1
rt_vbl:         .res 1      ; bit 7: the vblank flag PPUSTATUS returns (set by rt_vblank)
rt_w:           .res 1      ; the write toggle
rt_fine_x:      .res 1
rt_readbuf:     .res 1
rt_mirror:      .res 1      ; MMC3 $A000 bit 0: 0 vertical, 1 horizontal
rt_bank_select: .res 1
rt_chr:         .res 6      ; R0-R5
rt_chr_dirty:   .res 1      ; bit n: Rn changed since the last vblank
rt_prg:         .res 2      ; R6, R7
rt_views_on:    .res 1      ; set by the port's start-up: R6/R7 switch views (not in tests)
rt_view_bank:   .res 1      ; $80 + the view the game runs in
rt_spr_pair:    .res 1      ; the pair draw_objects' sprites are drawn from, its map left
                            ; for the end (src/bank_1E.asm, spr_pair_flush; 0: none)
rt_vlog:        .res 1
rt_nmitimen:    .res 1      ; NMITIMEN's value (the NMI held off around a view switch; irq.asm's timer)
rt_pal:         .res 32     ; palette RAM
rt_pal_dirty:   .res 1
rt_pal_chg:     .res 32     ; per palette RAM byte: nonzero when it changed (vblank.asm, colours)
rt_rows:        .res 8      ; dirty tilemap rows: bytes 0-3 nametable 0, 4-7 nametable 1
rt_pal_ok:      .res 8      ; rows whose tilemap high bytes (palettes) match RT_ATTR (as rt_rows)
rt_pal_col:     .res 64     ; per row (nametable * 32 + row) not in rt_pal_ok: its attribute
                            ; columns (bit k: tiles 4k..4k+3) to compute again, 0: all of them
rt_col_bit:     .res 1      ; mark_row_col: the column's bit
rt_val:         .res 1
rt_ret:         .res 1
rt_t:           .res 2
rt_v:           .res 2
rt_inc:         .res 2      ; 1 or 32 (PPUCTRL bit 2)
rt_ntmask:      .res 2      ; the address bit that selects the physical nametable:
                            ; $0400 vertical mirroring, $0800 horizontal
rt_phys:        .res 2      ; 0 or $0400: the physical nametable, in tilemap words
rt_off:         .res 2
rt_tmp:         .res 2
rec_key:        .res 2      ; (rec_k, rec_2)
rt_tmp2:        .res 2
rt_cnt:         .res 2
; mid-frame writes (IRQ replay; docs/snes-port.md 3.6): split.asm builds the
; HDMA tables from the frame-start state and the records
rt_split_on:    .res 1      ; set by rt_split_line: the writes now come from the splits
band_rp:        .res 2
rt_pair_bank:   .res 256    ; the view of each pair as its bank, by R7 (hw_map_pair, bank 31; R7 & $1F)      ; rt_bands: the next record's offset
hud_frame:      .res 1      ; the status bar is the runtime's (rt_hud): its own writes
                            ; keep no records
rt_hud_vofs:    .res 2      ; BG2's vertical scroll: the status bar (rt_hud)
hud_line:       .res 1      ; rt_hud: the last good line of split 1 (0: none yet)
hud_shift:      .res 1      ; rt_hud: the lines the splits moved by
rt_split_cur:   .res 1      ; the NES line they take effect at
chr_site:       .res 2      ; (rt_mmc3_data_irq: the site's address, its delta and flag)
rt_split_late:  .res 1      ; set by rt_split_line_late: the writes come after cycle 257
rt_split_count: .res 2      ; records in RT_SPLITS
rt_split_hash:  .res 2      ; their shape (hash_word; split.inc, tpl_check)
band_first:     .res 2      ; rt_bands, rt_wave: the first record's line (high byte 0)
rt_split_kind:  .res 1
rt_split_val:   .res 2
rt_split_start: .res 12     ; the frame-start state: t (2), fine x, mask, mirror, R0-R5, spare
rt_split_masks: .res 1      ; the frame-start mask ORed with the splits' PPUMASK writes

.segment "CODE"

; Saves A, X, Y (16 bits) and P; A 8 bits, X and Y 16 bits after.
.macro ENTER
    php
    rep #$30
    pha
    phx
    phy
    sep #$20
    .a8
    .i16
.endmacro

.macro LEAVE
    rep #$30
    ply
    plx
    pla
    plp
    rtl
.endmacro

; --- initial state ------------------------------------------------------------
.proc rt_ppu_init
    php
    rep #$30
    .a16
    .i16
    ldx #0
:   stz rt_ctrl,x
    inx
    inx
    cpx #(rt_cnt + 2 - rt_ctrl)
    bcc :-
    lda #1
    sta rt_inc
    lda #$0400
    sta rt_ntmask
    sep #$20
    .a8
    ldx #31
:   lda f:rt_pair_view,x
    and #$7F
    ora #$80
    sta rt_pair_bank,x
    dex
    bpl :-
    ldx #32                 ; (the same for every R7 with those low 5 bits)
:   lda rt_pair_bank - 32,x
    sta rt_pair_bank,x
    inx
    cpx #256
    bne :-
    rep #$20
    .a16
    ldx #0
    lda #0
:   sta f:RT_TILEMAP,x      ; tilemap and attributes
    inx
    inx
    cpx #$1080
    bne :-
    sep #$20
    .a8
    lda #$3F
    sta rt_chr_dirty        ; load whatever R0-R5 hold at the first vblank
    lda #$FF
    ldx #7
:   sta rt_rows,x
    stz rt_pal_ok,x
    dex
    bpl :-
    sta rt_pal_dirty
    ldx #31
:   sta rt_pal_chg,x
    dex
    bpl :-
    ldx #63
:   stz rt_pal_col,x
    dex
    bpl :-
    plp
    rtl
.endproc

; --- register writes ------------------------------------------------------------
.ifndef RT_TEST
; irq_scroll_bands' bands (stage 2's water; bank_1F.asm's SNES batch), in
; its IRQ handler: bands Y (1-13) to 13 at once. Each band k writes PPUCTRL
; ($03AC + k), reads PPUSTATUS, writes PPUSCROLL twice ($039E + k) and the
; latch for the next IRQ (the table rt_band_lines points to, + k); the
; records are written here directly: at the band's line + 2 (the deltas of
; snes/irq_sites.inc) kind 1 with the old coarse X and the new nametable
; and fine X, at the next line kind 1 all new; the IRQ's line moves on to
; the next band's (the latch + 1 lines on). The PPU state and the counter
; are set once, as the last band leaves them. Returns Y = the last band
; done, C set if the next was past the picture.
.import irq_cur, irq_clk, irq_cnt, rt_irq_latch, rt_irq_reload, rt_nmi_writes, rt_irq_vblank_done

JOYSER0 = $4016
JOYSER1 = $4017
.export rt_bands, rt_band_lines, rt_set_chr, rt_read_pads, rt_read_pads_verify
.export split_epoch, bc_x, bc_xend, bc_y0, bc_epoch, bk_n, bk_x0, bd_pend
.segment "BSS"
rt_band_lines:  .res 2      ; (set by the caller: scroll_band_lines)
band_x:         .res 2      ; the band's X scroll
band_nt:        .res 2      ; its nametable: 0 or 256
band_coarse:    .res 2      ; the coarse X (* 8) the PPU has before it
band_line:      .res 2
band_last:      .res 1      ; C at the end
band_lat_src:   .res 2      ; the table band_lat is a copy of
band_lat:       .res 14     ; the latches (rt_band_lines)
; rt_bands' last records, kept for the next frame's: their headers (line,
; kind) are left in RT_SPLITS and only the values written again, when the
; frame before wrote them at the same place from the same start
split_epoch:    .res 2      ; + 1 each time the records start from 0 (split_line_common)
bc_ok:          .res 1      ; the rest valid
bc_epoch:       .res 2      ; split_epoch of their frame
bc_x:           .res 2      ; the first record's offset
bc_irq0:        .res 2      ; irq_cur, Y and rt_band_lines at the start
bc_y0:          .res 2
bc_src:         .res 2
bc_xend:        .res 2      ; at the end: the next record's offset, Y, irq_cur, band_last
bc_yend:        .res 2
bc_irq:         .res 2
bc_last:        .res 1
; the bands' values deferred (rt_bands' fast path): the band state as the
; bands' writes read it, for the template's band entries (rt_tpl_bands,
; split.inc's tpl_apply) or, when something reads the records, their values
; (rt_bands_flush)
bd_pend:        .res 2      ; nonzero: the records bc_x to bc_xend have no values yet
bd_epoch:       .res 2      ; split_epoch of their frame
bc_key:         .res 2      ; bc_x | bc_y0 << 12, and the records (rt_tpl_bands)
bc_n:           .res 2
bk_n:           .res 2      ; rt_bands_keep: the frame's band records (0: none), bc_x,
bk_x0:          .res 2      ;   bc_key, bc_y0 (a full build's, before the next frame's
bk_key:         .res 2      ;   IRQs can come in)
bk_y0:          .res 2
bd_snap:        .res 29     ; the first band's coarse X before it (at bd_snap + bc_y0), then
                            ; $039E-$03B9: the bands' X (BD_X + k), PPUCTRL (BD_NT + k)
BD_X  = bd_snap + 1
BD_NT = bd_snap + 15
; rt_wave's records made in the NES NMI handler (its IRQ before the logic
; is done: the lag-free NES runs the logic before its first line): their
; values again from the table when the handler is done (rt_wave_fix)
wave_pend:      .res 1
wave_epoch:     .res 2      ; split_epoch of their frame
wave_r0:        .res 2      ; the first record and the one after the last
wave_r1:        .res 2
wave_k0:        .res 2      ; the first one's table entry
wave_line0:     .res 2      ; its line
wave_n:         .res 2      ; the lines (records with room or not)
wave_nt:        .res 2      ; the records' high byte (the nametable bit, kind 1)
wave_last:      .res 2      ; the last line's value
.segment "CODE"
; set_chr_banks / set_chr_banks_lag (bank 31) in one call: R0 = $30, R1 =
; $32, R2-R5 = the 4 bytes at $34 (A = 0) or $38 (A = 1, the lagged NMI's),
; as six MMC3 data writes would leave the CHR registers (a change kept,
; recorded in a split, marked dirty); the bank select ends at $45
.proc rt_set_chr
    php
    rep #$30
    .a16
    .i16
    pha
    phx
    phy
    phb
    sep #$20
    .a8
    pea $8080
    plb
    plb
    rep #$20
    .a16
    and #$0001
    asl
    asl
    tay                     ; 0 or 4: where R2-R5 are
    sep #$20
    .a8
    lda $30
    ldx #0
    jsr @reg
    lda $32
    inx
    jsr @reg
:   inx
    lda $0034,y
    jsr @reg
    iny
    cpx #5
    bne :-
    lda #$45
    sta rt_bank_select
    rep #$30
    plb
    ply
    plx
    pla
    plp
    rtl
@reg:                       ; register X = A
    .a8
    cmp rt_chr,x
    beq @same
    sta rt_chr,x
    xba
    lda rt_split_on         ; (no split: no record)
    beq :+
    xba
    stx rt_split_val
    sta rt_split_val + 1
    lda #4
    jsr split_rec
:   lda f:bits,x
    ora rt_chr_dirty
    sta rt_chr_dirty
@same:
    rts
.endproc

; read_joypad_bits (bank 31) for X = 0 or 2: the pads from the SNES's
; auto-joypad read of this vblank (nmi.asm turns it on; JOY1H, JOY2H hold
; the first 8 bits the serial port gives: B, Y, Select, Start, Up, Down,
; Left, Right, the NES's A = B and B = Y, in the NES loop's bit order);
; zp_08,x pad 1, zp_09,x pad 2, zp_0C and zp_0D the last reads as the
; joypad stubs return them (bit 0, $40). The first read of the NMI handler
; ends its vblank part (hw_joy1_read)
.proc rt_read_pads
    php
    sep #$30                ; (8-bit index: X is the game's)
    .a8
    .i8
    lda f:rt_nmi_writes
    bpl :+
    sei
    jsl rt_irq_vblank_done
:   lda f:HVBJOY            ; (the read takes the vblank's first 3 lines)
    lsr
    bcs :-
    lda f:JOY1L + 1
    sta $08,x
    and #$01
    ora #$40
    sta $0C
    lda f:JOY2L + 1
    sta $09,x
    and #$01
    ora #$40
    sta $0D
    plp
    rtl
.endproc

.import rt_verify_pads, rt_verify_base
.segment "CODE2"
; read_joypad_bits in VERIFY builds: the pads from the harness's mailbox
; (rt_verify_pads, verify.asm: pad 1, pad 2 in the NES bit order), zp_0C and
; zp_0D as the serial loop leaves them ($40 | the last bit); the vblank part
; ends here as in rt_read_pads
.proc rt_read_pads_verify
    php
    sep #$30
    .a8
    .i8
    lda f:rt_nmi_writes
    bpl :+
    sei
    jsl rt_irq_vblank_done
:   phy
    txy                     ; (X: the mailbox's entry, verify.asm)
    ldx #0
    lda $23                 ; (the game's frame counter)
    cmp f:rt_verify_base
    beq :+
    ldx #2
:   lda f:rt_verify_pads + 1,x
    pha
    lda f:rt_verify_pads,x
    tyx
    ply                     ; (pad 2)
    sta $08,x
    and #$01
    ora #$40
    sta $0C
    tya
    ply
    sta $09,x
    and #$01
    ora #$40
    sta $0D
    plp
    rtl
.endproc
.segment "CODE"

BD_MAX = 14                     ; (the bands at most: 0-13)
; band Y - (j + 1)'s two values from the kept state (A8, data bank $7E;
; Y the band after the last, X the place after the last): the nametable bit
; at X + nt1 - st * (j + 1) and X + nt2 - st * (j + 1), its X at
; X + lo2 - ..., its fine X over the coarse X before it at X + lo1 - ...
.macro BD_BAND j, nt1, nt2, lo2, lo1, st
    lda a:BD_NT - (j + 1),y
    and #$01
    sta a:nt1 - st * (j + 1),x
    sta a:nt2 - st * (j + 1),x
    lda a:BD_X - (j + 1),y
    sta a:lo2 - st * (j + 1),x
    eor a:BD_X - (j + 2),y
    and #$07
    eor a:BD_X - (j + 2),y
    sta a:lo1 - st * (j + 1),x
.endmacro
.proc rt_bands
    php
    rep #$30
    .a16
    .i16
    pha
    phx
    sep #$20
    .a8
    stz band_last
    lda f:irq_cur
    clc
    adc #2
    sta band_first
    ldx rt_split_on - 1     ; (high byte)
    cpx #$0100
    bcs :+
    jsl rt_split_line       ; the frame's first record: keeps the frame-start state
:   rep #$20
    .a16
    lda bd_pend             ; (an earlier call's values still deferred: theirs first)
    beq :+
    lda split_epoch
    cmp bd_epoch
    bne :+
    jsl rt_bands_flush
:
    lda rt_t
    and #$001F
    asl
    asl
    asl
    sta band_coarse
    tya
    and #$00FF
    tay
    lda rt_band_lines       ; the latches (the table is in bank 31: every view)
    cmp band_lat_src
    beq :++
    sta band_lat_src
    phx
    tax
    phy
    ldy #0
    sep #$20
    .a8
:   lda a:$0000,x
    sta band_lat,y
    inx
    iny
    cpy #14
    bne :-
    rep #$20
    .a16
    ply
    plx
:   lda rt_split_count      ; X: the next record's offset (rt_split_count at the end)
    asl
    asl
    tax
    ; the same headers as the last frame's at the same place: only the values
    lda split_epoch
    dec a
    cmp bc_epoch
    bne @headers
    lda bc_ok - 1
    bpl @headers
    cpx bc_x
    bne @headers
    cpy bc_y0
    bne @headers
    lda a:irq_cur
    cmp bc_irq0
    bne @headers
    lda rt_band_lines
    cmp bc_src
    bne @headers
    jmp bands_defer
@headers:
    stz bd_pend             ; (the values are written here)
    stx bc_x                ; (kept at the end)
    sty bc_y0
    lda a:irq_cur
    sta bc_irq0
    lda rt_band_lines
    sta bc_src
@band:                      ; Y: the band
    lda a:irq_cur
    clc
    adc #2
    cmp #230                ; (below the SNES picture: no records)
    bcs @recs_full
    cpx #(512 - 2) * 4
    bcs @recs_full
    ora #$0100              ; kind 1
    sta f:RT_SPLITS,x
    inc a
    sta f:RT_SPLITS + 4,x
    lda $03AC,y             ; (C: the nametable)
    lsr
    lda $039E,y
    and #$00FF
    bcc :+
    ora #$0100
:   sta f:RT_SPLITS + 6,x   ; all new
    and #$0107
    ora band_coarse
    sta f:RT_SPLITS + 2,x   ; the old coarse X
    txa
    clc
    adc #8
    tax
@recs_full:
    lda $039E,y
    and #$00F8
    sta band_coarse
    cpy #$000D
    bcs @done               ; the last band: the next IRQ is the handler's own
    lda band_lat,y          ; the latch: the next band's line
    and #$00FF
    sec
    adc a:irq_cur
    cmp #240
    bcs @past
    sta a:irq_cur
    iny
    bra @band
@past:
    lda #1
    sta band_last
@done:
    stx bc_xend             ; (for the next frame's)
    sty bc_yend
    txa                     ; (rt_tpl_bands' keys)
    sec
    sbc bc_x
    lsr a
    lsr a
    sta bc_n
    lda bc_y0
    xba
    asl a
    asl a
    asl a
    asl a
    ora bc_x
    sta bc_key
    lda a:irq_cur
    sta bc_irq
    lda split_epoch
    sta bc_epoch
    sep #$20
    .a8
    lda band_last
    sta bc_last
    lda #$80
    sta bc_ok
    rep #$20
    .a16
bands_done:
    txa                     ; (the records kept)
    lsr
    lsr
    sta rt_split_count
    jsr hash_count          ; (their shape: their number and the first line,
                            ; the lines from the table)
    lda $039E,y             ; the last band's X, line
    and #$00FF
    sta band_x
    lda a:irq_cur
    clc
    adc #2
    cmp #240
    bcc :+
    lda #240
:   sta band_line
    ; the PPU as the last band leaves it
    sep #$20
    .a8
    lda $03AC,y
    sta rt_ctrl
    and #CTRL_INC32
    beq :+
    lda #32
    bra :++
:   lda #1
:   sta rt_inc
    stz rt_inc + 1
    lda band_x
    and #$07
    sta rt_fine_x
    stz rt_w
    stz rt_vbl
    lda #1
    sta f:rt_split_late
    lda band_line
    sta rt_split_cur
    rep #$20
    .a16
    lda $03AC,y             ; t: nametable bits, coarse X, fine Y and coarse Y (the
    and #$0003              ; second PPUSCROLL write: the same value: bt_t)
    xba
    asl
    asl
    sta rt_tmp
    lda band_x
    asl
    tax
    lda rt_t
    and #$8000
    ora f:bt_t,x
    ora rt_tmp
    sta rt_t
    ; the counter: at the last band's line (0 there), its latch
    lda f:irq_cur
    sta f:irq_clk
    tya
    clc
    adc rt_band_lines
    tax
    sep #$20
    .a8
    lda a:$0000,x
    sta f:rt_irq_latch
    lda #0
    sta f:irq_cnt
    sta f:rt_irq_reload
    lda band_last
    lsr                     ; C
    rep #$30
    plx
    pla
    bcs :+
    plp
    clc
    rtl
:   plp
    sec
    rtl

.a16
; the same headers as the last frame's at the same place (A16; X the first
; record, Y the first band): the values are not written, the band state is
; kept instead (BD_X, BD_NT: $039E-$03B9 as the bands' writes read it, and
; the first band's coarse X before it); the end as the last frame's
bands_defer:
    .a16
.repeat 14, k
    lda a:$039E + 2 * k
    sta bd_snap + 1 + 2 * k
.endrepeat
    lda split_epoch         ; (this frame's now)
    sta bd_epoch
    sta bc_epoch
    sep #$20
    .a8
    lda band_coarse         ; (the PPU's coarse X * 8 before the first band)
    sta bd_snap,y           ; (BD_X + Y - 1)
    lda #1
    sta bd_pend
    lda bc_last
    sta band_last
    rep #$20
    .a16
    ldx bc_xend
    ldy bc_yend
    lda bc_irq
    sta a:irq_cur
    jmp bands_done
.endproc
.endif

.ifndef RT_TEST
; irq_line_wave's lines (the title logo's wave; bank_1F.asm's SNES batch), in
; its IRQ handler: the IRQs of irq_count Y to $58 at once, one every 2 lines
; (latch 1). Each writes PPUSCROLL once (after PPUSTATUS: the first write)
; with $0390 + (k & 15): kind 1 at its line + 2 (snes/irq_sites.inc). The
; PPU state and the counter are set once, as the last leaves them. Returns
; Y = the last one done.
;
; The values: on the lag-free NES the NES NMI handler (the logic that writes
; the table) is done long before the wave's first line; here its IRQ can come
; while the handler still runs (it started late, after a long frame end), and
; the lines would show the table half written. Then the records' places are
; taken now and they are written when the handler is done (nmi.asm), or by
; the frame end if it takes them first (rt_wave_fix): the table as the logic
; leaves it, whenever the frame end runs.
.export rt_wave
.proc rt_wave
    php
    rep #$30
    .a16
    .i16
    pha
    phx
    sep #$20
    .a8
    lda f:irq_cur
    clc
    adc #2
    sta band_first
    ldx rt_split_on - 1     ; (high byte)
    cpx #$0100
    bcs :+
    jsl rt_split_line       ; the frame's first record: keeps the frame-start state
:   rep #$20
    .a16
    lda rt_t                ; the nametable: + 256
    and #$0400
    beq :+
    lda #$0100
:   sta wave_nt
    tya
    and #$00FF
    tay
    sty wave_k0
    lda band_first
    sta wave_line0
    lda rt_split_count
    sta wave_r0
    ldx #0                  ; X: the records
@line:
    lda rt_split_count
    cmp #512
    bcs :+
    inc rt_split_count
:   inx
    cpy #$0058
    bcs @done
    lda f:irq_cur
    clc
    adc #2                  ; latch 1: the next IRQ 2 lines on
    cmp #240
    bcs @done
    sta f:irq_cur
    iny
    bra @line
@done:
    stx wave_n
    lda rt_split_count
    sta wave_r1
    lda split_epoch
    sta wave_epoch
    jsr hash_count
    sep #$20
    .a8
    lda #1
    sta wave_pend
    lda f:rt_nes_nmi        ; (in the NES NMI handler: the values when it is done)
    bne :+
    jsr wave_recs
:   lda wave_last           ; the PPU: coarse X, fine X; w = 1
    jsr wave_x
    lda #1
    sta rt_w
    stz rt_vbl
    stz rt_split_late
    lda f:irq_cur
    clc
    adc #2
    sta rt_split_cur
    rep #$20
    .a16
    lda f:irq_cur
    sta f:irq_clk
    sep #$20
    .a8
    lda #1
    sta f:rt_irq_latch
    lda #0
    sta f:irq_cnt
    sta f:rt_irq_reload
    rep #$30
    plx
    pla
    plp
    rtl
.endproc

; rt_wave's records (wave_r0 to wave_r1, the lines from wave_line0, the table
; from entry wave_k0) from the table now; wave_last the last line's value.
; 8-bit A, 16-bit index, DB with the low WRAM; clears wave_pend
.proc wave_recs
    .a8
    .i16
    stz wave_pend
    rep #$30
    .a16
    phx
    phy
    lda wave_r0
    asl
    asl
    tax                     ; X: the record's offset
    lda wave_r1
    sec
    sbc wave_r0
    beq @last               ; (no room left)
    sta rt_tmp
    lda wave_line0
    sta band_line
    lda wave_k0
    and #$000F
    tay
@rec:
    lda band_line
    ora #$0100              ; kind 1
    sta f:RT_SPLITS,x
    inc a
    inc a
    sta band_line
    lda $0390,y
    and #$00FF
    ora wave_nt
    sta f:RT_SPLITS + 2,x
    inx
    inx
    inx
    inx
    iny
    tya
    and #$000F
    tay
    dec rt_tmp
    bne @rec
@last:
    lda wave_n              ; (records left out for room: the last line's value)
    dec a
    clc
    adc wave_k0
    and #$000F
    tay
    lda $0390,y
    and #$00FF
    sta wave_last
    ply
    plx
    sep #$20
    .a8
    rts
.endproc

; the PPU's X as a line of the wave leaves it: A = its value (8-bit A)
.proc wave_x
    .a8
    pha
    and #$07
    sta rt_fine_x
    pla
    lsr
    lsr
    lsr
    sta rt_tmp
    stz rt_tmp + 1
    rep #$20
    .a16
    lda rt_t
    and #$FFE0
    ora rt_tmp
    sta rt_t
    sep #$20
    .a8
    rts
.endproc
.endif

; after the NES NMI handler (nmi.asm) and before the frame end takes its
; records (vblank.asm): rt_wave's records it left for then (its IRQ came in
; the NES NMI handler) from the table as the logic left it, and the PPU's X
; as the last line leaves it if no write came after (no record since). Not
; for records already taken or dropped (another split_epoch, fewer records).
; 8-bit A; DB any.
.export rt_wave_fix
.ifdef RT_TEST
rt_wave_fix:
    rtl
.else
.proc rt_wave_fix
    .a8
    lda f:wave_pend
    bne :+
    rtl
:   php
    phb
    rep #$30
    .a16
    .i16
    pha
    phx
    phy
    pea $0000
    plb
    plb
    sep #$20
    .a8
    stz wave_pend
    rep #$20
    .a16
    lda split_epoch
    cmp wave_epoch
    bne @out
    lda rt_split_count
    cmp wave_r1
    bcc @out
    pha
    sep #$20
    .a8
    jsr wave_recs
    rep #$20
    .a16
    pla
    cmp wave_r1
    bne @out
    sep #$20
    .a8
    lda wave_last
    jsr wave_x
@out:
    rep #$30
    ply
    plx
    pla
    plb
    plp
    rtl
.endproc
.endif

.proc rt_ppu_write_2000
    php                     ; (A kept; X and Y are not used, but by split_rec, which keeps X)
    rep #$30
    .a16
    .i16
    pha
    sep #$20
    .a8
.ifndef RT_TEST
    bit rt_ctrl             ; the game's NMIs going off: from this vblank on they
    bpl :+                  ; are lost (rt_vram_screen counts them)
    cmp #$80
    bcs :+
    pha
    lda f:rt_nmi_lost       ; (before rt_ctrl: an NMI before the write is not lost)
    sta vs_nmi0
    pla
:
.endif
    sta rt_ctrl
    cmp #$80
    bcc :+
    stz rt_nmi_prologue     ; (nmi.asm: the NES NMI handler's NMIs back on)
:
    rep #$20
    .a16
    and #$0003              ; nametable bits -> t bits 10-11
    xba
    asl
    asl
    sta rt_tmp
    lda rt_t
    and #$F3FF
    ora rt_tmp
    sta rt_t
    sep #$20
    .a8
    lda rt_ctrl
    and #CTRL_INC32
    beq :+
    lda #32
    bra :++
:   lda #1
:   sta rt_inc
    stz rt_inc + 1
    jsr split_hscroll
    rep #$20
    pla
    plp
    rtl
.endproc

.proc rt_ppu_write_2001
    php                     ; (A, X and Y kept)
    sep #$20
    .a8
    sta rt_mask
    pha
    lda rt_split_on
    beq :+
    lda 1,s
    sta rt_split_val
    ora rt_split_masks
    sta rt_split_masks
    rep #$10
    .i16
    lda #3
    jsr split_rec
:   pla
    plp
    rtl
.endproc

.proc rt_ppu_write_2003     ; OAMADDR: the game always writes 0 before its DMA
    rtl
.endproc

.proc rt_ppu_write_2004     ; OAMDATA: not used by the game
    rtl
.endproc

.proc rt_ppu_write_2005
    php                     ; (A kept; X and Y are used only in a split)
    rep #$20
    pha
    sep #$20
    .a8
val:
    sta rt_val
    lda rt_w
    bne @second
    lda rt_val              ; first: coarse X into t, fine X
    and #$07
    sta rt_fine_x
    rep #$20
    .a16
    lda rt_val
    and #$00F8
    lsr
    lsr
    lsr
    sta rt_tmp
    lda rt_t
    and #$FFE0
    ora rt_tmp
    sta rt_t
    sep #$20
    .a8
    lda #1
    sta rt_w
    lda rt_split_on
    bne @split
@out:
    rep #$20
    pla
    plp
    rtl
@split:
    ; in a split: fine X takes effect at once, coarse X when the PPU copies
    ; t at cycle 257: a write after that (rt_split_line_late) moves the
    ; coarse part a line later than the fine part
    rep #$30
    phx
    phy
    sep #$20
    .a8
    .i16
    lda rt_split_late
    beq :+
    lda rt_fine_x
    sta rt_split_val
    lda #6
    jsr split_rec
    inc rt_split_cur
    jsr split_hscroll
    dec rt_split_cur
    bra :++
:   jsr split_hscroll
:   rep #$30
    ply
    plx
    pla
    plp
    rtl
@second:                    ; second: fine Y (bits 12-14), coarse Y (5-9)
    .a8
    rep #$20
    .a16
    lda rt_val
    and #$0007
    xba
    asl
    asl
    asl
    asl
    sta rt_tmp
    lda rt_val
    and #$00F8
    asl
    asl
    ora rt_tmp
    sta rt_tmp
    lda rt_t
    and #$8C1F
    ora rt_tmp
    sta rt_t
    sep #$20
    .a8
    stz rt_w
    bra @out
.endproc

; a store of X through rt_ppu_write_2005 (the stubs' sta PPU..,x; A kept)
.proc rt_ppu_write_2005_x
    php
    rep #$20
    pha
    sep #$20
    .a8
    txa
    jmp rt_ppu_write_2005::val
.endproc

.proc rt_ppu_write_2006
    php                     ; (A kept; X and Y are used only for a record)
    rep #$20
    pha
    sep #$20
    .a8
val:
    sta rt_val
.ifndef RT_TEST
    lda f:apu_chunk         ; (APU_POLL)
    ora f:apu_queued
    beq :+
    jsl rt_apu_poll
:
.endif
    lda rt_w
    bne @second
    lda rt_val
    and #$3F
    sta rt_t + 1
    lda #1
    sta rt_w
    rep #$20
    pla
    plp
    rtl
@second:
    .a8
    lda rt_val
    sta rt_t
    stz rt_w
    rep #$20
    .a16
    lda rt_t
    sta rt_v
    sta rt_split_val
    sep #$20
    .a8
    lda rt_split_on         ; (no split: no record, split_rec would return)
    bne @rec
    rep #$20
    pla
    plp
    rtl
@rec:
    rep #$30
    phx
    phy
    sep #$20
    .a8
    .i16
    lda rt_fine_x           ; kind 2 (v restarts the line's scroll), fine X in bits 4-6,
    asl                     ; bit 3: written before the line's Y increment (not
    asl                     ; rt_split_line_late), so the line shows v's row + 1
    asl
    asl
    ora #2
    ldx rt_split_late - 1   ; (high byte: rt_split_late)
    cpx #$0100
    bcs :+
    ora #8
:   jsr split_rec
    rep #$30
    ply
    plx
    pla
    plp
    rtl
.endproc

; a store of X through rt_ppu_write_2006 (the stubs' sta PPU..,x; A kept)
.proc rt_ppu_write_2006_x
    php
    rep #$20
    pha
    sep #$20
    .a8
    txa
    jmp rt_ppu_write_2006::val
.endproc

; a store of Y through rt_ppu_write_2006 (the stubs' sta PPU..,y; A kept)
.proc rt_ppu_write_2006_y
    php
    rep #$20
    pha
    sep #$20
    .a8
    tya
    jmp rt_ppu_write_2006::val
.endproc

.ifndef RT_TEST
; --- the IRQ handlers' PPUSCROLL and PPUADDR writes ------------------------------
; Called by the stubs (src/hw.inc, HW_STUB_SITE_CHR) in the game's IRQ handler
; in place of rt_site and the entry point: the site (5-6,s at the call, the
; stub's JSR return) is looked up only by the writes that keep a record (the
; second PPUADDR write, the first PPUSCROLL write), and their records are
; written here (split_rec's work, the checks it makes, inline). A frame's
; first write in a split (rt_split_on clear: its start state) goes the
; general way, rt_site's work then the entry point. A, X, Y and P kept.
.import site_line, site_first

; the record (A16 = its key: line | kind << 8; value rt_split_val) appended
; and hashed as split_rec does kinds 1 and 6: the key only (A16, I16; X)
.proc rec_k
    .a16
    .i16
    sta rec_key
    lda rt_split_count
    cmp #512
    bcs @out
    inc rt_split_count
    asl
    asl
    tax
    lda rt_split_val
    sta f:RT_SPLITS + 2,x
    lda rec_key
    sta f:RT_SPLITS,x
    lda rt_split_hash
    asl
    adc #0
    clc
    adc rec_key
    sta rt_split_hash
@out:
    rts
.endproc

; the same for kind 2: the key without fine X (bits 12-14), and the value
.proc rec_2
    .a16
    .i16
    sta rec_key
    lda rt_split_count
    cmp #512
    bcs @out
    inc rt_split_count
    asl
    asl
    tax
    lda rt_split_val
    sta f:RT_SPLITS + 2,x
    lda rec_key
    sta f:RT_SPLITS,x
    and #$8FFF
    sta rec_key
    lda rt_split_hash
    asl
    adc #0
    clc
    adc rec_key
    asl
    adc #0
    clc
    adc rt_split_val
    sta rt_split_hash
@out:
    rts
.endproc

.macro IRQ_W_ENTER
    php
    rep #$30
    pha
    phx
    phy
    sep #$20
    .a8
.endmacro

.macro IRQ_W_FIRST orig        ; (the frame's first record: the general way)
    rep #$20
    .a16
    lda 12,s                    ; (the site: after 7 bytes pushed)
    jsr site_first
    ply
    plx
    pla
    plp
    jmp orig
.endmacro

.proc rt_ppu_write_2006_irq
    IRQ_W_ENTER
    lda rt_split_on
    beq general
    lda 5,s                     ; (A as entered)
val:
    sta rt_val
    lda f:apu_chunk             ; (APU_POLL)
    ora f:apu_queued
    beq :+
    jsl rt_apu_poll
:   lda rt_w
    bne @second
    lda rt_val
    and #$3F
    sta rt_t + 1
    inc rt_w
    bra @leave
@second:
    lda rt_val
    sta rt_t
    stz rt_w
    rep #$20
    .a16
    lda rt_t
    sta rt_v
    sta rt_split_val
    lda 12,s                    ; the site
    jsr site_line               ; A8: its line (rt_split_cur, rt_split_late)
    .a8
    cmp #230                    ; (split_rec: none below the SNES picture)
    bcs @leave
    lda hud_frame
    bne @leave
    lda rt_fine_x               ; kind 2, fine X in bits 4-6, bit 3: not late
    asl
    asl
    asl
    asl
    ora #$0A
    ldy rt_split_late - 1       ; (high byte: rt_split_late)
    cpy #$0100
    bcc :+
    and #$F7
:   xba
    lda rt_split_cur
    rep #$20
    .a16
    jsr rec_2
@leave:
    rep #$30
    ply
    plx
    pla
    plp
    rtl
general:
    .a8
    IRQ_W_FIRST rt_ppu_write_2006
.endproc

.proc rt_ppu_write_2006_x_irq
    IRQ_W_ENTER
    lda rt_split_on
    beq general
    txa
    jmp rt_ppu_write_2006_irq::val
general:
    IRQ_W_FIRST rt_ppu_write_2006_x
.endproc

.proc rt_ppu_write_2006_y_irq
    IRQ_W_ENTER
    lda rt_split_on
    beq general
    tya
    jmp rt_ppu_write_2006_irq::val
general:
    IRQ_W_FIRST rt_ppu_write_2006_y
.endproc

.proc rt_ppu_write_2005_irq
    IRQ_W_ENTER
    lda rt_split_on
    bne :+
    jmp general
:   lda 5,s                     ; (A as entered)
val:
    sta rt_val
    lda rt_w
    bne @second
    ; first: fine X, coarse X into t; in a split the horizontal scroll's
    ; records (rt_ppu_write_2005: kind 1, or for a late write kind 6 at the
    ; line, kind 1 at the next)
    lda rt_val
    and #$07
    sta rt_fine_x
    lda rt_val
    lsr
    lsr
    lsr
    sta rt_tmp
    lda rt_t
    and #$E0
    ora rt_tmp
    sta rt_t
    inc rt_w
    rep #$20
    .a16
    lda 12,s                    ; the site
    jsr site_line               ; A8: its line (rt_split_cur, rt_split_late)
    .a8
    ldy hud_frame - 1           ; (high byte: hud_frame)
    cpy #$0100
    bcs @leave
    ldy rt_split_late - 1
    cpy #$0100
    bcc @h
    cmp #230
    bcs @leave
    lda rt_fine_x               ; kind 6: fine X (the value's low byte)
    sta rt_split_val
    lda #6
    xba
    lda rt_split_cur
    rep #$20
    .a16
    jsr rec_k
    sep #$20
    .a8
    lda rt_split_cur            ; kind 1 a line later
    inc a
@h:
    cmp #230
    bcs @leave
    xba
    lda rt_val                  ; the value (split_hscroll): coarse X * 8 + fine
    sta rt_split_val            ; X, + 256 for t's nametable bit 0
    lda rt_t + 1
    and #$04
    lsr
    lsr
    sta rt_split_val + 1
    lda #1
    xba
    rep #$20
    .a16
    jsr rec_k
@leave:
    rep #$30
    ply
    plx
    pla
    plp
    rtl
@second:                        ; second: fine Y (bits 12-14), coarse Y (5-9)
    .a8
    stz rt_w
    rep #$20
    .a16
    lda rt_val
    and #$0007
    xba
    asl
    asl
    asl
    asl
    sta rt_tmp
    lda rt_val
    and #$00F8
    asl
    asl
    ora rt_tmp
    sta rt_tmp
    lda rt_t
    and #$8C1F
    ora rt_tmp
    sta rt_t
    bra @leave
general:
    .a8
    IRQ_W_FIRST rt_ppu_write_2005
.endproc

.proc rt_ppu_write_2005_x_irq
    IRQ_W_ENTER
    lda rt_split_on
    beq general
    txa
    jmp rt_ppu_write_2005_irq::val
general:
    IRQ_W_FIRST rt_ppu_write_2005_x
.endproc

; --- stage 3's parallax bands in one call -----------------------------------------
; irq_parallax_bands (bank 31, irq_split_mode 5: the sea) takes seven IRQs
; a frame, splits 0-6, then hands over to the status bar. Its writes carry
; their own lines, so when they run only matters to the game's RAM, and
; there the latest is the best: the bands read scroll_x and scroll_dx,
; which the game's logic sets during the frame (on the lag-free NES the
; IRQs come after the frame's work). So at split 0's IRQ (bank 31's
; parallax_batch, at the handler's @split with irq_count 0, ram_03A6 and
; ram_078F 0) nothing is done but the counter set for a later IRQ: the
; status bar's when all seven splits and it come before line 240 (each
; split's latch is known at split 0: only the handler's end changes
; ram_0398 and ram_0399), else the last split's. At that IRQ this does the
; seven splits as the handler and the runtime's stubs would, one after the
; other: the game's RAM as the handler leaves it after each split, the
; PPU's t, v, w and fine X, the CHR registers and the records
; (rt_ppu_write_2005_irq, rt_ppu_write_2006_irq, rt_mmc3_data_irq: the same
; records, keys and hash, each at its site's line, RT_SITE_DIRECT; the
; frame's first write in a split the general way, site_first), and the MMC3
; counter as the next IRQ finds it; then the handler's end (bank 31), and
; for the status bar's IRQ its handler, entered as the IRQ enters it.
;
; X/Y (8 bits) = the table of bank 31 (parallax_sites: data_1FEE7F, then
; the 14 sites). Out: C set if declined (nothing done), else A = 0: the
; handler ends (nothing done, or the splits stopped before split 6), 1:
; split 6 done, the handler goes on at its @last, 2: the same, then the
; status bar's handler. The APU is polled once a split with writes (the
; stubs poll at every PPUADDR and CHR write).
.import irq_cur, irq_clk, irq_cnt, irq_frame_n
.import rt_irq_latch, rt_irq_reload, rt_irq_enabled, rt_irq_count, rt_in_irq
.segment "BSS"
px_new:     .res 2
px_ptr:     .res 2          ; the table px_s and px_d were taken from
px_dat:     .res 2          ; data_1FEE7F
px_s:       .res 2 * 14     ; the sites
px_d:       .res 2 * 14     ; their delta | late << 8 (RT_SITE_DIRECT; none: 1)
px_latch:   .res 2          ; the last split's latch (high byte 0)
px_x:       .res 2
px_runs:    .res 2          ; splits done
px_line:    .res 2          ; a site's line (high byte 0)
px_key:     .res 2
px_bx:      .res 2          ; px_band's split
px_off:     .res 2          ; the next record's offset in RT_SPLITS (0: none yet)
px_sv:      .res 1          ; the last PPUSCROLL value
px_defer:   .res 1          ; 1: the batch waits for the IRQ at px_last, 2: the
                            ; status bar's
px_defer_n: .res 1          ; irq_frame_n then
px_l0:      .res 2          ; split 0's line
px_last:    .res 2          ; the IRQ waited for
px_l6:      .res 2          ; (px_lines: split 6's line, or the last split's)
px_counted: .res 2          ; the splits' IRQs run_handler counted
px_mode:    .res 1          ; 0: the batch at split 0's IRQ, else px_defer's
rt_px_then: .res 1          ; (bank 31's parallax_batch: rt_parallax's A)
.segment "CODE"
PX_A3A = 0                  ; (px_s / px_d offsets)
PX_A3B = 2
PX_S3A = 4
PX_S3B = 6
PX_A5A = 8
PX_A5B = 10
PX_C5A = 12
PX_C5B = 14
PX_A6A = 16
PX_A6B = 18
PX_A7A = 20
PX_A7B = 22
PX_BSA = 24
PX_BSB = 26

; A8 = the line of the site at offset `ofs` (site_line: rt_split_cur,
; rt_split_late); px_line
.macro PX_LINE ofs
    .local cap, ok
    lda px_d + ofs + 1
    sta rt_split_late
    lda px_d + ofs
    clc
    adc irq_cur
    bcs cap
    cmp #240
    bcc ok
cap:
    lda #240
ok:
    sta rt_split_cur
    sta px_line
.endmacro

; the APU's next chunk, if one waits (A8 kept)
.macro PX_POLL
    .local skip
    lda f:apu_chunk
    ora f:apu_queued
    beq skip
    jsl rt_apu_poll
skip:
.endmacro

; the next split's IRQ (px_next), or the batch's end
.macro PX_NEXT
    .local go
    jsr px_next
    bcc go
    jmp px_stop
go:
.endmacro

; a record (A16 = key, px_x = value; X = px_off): RT_SPLITS, px_off + 4
.macro PX_PUT
    ldx px_off
    cpx #512 * 4
    bcs :+
    sta f:RT_SPLITS,x
    lda px_x
    sta f:RT_SPLITS + 2,x
    inx
    inx
    inx
    inx
    stx px_off
:
.endmacro

.proc rt_parallax
    .a8
    .i8
    php
    stx px_new
    sty px_new + 1
    stz px_mode
    lda px_defer            ; the IRQ the batch waited for?
    beq @fresh
    stz px_defer
    sta px_mode
    lda irq_frame_n
    cmp px_defer_n
    bne @fresh0
    rep #$30
    .a16
    .i16
    lda irq_cur
    cmp px_last
    bne @fresh16
    lda px_l0               ; (split 0's line: the splits' lines from there)
    sta irq_cur
    lda #1                  ; (run_handler's: split 0's, and this one unless it
    ldx px_mode - 1         ; is the status bar's)
    cpx #$0200
    bcs :+
    inc a
:   sta px_counted
    jmp px_batch
@fresh16:
    sep #$30
    .a8
    .i8
@fresh0:
    stz px_mode
@fresh:
    lda hud_frame
    bne @no
    lda irq_frame_n
    cmp #32 - 8             ; (irq.asm's MAX_IRQS guard, with room)
    bcc :+
@no:
    plp
    sec
    rtl
:   rep #$30
    .a16
    .i16
    lda px_new
    cmp px_ptr
    beq :+
    jsr px_load
:   jsr px_lines            ; A: the IRQ to wait for, X: 1 or 2 (px_defer)
    cmp irq_cur
    bne :+
    lda #1                  ; (split 0 is the last: at once)
    sta px_counted
    jmp px_batch
:   sta px_last
    sec
    sbc irq_cur
    dec a
    sep #$20
    .a8
    sta rt_irq_latch        ; (the counter: the next IRQ at px_last)
    lda irq_frame_n
    inc a
    sta px_defer_n
    txa
    sta px_defer
    rep #$20
    .a16
    lda irq_cur
    sta px_l0
    sep #$20
    .a8
    plp                     ; (the handler ends: no RAM changed)
    lda #0
    clc
    rtl
.endproc

; the IRQ the batch waits for, from split 0 at irq_cur (A16, I16): A = the
; status bar's line and X = 2 when the seven splits and it come before line
; 240, else A = the last split's line (from irq_cur on, each the last + its
; latch + 1: $2F, ram_0399, $79 - ram_0399, ram_0398, data_1FEE7F[ram_0398]
; twice; split 6's: $0F - ram_0398 - 2 data_1FEE7F[ram_0398]) and X = 1
.proc px_lines
    .a16
    .i16
    lda $0398
    and #$00FF
    sta px_bx               ; (ram_0398)
    clc
    adc px_dat
    tax
    lda a:0,x
    and #$00FF
    sta px_key              ; (data_1FEE7F[ram_0398])
    lda $0399
    and #$00FF
    sta px_x                ; (ram_0399)
    ldx #1
    lda irq_cur
    tay
    clc
    adc #$2F + 1
    cmp #240
    bcs @last               ; split 1's line
    adc px_x
    inc a
    cmp #240
    bcs @l1
    sta px_line             ; split 2's: split 1's + ram_0399 + 1; split 3's:
    sec                     ; that + ($79 - ram_0399) + 1 (8 bits)
    lda #$0079
    sbc px_x
    and #$00FF
    sec
    adc px_line
    cmp #240
    bcs @l2
    tay                     ; (split 3's)
    sec
    adc px_bx               ; split 4's
    cmp #240
    bcs @last
    tay
    sec
    adc px_key              ; split 5's
    cmp #240
    bcs @last
    tay
    sec
    adc px_key              ; split 6's
    cmp #240
    bcs @last
    sta px_l6
    tay
    sep #$20                ; the status bar's: + ($0F - ram_0398 - 2 data) + 1
    .a8
    lda #$0F
    sec
    sbc px_bx
    sec
    sbc px_key
    sec
    sbc px_key
    rep #$20
    .a16
    and #$00FF
    sec
    adc px_l6
    cmp #240
    bcs @last
    ldx #2
    rts
@l1:
    tya
    clc
    adc #$2F + 1
    rts
@l2:
    lda px_line
    rts
@last:
    tya
    rts
.endproc

; the table's sites and their deltas (A16, I16: the table)
.proc px_load
    .a16
    .i16
    sta px_ptr
    tax
    lda a:0,x               ; (bank 31: in every view, the data bank)
    sta px_dat
    inx
    inx
    ldy #0
@site:
    lda a:0,x
    sta px_s,y
    phx
    tax
    lda f:RT_SITE_DIRECT,x
    bne :+
    lda #1                  ; (not a site: the next line, not late, as site_line)
:   sta px_d,y
    plx
    inx
    inx
    iny
    iny
    cpy #2 * 14
    bne @site
    rts
.endproc

; the seven splits (A16, I16; irq_cur split 0's line, px_counted set)
.proc px_batch
    .a16
    .i16
    stz px_runs
    stz px_latch
    stz px_line
    lda #$FFFF
    sta px_off              ; (no record yet)
    sep #$20
    .a8
    ; split 0: the top bands' move, sprite_wave_y
    lda #$2F
    sta px_latch
    lda $0397
    beq @move
    inc $0397
    bne @count0
@move:
    lda z:$45               ; game_paused
    bne @count0
    lda $0395
    sec
    sbc #$D0
    sta $0395
    lda $0396
    sbc #$02
    sta $0396
    sta $0397
    lda $0399
    clc
    adc $078E
    sta $078D               ; sprite_wave_y
    beq @top_down
    cmp #$09
    bcc @count0
    lda #$FF
    sta $078E
    lda #$08
    sta $078D
    bra @reset_top
@top_down:
    lda #$01
    sta $078E
    sta $078D
@reset_top:
    stz $0395
    stz $0396
    lda #$D0
    sta $0397
@count0:
    inc z:$E6               ; irq_count
    PX_NEXT
    ; split 1
    lda $0399
    sta px_latch
    inc z:$E6
    PX_NEXT
    ; split 2: the deck, from $20C0 at scroll_x
    lda #$79
    sec
    sbc $0399
    sta px_latch
    lda rt_split_on         ; (the frame's first write in a split: its start
    bne :+                  ; state, site_first)
    rep #$20
    .a16
    lda px_s + PX_A3A
    jsr site_first
    sep #$20
    .a8
:   rep #$20                ; the records from here
    .a16
    lda rt_split_count
    asl
    asl
    sta px_off
    sep #$20
    .a8
    PX_POLL
    lda #$20
    sta rt_t + 1
    lda #$C0
    sta rt_t
    PX_LINE PX_A3B
    jsr px_addr
    PX_LINE PX_S3A
    lda z:$FD               ; scroll_x
    jsr px_scroll
    inc z:$E6
    PX_NEXT
    ; split 3
    lda $0398
    sta px_latch
    inc z:$E6
    PX_NEXT
    ; split 4: the lower bands from $2800, CHR $FE in R2 and R3
    jsr px_table
    sta px_latch
    PX_POLL
    lda #$28
    sta rt_t + 1
    stz rt_t
    PX_LINE PX_A5B
    jsr px_addr
    PX_LINE PX_C5A
    ldx #2
    jsr px_chr
    PX_LINE PX_C5B
    ldx #3
    jsr px_chr
    PX_LINE PX_BSA
    ldx #4
    jsr px_band
    PX_NEXT
    ; split 5: from $2820
    jsr px_table
    sta px_latch
    PX_POLL
    lda #$28
    sta rt_t + 1
    lda #$20
    sta rt_t
    PX_LINE PX_A6B
    jsr px_addr
    PX_LINE PX_BSA
    ldx #5
    jsr px_band
    PX_NEXT
    ; split 6: from $2840, the latch to the status bar
    jsr px_table
    sta px_x
    lda #$0F
    sec
    sbc $0398
    sec
    sbc px_x
    sec
    sbc px_x
    sta px_latch
    PX_POLL
    lda #$28
    sta rt_t + 1
    lda #$40
    sta rt_t
    PX_LINE PX_A7B
    jsr px_addr
    PX_LINE PX_BSA
    ldx #6
    jsr px_band
    inc px_runs
    jsr px_end
    lda px_mode
    cmp #2
    bne :+
    rep #$20                ; the status bar's IRQ, as run_handler clocks it
    .a16
    lda px_last
    sta irq_cur
    sta irq_clk
    sep #$20
    .a8
    stz irq_cnt
    plp
    lda #2
    clc
    rtl
:   plp
    lda #1
    clc
    rtl
.endproc
.proc px_stop
    .a8
    jsr px_end
    plp
    lda #0
    clc
    rtl
.endproc

; A8 = data_1FEE7F[ram_0398]
.proc px_table
    .a8
    .i16
    rep #$21
    .a16
    lda $0398
    and #$00FF
    adc px_dat
    tax
    sep #$20
    .a8
    lda a:0,x
    rts
.endproc

; after a split: the next split's IRQ, at the line the latch gives (as
; run_handler's chain finds it); C set if there is none in the frame (past
; line 239), irq_cur left at the last split's
.proc px_next
    .a8
    .i16
    inc px_runs
    rep #$21
    .a16
    lda px_latch
    adc irq_cur
    inc a
    cmp #240
    bcs @none
    sta irq_cur
    sep #$20
    .a8
    clc
    rts
@none:
    sep #$20
    .a8
    rts
.endproc

; the batch's end: the records counted, t as the last PPUSCROLL writes leave
; it, the MMC3 counter at the last split's line as its IRQ and handler
; leave it, the IRQs counted, the bank select as the handler's exit leaves
; it
.proc px_end
    .a8
    .i16
    rep #$20
    .a16
    lda px_off
    cmp #$FFFF
    beq :+                  ; (no write)
    lsr
    lsr
    sta rt_split_count
    lda px_sv               ; t: coarse X, fine Y and coarse Y of the last
    and #$00F8              ; PPUSCROLL value (both writes: the same value)
    lsr
    lsr
    lsr
    sta px_x
    lda rt_t
    and #$FFE0
    ora px_x
    and #$8C1F
    sta px_x
    lda px_sv
    and #$0007
    xba
    asl
    asl
    asl
    asl
    ora px_x
    sta px_x
    lda px_sv
    and #$00F8
    asl
    asl
    ora px_x
    sta rt_t
:   lda irq_cur
    sta irq_clk
    lda px_runs
    sec                     ; (the IRQs run_handler counted are its own)
    sbc px_counted
    sta px_x
    clc
    adc rt_irq_count
    sta rt_irq_count
    sep #$20
    .a8
    lda px_x
    clc
    adc irq_frame_n
    sta irq_frame_n
    stz irq_cnt
    stz rt_irq_reload
    lda px_latch
    sta rt_irq_latch
    lda #1
    sta rt_irq_enabled
    lda z:$E9               ; bank_select_copy (the handler's exit)
    sta rt_bank_select
    rts
.endproc

; PPUSTATUS, PPUADDR t (set by the caller) twice: v = t and the kind 2
; record at px_line (rt_ppu_write_2006_irq); rt_val the second byte
.proc px_addr
    .a8
    .i16
    stz rt_vbl              ; (rt_ppu_read_2002)
    stz rt_w
    lda rt_t
    sta rt_val
    lda px_line
    cmp #230
    bcs @out8
    lda rt_fine_x           ; kind 2, fine X in bits 4-6, bit 3: not late
    asl
    asl
    asl
    asl
    ora #$0A
    ldy rt_split_late - 1
    cpy #$0100
    bcc :+
    and #$F7
:   xba
    lda px_line
    rep #$20
    .a16
    tay                     ; (the key)
    lda rt_t
    sta rt_v
    sta rt_split_val
    sta px_x
    tya
    PX_PUT
    tya
    and #$8FFF
    sta px_key
    lda rt_split_hash
    asl
    adc #0
    clc
    adc px_key
    asl
    adc #0
    clc
    adc px_x
    sta rt_split_hash
    sep #$20
    .a8
    rts
@out8:
    rep #$20
    .a16
    lda rt_t
    sta rt_v
    sta rt_split_val
    sep #$20
    .a8
    rts
.endproc

; a record of kind 1 or 6 (A16 = its key, px_x its value): RT_SPLITS, the
; hash (the key: rec_k)
.macro PX_RECK
    tay
    PX_PUT
    tya
    sta px_key
    lda rt_split_hash
    asl
    adc #0
    clc
    adc px_key
    sta rt_split_hash
.endmacro

; PPUSCROLL A8 twice (rt_ppu_write_2005_irq; w 0 before and after), the
; line the first's site gives in px_line: fine X, the kind 6 and 1 records
; (t: px_end, from the last value)
.proc px_scroll
    .a8
    .i16
    sta rt_val
    sta px_sv
    and #$07
    sta rt_fine_x
    lda px_line
    ldy rt_split_late - 1
    cpy #$0100
    bcc @h
    cmp #230
    bcc :+
    rts
:   lda rt_fine_x           ; kind 6: fine X (rt_split_val's low byte)
    sta rt_split_val
    lda #6
    xba
    lda px_line
    rep #$20
    .a16
    pha
    lda rt_split_val
    sta px_x
    pla
    PX_RECK
    sep #$20
    .a8
    lda px_line             ; kind 1 a line later
    inc a
@h:
    cmp #230
    bcs @out
    xba
    lda rt_val              ; the value: coarse X * 8 + fine X, + 256 for t's
    sta rt_split_val        ; nametable bit 0
    lda rt_t + 1
    and #$04
    lsr
    lsr
    sta rt_split_val + 1
    lda #1
    xba
    rep #$20
    .a16
    pha
    lda rt_split_val
    sta px_x
    pla
    PX_RECK
    sep #$20
    .a8
@out:
    rts
.endproc

; CHR register X (R2, R3) = $FE (rt_mmc3_data_irq), at px_line
.proc px_chr
    .a8
    .i16
    lda #$FE
    sta rt_val
    cmp rt_chr,x
    beq @done
    sta rt_chr,x
    lda f:bits,x
    ora rt_chr_dirty
    sta rt_chr_dirty
    lda px_line             ; (no record below the SNES picture)
    cmp #230
    bcs @done
    rep #$20
    .a16
    txa
    ora #$FE00              ; register, value
    sta px_x
    lda px_line
    ora #$0400              ; line, kind 4
    sta px_key
    PX_PUT
    lda rt_split_hash       ; hash_word of both
    asl
    adc #0
    clc
    adc px_key
    asl
    adc #0
    clc
    adc px_x
    sta rt_split_hash
    sep #$20
    .a8
@done:
    rts
.endproc

; @band_scroll for split X (the first PPUSCROLL's line in px_line):
; PPUSCROLL ram_0399,x twice, the band's move
.proc px_band
    .a8
    .i16
    stx px_bx
    lda $0399,x
    jsr px_scroll
    lda z:$45               ; game_paused
    bne :+
    ldx px_bx
    lda $0396,x
    clc
    adc $039C,x
    sta $0396,x
    lda $0399,x
    adc $039F,x
    adc z:$79               ; scroll_dx
    sta $0399,x
:   inc z:$E6               ; irq_count
    rts
.endproc
.endif

; PPUDATA: a nametable tile (most writes: whole screens are loaded so) in a
; few instructions, the rest as before (ppu_write_2007_slow): the tile
; number into the tilemap shadow, its row marked dirty (its palette when the
; row goes to VRAM), v advanced
.proc rt_ppu_write_2007
    php
    rep #$30
    .a16
    .i16
    pha
    phx
    phy
    lda rt_v
    cmp #$3F00
    bcs @slow
    cmp #$2000
    bcc @advance
    tax
    and #$03FF
    cmp #$03C0
    bcs @slow
    sta rt_off              ; row * 32 + column
    ldy #0
    txa
    and rt_ntmask
    beq :+
    ldy #4                  ; (the second nametable: rt_rows bytes 4-7)
    lda #$0400
:   ora rt_off
    asl
    tax
    sep #$20
    .a8
    lda 5,s                 ; the value (stack: Y, X, A)
    sta f:RT_TILEMAP,x
    rep #$20
    .a16
    tya
    sta rt_tmp
    lda rt_off
    lsr
    lsr
    lsr
    lsr
    lsr
    tax                     ; the row
    lsr
    lsr
    lsr
    ora rt_tmp
    tay                     ; its byte of rt_rows
    sep #$20
    .a8
    lda f:bits,x            ; (bits: 8 entries, repeated below for rows 8-31)
    ora rt_rows,y
    sta rt_rows,y
@advance:
    rep #$20
    .a16
    lda rt_v
    clc
    adc rt_inc
    and #$3FFF
    sta rt_v
    rep #$30
    ply
    plx
    pla
    plp
    rtl
@slow:
    rep #$30
    ply
    plx
    pla
    plp
    jml ppu_write_2007_slow
.endproc

.proc ppu_write_2007_slow
    ENTER
    sta rt_val
    ldx rt_v
    cpx #$3F00
    bcs @palette
    cpx #$2000
    bcc @advance            ; pattern tables: ROM here, nothing to do
    jsr nt_write
    bra @advance
@palette:
    jsr pal_write
@advance:
    jsr advance
    LEAVE
.endproc

; draw_vram_screen (bank 30) after its push_bank_pair: the compressed screen
; at (zp_08) decoded here instead of byte by byte through PPUDATA (each a
; call of rt_ppu_write_2007: the black-screen loads took up to 13 frames).
; The same writes as the NES loop: PPUSTATUS and the two PPUADDR writes at
; each address, then the bytes; the nametable tiles (all but the attributes
; and the palette) straight into the tilemap shadow in tight loops, the rest
; through ppu_write_2007_slow. RAM as the loop leaves it: zp_08/09 at the
; $FF, zp_0A the last count, zp_0B a sequence's last value + 1. A, X, Y and
; P are not kept (the caller sets X and Y as the loop leaves them).
VS_PTR = $08
VS_CNT = $0A
VS_SEQ = $0B
.export rt_vram_screen
.segment "BSS"
vs_kind:   .res 1           ; 0 a run (vs_val), 1 a sequence (vs_val + 1 each), 2 literal
vs_val:    .res 1
vs_src:    .res 2           ; literal: the offset of the next byte at (zp_08)
vs_left:   .res 2           ; bytes of the command left
vs_k:      .res 2
vs_nt:     .res 1           ; bit 0 / 1: nametable 0 / 1 written (its rows dirty at the end)
vs_room:   .res 2           ; emit_fast: tiles left before the attributes (0: unknown)
vs_x:      .res 2           ;   the tilemap offset of v (bit 15: RT_ATTR's)
vs_n:      .res 2           ; emit's unrolled loops: the bytes left, the entry
vs_jmp:    .res 2
vs_nes_t:  .res 2           ; the NES's time in its NMI handler (CPU cycles, mod a frame)
vs_lost:   .res 2           ; vblanks the NES's loop covers in this screen
vs_nmi0:   .res 1           ; rt_nmi_lost when the game's NMIs went off
.segment "CODE"
; The NES's time (docs/snes-native.md 9.2): the NES loop's CPU cycles per
; command (its code, src/bank_1E.asm: a run 9n + 65, a literal 19n + 61, a
; sequence 17n + 81, a new address 103, the rest 245), from VS_T_PRE into
; the NES NMI handler (rt_nmi sets vs_nes_t at its start: the NES starts the
; screens it draws there 26-59 lines after its vblank, 36 typical); each
; frame boundary passed is a vblank the NES has the NMIs off for. The SNES
; screen then has as many: it waits for the vblanks the NES would lose and
; owes a sound driver run (rt_sound_owe) for each one more it lost.
VS_FRAME = 29781            ; NES CPU cycles a frame (262 x 341 / 3)
VS_T_PRE = 36 * 341 / 3
.export vs_nes_t, VS_T_PRE, vs_lost, vs_nmi0
.proc rt_vram_screen
    php
    sep #$20
    .a8
    TLOG 24
    rep #$10
    .i16
    stz vs_nt
    ldx #6                  ; (fill_run writes the high bytes too: no row's
:   stz rt_pal_ok,x         ; palettes are kept)
    stz rt_pal_ok + 1,x
    dex
    dex
    bpl :-
    ldx #62
:   stz rt_pal_col,x        ; (all their columns)
    stz rt_pal_col + 1,x
    dex
    dex
    bpl :-
.ifndef RT_TEST
    bit rt_ctrl             ; (the NMIs went off at draw_vram_screen's start:
    bpl :+                  ; rt_ppu_write_2000 noted the vblanks since then)
    lda f:rt_nmi_lost
    sta vs_nmi0
:
.endif
    ldx #0
    stx vs_lost
    rep #$20
    .a16
    lda #245
    jsr nes_add
    sep #$20
    .a8
@address:
    ldx #0
    stx vs_room
    jsl rt_ppu_read_2002
    ldy #1
    lda (VS_PTR),y
    jsl rt_ppu_write_2006
    lda (VS_PTR)
    jsl rt_ppu_write_2006
    lda #2
@advance:
    rep #$21
    .a16
    and #$00FF
    adc VS_PTR
    sta VS_PTR
    sep #$20
    .a8
@command:
    lda (VS_PTR)
    cmp #$FF
    bne :+
    jmp @end
:
    cmp #$7F
    beq @new_address
    cmp #$80
    bcs @literal
    sta VS_CNT              ; a run: n copies of the next byte (0: 256)
    ldy #1
    lda (VS_PTR),y
    sta vs_val
    stz vs_kind
    rep #$20
    .a16
    lda VS_CNT
    and #$00FF
    bne :+
    lda #$0100
:   sta vs_left
    asl                     ; (the NES: 9n + 65)
    asl
    asl
    clc
    adc vs_left
    adc #65
    jsr nes_add
    sep #$20
    .a8
    jsr emit_fast
    lda #2
    bra @advance
@new_address:
    lda #1
    rep #$21
    .a16
    and #$00FF
    adc VS_PTR
    sta VS_PTR
    lda #103                ; (the NES)
    jsr nes_add
    sep #$20
    .a8
    jmp @address
@literal:
    and #$7F
    sta VS_CNT
    bit #$40
    bne @sequence
    lda #2                  ; the bytes at 1 ... n (n = 0: 1 ... 255)
    sta vs_kind
    ldx #1
    stx vs_src
    rep #$20
    .a16
    lda VS_CNT
    and #$00FF
    bne :+
    lda #$00FF
:   sta vs_left
    asl                     ; (the NES: 19n + 61)
    clc
    adc vs_left
    sta vs_k
    lda vs_left
    asl
    asl
    asl
    asl
    clc
    adc vs_k
    adc #61
    jsr nes_add
    sep #$20
    .a8
    jsr emit_fast
    lda VS_CNT
    inc
    jmp @advance
@sequence:
    ldy #1                  ; n & $3F bytes b, b + 1 ... (0: 256)
    lda (VS_PTR),y
    sta vs_val
    lda #1
    sta vs_kind
    rep #$20
    .a16
    lda VS_CNT
    and #$003F
    bne :+
    lda #$0100
:   sta vs_left
    asl                     ; (the NES: 17n + 81)
    asl
    asl
    asl
    clc
    adc vs_left
    adc #81
    jsr nes_add
    sep #$20
    .a8
    jsr emit_fast
    lda vs_val
    sta VS_SEQ
    lda #2
    jmp @advance
@end:
    lda vs_nt               ; the rows of the nametables written: dirty
    lsr
    bcc :+
    ldx #$FFFF
    stx rt_rows
    stx rt_rows + 2
:   lsr
    bcc :+
    ldx #$FFFF
    stx rt_rows + 4
    stx rt_rows + 6
:
.ifndef RT_TEST
    lda f:rt_nmi_depth      ; (in the NES NMI handler: the NES's vblanks)
    beq @out
    lda f:rt_nmi_lost
    sec
    sbc vs_nmi0
    cmp vs_lost
    beq @out
    bcs @owe
@wait:                      ; fewer than the NES: the next vblank comes with
    lda f:rt_nmi_lost       ; the game's NMIs still off (meanwhile the rows'
    sec                     ; palettes, one row at a time: vblank.asm)
    sbc vs_nmi0
    cmp vs_lost
    bcs @out
    jsr pal_ahead
    bra @wait
@owe:                       ; more: the runs the NES would have done, owed
    sbc vs_lost
    rep #$20
    .a16
    and #$00FF
    tax
    sep #$20
    .a8
:   jsl rt_sound_owe
    dex
    bne :-
.endif
@out:
    plp
    rtl
.endproc

; vs_nes_t += A16 (NES cycles); vs_lost + 1 for each frame boundary passed
.proc nes_add
    .a16
    clc
    adc vs_nes_t
:   cmp #VS_FRAME
    bcc :+
    sbc #VS_FRAME
    inc vs_lost
    bra :-
:   sta vs_nes_t
    rts
.endproc

; emit, with a fast path for a command that stays in the tiles of one
; nametable with increment 1 (the state, vs_room and vs_x, kept from one
; command to the next): the unrolled loops straight away
.proc emit_fast
    .a8
    .i16
    rep #$20
    .a16
    lda vs_room
    bne @known
    lda rt_inc              ; the state from v
    dec
    bne @slow_far
    lda rt_v
    cmp #$3F00
    bcs @slow_far
    cmp #$2000
    bcc @slow_far
    and #$03FF
    cmp #$03C0
    bcc :+
    jmp @attr_state
@slow_far:
    jmp @slow
:   sta rt_off
    lda #$03C0
    sec
    sbc rt_off
    sta vs_room
    ldx #1
    lda rt_v
    and rt_ntmask
    beq :+
    ldx #2
    lda #$0400
:   ora rt_off
    asl
    sta vs_x
    txa
    sep #$20
    .a8
    tsb vs_nt
    rep #$20
    .a16
@known:
    lda vs_left
    cmp vs_room
    beq :+
    bcs @slow
:   bit vs_x                ; (bit 15: attribute bytes)
    bpl :+
    jmp @attrs
:   sta vs_k
    lda vs_room
    sec
    sbc vs_k
    sta vs_room
    lda rt_v
    clc
    adc vs_k
    sta rt_v
    ldx vs_x
    ldy vs_k
    sep #$20
    .a8
    lda vs_kind
    beq @run
    dec
    beq @seq
    rep #$21                ; literal
    .a16
    lda VS_PTR
    adc vs_src
    tay
    lda vs_src
    clc
    adc vs_k
    sta vs_src
    sep #$20
    .a8
    jsr fill_literal
    bra @done
@run:
    lda vs_val
    jsr fill_run
    bra @done
@seq:
    lda vs_val
    jsr fill_seq
    sta vs_val
@done:
    stx vs_x
    rts
@slow:
    .a16
    stz vs_room
    sep #$20
    .a8
    jmp emit
@attr_state:                ; attribute bytes: to RT_ATTR (row_palettes reads them;
    .a16                    ; the nametable's rows are all dirty at the end)
    sta rt_off
    lda #$0400
    sec
    sbc rt_off
    sta vs_room
    lda rt_off
    sec
    sbc #$03C0
    sta rt_off
    ldx #1
    lda rt_v
    and rt_ntmask
    beq :+
    ldx #2
    lda #$0040
:   ora rt_off
    ora #$8000
    sta vs_x
    txa
    sep #$20
    .a8
    tsb vs_nt
    rep #$20
    .a16
    jmp @known
@attrs:
    .a16
    sta vs_k
    lda vs_room
    sec
    sbc vs_k
    sta vs_room
    lda rt_v
    clc
    adc vs_k
    sta rt_v
    lda vs_x
    and #$7FFF
    tax
    ldy vs_k
    sep #$20
    .a8
:   phy
    jsr next_byte
    ply
    sta f:RT_ATTR,x
    inx
    dey
    bne :-
    rep #$20
    .a16
    txa
    ora #$8000
    sta vs_x
    sep #$20
    .a8
    rts
.endproc

; vs_left bytes of the command (vs_kind) to v on: runs of nametable tiles
; (v in $2000-$3EFF, not an attribute byte, increment 1) in a tight loop,
; any other byte by ppu_write_2007_slow
.proc emit
    .a8
    .i16
@again:
    ldx vs_left
    bne :+
    rts
:   rep #$20
    .a16
    lda rt_inc
    dec
    beq :+
    jmp @one
:
    lda rt_v
    cmp #$3F00
    bcc :+
    jmp @one
:
    cmp #$2000
    bcs :+
    jmp @one
:
    and #$03FF
    cmp #$03C0
    bcc :+
    jmp @attr
:
    sta rt_off
    lda #$03C0              ; tiles left in this nametable
    sec
    sbc rt_off
    cmp vs_left
    bcc :+
    lda vs_left
:   sta vs_k
    lda rt_v
    and rt_ntmask
    beq :+
    lda #$0400
:   ora rt_off
    asl
    tax                     ; the tilemap word
    lda rt_v
    and rt_ntmask
    sep #$20
    .a8
    beq :+
    lda #2
    bra :++
:   lda #1
:   tsb vs_nt
    ldy vs_k
    lda vs_kind
    beq @run
    dec
    beq @seq
    rep #$21                ; literal: k bytes from (zp_08) + vs_src
    .a16
    lda VS_PTR
    adc vs_src
    tay                     ; (absolute: the data bank is the caller's view)
    lda vs_src
    clc
    adc vs_k
    sta vs_src
    sep #$20
    .a8
    jsr fill_literal
    bra @moved
@run:
    lda vs_val
    jsr fill_run
    bra @moved
@seq:
    lda vs_val
    jsr fill_seq
    sta vs_val
@moved:
    rep #$21
    .a16
    lda rt_v                ; (k tiles: v stays below $3F00)
    adc vs_k
    sta rt_v
    lda vs_left
    sec
    sbc vs_k
    sta vs_left
    sep #$20
    .a8
    jmp @again
@attr:
    .a16                    ; an attribute byte: kept for row_palettes (the
    sec                     ; nametable's rows are all dirty at the end)
    sbc #$03C0
    sta rt_tmp
    ldy #1
    lda rt_v
    and rt_ntmask
    beq :+
    ldy #2
    lda #$0040
:   ora rt_tmp
    tax
    tya
    sep #$20
    .a8
    tsb vs_nt
    jsr next_byte
    sta f:RT_ATTR,x
    rep #$21
    .a16
    lda rt_v
    adc #1
    sta rt_v
    dec vs_left
    sep #$20
    .a8
    jmp @again
@one:
    .a16
    dec vs_left
    sep #$20
    .a8
    jsr next_byte
    jsl ppu_write_2007_slow
    jmp @again
.endproc

; emit's loops, unrolled 32 at a time (A 8 bits, index 16 bits): to the
; tilemap words from X, every other byte. fill_run: Y copies of A;
; fill_seq: Y bytes A, A + 1 ... (A: the next); fill_literal: vs_k bytes
; from Y (absolute, in the data bank)
.proc fill_run
    .a8
    .i16
@big:
    cpy #32
    bcs @dma
    jmp @tail
    ; 32 tiles or more: a DMA of the value from fill_bytes to WRAM (WMDATA),
    ; both bytes of each tilemap word (the high byte is row_palettes': the
    ; rows written are dirty), 128 tiles at most at a time (an NMI waits
    ; for a DMA: 2 KB of master cycles, 1.5 lines)
@dma:
    pha
    rep #$21
    .a16
    txa
    adc #.loword(RT_TILEMAP)
    sta f:WMADDL            ; (and WMADDM)
    lda 1,s
    and #$00FF
    clc
    adc #.loword(fill_bytes)
    sta f:A1T0L
    tya
    cmp #128
    bcc :+
    lda #128
:   sta vs_n
    asl
    sta f:DAS0L
    txa
    clc
    adc vs_n
    adc vs_n
    tax
    tya
    sec
    sbc vs_n
    tay
    sep #$20
    .a8
    lda #^RT_TILEMAP
    sta f:WMADDH
    lda #$08                ; A to B, a fixed source, one register
    sta f:DMAP0
    lda #<WMDATA
    sta f:BBAD0
    lda #^fill_bytes
    sta f:A1B0
    lda #$01
    sta f:MDMAEN
    pla
    jmp @big
@tail:
    cpy #0
    bne :+
    rts
:   pha
    rep #$21
    .a16
    sty vs_n
    txa
    adc vs_n
    adc vs_n
    tax                     ; X + 2k, from block 32 - k
    lda #32
    sec
    sbc vs_n
    asl
    asl
    adc #.loword(@blocks)
    sta vs_jmp
    sep #$20
    .a8
    pla
    jmp (vs_jmp)
@blocks:
.repeat 32, j
    sta f:RT_TILEMAP - 64 + 2 * j,x
.endrepeat
@done:
    rts
.endproc

.proc fill_seq
    .a8
    .i16
@loop:
    sta f:RT_TILEMAP,x
    inc a
    inx
    inx
    dey
    bne @loop
    rts
.endproc

.proc fill_literal
    .a8
    .i16
    phx
    ldx vs_k
    stx vs_n
    plx
@big:
    lda vs_n + 1
    bne :+
    lda vs_n
    cmp #32
    bcs :+
    jmp @tail
:
.repeat 32, j
    lda a:j,y
    sta f:RT_TILEMAP + 2 * j,x
.endrepeat
    rep #$21
    .a16
    txa
    adc #64
    tax
    tya
    clc
    adc #32
    tay
    lda vs_n
    sec
    sbc #32
    sta vs_n
    sep #$20
    .a8
    jmp @big
@tail:
    lda vs_n
    bne :+
    rts
:   rep #$21
    .a16
    txa
    adc vs_n
    adc vs_n
    tax                     ; X + 2k, Y + k - 32, from block 32 - k
    tya
    clc
    adc vs_n
    sec
    sbc #32
    tay
    lda #32
    sec
    sbc vs_n
    sta vs_jmp
    asl
    asl
    asl                     ; (7 bytes a block)
    sec
    sbc vs_jmp
    clc
    adc #.loword(@blocks)
    sta vs_jmp
    sep #$20
    .a8
    jmp (vs_jmp)
@blocks:
.repeat 32, j
    lda a:j,y
    sta f:RT_TILEMAP - 64 + 2 * j,x
.endrepeat
@done:
    rts
.endproc


; --- flush_ppu_queue (bank 30), native ------------------------------------------
; The game's PPU queue (ppu_queue, $0300: entry types 1-5, bank_1E.asm's
; flush_ppu_queue) written as the NES loop writes it: per entry PPUCTRL
; (ppu_ctrl_copy & $7B | the increment), PPUADDR twice, through the
; runtime's own entry points; the data bytes of an entry that stays in the
; tiles of one nametable (increment 1 along a row, or 32 down a column)
; straight into the tilemap shadow with its rows marked dirty once, any
; other byte through rt_ppu_write_2007. Returns Y (8 bits) at the queue's
; terminator, as the NES loop leaves it. The data bank is the game's view
; (the low RAM in it), D = 0
FQ          = $0300             ; src/ram.inc: ppu_queue
FQ_CTRL     = $FF               ; ppu_ctrl_copy
.segment "BSS"
fq_type:    .res 1
fq_kind:    .res 1              ; 0: fq_n copies of fq_val; 1: fq_n bytes from FQ + fq_src
fq_val:     .res 1
fq_n:       .res 2
fq_src:     .res 2
fq_y:       .res 2
fq_r:       .res 2              ; (the nametable's first byte of rt_rows)
fq_r1:      .res 2              ; (the last row)
fq_cnt:     .res 2
fq_last:    .res 2              ; (the last byte's offset in the nametable)
fq_chg:     .res 1              ; (palettes: bit 7, a byte changed; attributes: the columns changed)
fq_step:    .res 2
fq_end:     .res 2              ; (the string's end in FQ)
fq_edge:    .res 2              ; nonzero: VRAM has the string's tiles (edge.asm)
.import e_vc, e_alt, e_cur, e_sent, e_sent_row, e_sent_at   ; (edge.asm)
.segment "CODE"
fq_incs:    .byte $00, $04, $00, $00, $04   ; ppu_queue_increments

.proc rt_flush_queue
    php
    sep #$20
    rep #$10
    .a8
    .i16
    TLOG 27
    ldy #0
@entry:
    lda a:FQ,y
    bne :+
    TLOG 28
    plp
    .i8
    rtl
    .i16
:   sta fq_type
    rep #$20
    .a16
    and #$00FF
    tax
    sep #$20
    .a8
    lda z:FQ_CTRL
    and #$7B
    ora f:fq_incs - 1,x
    jsl rt_ppu_write_2000
    iny
    lda a:FQ + 1,y
    jsl rt_ppu_write_2006
    lda a:FQ,y
    jsl rt_ppu_write_2006
    iny
    iny
    lda fq_type
    cmp #3
    bcc @string
    beq @counted
    lda a:FQ,y              ; a run: count (0: 256), byte
    jsr count_n
    lda a:FQ + 1,y
    sta fq_val
    stz fq_kind
    iny
    iny
    jsr fq_put
    jmp @entry
@string:                    ; bytes until $FF
    sty fq_src
    ldx #0
:   lda a:FQ,y
    iny
    cmp #$FF
    beq :+
    inx
    bra :-
:   stx fq_n
    lda #1
    sta fq_kind
    jsr fq_put
    jmp @entry
@counted:                   ; a count, the bytes, then $FF (next entry) or a byte
    lda a:FQ,y              ; < $80, an address and the same again
    iny
    jsr count_n
    sty fq_src
    rep #$21
    .a16
    tya
    adc fq_n
    pha                     ; (past the bytes)
    sep #$20
    .a8
    lda #1
    sta fq_kind
    jsr fq_put
    ply
    iny
    lda a:FQ - 1,y
    bpl :+
    jmp @entry
:   lda a:FQ + 1,y
    jsl rt_ppu_write_2006
    lda a:FQ,y
    jsl rt_ppu_write_2006
    iny
    iny
    bra @counted
.endproc

; fq_n = A8 (0: 256)
.proc count_n
    .a8
    sta fq_n
    stz fq_n + 1
    cmp #0
    bne :+
    inc fq_n + 1
:   rts
.endproc

; fq_n bytes (fq_kind) to v on; Y kept
.proc fq_put
    .a8
    .i16
    sty fq_y
    rep #$20
    .a16
    stz fq_edge
    lda fq_n
    bne :+
    jmp @out
:   sta fq_cnt
    lda rt_v                ; in the tiles of one nametable all along?
    cmp #$3F00
    bcc :+
    jmp @palette
:
    cmp #$2000
    bcc @slow_far
    and #$03FF
    sta rt_off
    ldx rt_inc
    cpx #1
    beq @row
    lda fq_cnt              ; down: the last at + 32 (n - 1)
    dec a
    asl
    asl
    asl
    asl
    asl
    clc
    adc rt_off
    cmp #$03C0
    bcs @slow_far
    sta fq_last
    lda rt_off                  ; the map's 28 rows: edge.asm)
    eor e_vc
    and #$001F
    bne @down
    lda fq_cnt
    cmp #28
    beq :+
    inc e_alt
    bra @down
:   ldx e_sent                  ; the map's: VRAM has had it since it entered, rows
    beq @down                   ; and all? Then no row has to go
    cpx e_cur
    bne @down
    lda rt_v
    and rt_ntmask
    beq :+
    lda #$0400
:   ora rt_off
    cmp e_sent_at
    bne @down
    inc fq_edge
@down:
    lda #64
    sta fq_step
    bra @fast
@slow_far:
    jmp @slow
@row:
    lda rt_off
    cmp #$03C0
    bcc :+
    jmp @attr
:   clc
    adc fq_cnt
    dec a
    cmp #$03C0
    bcs @slow_far
    sta fq_last
    lda e_vc                    ; (the same, a row's string over it)
    sec
    sbc rt_off
    and #$001F
    cmp fq_cnt
    bcs :+
    inc e_alt
:
    lda #2
    sta fq_step
@fast:
    ldx #0
    lda rt_v
    and rt_ntmask
    beq :+
    ldx #4                  ; (the second nametable: rt_rows bytes 4-7)
    lda #$0400
:   stx fq_r
    ora rt_off
    asl
    tax                     ; the tilemap byte
    ldy fq_src
    lda fq_step
    cmp #2
    bne @loop               ; (down a column)
    tya                     ; along a row: the string's end in FQ
    clc
    adc fq_n
    sta fq_end
    sep #$20
    .a8
    lda fq_kind
    beq @row_run
@row_str:
    lda a:FQ,y
    sta f:RT_TILEMAP,x
    inx
    inx
    iny
    cpy fq_end
    bne @row_str
    bra @marks
@row_run:
    ldy fq_n
    lda fq_val
:   sta f:RT_TILEMAP,x
    inx
    inx
    dey
    bne :-
    bra @marks
@loop:
    .a16
    sep #$20
    .a8
    lda fq_kind
    beq :+
    lda a:FQ,y
    iny
    bra :++
:   lda fq_val
:   sta f:RT_TILEMAP,x
    rep #$21
    .a16
    txa
    adc fq_step
    tax
    dec fq_n
    bne @loop
@marks:
    rep #$20
    .a16
    lda fq_edge
    bne @advance
    lda rt_off              ; the rows from v's to the last byte's: dirty
    lsr
    lsr
    lsr
    lsr
    lsr
    tax
    lda fq_last
    lsr
    lsr
    lsr
    lsr
    lsr
    sta fq_r1
@mark:
    txa
    lsr
    lsr
    lsr
    ora fq_r
    tay
    phx
    txa
    and #$0007
    tax
    sep #$20
    .a8
    lda f:bits,x
    ora rt_rows,y
    sta rt_rows,y
    rep #$20
    .a16
    plx
    inx
    cpx fq_r1
    bcc @mark
    beq @mark
@advance:
    lda fq_cnt              ; v + n * the increment
    ldx rt_inc
    cpx #1
    beq :+
    asl
    asl
    asl
    asl
    asl
:   clc
    adc rt_v
    and #$3FFF
    sta rt_v
    bra @out
@slow:
    .a16
    ldy fq_src
    sep #$20
    .a8
@byte:
    lda fq_kind
    beq :+
    lda a:FQ,y
    iny
    bra :++
:   lda fq_val
:   ldx rt_v
    cpx #$3F00
    bcc :+
    jmp @pal
:   jsl rt_ppu_write_2007
@next:
    rep #$20
    .a16
    dec fq_n
    sep #$20
    .a8
    bne @byte
@out:
    sep #$20
    .a8
    ldy fq_y
    rts
@attr:                      ; attribute bytes with increment 1 that stay in the
    .a16                    ; nametable's attributes: to RT_ATTR, as nt_write does
    ldx rt_inc              ; them, and the rows of their blocks dirty once
    cpx #1
    beq :+
@to_slow:
    jmp @slow
:   clc
    adc fq_cnt
    dec a
    cmp #$0400
    bcs @to_slow
    sbc #$03C0 - 1          ; (C clear: the last byte's attribute index)
    lsr
    lsr
    lsr
    asl
    asl                     ; its block row * 4
    adc #4
    cmp #31
    bcc :+
    lda #30                 ; (rows 30, 31 do not exist)
:   sta fq_r1               ; the rows to mark: up to fq_r1 - 1
    lda rt_v
    and rt_ntmask
    beq :+
    lda #$0400
:   sta rt_phys
    lsr
    lsr
    lsr
    lsr                     ; $0400 -> $40
    sta fq_r
    lda rt_off
    sec
    sbc #$03C0
    ora fq_r
    tax                     ; RT_ATTR's index
    lda rt_off
    sec
    sbc #$03C0
    lsr
    lsr
    lsr
    asl
    asl
    sta fq_last             ; the first row to mark
    ldy fq_src
    sep #$20
    .a8
    stz fq_chg
@attr_byte:
    lda fq_kind
    beq :+
    lda a:FQ,y
    iny
    bra :++
:   lda fq_val
:   cmp f:RT_ATTR,x
    beq :+
    pha
    eor f:RT_ATTR,x
    sta fq_edge             ; (the bits that change: for a string of one byte)
    pla
    sta f:RT_ATTR,x
    phx                     ; (its column's bit: the columns that changed)
    txa
    and #$07
    tax
    lda f:bits,x
    tsb fq_chg
    plx
:   inx
    rep #$20
    .a16
    dec fq_n
    sep #$20
    .a8
    bne @attr_byte
    rep #$20
    .a16
    lda fq_chg              ; (the same bytes as before: no row changes)
    and #$00FF
    beq @attr_kept
    sep #$20
    .a8
    sta rt_col_bit          ; (the columns of every attribute row of the
    rep #$20                ; string: a column more is computed for nothing)
    .a16
    lda fq_cnt
    cmp #1
    bne @attr_rows
    jsr edge_attr
    bcs @attr_kept
@attr_rows:
    lda fq_last
:   jsr mark_row_col
    inc a
    cmp fq_r1
    bcc :-
@attr_kept:
    lda rt_v
    clc
    adc fq_cnt
    and #$3FFF
    sta rt_v
    jmp @out
@palette:                   ; bytes from FQ into the palette with increment 1, all
    .a16                    ; below $4000: as pal_write does them, in a tight loop
    ldx rt_inc
    cpx #1
    beq :+
@pal_slow:
    jmp @slow
:
    lda fq_kind
    and #$00FF
    beq @pal_slow               ; (a run)
    lda fq_cnt
    cmp #$0100
    bcs @pal_slow
    lda rt_v
    and #$001F
    tax                     ; the first byte's palette index
    lda fq_cnt
    clc
    adc rt_v
    cmp #$4001
    bcs @pal_slow
    and #$3FFF
    sta rt_v                ; (v after the bytes)
    ldy fq_src
    lda #0                  ; (B = 0: TAX of an 8-bit A gives the index)
    sep #$20
    .a8
    stz fq_chg
@pal_loop:
    phx
    lda f:pal_dst,x
    tax
    lda a:FQ,y
    iny
    and #$3F
    cmp rt_pal,x            ; (the same colour: nothing to convert or send)
    beq :+
    sta rt_pal,x
    lda #$80
    sta rt_pal_chg,x
    tsb fq_chg
:   plx
    inx
    cpx #32
    bcc :+
    ldx #0
:   dec fq_cnt
    bne @pal_loop
    lda fq_chg
    beq :+
    lda #1
    sta rt_pal_dirty
:   jmp @out
@pal:                       ; a palette byte (X = v): as ppu_write_2007_slow's
    .a8                     ; pal_write and advance, without the calls
    pha
    rep #$20
    .a16
    txa
    and #$001F
    bit #$0003
    bne :+
    and #$000F              ; $3F10/$3F14/$3F18/$3F1C are $3F00/$3F04/...
:   tax
    sep #$20
    .a8
    pla
    and #$3F
    cmp rt_pal,x
    beq :+
    sta rt_pal,x
    lda #1
    sta rt_pal_dirty
    sta rt_pal_chg,x
:   rep #$21
    .a16
    lda rt_v
    adc rt_inc
    and #$3FFF
    sta rt_v
    sep #$20
    .a8
    jmp @next
.endproc

; an attribute byte written (rows fq_last to fq_r1 - 1 of nametable rt_phys),
; bits fq_edge of it changed: C, and its rows' palettes only marked to be
; computed, when it is the map's for the column at the edge (the pair of
; columns from it), which VRAM has with its palettes (edge.asm): the rows do
; not have to go. The pair's second column is the one the window hides, until
; its turn at the edge. 16-bit A
.proc edge_attr
    .a16
    .i16
    ldx e_sent
    beq @no
    cpx e_cur
    bne @no
    lda e_vc                ; its attribute column
    lsr
    lsr
    and #$0007
    sta rt_tmp
    lda rt_off              ; ($03C0 + the byte: bits 0-2)
    and #$0007
    cmp rt_tmp
    bne @no
    lda e_vc
    and #$0002
    beq :+
    lda #$00CC ^ $0033
:   eor #$00CC              ; (the other pair's bits)
    and fq_edge
    and #$00FF
    bne @no
    lda rt_phys             ; its rows among those sent (28 from e_sent_row)
    beq :+
    lda #30
:   clc
    adc fq_last
    sec
    sbc e_sent_row
    bcs :+
    adc #60
:   cmp #28 - 3
    bcs @no
    lda fq_last             ; (4 rows, in one byte of rt_rows)
    lsr
    lsr
    lsr
    ldy rt_phys
    beq :+
    ora #4
:   tay
    lda rt_rows,y
    pha
    lda fq_last
:   jsr mark_row_col
    inc a
    cmp fq_r1
    bcc :-
    pla
    sep #$20
    .a8
    sta rt_rows,y
    rep #$20
    .a16
    sec
    rts
@no:
    clc
    rts
.endproc

; fill_run's DMA sources: byte n at fill_bytes + n
.segment "CODE2"                ; (no room in the runtime's bank)
fill_bytes:
.repeat 256, i
    .byte i
.endrepeat
.segment "CODE"

; palette RAM index -> rt_pal's (pal_write: $10, $14, $18, $1C are $00 ...)
pal_dst:
.repeat 32, i
  .if i >= 16 && (i & 3) = 0
    .byte i & $0F
  .else
    .byte i
  .endif
.endrepeat

; A8 = the command's next byte (vs_kind); Y not kept
.proc next_byte
    .a8
    .i16
    lda vs_kind
    beq @run
    dec
    beq @seq
    ldy vs_src
    lda (VS_PTR),y
    iny
    sty vs_src
    rts
@seq:
    lda vs_val
    inc vs_val
    rts
@run:
    lda vs_val
    rts
.endproc

.proc advance
    rep #$20
    .a16
    lda rt_v
    clc
    adc rt_inc
    and #$3FFF
    sta rt_v
    sep #$20
    .a8
    rts
.endproc

; palette RAM write: X = v, rt_val
.proc pal_write
    .a8
    .i16
    rep #$20
    .a16
    txa
    and #$001F
    bit #$0003
    bne :+
    and #$000F              ; $3F10/$3F14/$3F18/$3F1C are $3F00/$3F04/...
:   tax
    sep #$20
    .a8
    lda rt_val
    and #$3F
    cmp rt_pal,x            ; (the same colour: nothing to convert or send)
    beq :+
    sta rt_pal,x
    lda #1
    sta rt_pal_dirty
    sta rt_pal_chg,x
:   rts
.endproc

; the physical nametable of address X: rt_phys = 0 or $0400; A16 = X & $3FF
.proc nt_locate
    rep #$20
    .a16
    txa
    and rt_ntmask
    beq :+
    lda #$0400
:   sta rt_phys
    txa
    and #$03FF
    sta rt_off
    rts
.endproc

; nametable write: X = v ($2000-$3EFF), rt_val
.proc nt_write
    .i16
    jsr nt_locate
    .a16
    cmp #$03C0
    bcs @attr
    ; a tile: the low byte of its tilemap word
    clc
    adc rt_phys
    asl
    tax
    sep #$20
    .a8
    lda rt_val
    sta f:RT_TILEMAP,x      ; (its palette, the high byte, when the row goes to
    rep #$20                ; VRAM: vblank.asm, row_palettes)
    .a16
    lda rt_off
    lsr
    lsr
    lsr
    lsr
    lsr                     ; row
    jsr mark_row
    sep #$20
    .a8
    rts
@attr:
    .a16
    sec
    sbc #$03C0
    sta rt_tmp              ; attribute index 0-63
    lda rt_phys
    lsr
    lsr
    lsr
    lsr                     ; $0400 -> $40
    ora rt_tmp
    tax
    sep #$20
    .a8
    lda rt_val
    cmp f:RT_ATTR,x
    bne :+
    rts                     ; (the same: no row changes)
:   sta f:RT_ATTR,x
    ; its 4x4 tiles: rows (i >> 3) * 4 .. + 3, columns (i & 7) * 4 .. + 3
    rep #$20
    .a16
    lda rt_tmp
    and #$0038
    asl
    asl                     ; row * 32 * 4 / 8 ... = (i >> 3) * 4 * 32 = (i & $38) << 4
    asl
    asl
    sta rt_off
    lda rt_tmp
    and #$0007
    tax
    lda f:bits,x
    sep #$20
    .a8
    sta rt_col_bit          ; (its column's palettes)
    rep #$20
    .a16
    txa
    asl
    asl                     ; column
    ora rt_off
    sta rt_off              ; offset of the block's first tile
    lda #4                  ; its four rows dirty (their palettes when they go to
    sta rt_cnt              ; VRAM: vblank.asm, row_palettes)
@row:
    lda rt_off
    cmp #$03C0
    bcs @done               ; rows 30, 31 do not exist
    lsr
    lsr
    lsr
    lsr
    lsr
    jsr mark_row_col
    lda rt_off
    clc
    adc #32
    sta rt_off
    dec rt_cnt
    bne @row
@done:
    sep #$20
    .a8
    rts
.endproc

; A16 = tile offset in its nametable (row * 32 + column), rt_phys: returns
; A8 = (palette from the attribute byte) << 2, the tilemap word's high byte
.proc tile_palette
    .a16
    .i16
    phx
    pha
    ; attribute index: (row >> 2) * 8 + (column >> 2) = ((off >> 7) << 3) | ((off & 31) >> 2)
    and #$0380
    lsr
    lsr
    lsr
    lsr
    sta rt_tmp
    pla
    pha
    and #$001C
    lsr
    lsr
    ora rt_tmp
    sta rt_tmp
    lda rt_phys
    lsr
    lsr
    lsr
    lsr
    ora rt_tmp
    tax
    ; quadrant shift: ((row & 2) << 1) | (column & 2) = ((off >> 4) & 4) | (off & 2)
    pla
    pha
    lsr
    lsr
    lsr
    lsr
    and #$0004
    sta rt_tmp
    pla
    and #$0002
    ora rt_tmp
    tay
    sep #$20
    .a8
    lda f:RT_ATTR,x
    cpy #0
    beq @shifted
:   lsr
    dey
    bne :-
@shifted:
    and #$03
    asl
    asl
    plx
    rts
.endproc

; A16 = row 0-29 of the nametable rt_phys: marks it dirty (A16 kept 16 bits)
; as mark_row, and its palettes to be computed again for an attribute
; byte's column (rt_col_bit): a row whose palettes are right but for it gets
; only that column computed (one that has columns to compute gets it with
; them; one to compute whole stays so)
.proc mark_row_col
    .a16
    .i16
    phx
    phy
    pha
    and #$0007
    tax
    pla
    pha
    lsr
    lsr
    lsr
    ldy rt_phys
    beq :+
    ora #4
:   tay
    sep #$20
    .a8
    lda f:bits,x
    ora rt_rows,y
    sta rt_rows,y
    lda f:bits,x
    and rt_pal_ok,y
    beq @stale              ; (already to compute)
    eor rt_pal_ok,y
    sta rt_pal_ok,y
    rep #$20
    .a16
    jsr @index
    sep #$20
    .a8
    lda rt_col_bit
    sta rt_pal_col,x
    bra @out
@stale:
    rep #$20
    .a16
    jsr @index
    sep #$20
    .a8
    lda rt_pal_col,x
    beq @out                ; (the whole row)
    ora rt_col_bit
    sta rt_pal_col,x
@out:
    rep #$20
    .a16
    pla
    ply
    plx
    rts
@index:                     ; X = the row's rt_pal_col index
    lda 3,s
    ldx rt_phys
    beq :+
    ora #32
:   tax
    rts
.endproc

.proc mark_row
    .a16
    .i16
    phx
    phy
    pha
    and #$0007
    tax                     ; X = bit
    pla
    pha
    lsr
    lsr
    lsr                     ; byte of the nametable
    ldy rt_phys
    beq :+
    ora #4
:   tay                     ; Y = byte of rt_rows
    sep #$20
    .a8
    lda f:bits,x
    ora rt_rows,y
    sta rt_rows,y
    rep #$20
    .a16
    pla
    ply
    plx
    rts
.endproc

bits: .byte $01, $02, $04, $08, $10, $20, $40, $80
    .repeat 3       ; (rt_ppu_write_2007 indexes it by row)
    .byte $01, $02, $04, $08, $10, $20, $40, $80
    .endrepeat

; --- register reads ---------------------------------------------------------------
.proc rt_ppu_read_2002
    php                     ; (status: X, Y and the high byte of A kept)
    sep #$20
    .a8
    lda #$80                ; (bit 7 read and cleared in one instruction: an NMI
    trb rt_vbl              ; between a load and a clear set it for nothing, the
    bne :+                  ; game's vblank wait lost that vblank)
    lda #0
:   sta rt_ret
    stz rt_w
    plp
    lda rt_ret              ; A, N and Z as the NES load sets them (absolute:
    rtl                     ; any data bank $00-$3F/$80-$BF sees this RAM)
.endproc

.proc rt_ppu_read_2002_y
    php
    sep #$20
    .a8
    pha
    lda #$80                ; (read and cleared at once: rt_ppu_read_2002)
    trb rt_vbl
    bne :+
    lda #0
:   sta rt_ret
    stz rt_w
    pla
    plp
    ldy rt_ret
    rtl
.endproc

.ifndef RT_TEST
.segment "CODE2"
; rt_bands: t's bits from both PPUSCROLL writes of X: (X & 7) << 12 | (X & $F8) << 2 | X >> 3
bt_t:
.repeat 256, xv
    .word ((xv & 7) << 12) | ((xv & $F8) << 2) | (xv >> 3)
.endrepeat
; rt_bands' deferred values (bands_defer) into their records, if they are
; still to be written (bd_pend, this frame's): the values the bands' writes
; leave there (kind 1 at the band's line + 2: its nametable and fine X over
; the coarse X before it; at the next line: its nametable and X), from the
; state they read (BD_X, BD_NT). For what reads the records (a full build,
; the template's other entries). Registers and flags kept
.export rt_bands_flush
.proc rt_bands_flush
    php
    rep #$30
    .a16
    .i16
    pha
    phx
    phy
    phb
    lda f:bd_pend
    beq bf_oj
    lda #0
    sta f:bd_pend
    lda f:split_epoch
    cmp f:bd_epoch
    beq :+                  ; (another frame's: not wanted)
bf_oj:
    jmp bf_out
:
    sep #$20
    .a8
    lda #$7E                ; (RT_SPLITS absolute; the low WRAM there too)
    pha
    plb
    rep #$20
    .a16
    lda bc_xend
    sec
    sbc bc_x                ; the records * 4
    beq bf_oj
    lsr a
    tax                     ; the records * 2 (the bands * 4)
    lsr a
    lsr a
    clc
    adc bc_y0
    tay                     ; Y: the band after the last
    lda f:bf_entry - 4,x
    sta band_line           ; (scratch)
    ldx bc_xend             ; X: the record after the last
    sep #$20
    .a8
    jmp (band_line)         ; (in the low WRAM: bank 0's)
.repeat ::BD_MAX, k
    .ident(.sprintf("bf_%d", ::BD_MAX - 1 - k)):
    BD_BAND (::BD_MAX - 1 - k), .loword(RT_SPLITS) + 3, .loword(RT_SPLITS) + 7, .loword(RT_SPLITS) + 6, .loword(RT_SPLITS) + 2, 8
.endrepeat
bf_out:
    rep #$30
    plb
    ply
    plx
    pla
    plp
    rtl
bf_entry:
.repeat ::BD_MAX, n
    .word .loword(.ident(.sprintf("bf_%d", n))), 0
.endrepeat
.endproc

; tpl_apply's band entries (split.inc; A16, I16, data bank $7E, X = the
; template's signature): its TPL_BAND records' values into their HOFS (5
; bytes apart, at the buffer b_buf + the first one's offset), from the band
; state rt_bands kept when the frame's bands are the template's (the same
; records, first band and count), else from the records
.import b_buf
.export rt_tpl_bands
.proc rt_tpl_bands
    .a16
    .i16
    lda bd_pend
    beq bt_rj
    lda split_epoch
    cmp bd_epoch
    bne bt_rj
    lda bc_key
    cmp a:TPL_BAND + 2,x
    bne bt_rj
    lda bc_n
    cmp a:TPL_BAND,x
    beq bt_state
bt_rj:
    jmp bt_records
bt_state:                   ; from the band state
    lda a:TPL_BAND + 8,x
    sta band_line           ; (scratch: the first band's block)
    lda a:TPL_BAND + 6,x
    tay                     ; Y: the band after the last
    lda a:TPL_BAND + 4,x
    clc
    adc b_buf
    tax                     ; X: the entry after the last, from RT_HDMA_A
    sep #$20
    .a8
    jmp (band_line)         ; (in the low WRAM: bank 0's)
.repeat ::BD_MAX, k
    .ident(.sprintf("bt_%d", ::BD_MAX - 1 - k)):
    BD_BAND (::BD_MAX - 1 - k), .loword(RT_HDMA_A) + 1, .loword(RT_HDMA_A) + 6, .loword(RT_HDMA_A) + 5, .loword(RT_HDMA_A), 10
.endrepeat
    rep #$20
    .a16
    rtl
bt_records:
    .a16
    jsl rt_bands_flush      ; (if theirs are still deferred)
    lda a:TPL_BAND,x
    sta band_line           ; (scratch: the records left)
    lda a:TPL_BAND + 10,x
    clc
    adc b_buf
    pha
    lda a:TPL_BAND + 12,x
    tay
    plx
:   lda .loword(RT_SPLITS) + 2,y
    and #$03FF
    sta a:$0000,x
    iny
    iny
    iny
    iny
    inx
    inx
    inx
    inx
    inx
    dec band_line
    bne :-
    rtl
bt_entry:
.repeat ::BD_MAX, n
    .word .loword(.ident(.sprintf("bt_%d", n))), 0
.endrepeat
.endproc

; a full build (split.inc, before its records are copied): this frame's
; band records, if it has them (bk_n, bk_x0, bk_key, bk_y0). Registers and
; flags kept
.export rt_bands_keep
.proc rt_bands_keep
    php
    rep #$20
    .a16
    pha
    lda #0
    sta f:bk_n
    lda f:bc_epoch
    cmp f:split_epoch
    bne :+
    lda f:bc_n
    sta f:bk_n
    lda f:bc_x
    sta f:bk_x0
    lda f:bc_key
    sta f:bk_key
    lda f:bc_y0
    sta f:bk_y0
:   pla
    plp
    rtl
.endproc

; split.inc's tpl_band_run: this frame's band records (bk_n from bk_x0) as
; the template's band entries, the first one's at A (from the buffer; X =
; the signature, data bank $7E): TPL_BAND the records, the key (bc_key), the
; entry after the last from RT_HDMA_A less the buffer, the band after the
; last, the first band's block in rt_tpl_bands, the first entry, the first
; record
.export rt_tpl_band_set
.proc rt_tpl_band_set
    .a16
    .i16
    sta a:TPL_BAND + 10,x
    lda bk_x0
    sta a:TPL_BAND + 12,x
    lda bk_key
    sta a:TPL_BAND + 2,x
    lda bk_n
    sta a:TPL_BAND,x
    sta band_line           ; (scratch)
    asl a
    asl a
    clc
    adc band_line           ; the entries' bytes
    adc a:TPL_BAND + 10,x
    sec
    sbc #.loword(RT_HDMA_A)
    sta a:TPL_BAND + 4,x
    lda band_line
    lsr a
    clc
    adc bk_y0
    sta a:TPL_BAND + 6,x
    phx
    lda band_line
    asl a
    tax                     ; the bands * 4
    lda f:rt_tpl_bands::bt_entry - 4,x
    plx
    sta a:TPL_BAND + 8,x
    rtl
.endproc

; start_irq_splits' writes (bank 31, loc_1FF55D, the SNES build) after its
; $E000 + Y write (Y = irq_split_on, not 0) in one call: PPUSTATUS, PPUSCROLL
; 0 and 0, PPUSTATUS, $C000 = $FF, $C001, PPUADDR $00 $00 $10 $10 $00 $00
; $10 $10 $00 $00, $C000 = A (irq_first_line), $C001. When each of them
; would go its fast way (no split: no records; the IRQ registers'
; IRQ_FAST conditions), the PPUADDR writes' APU polls and the
; state they leave: t and v 0, the toggle 0, fine X 0, the vblank flag read
; and cleared, the counter's latch A and its reload asked (the MMC3 model
; clocks by lines, not by A12). Z set: done (C, V kept); Z clear: nothing
; done, the caller makes the writes
.export rt_start_splits
.proc rt_start_splits
    php
    sep #$30
    .a8
    .i8
    pha
    lda a:rt_split_on
    bne @no
    lda f:rt_in_irq
    bmi @fast
    lda f:rt_nmi_writes     ; (IRQ_FAST: the NES NMI handler's vblank part, the
    bpl @no                 ; timer off, the frame not begun)
    lda f:rt_nmitimen
    and #$20
    bne @no
    lda f:irq_clk + 1
    inc a
    bne @no
    lda f:irq_clk
    cmp #$FE
    bne @no
@fast:
    lda f:apu_chunk         ; (the PPUADDR writes' polls: none when no packet is
    ora f:apu_queued        ; on its way)
    beq :++
    ldx #10
:   jsr fs_poll
    dex
    bne :-
:
    pla
    sta f:rt_irq_latch
    lda #1
    sta f:rt_irq_reload
    lda #0
    sta f:irq_cnt
    lda #$80
    trb a:rt_vbl
    stz a:rt_ret
    stz a:rt_w
    stz a:rt_fine_x
    stz a:rt_val
    rep #$20
    .a16
    stz a:rt_t
    stz a:rt_v
    stz a:rt_split_val
    stz a:rt_tmp
    plp
    sep #$02                ; (Z)
    rtl
@no:
    .a8
    pla
    plp
    rep #$02
    rtl
.endproc

; the NES NMI handler's first PPU writes in one call (bank 31, the SNES
; build): disable_nmi_and_rendering. When none of the writes
; would keep a record (no split, not in the game's IRQ handler: no site),
; the runtime's state as the writes leave it, through the same steps without
; the stubs and the entry points' work (fs_2006 with its APU poll; PPUCTRL by rt_ppu_write_2000). (set_scroll the same way: one
; picture fewer in S/stagecmp's stage 2, a lag frame of the overclocked run
; at logic frame 1654 from the NMI handler's shorter prologue; left out.) Z set: done
; (C, V kept); Z clear: nothing done, the caller makes the writes
G_MASK     = $00FE              ; (src/ram.inc)
G_CTRL     = $00FF

; C clear: the fast way (A 8 bits)
.proc fs_ok
    .a8
    lda a:rt_split_on
    bne @no
    lda f:rt_in_irq
    bmi @no
    clc
    rts
@no:
    sec
    rts
.endproc

fs_yes:
    plp
    sep #$02                ; (Z)
    rtl
fs_no:
    plp
    rep #$02
    rtl

; disable_nmi_and_rendering: PPUCTRL ppu_ctrl_copy & $7F, PPUADDR 0 0,
; PPUMASK ppu_mask_copy & $E7
.export rt_disable_nmi_rendering
.proc rt_disable_nmi_rendering
    php
    sei
    sep #$20
    .a8
    jsr fs_ok
    bcs fs_no
    lda a:G_CTRL
    and #$7F
    jsl rt_ppu_write_2000
    lda #$00
    jsr fs_2006
    lda #$00
    jsr fs_2006
    lda a:G_MASK
    and #$E7
    sta a:rt_mask           ; (rt_ppu_write_2001 with no split)
    bra fs_yes
.endproc

; APU_POLL (A 8 bits; X, Y kept)
.proc fs_poll
    .a8
    lda f:apu_chunk
    ora f:apu_queued
    beq :+
    jsl rt_apu_poll
:   rts
.endproc

; rt_ppu_write_2006 with no split (A 8 bits: the value)
.proc fs_2006
    .a8
    pha
    jsr fs_poll
    pla
    sta a:rt_val
    lda a:rt_w
    bne @second
    lda a:rt_val
    and #$3F
    sta a:rt_t + 1
    lda #1
    sta a:rt_w
    rts
@second:
    lda a:rt_val
    sta a:rt_t
    stz a:rt_w
    rep #$20
    .a16
    lda a:rt_t
    sta a:rt_v
    sta a:rt_split_val
    sep #$20
    .a8
    rts
.endproc

.segment "CODE"
.endif

.proc status
    .a8
    lda #$80                ; (read and cleared at once: rt_ppu_read_2002)
    trb rt_vbl
    bne :+
    lda #0
:   sta rt_ret
    stz rt_w
    rts
.endproc

.proc rt_ppu_read_2007
    ENTER
    ldx rt_v
    cpx #$3F00
    bcs @palette
    lda rt_readbuf
    sta rt_ret
    jsr peek                ; A8 = the byte at X
    sta rt_readbuf
    bra @done
@palette:
    rep #$20
    .a16
    txa
    and #$001F
    bit #$0003
    bne :+
    and #$000F
:   tax
    sep #$20
    .a8
    lda rt_pal,x
    sta rt_ret
    rep #$20
    .a16
    lda rt_v
    and #$2FFF              ; the buffer gets the nametable byte underneath
    tax
    sep #$20
    .a8
    jsr peek
    sta rt_readbuf
@done:
    jsr advance
    rep #$30
    ply
    plx
    pla
    plp
    lda rt_ret
    rtl
.endproc

; A8 = the byte of PPU address X (below $3F00): CHR ROM through R0-R5, or a nametable
.proc peek
    .a8
    .i16
    cpx #$2000
    bcs @nt
    ; window w = X >> 10: R0 (w 0, 1), R1 (2, 3), R2-R5 (4-7)
    rep #$20
    .a16
    txa
    xba
    lsr
    lsr
    and #$0007
    tay
    sep #$20
    .a8
    cpy #4
    bcs @spr
    tya
    and #$01
    sta rt_tmp
    tya
    lsr
    tay
    lda rt_chr,y
    and #$FE
    ora rt_tmp
    bra @bank
@spr:
    lda rt_chr - 2,y
@bank:
    ; long address of the bank's 2bpp data: rt_chr_bg + 3 * bank
    rep #$20
    .a16
    and #$00FF
    sta rt_tmp
    asl
    adc rt_tmp
    phx
    tax                     ; X = 3 * bank, into rt_chr_bg
    ply                     ; Y = the PPU address
    ; offset in 2bpp: tile * 16 + row * 2 + plane, from o = X & $3FF:
    ; tile = o >> 4, row = o & 7, plane = (o >> 3) & 1
    tya
    and #$03F0
    sta rt_tmp
    tya
    and #$0007
    asl
    ora rt_tmp
    sta rt_tmp
    tya
    lsr
    lsr
    lsr
    and #$0001
    ora rt_tmp
    clc
    adc f:rt_chr_bg,x       ; + the bank's address (low 16 bits; a bank never crosses 64 KB)
    tay
    sep #$20
    .a8
    phb
    lda f:rt_chr_bg + 2,x
    pha
    plb
    lda a:$0000,y
    plb
    rts
@nt:
    jsr nt_locate
    .a16
    cmp #$03C0
    bcs @attr
    clc
    adc rt_phys
    asl
    tax
    sep #$20
    .a8
    lda f:RT_TILEMAP,x
    rts
@attr:
    .a16
    sec
    sbc #$03C0
    sta rt_tmp
    lda rt_phys
    lsr
    lsr
    lsr
    lsr
    ora rt_tmp
    tax
    sep #$20
    .a8
    lda f:RT_ATTR,x
    rts
.endproc

; --- mid-frame writes ---------------------------------------------------------------

; The writes that follow come from the splits and take effect at NES line A
; (the IRQ replay, or the test player, says which). The first call of a
; frame keeps the frame-start state for split.asm; rt_frame_end ends it.
.proc rt_split_line_late
    php
    sep #$20
    pha
    lda #1
    bra split_line_common
.endproc

.proc rt_split_line
    php
    sep #$20
    pha
    lda #0
.endproc
.proc split_line_common
    sta f:rt_split_late
    pla
    rep #$10
    .a8
    .i16
    sta rt_split_cur
    lda rt_split_on
    bne @done
    lda #1
    sta rt_split_on
    phx
    ldx #0
    stx rt_split_count
    stx rt_split_hash
.ifndef RT_TEST
    rep #$20
    .a16
    inc split_epoch         ; (rt_bands)
    sep #$20
    .a8
.endif
    lda rt_t
    sta rt_split_start
    lda rt_t + 1
    sta rt_split_start + 1
    lda rt_fine_x
    sta rt_split_start + 2
    lda rt_mask
    sta rt_split_start + 3
    sta rt_split_masks
    lda rt_mirror
    sta rt_split_start + 4
:   lda rt_chr,x
    sta rt_split_start + 5,x
    inx
    cpx #6
    bne :-
    plx
@done:
    plp
    rtl
.endproc

; kind 1: the horizontal scroll from t and fine X, if in a split
.proc split_hscroll
    .a8
    .i16
    lda rt_split_on
    beq @done
    rep #$20
    .a16
    lda rt_t                ; coarse X * 8 + fine X, + 256 for nametable bit 0
    and #$001F
    asl
    asl
    asl
    sta rt_split_val
    lda rt_t
    and #$0400
    beq :+
    lda #$0100
:   ora rt_split_val
    sta rt_split_val
    sep #$20
    .a8
    lda rt_fine_x
    ora rt_split_val
    sta rt_split_val
    lda #1
    jsr split_rec
@done:
    rts
.endproc

; rt_bands, rt_wave: their records in the hash as the record count and the
; line of the first (16-bit A)
.proc hash_count
    .a16
    lda rt_split_count
    xba
    ora band_first
    jmp hash_word
.endproc

; rt_split_hash = rotated left + A (16-bit A, kept): the records' shape
.proc hash_word
    .a16
    pha
    lda rt_split_hash
    asl
    adc #0
    clc
    adc 1,s
    sta rt_split_hash
    pla
    rts
.endproc

; appends a record (line, kind A, rt_split_val) if in a split
.proc split_rec
    .a8
    .i16
    pha
    lda rt_split_on
    beq @out
    lda hud_frame
    bne @out
    lda rt_split_cur        ; below the SNES picture (NES line 230 on): no scroll
    cmp #230                ; or CHR record (nothing to draw; the mask and the
    bcc @rec                ; mirroring are kept)
    lda 1,s
    cmp #3
    beq @rec
    cmp #5
    beq @rec
@out:
    pla
    rts
@rec:
    phx
    rep #$20
    .a16
    lda rt_split_count
    cmp #512
    bcs @full
    inc rt_split_count
    asl
    asl
    tax
    lda rt_split_val
    sta f:RT_SPLITS + 2,x
    sep #$20
    .a8
    lda rt_split_cur
    xba
    lda 3,s                 ; the kind
    xba
    rep #$20
    .a16
    sta f:RT_SPLITS,x       ; line, kind
    ; the shape's hash (split.inc, tpl_check; hash_word inline): the key as
    ; tpl_rec_key makes it (kind 2 without fine X), the value but for kinds
    ; 1 and 6 (patched)
    pha
    and #$0700
    cmp #$0200
    bne :+
    lda 1,s
    and #$8FFF
    sta 1,s
    lda #$0200
:   tax                     ; (X: the kind)
    lda rt_split_hash
    asl
    adc #0
    clc
    adc 1,s
    cpx #$0100
    beq :+
    cpx #$0600
    beq :+
    asl
    adc #0
    clc
    adc rt_split_val
:   sta rt_split_hash
    pla
@full:
    sep #$20
    .a8
    plx
    pla
    rts
.endproc

; --- MMC3 ---------------------------------------------------------------------------
.proc rt_mmc3_select
    php
    sep #$20
    .a8
    sta rt_bank_select
    plp
    rtl
.endproc

.proc rt_mmc3_data_x
    ENTER
    txa
    bra mmc3_data
.endproc

.proc rt_mmc3_data_y
    ENTER
    tya
    bra mmc3_data
.endproc

.proc rt_mmc3_data
    ENTER
.endproc
; (the three entries share this frame: P, A, X, Y pushed, the JSL's return
; address at 8,s, its bank at 10,s)
.proc mmc3_data
    sta rt_val
    APU_POLL
    rep #$20
    .a16
    lda rt_bank_select
    and #$0007
    tax
    sep #$20
    .a8
    cpx #6
    bcs @prg
    lda rt_val
    cmp rt_chr,x
    beq @done
    sta rt_chr,x
    stx rt_split_val        ; kind 4: register, value
    sta rt_split_val + 1
    lda #4
    jsr split_rec
    lda f:bits,x
    ora rt_chr_dirty
    sta rt_chr_dirty
@done:
    LEAVE
@prg:
    lda rt_views_on
    bne @switch
    lda rt_val
    sta rt_prg - 6,x
    LEAVE
@switch:
    .a8
    .i16
    lda rt_val              ; the same bank again (the game remaps often): nothing
    cmp rt_prg - 6,x
    bne :+
    LEAVE
:   .a8
    .i16
    ; (the register, the view and the return bank change together: an NMI
    ; meanwhile, in the runtime, leaves the NES NMI handler for after, nmi.asm)
    lda rt_val
    sta rt_prg - 6,x
    ; the view of R7 ($A000) and R6 ($C000): the code goes on at the same
    ; address in that view (the caller is in a fixed bank, the same in all
    ; views, or in the window that does not change), data bank with it
view_tail:                  ; (rt_map_pair: R6 and R7 set, the NMI held off)
    rep #$20
    .a16
    lda rt_prg + 1          ; R7 * 32 + R6
    and #$001F
    xba
    lsr
    lsr
    lsr
    sta rt_tmp
    lda rt_prg
    and #$001F
    ora rt_tmp
    tax
    sep #$20
    .a8
    lda f:rt_view_table,x
    sta rt_tmp              ; (for the log)
    and #$7F
    ora #$80
    cmp rt_view_bank
    bne :+
    LEAVE
:   .a8
    .i16
    sta rt_view_bank
.ifdef VIEW_LOG
    ; (a log of the last 64 switches for debugging: RT_VIEW_LOG; make
    ; snes RT_FLAGS=-DVIEW_LOG)
    pha
    lda rt_vlog
    rep #$20
    .a16
    and #$00FC
    tax
    sep #$20
    .a8
    lda 13,s                ; (A pushed: the frame is one byte deeper) the stub's
    sta f:RT_VIEW_LOG,x     ; caller: its JSR's return address, beyond the JSL's
    lda 14,s                ; and the stub's PHP
    sta f:RT_VIEW_LOG + 1,x
    lda 11,s
    sta f:RT_VIEW_LOG + 2,x
    lda rt_tmp              ; the view table's byte: bit 7 for an unseen pair
    sta f:RT_VIEW_LOG + 3,x
    lda rt_vlog
    clc
    adc #4
    sta rt_vlog
    pla
.endif
    sta 10,s                ; the return bank
    pha
    plb                     ; the data bank
    LEAVE
.endproc

.ifndef RT_TEST
;  irq_story_chr's splits (src/bank_1F.asm, the SNES build): A = 0, R0-R5
; from ram_0388-ram_038D (the picture's banks), 1: R0-R5 $FE (the text);
; each at the line of its site in snes/irq_sites.inc (irq_cur + 2 or 3,
; not late), as six rt_mmc3_data_irq calls would set them
story_delta: .byte 2, 2, 3, 3, 3, 3, 2, 2, 2, 3, 3, 3
.proc rt_story_chr
    php
    rep #$30
    pha
    phx
    phy
    sep #$20
    .a8
    lda f:apu_chunk             ; (APU_POLL)
    ora f:apu_queued
    beq :+
    jsl rt_apu_poll
:   ldx #0
@reg:
    lda 5,s                     ; (A)
    beq :+
    lda #$FE
    bra :++
:   lda f:$000388,x
:   sta rt_val
    lda 5,s
    beq :+
    txa
    clc
    adc #6
    bra :++
:   txa
:   rep #$20
    .a16
    and #$00FF
    phx
    tax
    lda f:story_delta,x
    plx
    and #$00FF
    clc
    adc f:irq_cur
    cmp #240
    bcc :+
    lda #240
:   tay
    sep #$20
    .a8
    jsr chr_rec
    inx
    cpx #6
    bne @reg
    rep #$30
    ply
    plx
    pla
    plp
    rtl
.endproc

; register X (0-5) gets rt_val from NES line Y (8-bit A): rt_split_line,
; mmc3_data and split_rec for a CHR register, not late
.proc chr_rec
    .a8
    .i16
    lda rt_split_on
    bne :+
    tya
    jsl rt_split_line           ; (the frame-start state)
:   tya
    sta rt_split_cur
    lda #0
    sta f:rt_split_late
    lda rt_val
    cmp rt_chr,x
    beq @done
    sta rt_chr,x
    lda f:bits,x
    ora rt_chr_dirty
    sta rt_chr_dirty
    lda hud_frame
    bne @done
    cpy #230
    bcs @done
    rep #$20
    .a16
    lda rt_split_count
    cmp #512
    bcs @done16
    inc rt_split_count
    asl
    asl
    phx
    tax
    tya
    and #$00FF
    ora #$0400
    sta f:RT_SPLITS,x           ; line, kind 4
    pha
    lda rt_val - 1
    and #$FF00
    ora 3,s                     ; register, value
    sta f:RT_SPLITS + 2,x
    plx
    pha
    lda rt_split_hash           ; hash_word of both
    asl
    adc #0
    stx chr_site
    clc
    adc chr_site
    asl
    adc #0
    clc
    adc 1,s
    sta rt_split_hash
    pla
    plx
@done16:
    sep #$20
    .a8
@done:
    rts
.endproc

; the CHR writes of the game's IRQ handler (src/hw.inc, HW_STUB_SITE_CHR):
; rt_site and rt_mmc3_data in one call. The site's line from RT_SITE_HASH as
; rt_site finds it; a CHR register (R0-R5) set in a split above the
; picture's end is recorded here (split_rec's record and hash), anything
; else goes through rt_split_line and mmc3_data as before
.proc rt_mmc3_data_x_irq
    ENTER
    txa
    bra mmc3_data_irq
.endproc

.proc rt_mmc3_data_y_irq
    ENTER
    tya
    bra mmc3_data_irq
.endproc

.proc rt_mmc3_data_irq
    ENTER
.endproc
.proc mmc3_data_irq            ; (the frame of mmc3_data; the stub's JSR return at 12,s)
    .a8
    .i16
    sta rt_val
    lda f:apu_chunk             ; (APU_POLL: A is free here)
    ora f:apu_queued
    beq :+
    jsl rt_apu_poll
:   rep #$20
    .a16
    lda 12,s                    ; the site (irq.asm, site_line: rt_split_cur,
    jsr site_line               ; rt_split_late)
    .a8
    rep #$20
    .a16
    and #$00FF
    tay                         ; (Y: the line)
    sep #$20
    .a8
    lda rt_split_on             ; the common case: in a split, above line 230,
    beq @to_slow                ; no status bar, R0-R5
    lda hud_frame
    bne @to_slow
    cpy #230
    bcs @to_slow
    lda rt_bank_select
    and #$07
    cmp #6
    bcc @fast
@to_slow:
    jmp @slow
@fast:
    rep #$20
    .a16
    lda rt_bank_select
    and #$0007
    tax
    sep #$20
    .a8
    lda rt_val
    cmp rt_chr,x
    beq @done
    sta rt_chr,x
    lda f:bits,x
    ora rt_chr_dirty
    sta rt_chr_dirty
    rep #$20                    ; the record (split_rec): line, kind 4; register, value
    .a16
    lda rt_split_count
    cmp #512
    bcs @done
    inc rt_split_count
    asl
    asl
    phx
    tax
    tya
    and #$00FF
    ora #$0400
    sta f:RT_SPLITS,x
    pha                         ; (the key for the hash)
    lda rt_val - 1              ; (value in the high byte)
    and #$FF00
    ora 3,s                     ; register
    sta f:RT_SPLITS + 2,x
    plx                         ; the key
    pha                         ; the value word
    lda rt_split_hash           ; hash_word: rotate left, add (the key, the value)
    asl
    adc #0
    stx chr_site
    clc
    adc chr_site
    asl
    adc #0
    clc
    adc 1,s
    sta rt_split_hash
    pla
    plx
@done:
    LEAVE
@slow:
    .a8
    tya                         ; (rt_site's call)
    ldx rt_split_late - 1       ; (the late flag)
    cpx #$0100
    bcs :+
    jsl rt_split_line
    bra :++
:   jsl rt_split_line_late
:   lda rt_val
    jmp mmc3_data
.endproc
.endif

; the game's map_bank_pair / pop_bank_pair in one call (src/bank_1F.asm,
; hw_map_pair): A = the bank for R7 ($A000), A + 1 for R6 ($C000), the bank
; select left on R6; one view switch, never through a pair the views lack
.export rt_map_pair
.proc rt_map_pair
    php
    APU_POLL
    rep #$30
    phx
    pha
    sep #$20
    .a8
    .i16
    xba
    lda #$46                ; the bank select left on R6
    sta rt_bank_select
    xba
    cmp rt_prg + 1
    bne :+
    inc a
    cmp rt_prg
    beq @out                ; (the pair mapped already)
    dec a
:   sta rt_prg + 1
    inc a
    sta rt_prg
    lda rt_views_on
    beq @out
    rep #$20
    .a16
    lda rt_prg + 1          ; R7 * 32 + R6
    and #$001F
    xba
    lsr
    lsr
    lsr
    sta rt_tmp
    lda rt_prg
    and #$001F
    ora rt_tmp
    tax
    sep #$20
    .a8
    lda f:rt_view_table,x
    and #$7F
    ora #$80
    cmp rt_view_bank
    beq @out
    sta rt_view_bank
    sta 8,s                 ; the return bank (above P, X, A)
    pha
    plb                     ; the data bank
@out:
    rep #$30
    pla
    plx
    plp
    rtl
.endproc

; --- the status bar (docs/snes-native.md 3) ------------------------------------
; The status bar is BG2 (mode 0), a second view of the two nametables: its
; scroll points at the HUD's rows (hud_vram_addr) with horizontal mirroring,
; as the NES's split does, and TM shows it instead of BG1 from the split's
; line. irq_status_bar's three splits (status_bar_batch, src/bank_1F.asm)
; leave one record each (kind 7: value the HUD's address, then 1, then 2),
; after rt_irq_mark has set their line; split.inc turns them into the CHR
; sets of the HUD's bands, the OBJ set $FE below and the TM change; their
; own PPU writes keep no records (hud_frame).

; split 1: A (16) = hud_vram_addr. The status bar's line is the same in
; every stage (NES line 190, 189 in stage 3): a line out of HUD_MIN-HUD_MAX
; (the IRQ model off in a lagging frame: the status bar drawn 40-55 lines
; too high was reported on 917a371) takes the last good one, and the two
; other splits move with it
HUD_MIN = 186
HUD_MAX = 196
.proc rt_hud
    ENTER
    stz hud_shift
    lda rt_split_cur
    cmp #HUD_MIN
    bcc @off
    cmp #HUD_MAX + 1
    bcs @off
    sta hud_line
    bra @line
@off:
    lda hud_line
    beq @line               ; (none yet)
    sec
    sbc rt_split_cur
    sta hud_shift
    lda hud_line
    sta rt_split_cur
@line:
    rep #$20
    .a16
    lda 5,s                 ; (A as entered)
    and #$3FFF
    sta rt_split_val
    sta rt_v
    and #$7FE0              ; (the PPUSCROLL write of 0: coarse X 0)
    sta rt_t
    ; BG2's vertical scroll: the nametable's row and fine Y the address
    ; gives, at the split's line, as split.inc's SPLIT_VADJ (SNES line + 1
    ; shows BG line VOFS + 1)
    lda rt_v
    and #$0800              ; (horizontal mirroring: the lower nametable)
    lsr
    lsr
    lsr                     ; 256
    sta rt_hud_vofs
    lda rt_v
    and #$03E0
    lsr
    lsr                     ; coarse Y * 8
    clc
    adc rt_hud_vofs
    sta rt_hud_vofs
    lda rt_v
    xba
    lsr
    lsr
    lsr
    lsr
    and #$0007              ; fine Y
    clc
    adc rt_hud_vofs
    clc
    adc #SPLIT_VADJ_HUD
    sta rt_hud_vofs
    lda rt_split_cur        ; - the line
    and #$00FF
    eor #$FFFF
    sec
    adc rt_hud_vofs
    and #$03FF
    sta rt_hud_vofs
    sep #$20
    .a8
    lda #7
    jsr split_rec
    lda #1
    sta hud_frame
    sta rt_w
    sta rt_mirror
    stz rt_fine_x
    ldy #$0800
    sty rt_ntmask
    lda #$FE
    ldx #5
:   sta rt_chr,x
    dex
    bpl :-
    LEAVE
.endproc
SPLIT_VADJ_HUD = 5

; split 2 (the HUD's letters: R0/R1 $F0/$F2) and 3 (R0/R1 $FE)
.proc rt_hud2
    ENTER
    lda #$F0
    sta rt_chr
    lda #$F2
    sta rt_chr + 1
    ldx #1
    bra hud_rec
.endproc

.proc rt_hud3
    ENTER
    lda #$FE
    sta rt_chr
    sta rt_chr + 1
    ldx #2
.endproc
.proc hud_rec
    lda rt_split_cur        ; (with split 1, if it moved)
    clc
    adc hud_shift
    sta rt_split_cur
    stx rt_split_val
    stz hud_frame
    lda #7
    jsr split_rec
    lda #1
    sta hud_frame
    LEAVE
.endproc

.proc rt_mmc3_mirror
    ENTER
    and #$01
    sta rt_mirror
    sta rt_split_val
    lda #5
    jsr split_rec
    ldy #$0400
    lda rt_mirror
    beq :+
    ldy #$0800
:   sty rt_ntmask
    LEAVE
.endproc
