; split.inc -- the picture of a frame as HDMA tables (docs/snes-port.md 3.4,
; 3.6), included by vblank.asm. Called from rt_frame_end.
;
; The state at the start of the frame (rt_split_start, kept by the first
; rt_split_line of the frame; the current state if there was none) and the
; frame's mid-frame records (RT_SPLITS: NES line, kind, value; ppu.asm) are
; replayed line by line into five HDMA channels:
;
;   3  BG1HOFS, BG1VOFS (mode 3)   horizontal: t's coarse X, fine X and
;                                  nametable bit; vertical: the line's row of
;                                  the nametables, from where v was set
;                                  (pre-render line, or a $2006 write) and
;                                  the lines since, with the NES's wrap after
;                                  row 29 (240 lines: the SNES tilemaps are
;                                  256 high, so the scroll jumps 16 there) and
;                                  after row 31 (no nametable switch)
;   4  BG1SC                       the mirroring: 64x32 or 32x64
;   5  BG12NBA                     the BG CHR image of the line's R0, R1
;   6  OBSEL                       the OBJ CHR image of the line's R2-R5
;   7  TM                          PPUMASK bits 3, 4 (rendering off: backdrop)
;
; SNES line s shows NES line s + 6 (the 224-line crop). A record's line is
; the NES line it takes effect at; before line 6 it sets the first value.
;
; CHR images: every set of R0, R1 (BG) or R2-R5 (OBJ) the frame uses needs
; its own image in VRAM: 5 BG images ($2000, $6000, $A000, $C000, $E000) and
; 3 OBJ images ($0000, $4000, $8000) are kept with what they hold; a set
; takes the image that holds most of it, and only its missing 2 KB blocks
; are loaded (within the budget). The status bar's banks stay in their
; image, so a frame with the HUD costs no CHR transfer unless the
; playfield's banks change.

SPLIT_VADJ = 5              ; VOFS = row - NES line + 6 - 1 (the SNES BG starts a line late)
SNES_LINES = 224

CH_SCROLL  = 0              ; channel table offsets in an HDMA buffer
CH_BG1SC   = $500
CH_NBA     = $700
CH_OBSEL   = $900
CH_TM      = $B00

.segment "BSS"
b_hx:       .res 2
b_y0:       .res 2
b_lbase:    .res 2
b_wrap:     .res 2
b_mask:     .res 1
b_mirror:   .res 1
b_hud:      .res 1          ; bit 7: below the status bar's split (BG2 for BG1)
tpl_hash:   .res 4          ; each buffer's records' shape hash (tpl_check)
b_chr:      .res 6
b_rec:      .res 2          ; offset of the next record
b_left:     .res 2          ; records left
b_line:     .res 2          ; NES line of the record
b_buf:      .res 2          ; .loword of the HDMA buffer being built
hdma_front: .res 2          ; .loword of the buffer HDMA reads
ch_start:   .res 10         ; per channel: SNES line its pending entry starts at
ch_ptr:     .res 10         ; per channel: offset of the next table byte
ch_data:    .res 20         ; per channel: pending data (4 bytes)
ch_new:     .res 4          ; the data being set
n_bg:       .res 2
n_obj:      .res 2
bg_cfg:     .res 16         ; up to 8 BG sets: R0 & $FE, R1 & $FE
obj_cfg:    .res 32         ; up to 8 OBJ sets: R2-R5
cfg_slot:   .res 16         ; BG sets' images (0-4), then OBJ sets' (8-15)
bg_slot:    .res 10         ; what each BG image holds (2 blocks)
obj_slot:   .res 12         ; what each OBJ image holds (4 blocks)
slot_used:  .res 8
b_tmp:      .res 4
sp_x:       .res 2
we_lines:   .res 2
we_ch:      .res 2
best:       .res 2
chr_pend:   .res 1          ; bit 0: BG set changed, bit 1: OBJ set changed (emitted at the next line)
pend_line:  .res 2
sc_line:    .res 2
we_ptr:     .res 2
hx_src:     .res 2          ; template: the source of b_hx (a record, SRC_START, SRC_FIXED)
ch_owner:   .res 2          ;   that of the scroll channel's pending entry
tpl_rec:    .res 1          ;   recording this build's patch list
tpl_abort:  .res 1          ;   this picture cannot be a template
em_src:     .res 2          ;   the record whose line the emissions are at (its index; $FF:
v_src:      .res 2          ;   none), the one the vertical scroll is from, pend_line's
pend_src:   .res 2
ch_src:     .res 10         ;   per channel: its pending entry's em_src
ch_vsrc:    .res 2          ;   the scroll channel's pending entry's v_src
ln_n:       .res 10         ;   per channel: the entries written (TPL_LSRC)
ln_bad:     .res 2          ;   nonzero: too many
ln_end:     .res 2          ; tpl_line_patch: the records' end
ln_xor:     .res 2
ln_s:       .res 2          ;   an entry's old start, its new one
ln_p:       .res 2
tpl_bgdep:  .res 1          ;   a record changes R0 or R1 alone
tpl_sig:    .res 2          ;   this buffer's signature, patch list (bank $7E offsets)
tpl_patch:  .res 2
tpl_n:      .res 2
tpl_end:    .res 2
tpl_obj:    .res 2          ;   this buffer's OBSEL list (bank $7E offset)
bg_before:  .res 20         ; assign_images: bg_slot, cfg_slot before
img_epoch:  .res 2          ; changes when assign_images assigns anew
last_n_bg:  .res 2          ; assign_images: the last frame's sets
last_n_obj: .res 2
last_bg_cfg: .res 16
last_obj_cfg: .res 32
np_line:    .res 2          ; (tpl_compile's scratch)
np_key:     .res 2
ao_n:       .res 2          ; assign_obj: the sets of its last full pass
ao_cfg:     .res 32
ao_ok:      .res 1          ; its sets all whole in their images (no block deferred)
np_fast:    .res 2          ; tpl_compile, tpl_apply: the buffer's compiled list
np_code:    .res 2          ; tpl_compile: the next byte of the buffer's code
np_scrolls: .res 2          ; tpl_compile: a scroll entry from a record
vs_h:       .res 2          ; tpl_vscroll: HOFS, the pending entry's VOFS and line
vs_v:       .res 2
vs_line:    .res 2
to_sig:     .res 2          ; tpl_other: this buffer's signature, the other buffer, offsets
to_buf:     .res 2
to_n:       .res 2
tb_s0:      .res 2          ; tpl_band_run: the bands' first record, their records (0: not
tb_len:     .res 2          ;   a run: compiled as the others), the next one, its first
tb_i:       .res 2          ;   entry's offset, the entries left
tb_off:     .res 2
tb_cnt:     .res 2
.segment "CODE"

ch_size: .byte 4, 1, 1, 1, 1
ch_base: .word CH_SCROLL, CH_BG1SC, CH_NBA, CH_OBSEL, CH_TM
bg_nba:  .byte (VRAM_BG >> 13) * $11, ($6000 >> 13) * $11, ($A000 >> 13) * $11 ; (BG1 and BG2:
         .byte ($C000 >> 13) * $11, ($E000 >> 13) * $11      ; BG2 is the status bar)
bg_vram: .word VRAM_BG >> 1, $6000 >> 1, $A000 >> 1, $C000 >> 1, $E000 >> 1
obj_obsel: .byte 0, 1, 2
obj_vram: .word VRAM_OBJ >> 1, $4000 >> 1, $8000 >> 1

.proc split_init                ; (from rt_vblank_init)
    .a8
    .i16
    lda #$FF
    ldx #21
:   sta bg_slot,x               ; bg_slot and obj_slot: nothing held
    dex
    bpl :-
    ldx #.loword(RT_HDMA_A)
    stx hdma_front
    lda #$6B                    ; (the templates' code: none yet, RTL)
    sta f:TPL_CODE_A
    sta f:TPL_CODE_B
    rts
.endproc

.proc build_picture
    .a8
    .i16
    ; the buffer HDMA does not read
    ldx #.loword(RT_HDMA_A)
    cpx hdma_front
    bne :+
    ldx #.loword(RT_HDMA_B)
:   stx b_buf
    jsr tpl_check               ; the same shape as this buffer's last picture:
    bcc :+                      ; its scroll values patched in, done
    rts
:
    ; the frame-start state
    lda rt_split_on
    beq @current
    ldx #0
:   lda rt_split_start,x
    sta b_tmp,x
    inx
    cpx #2
    bne :-
    lda rt_split_start + 2
    pha
    lda rt_split_start + 3
    sta b_mask
    lda rt_split_start + 4
    sta b_mirror
    ldx #0
:   lda rt_split_start + 5,x
    sta b_chr,x
    inx
    cpx #6
    bne :-
    bra @state
@current:
    lda rt_t
    sta b_tmp
    lda rt_t + 1
    sta b_tmp + 1
    lda rt_fine_x
    pha
    lda rt_mask
    sta b_mask
    lda rt_mirror
    sta b_mirror
    ldx #0
:   lda rt_chr,x
    sta b_chr,x
    inx
    cpx #6
    bne :-
@state:
    ; scroll from t (b_tmp) and fine X (on the stack)
    rep #$20
    .a16
    lda b_tmp
    jsr v_to_y
    stz b_lbase
    jsr compute_wrap
    lda b_tmp
    jsr v_to_x                  ; coarse X, nametable bit
    sta b_hx
    sep #$20
    .a8
    pla
    ora b_hx
    sta b_hx
    ldx #SRC_START              ; (template: the horizontal scroll's source)
    stx hx_src
    stx ch_owner
    stz tpl_bgdep
    ldx #$00FF
    stx em_src
    stx v_src
    ldx #0
    stx ln_bad
.repeat 5, k
    stx ln_n + 2 * k
.endrepeat
    ; the sets
    rep #$20
    .a16
    stz n_bg
    stz n_obj
    ; the channels at line 0
    ldx #0
:   stz ch_start,x
    lda f:ch_base,x             ; (ch_base: 5 words)
    sta ch_ptr,x
    inx
    inx
    cpx #10
    bne :-
    sep #$20
    .a8
    lda #$FF                    ; "no pending data" for the first set_channel
    ldx #19
:   sta ch_data,x
    dex
    bpl :-
    stz b_line
    stz b_line + 1
    stz chr_pend
    stz b_hud
    jsr emit_scroll
    jsr emit_bg1sc
    jsr emit_nba
    jsr emit_obsel
    jsr emit_tm

    ; the records, from a copy: the build runs with the next frame's NES NMI
    ; handler free to come in (vblank.asm, rt_frame_end's window), and its
    ; IRQs' records with it
    ldx #0
    stx b_rec
    ldx rt_split_count
    lda rt_split_on
    bne :+
    ldx #0
:   stx b_left
.ifndef RT_TEST
    jsl rt_bands_keep           ; (the bands' records, for tpl_compile)
.endif
    jsr rec_copy
    jsr fe_open
@record:
    ldx b_left
    bne :+
    jmp @records_done
:   ldx b_rec
    lda f:RT_SPLITS_C,x
    sta b_line
    stz b_line + 1
    rep #$20
    .a16
    txa
    lsr
    lsr
    sta em_src
    sep #$20
    .a8
    jsr flush_chr               ; a register set at an earlier line: its set now
    rep #$20
    .a16
@wraps:                         ; the vertical wraps before this line
    lda b_wrap
    cmp b_line
    beq :+
    bcs @no_wrap
:   jsr apply_wrap
    bra @wraps
@no_wrap:
    sep #$20
    .a8
    ldx b_rec
    lda f:RT_SPLITS_C + 1,x
    and #$07                    ; (bits 3-6: kind 2's flags and fine X)
    cmp #1
    bne @not_h
    rep #$20                    ; horizontal scroll
    .a16
    lda f:RT_SPLITS_C + 2,x
    sta b_hx
    lda b_rec                   ; (template: this record is its source)
    lsr
    lsr
    sta hx_src
    sep #$20
    .a8
    jsr emit_scroll
    jmp @next
@not_h:
    cmp #2
    bne @not_v
    rep #$20                    ; v: both scrolls start again here
    .a16
    lda b_rec                   ; (template: this record is its source)
    lsr
    lsr
    sta hx_src
    sta v_src
    lda f:RT_SPLITS_C + 2,x
    sta b_tmp
    jsr v_to_y
    lda b_line
    sta b_lbase
    sep #$20
    .a8
    lda f:RT_SPLITS_C + 1,x       ; bit 3: v set before the line's Y increment:
    and #$08                    ; this line shows the next row
    rep #$20
    .a16
    beq :+
    dec b_lbase
:   jsr compute_wrap
    lda b_tmp
    jsr v_to_x
    sta b_hx
    sep #$20
    .a8
    ldx b_rec
    lda f:RT_SPLITS_C + 1,x
    lsr
    lsr
    lsr
    lsr
    ora b_hx
    sta b_hx
    jsr emit_scroll
    jmp @next
@not_v:
    cmp #3
    bne @not_mask
    lda f:RT_SPLITS_C + 2,x
    sta b_mask
    jsr emit_tm
    jmp @next
@not_mask:
    cmp #4
    bne @not_chr
    lda f:RT_SPLITS_C + 3,x       ; value
    pha
    lda f:RT_SPLITS_C + 2,x       ; register
    rep #$20
    .a16
    and #$0007
    tay
    sep #$20
    .a8
    pla
    sta b_chr,y
    lda #1
    cpy #2
    bcs :+
    sta tpl_bgdep               ; (the other of R0/R1 from before the record)
    bra :++
:   lda #2
:   ora chr_pend
    sta chr_pend
    rep #$20
    .a16
    lda b_line
    sta pend_line
    lda em_src
    sta pend_src
    sep #$20
    .a8
    jmp @next
@not_chr:
    cmp #6
    bne @not_fine
    rep #$20                    ; (template: this record is its source)
    .a16
    lda b_rec
    lsr
    lsr
    sta hx_src
    sep #$20
    .a8
    lda b_hx                    ; fine X only
    and #$F8
    ora f:RT_SPLITS_C + 2,x
    sta b_hx
    jsr emit_scroll
    jmp @next
@not_fine:
    cmp #5
    bne @not_mirror
    lda f:RT_SPLITS_C + 2,x
    sta b_mirror
    jsr emit_bg1sc
    jmp @next
@not_mirror:
    cmp #7
    beq :+
    jmp @next
:   ; the status bar (ppu.asm, rt_hud): split 1 (the HUD's address) all six
    ; banks $FE and BG2 for BG1; split 2 the letters' $F0/$F2, 3 $FE
    lda f:RT_SPLITS_C + 3,x
    bne @hud1
    lda f:RT_SPLITS_C + 2,x
    cmp #1
    bne @hud3
    lda #$F0
    sta b_chr
    lda #$F2
    sta b_chr + 1
    bra @hud_bg
@hud3:
    lda #$FE
    sta b_chr
    sta b_chr + 1
@hud_bg:
    lda #1
    bra @hud_pend
@hud1:
    lda #$80                    ; (the line's TM: BG2)
    sta b_hud
    jsr emit_tm
    lda #$FE                    ; R0/R1 $FE from this line, R2-R5 from the next
    sta b_chr                   ; (as the NES handler writes them)
    sta b_chr + 1
    lda #1
    ora chr_pend
    sta chr_pend
    rep #$20
    .a16
    lda b_line
    sta pend_line
    lda em_src
    sta pend_src
    inc b_line
    sep #$20
    .a8
    jsr flush_chr
    rep #$20
    .a16
    dec b_line
    sep #$20
    .a8
    lda #$FE
    ldy #3
:   sta b_chr + 2,y
    dey
    bpl :-
    rep #$20
    .a16
    lda b_line
    inc a
    sta pend_line
    lda em_src
    sta pend_src
    sep #$20
    .a8
    lda #2
    ora chr_pend
    sta chr_pend
    jmp @next
@hud_pend:
    ora chr_pend
    sta chr_pend
    rep #$20
    .a16
    lda b_line
    sta pend_line
    lda em_src
    sta pend_src
    sep #$20
    .a8
@next:
    rep #$20
    .a16
    lda b_rec
    clc
    adc #4
    sta b_rec
    dec b_left
    sep #$20
    .a8
    jmp @record
@records_done:
    lda #$FF
    sta b_line                  ; (any line differs)
    jsr flush_chr
    rep #$20                    ; the wraps below the last record
    .a16
:   lda b_wrap
    cmp #240
    bcs :+
    sta b_line
    jsr apply_wrap
    bra :-
:   sep #$20
    .a8
    ; the tables' ends
    ldy #0
:   jsr finish_channel
    iny
    cpy #5
    bne :-
    jsr assign_images
    jmp tpl_done
.endproc

; the frame's b_left records to RT_SPLITS_C (8-bit A)
RT_SPLITS_C = $7ED000           ; (bank $7E: 512 records at most)
.proc rec_copy
    .a8
    .i16
    rep #$20
    .a16
    lda b_left
    beq @none
    asl
    asl
    dec a
    phb
    ldx #.loword(RT_SPLITS)
    ldy #.loword(RT_SPLITS_C)
    mvn #^RT_SPLITS, #^RT_SPLITS_C
    plb
@none:
    sep #$20
    .a8
    rts
.endproc

; the CHR sets changed by the records of the line pend_line, when the
; records reach another line (one set per line, not one per register write)
.proc flush_chr
    .a8
    lda chr_pend
    beq @done
    lda b_line
    cmp pend_line
    beq @done
    rep #$20
    .a16
    lda b_line
    pha
    lda em_src
    pha
    lda pend_src
    sta em_src
    lda pend_line
    sta b_line
    sep #$20
    .a8
    lda chr_pend
    and #1
    beq :+
    jsr emit_nba
:   lda chr_pend
    and #2
    beq :+
    jsr emit_obsel
:   stz chr_pend
    rep #$20
    .a16
    pla
    sta em_src
    pla
    sta b_line
    sep #$20
    .a8
@done:
    rts
.endproc

; A16 = v (or t): b_y0 = the line's row of the SNES tilemaps (coarse Y * 8 +
; fine Y + 256 for nametable bit 1)
.proc v_to_y
    .a16
    pha
    and #$03E0
    lsr
    lsr
    sta b_y0
    pla
    pha
    xba
    lsr
    lsr
    lsr
    lsr
    and #$0007
    ora b_y0
    sta b_y0
    pla
    and #$0800
    beq :+
    lda #$0100
    ora b_y0
    sta b_y0
:   rts
.endproc

; A16 = v: coarse X * 8 + 256 for nametable bit 0
.proc v_to_x
    .a16
    pha
    and #$001F
    asl
    asl
    asl
    sta b_tmp + 2
    pla
    and #$0400
    beq :+
    lda #$0100
:   ora b_tmp + 2
    rts
.endproc

; b_wrap = the NES line where the row wraps: after row 29 (240 lines into a
; nametable) to row 0 of the other nametable, after row 31 to row 0 of the same
.proc compute_wrap
    .a16
    lda b_y0
    and #$00FF
    cmp #240
    bcs @attr
    eor #$FFFF
    sec
    adc #240                    ; 240 - y
    bra @add
@attr:
    eor #$FFFF
    sec
    adc #256
@add:
    clc
    adc b_lbase
    sta b_wrap
    rts
.endproc

.proc apply_wrap
    .a16
    lda b_line                  ; (keep the record's line)
    pha
    lda em_src
    pha
    lda v_src
    sta em_src
    lda b_y0
    and #$00FF
    cmp #240
    lda b_y0
    bcs :+
    eor #$0100                  ; row 29 -> row 0 of the other nametable
:   and #$0100
    sta b_y0
    lda b_wrap
    sta b_lbase
    sta b_line
    jsr compute_wrap
    sep #$20
    .a8
    jsr emit_scroll
    rep #$20
    .a16
    pla
    sta em_src
    pla
    sta b_line
    rts
.endproc

; --- the channels -----------------------------------------------------------------

.proc emit_scroll
    .a8
    rep #$20
    .a16
    lda b_hx
    and #$03FF
    sta ch_new
    lda b_y0
    sec
    sbc b_lbase
    clc
    adc #6 - 1
    and #$03FF
    sta ch_new + 2
    sep #$20
    .a8
    ldy #0
    jmp set_channel
.endproc

.proc emit_bg1sc
    .a8
    lda b_mirror
    beq :+
    lda #(VRAM_MAP >> 9) | 2
    bra :++
:   lda #(VRAM_MAP >> 9) | 1
:   sta ch_new
    ldy #1
    jmp set_channel
.endproc

.proc emit_nba                  ; data: the set's index (assign_images puts the image in)
    .a8
    lda b_chr
    and #$FE
    sta b_tmp
    lda b_chr + 1
    and #$FE
    sta b_tmp + 1
    ldx #0
@find:
    cpx n_bg
    beq @add
    rep #$20
    .a16
    txa
    asl
    tay
    lda bg_cfg,y
    cmp b_tmp
    sep #$20
    .a8
    beq @found
    inx
    bra @find
@add:
    cpx #8
    bcc :+
    dex                         ; (more than 8 sets: the last one again)
    bra @found
:   rep #$20
    .a16
    txa
    asl
    tay
    lda b_tmp
    sta bg_cfg,y
    inc n_bg
    sep #$20
    .a8
@found:
    txa
    sta ch_new
    ldy #2
    jmp set_channel
.endproc

.proc emit_obsel
    .a8
    ldx #0
@find:
    cpx n_obj
    beq @add
    rep #$20
    .a16
    txa
    asl
    asl
    tay
    lda obj_cfg,y
    cmp b_chr + 2
    bne @no
    lda obj_cfg + 2,y
    cmp b_chr + 4
    beq @found16
@no:
    sep #$20
    .a8
    inx
    bra @find
@add:
    cpx #8
    bcc :+
    dex
    bra @found
:   rep #$20
    .a16
    txa
    asl
    asl
    tay
    lda b_chr + 2
    sta obj_cfg,y
    lda b_chr + 4
    sta obj_cfg + 2,y
    inc n_obj
@found16:
    sep #$20
    .a8
@found:
    txa
    sta ch_new
    ldy #3
    jmp set_channel
.endproc

.proc emit_tm
    .a8
    lda b_mask
    and #MASK_BG
    lsr
    lsr
    lsr
    bit b_hud                   ; (the status bar: BG2 for BG1, ppu.asm rt_hud)
    bpl :+
    asl
:   sta ch_new
    lda b_mask
    and #MASK_SPR
    ora ch_new
    sta ch_new
    ldy #4
    jmp set_channel
.endproc

; channel Y gets ch_new from NES line b_line on (the hot path of the
; picture: written out inline, write_entries for the long entries only)
.proc set_channel
    .a8
    .i16
    phx
    phy
    rep #$20
    .a16
    lda b_line                  ; SNES line: NES line - 6, at least 0
    sec
    sbc #6
    bpl :+
    lda #0
:   cmp #SNES_LINES
    bcc :+
    jmp @done                   ; below the picture
:   sta sc_line
    tya
    asl
    tay                         ; word index
    asl
    tax                         ; 4 * channel: the pending data
    lda sc_line
    cmp ch_start,y
    beq :+
    bcs :++
:   jmp @replace
:   ; the same data: nothing changes
    cpy #0
    bne @one
    lda tpl_rec                 ; (template: another source is another entry)
    and #$00FF
    beq :+
    lda hx_src
    cmp ch_owner
    bne @cmp
    lda v_src                   ; (and so is another one of the vertical scroll)
    cmp ch_vsrc
    bne @cmp
:   lda ch_new + 2
    eor ch_data + 2,x
    sta we_ptr                  ; (scratch)
    lda ch_new
    eor ch_data,x
    ora we_ptr
    bra @cmp
@one:
    lda ch_new
    eor ch_data,x
    and #$00FF
@cmp:
    bne :+
    jmp @done
:
    ; the pending entry lasts until this line: written (one entry when
    ; under 128 lines, else write_entries), the new one starts
    lda sc_line
    sec
    sbc ch_start,y
    cmp #128
    bcs @long
    sta b_tmp + 2
    lda ch_ptr,y
    clc
    adc b_buf
    sta we_ptr                  ; where the entry goes (bank $7E)
    phx
    tax
    lda b_tmp + 2
    sep #$20
    .a8
    sta f:$7E0000,x             ; line count
    rep #$20
    .a16
    plx
    lda ch_data,x               ; the data (a 1-byte channel's second byte is
    phx                         ; overwritten by what follows)
    ldx we_ptr
    sta f:$7E0001,x
    plx
    cpy #0
    bne @one_w
    lda ch_data + 2,x
    phx
    ldx we_ptr
    sta f:$7E0003,x
    plx
    lda we_ptr
    inc a
    jsr tpl_entry               ; (template: where this entry's HOFS is)
    jsr tpl_line_entry
    lda #5
    bra @adv
@one_w:
    cpy #6                      ; (Y: 2 * channel; 6: OBSEL)
    bne :+
    lda we_ptr
    inc a
    jsr tpl_obj_entry           ; (template: where this OBSEL entry's set is)
:   jsr tpl_line_entry
    lda #2
@adv:
    clc
    adc ch_ptr,y
    sta ch_ptr,y
    bra @new
@long:
    jsr write_entries
@new:
    lda sc_line
    sta ch_start,y
@replace:
    lda ch_new
    sta ch_data,x
    lda ch_new + 2
    sta ch_data + 2,x
    lda em_src
    sta ch_src,y
    cpy #0
    bne :+
    lda hx_src
    sta ch_owner
    lda v_src
    sta ch_vsrc
:
@done:
    sep #$20
    .a8
    ply
    plx
    rts
.endproc

; Y = 2 * channel: Z = ch_new equals the pending data
.proc same_as_pending          ; Y = 2 * channel: Z = ch_new equals the pending data
    .a16
    stx sp_x
    tya
    asl
    tax                         ; 4 * channel
    cpy #0
    bne @one
    lda ch_new
    cmp ch_data,x
    bne @out
    lda ch_new + 2
    cmp ch_data + 2,x
    bra @out
@one:
    sep #$20
    .a8
    lda ch_new
    cmp ch_data,x
    rep #$20
    .a16
@out:
    php                         ; keep Z over the restore of X
    ldx sp_x
    plp
    rts
.endproc

.proc copy_new
    .a16
    phx
    tya
    asl
    tax
    lda ch_new
    sta ch_data,x
    lda ch_new + 2
    sta ch_data + 2,x
    plx
    rts
.endproc

; A16 = lines, Y = 2 * channel: entries of the pending data for that many lines
.proc write_entries            ; A16 = lines, Y = 2 * channel: entries of the pending data
    .a16
    stx sp_x
    sta we_lines
    sty we_ch
@more:
    lda we_lines
    bne :+
    jmp @done
:
    cmp #127
    bcc :+
    lda #127
:   sta b_tmp + 2               ; this entry's lines
    ldy we_ch
    lda ch_ptr,y
    clc
    adc b_buf
    tax                         ; (bank $7E)
    sep #$20
    .a8
    lda b_tmp + 2
    sta f:$7E0000,x             ; line count
    inx
    rep #$20
    .a16
    lda we_ch
    bne :+
    txa
    jsr tpl_entry               ; (template: where this entry's HOFS is)
:   lda we_ch
    cmp #6
    bne :+
    txa
    jsr tpl_obj_entry
:   ldy we_ch
    jsr tpl_line_entry
    lda we_ch
    asl
    tay                         ; 4 * channel: the pending data
    lda we_ch
    lsr
    phx
    tax
    sep #$20
    .a8
    lda f:ch_size,x
    plx
    sta b_tmp + 3               ; bytes of data
:   lda ch_data,y
    sta f:$7E0000,x
    inx
    iny
    dec b_tmp + 3
    bne :-
    rep #$20
    .a16
    txa
    sec
    sbc b_buf
    ldy we_ch
    sta ch_ptr,y
    lda b_tmp + 2
    and #$00FF
    eor #$FFFF
    sec
    adc we_lines
    sta we_lines
    jmp @more
@done:
    ldy we_ch
    ldx sp_x
    rts
.endproc

; Y = channel: the last entry, to the end of the picture, and the end mark
.proc finish_channel           ; Y = channel: the last entry to the end of the picture, the end mark
    .a8
    phy
    rep #$20
    .a16
    tya
    asl
    tay
    lda #SNES_LINES
    sec
    sbc ch_start,y
    beq :+
    jsr write_entries
:   lda ch_ptr,y
    clc
    adc b_buf
    tax
    sep #$20
    .a8
    lda #0
    sta f:$7E0000,x
    ply
    rts
.endproc

; --- templates ------------------------------------------------------------------------
; A picture is kept with its shape: the frame-start state but the horizontal
; scroll, and the records but the horizontal scroll values (kind 1). When a
; frame has the shape of the last picture built in the same buffer (and the
; CHR images are as they were), that picture is reused: only the HOFS of its
; scroll entries are written again, each from its source (the record, or the
; frame-start scroll). Stage 2's water changes nothing else from frame to
; frame. Per buffer, in bank $7E: TPL_SIG (count, epoch, start, records)
; and TPL_PATCH (count, then offset and source per scroll entry).
TPL_MAX    = 128                ; records in a template at most
TPL_SIG_A  = $9000
TPL_SIG_B  = $9400
TPL_PAT_A  = $9800
TPL_PAT_B  = $A000
TPL_OBJ_A  = $A400              ; per buffer: count, then offset and set per OBSEL entry
TPL_OBJ_B  = $A600
TPL_OBJCFG = $300               ; (in the signature) n_obj and obj_cfg as built
TPL_OBJIMG = $322               ; (in the signature) the OBJ sets' images its OBSEL entries have
TPL_LSRC   = $210              ; (in the signature) per channel, TPL_LN bytes: each entry's
TPL_LN     = 36                 ;   record (em_src); then the scroll entries' v_src (tpl_line_patch)
TPL_LINES  = $2E8              ; (in the signature) nonzero: TPL_LSRC is whole
TPL_D      = $7EDA00           ; tpl_line_patch: per record (4 bytes each), how far its line moved
TPL_BGCFG  = $2EC              ; (in the signature) n_bg (0: not to patch) and the BG sets as
TPL_BGIMG  = $2F8              ;   built (5 at most), then their images (5 bytes): tpl_bg_patch
TPL_SCROLLS = $2FE              ; (in the signature) nonzero: a scroll entry from a record
TPL_CHLEN  = $32A               ; (in the signature) the channels' ch_ptr as built: their ends
TPL_FAST_A = $A800              ; per buffer: its patch list compiled (tpl_compile):
TPL_FAST_B = $AE00              ;   kind 1 sources (count, then HOFS and record value
TPL_SLOW   = $400               ;   addresses), and at +TPL_SLOW the other entries
TPL_CODE_A = $7EC000            ; per buffer: the kind 1 entries as code (tpl_compile:
TPL_CODE_B = $7EC800            ;   9 bytes an entry, then RTL; run by tpl_apply)
SRC_START  = $FFFF
SRC_FIXED  = $FFFE

; C set: the picture was the buffer's template, patched; else the build
; goes on, recording (b_buf chosen)
.proc tpl_check
    .a8
    .i16
    stz tpl_abort
    stz tpl_rec
    rep #$20
    .a16
    ldx #TPL_SIG_A
    ldy #TPL_PAT_A
    lda #TPL_OBJ_A
    sta tpl_obj
    lda b_buf
    cmp #.loword(RT_HDMA_A)
    beq :+
    ldx #TPL_SIG_B
    ldy #TPL_PAT_B
    lda #TPL_OBJ_B
    sta tpl_obj
:   stx tpl_sig
    sty tpl_patch
    ; this frame's shape against the buffer's
    lda #0
    ldy rt_split_on - 1
    cpy #$0100
    bcc :+
    lda rt_split_count
:   sta tpl_n
    cmp #TPL_MAX + 1
    bcc :+
    jmp @new_bad
:   ldx tpl_sig
    cmp f:$7E0000,x
    bne @to_new
    lda img_epoch
    cmp f:$7E0002,x
    bne @to_new
    jsr tpl_start_bytes         ; X = tpl_sig: compares the start (Z)
    beq @start_same
    cpy #4                      ; only R0/R1 differ (animated tiles), the records
    bne @not_bg                 ; the same shape: the start's BG set changed, the
    jsr tpl_hash_x              ; rest kept (tpl_bg_patch)
    lda tpl_n
    beq :+
    lda rt_split_hash
:   cmp tpl_hash,x
    bne @to_new
    jsr tpl_bg_patch
    bcc @to_new
    jmp @same
@not_bg:
    cpy #0                      ; only the vertical scroll (t & $7BE0) differs,
    bne @to_new                  ; the records have the same shape and none of
    ldy #2                      ; them moves the scroll: the scroll channel
    jsr tpl_start_from          ; is built anew, the other four kept
    bne @to_new
    jsr tpl_hash_x
    lda tpl_n
    beq :+
    lda rt_split_hash
:   cmp tpl_hash,x
    bne @to_new
    ldx tpl_sig                 ; (no scroll entry from a record: as the hash is
    lda f:$7E0000 + TPL_SCROLLS,x ; the same, none of this frame's records shows)
    bne @to_new
    TLOG 14
    jsr tpl_vscroll
    TLOG 20
    ldx #2
    jsr tpl_start_value
    sep #$20
    .a8
    sta b_mask
    rep #$20
    .a16
    bra @obj
@to_new:
    jmp @new
@start_same:
    ; the records: their shape's hash against the buffer's (ppu.asm,
    ; hash_word: every record's key, and its value but for kinds 1 and 6,
    ; the scroll values the patch puts in)
    jsr tpl_hash_x
    lda tpl_n
    beq :+
    lda rt_split_hash
:   cmp tpl_hash,x
    beq @same
    jsr tpl_line_patch          ; (only lines moved: the entries' counts)
    bcc @new
@same:
    TLOG 16
    ldx #2                      ; (b_mask: the start's, for the left-column window)
    jsr tpl_start_value
    sep #$20
    .a8
    sta b_mask
    rep #$20
    .a16
    jsr tpl_apply
@obj:
    jsr tpl_apply_obj
    sep #$20
    .a8
    sec
    rts
@new:
    .a16
    jsr tpl_other               ; (the other buffer's template, if it has this shape)
    bcc :+
    jmp @same
:   TLOG 15
.ifndef RT_TEST
    jsl rt_bands_flush          ; (a full build: the records' values)
.endif
    ; keep this frame's shape; the build records its scroll entries
    jsr tpl_hash_x
    lda tpl_n
    beq :+
    lda rt_split_hash
:   sta tpl_hash,x
    ldx tpl_sig
    lda tpl_n
    sta f:$7E0000,x
    jsr tpl_start_store
    phb
    sep #$20
    .a8
    lda #$7E
    pha
    plb
    rep #$20
    .a16
    lda tpl_sig
    clc
    adc #14
    tay
    lda tpl_n
    asl
    asl
    sta b_tmp
    ldx #0
:   cpx b_tmp
    beq :+
    jsr tpl_rec_key_b           ; (data bank $7E)
    sta a:$0000,y
    lda .loword(RT_SPLITS) + 2,x
    sta a:$0002,y
    inx
    inx
    inx
    inx
    iny
    iny
    iny
    iny
    bra :-
:   plb
    lda #0
    ldx tpl_patch
    sta f:$7E0000,x
    ldx tpl_obj
    sta f:$7E0000,x
    sep #$20
    .a8
    lda #1
    sta tpl_rec
    clc
    rts
@new_bad:
    .a16
.ifndef RT_TEST
    jsl rt_bands_flush
.endif
    ldx tpl_sig
    lda #$FFFF                  ; (no template)
    sta f:$7E0000,x
    sep #$20
    .a8
    clc
    rts
.endproc

; (the build) an entry of channel Y / 2 written: its record, and v's for the
; scroll channel (A16, not kept)
.proc tpl_line_entry
    .a16
    lda tpl_rec
    and #$00FF
    beq @out
    lda ln_n,y
    cmp #TPL_LN
    bcs @full
    inc a
    sta ln_n,y
    dec a
    phx
    tyx
    clc
    adc f:ln_off,x
    adc tpl_sig
    tax
    sep #$20
    .a8
    lda ch_src,y
    sta f:$7E0000,x
    cpy #0
    bne :+
    lda ch_vsrc
    sta f:$7E0000 + 5 * TPL_LN,x
:   rep #$20
    .a16
    plx
@out:
    rts
@full:
    lda #1
    sta ln_bad
    rts
.endproc
ln_off: .word TPL_LSRC, TPL_LSRC + TPL_LN, TPL_LSRC + 2 * TPL_LN, TPL_LSRC + 3 * TPL_LN, TPL_LSRC + 4 * TPL_LN

; the buffer's template but lines: the same records, some at other lines (stage
; 3's parallax bands, whose heights bob). Each entry of the tables starts at
; its record's line (or a fixed one, TPL_LSRC): the counts are written again
; from where the records are now, and the vertical offsets, which are relative
; to the line of the record that set the scroll. C clear: a full build
; (another record, or an entry that would vanish or outgrow its count; the
; tables may be half written then). A16, I16
.proc tpl_line_patch
    .a16
    .i16
    ldx tpl_sig
    lda f:$7E0000 + TPL_LINES,x
    bne :+
@no16:
    clc
    rts
:   lda tpl_n
    beq @no16
    asl
    asl
    sta ln_end
    lda tpl_sig
    clc
    adc #14
    tay
    phb
    sep #$20
    .a8
    lda #$7E
    pha
    plb
    stz a:.loword(TPL_D) + 4 * $FF  ; (an entry of no record)
    ldx #0
    ; the records: each one's kind and value as built (the values of kinds 1
    ; and 6 are patched), its line's move in TPL_D, its new line kept
@record:
    rep #$20
    .a16
    lda a:.loword(RT_SPLITS),x
    eor a:$0000,y
    beq @key_same
    sta ln_xor
    and #$FF00
    beq @moved
    lda a:$0000,y               ; (kind 2: its fine X, bits 12-14, is not in the key)
    and #$0700
    cmp #$0200
    bne @no
    lda ln_xor
    and #$8F00
    bne @no
    lda ln_xor
    and #$00FF
    bne @moved
@key_same:
    sep #$20
    .a8
    stz a:.loword(TPL_D),x
    lda a:$0000,y
    bra @value
@moved:
    sep #$20
    .a8
    lda a:.loword(RT_SPLITS),x  ; (both lines on the picture, below its first)
    cmp #7
    bcc @no8
    cmp #SNES_LINES + 6
    bcs @no8
    lda a:$0000,y
    cmp #7
    bcc @no8
    cmp #SNES_LINES + 6
    bcs @no8
    sec
    sbc a:.loword(RT_SPLITS),x
    eor #$FF
    inc a
    sta a:.loword(TPL_D),x
    lda a:$0000,y
@value:                         ; A: its old line
    cpx #0
    beq :+
    cmp ln_s                    ; two on one line stay on one line
    bne :+
    pha
    lda a:.loword(RT_SPLITS),x
    cmp a:.loword(RT_SPLITS) - 4,x
    beq @one_line
    pla
@no8:
    .a8
@no:
    sep #$20
    .a8
    plb
    rep #$20
    clc
    rts
@one_line:
    .a8
    pla
:   sta ln_s                    ; (the last record's old line)
    lda a:.loword(RT_SPLITS),x
    sta a:$0000,y
    lda a:$0001,y
    and #$07
    cmp #1
    beq @next
    cmp #6
    beq @next
    rep #$20
    .a16
    lda a:.loword(RT_SPLITS) + 2,x
    cmp a:$0002,y
    bne @no
@next:
    rep #$20
    .a16
    inx
    inx
    inx
    inx
    iny
    iny
    iny
    iny
    cpx ln_end
    beq :+
    jmp @record
:
    ; the tables
    ldy #0
@channel:
    phy
    tyx
    lda f:ch_base,x
    clc
    adc b_buf
    pha
    lda f:ln_off,x
    clc
    adc tpl_sig
    cpy #0
    beq :+
    tay
    plx
    jsr channel_1
    bra :++
:   tay
    plx
    jsr channel_0
:   ply
    bcs @no
    iny
    iny
    cpy #10
    bne @channel
    plb
    jsr tpl_hash_x
    lda rt_split_hash
    sta tpl_hash,x
    sec
    rts

; one channel's table at X (stride: 1 + its data's size), its records at Y:
; C set if it does not fit (A16 on entry and return)
.macro LINE_CHANNEL stride
    .local entry, last, set, bad, out
    stz ln_s
    stz ln_p
entry:
  .if stride = 5
    .a16
    phx                         ; the vertical offset: less the move of its record
    lda a:5 * TPL_LN,y
    and #$00FF
    asl
    asl
    tax
    lda a:.loword(TPL_D),x
    plx
    and #$00FF
    beq :+
    cmp #$0080
    bcc :++
    ora #$FF00
    bra :++
:   bra :++
:   eor #$FFFF
    sec
    adc a:3,x
    and #$03FF
    sta a:3,x
:
  .endif
    sep #$20
    .a8
    lda a:0,x
    clc
    adc ln_s
    sta ln_s                    ; the next entry's old start
    lda a:stride,x
    beq last
    iny
    rep #$20
    .a16
    phx
    lda a:0,y
    and #$00FF
    asl
    asl
    tax
    lda a:.loword(TPL_D),x
    plx
    sep #$20
    .a8
    clc
    adc ln_s                    ; its new one
    sec
    sbc ln_p
    beq bad
    bmi bad
    sta a:0,x
    clc
    adc ln_p
    sta ln_p
    rep #$20
    .a16
  .repeat stride
    inx
  .endrepeat
    bra entry
last:
    .a8
    lda ln_s                    ; (the picture's end)
    sec
    sbc ln_p
    beq bad
    bmi bad
    sta a:0,x
    rep #$20
    .a16
    clc
    rts
bad:
    .a8
    rep #$20
    .a16
    sec
    rts
.endmacro
channel_0:
    LINE_CHANNEL 5
channel_1:
    LINE_CHANNEL 2
.endproc

; the buffer's template but the start's R0/R1 (a background's animated tiles:
; animate_bg_chr, one picture in 32 in stage 1, which a full build made late):
; the BG sets as built with the first (the frame start's) changed, their
; images assigned as assign_images does; the new block goes into the image
; the set has, so that the tables stand. C clear: a full build (the sets or
; their images do not allow it; what was loaded meanwhile stays right). A16,
; I16
.proc tpl_bg_patch
    .a16
    .i16
    ldx tpl_sig
    lda f:$7E0000 + TPL_BGCFG,x
    bne :+
    clc
    rts
:   sta n_bg
.repeat 5, k
    lda f:$7E0000 + TPL_BGCFG + 2 + 2 * k,x
    sta bg_cfg + 2 * k
.endrepeat
    ldx #4
    jsr tpl_start_value         ; R0, R1
    and #$FEFE
    sta bg_cfg
    lda n_bg                    ; another set the same already: its image is that
    dec a                       ; set's (the full build gives both one)
    asl
    beq @free
    tax
    lda bg_cfg
:   cmp bg_cfg,x
    beq @same_set
    dex
    dex
    bne :-
    bra @free
@same_set:
    clc
    rts
@free:
.repeat 5, k
    lda bg_slot + 2 * k
    sta bg_before + 2 * k
.endrepeat
.repeat 4, k
    stz slot_used + 2 * k
.endrepeat
    sep #$20
    .a8
    ldx #0
:   phx
    jsr bg_set
    plx
    inx
    cpx n_bg
    bne :-
    rep #$20
    .a16
.repeat 5, k
    lda bg_slot + 2 * k
    cmp bg_before + 2 * k
    bne @changed
.endrepeat
    bra @images
@changed:
    inc img_epoch               ; (templates made before are stale)
@images:                        ; the images the tables have?
    sep #$20
    .a8
    ldx tpl_sig
    ldy #0
:   lda f:$7E0000 + TPL_BGIMG,x
    cmp cfg_slot,y
    bne @no
    inx
    iny
    cpy n_bg
    bne :-
    rep #$20
    .a16
    ldx #4
    jsr tpl_start_value
    ldx tpl_sig
    sta f:$7E0008,x
    lda bg_cfg
    sta f:$7E0000 + TPL_BGCFG + 2,x
    lda img_epoch
    sta f:$7E0002,x
    lda tpl_abort               ; (a block deferred, bg_block: this picture, but
    and #$00FF                  ; not the next ones)
    beq :+
    lda #$FFFF
    sta f:$7E0000,x
    stz tpl_abort
:   sec
    rts
@no:
    rep #$20
    .a16
    clc
    rts
.endproc

; tpl_check's @new: the other buffer's template has this frame's shape (the
; same count, CHR images, start and records' hash: a new shape is built into
; one buffer, and the next frame, which goes into the other, has it too):
; that template copied into this buffer instead of a full build: the
; tables' used lengths (TPL_CHLEN), the signature's header and its tail
; (TPL_SCROLLS to TPL_CHLEN; the records' copy is not read), the patch and
; OBSEL lists (offsets from the buffer) and the compiled entries (TPL_SLOW
; as it is, TPL_CODE with its HOFS addresses moved to this buffer). C set if
; done (then patched as any template: tpl_check's @same). A16, I16
.proc tpl_other
    .a16
    .i16
    lda tpl_sig
    sta to_sig
    eor #TPL_SIG_A ^ TPL_SIG_B
    tax                         ; X: the other signature
    lda f:$7E0000,x
    cmp tpl_n
    bne @no
    lda f:$7E0002,x
    cmp img_epoch
    bne @no
    stx tpl_sig
    jsr tpl_start_bytes         ; (against the other's start)
    bne @restore
    lda to_sig
    sta tpl_sig
    jsr tpl_hash_x
    txa
    eor #2
    tax                         ; (the other's hash)
    lda tpl_n
    beq :+
    lda rt_split_hash
:   cmp tpl_hash,x
    bne @no
    ; its tables' ends, each within its channel's room (a template from the
    ; start's zeroed RAM has none)
    phb
    sep #$20
    .a8
    lda #$7E
    pha
    plb
    rep #$20
    .a16
    lda to_sig
    eor #TPL_SIG_A ^ TPL_SIG_B
    sta to_n
    ldx #0
@check:
    txa
    clc
    adc to_n
    tay
    lda a:TPL_CHLEN,y
    cmp f:ch_base,x
    bcc @no_b
    cmp f:ch_end,x
    bcs @no_b
    inx
    inx
    cpx #10
    bne @check
    plb
    bra @go
@no_b:
    plb
    bra @no
@restore:
    lda to_sig
    sta tpl_sig
@no:
    clc
    rts
@go:
    TLOG 21
    jsr tpl_hash_x              ; this buffer's hash: the frame's (the other's)
    lda tpl_n
    beq :+
    lda rt_split_hash
:   sta tpl_hash,x
    lda b_buf
    eor #.loword(RT_HDMA_A) ^ .loword(RT_HDMA_B)
    sta to_buf                  ; the other buffer
    phb
    ; the signature's header and tail
    lda to_sig
    tay
    eor #TPL_SIG_A ^ TPL_SIG_B
    tax
    lda #14
    jsr copy7e
    lda to_sig
    eor #TPL_SIG_A ^ TPL_SIG_B
    clc
    adc #TPL_LSRC
    tax
    lda to_sig
    clc
    adc #TPL_LSRC
    tay
    lda #TPL_BAND + 14 - TPL_LSRC ; (to TPL_CHLEN and TPL_BAND)
    jsr copy7e
    lda tpl_n                   ; (the records as built, for tpl_line_patch)
    beq :+
    asl
    asl
    pha
    lda to_sig
    clc
    adc #14
    tay
    eor #TPL_SIG_A ^ TPL_SIG_B
    tax
    pla
    jsr copy7e
:
    ; the patch list, the OBSEL list
    lda tpl_patch
    tay
    eor #TPL_PAT_A ^ TPL_PAT_B
    tax
    jsr copy_list
    lda tpl_obj
    tay
    eor #TPL_OBJ_A ^ TPL_OBJ_B
    tax
    jsr copy_list
    ; the compiled lists: no fast entries (tpl_compile's count), the slow list
    ldy #TPL_FAST_A
    lda tpl_patch
    cmp #TPL_PAT_A
    beq :+
    ldy #TPL_FAST_B
:   tyx
    lda #0
    sta f:$7E0000,x
    tya
    eor #TPL_FAST_A ^ TPL_FAST_B
    clc
    adc #TPL_SLOW
    tax
    tya
    clc
    adc #TPL_SLOW
    tay
    jsr copy_list
    ; the code: 9 bytes an entry (lda value; and #$03FF; sta HOFS), then RTL
    ldy #.loword(TPL_CODE_A)
    lda tpl_patch
    cmp #TPL_PAT_A
    beq :+
    ldy #.loword(TPL_CODE_B)
:   tya
    eor #.loword(TPL_CODE_A) ^ .loword(TPL_CODE_B)
    tax
    sep #$20
    .a8
    lda #$7E
    pha
    plb
    rep #$20
    .a16
@code:
    lda a:$0000,x
    and #$00FF
    cmp #$006B
    beq @code_end
    lda a:$0000,x
    sta a:$0000,y
    lda a:$0002,x
    sta a:$0002,y
    lda a:$0004,x
    sta a:$0004,y
    lda a:$0006,x               ; ($8D, then the HOFS address: in this buffer)
    sta a:$0006,y
    lda a:$0007,x
    sec
    sbc to_buf
    clc
    adc b_buf
    sta a:$0007,y
    txa
    clc
    adc #9
    tax
    tya
    clc
    adc #9
    tay
    bra @code
@code_end:
    sep #$20
    .a8
    sta a:$0000,y               ; (rtl)
    rep #$20
    .a16
    ; the tables, as far as they are used (to their end marks)
    ldx #0
@table:
    stx to_n
    lda f:ch_base,x
    sta b_tmp
    txa
    clc
    adc to_sig
    tax
    lda f:$7E0000 + TPL_CHLEN,x ; (copied: the other's)
    sec
    sbc b_tmp
    inc a
    pha
    lda b_tmp
    clc
    adc to_buf
    tax
    lda b_tmp
    clc
    adc b_buf
    tay
    pla
    jsr copy7e
    ldx to_n
    inx
    inx
    cpx #10
    bne @table
    plb
    sec
    rts
.endproc

ch_end:  .word CH_BG1SC, CH_NBA, CH_OBSEL, CH_TM, $1000 ; (tpl_other: each table's room)

; A16 = bytes (1 or more) from X to Y, in bank $7E (the data bank becomes $7E)
.proc copy7e
    .a16
    .i16
    dec a
    mvn #$7E, #$7E
    rts
.endproc

; the list at X (count, then 4 bytes an entry) to Y, in bank $7E
.proc copy_list
    .a16
    .i16
    lda f:$7E0000,x
    asl
    asl
    inc a
    inc a
    jmp copy7e
.endproc

; the frame-start state but its horizontal scroll, 10 bytes at tpl_sig + 4:
; t & $7BE0, mask, mirror, R0-R5
.proc tpl_start_value           ; A16 = start word k (X = 0, 2, 4, 6, 8)
    .a16
    lda rt_split_on - 1
    and #$FF00
    beq @current
    cpx #0
    bne :+
    lda rt_split_start
    and #$7BE0
    rts
:   lda rt_split_start + 1,x    ; mask, mirror; R0, R1; R2, R3; R4, R5
    rts
@current:
    cpx #0
    bne :+
    lda rt_t
    and #$7BE0
    rts
:   cpx #2
    bne :+
    lda rt_mirror
    xba
    sep #$20
    .a8
    lda rt_mask
    rep #$20
    .a16
    rts
:   lda rt_chr - 4,x
    rts
.endproc

; Z: the start equals the signature's (at tpl_sig + 4)
; X = this buffer's tpl_hash offset (A16 kept)
.proc tpl_hash_x
    .a16
    ldx #0
    pha
    lda b_buf
    cmp #.loword(RT_HDMA_A)
    beq :+
    ldx #2
:   pla
    rts
.endproc

.proc tpl_start_bytes
    .a16
    lda rt_split_on - 1         ; (in a split, most frames: the three words inline)
    and #$FF00
    beq @generic
    ldx tpl_sig
    ldy #0
    lda rt_split_start
    and #$7BE0
    cmp f:$7E0004,x
    bne @out
    ldy #2
    lda rt_split_start + 3      ; mask, mirror
    cmp f:$7E0006,x
    bne @out
    ldy #4
    lda rt_split_start + 5      ; R0, R1
    cmp f:$7E0008,x
    bne @out
    lda #0
@out:
    rts
@generic:
    ldy #0
    jmp tpl_start_from
.endproc
.proc tpl_start_from            ; (from start word Y)
    .a16
:   tyx
    jsr tpl_start_value
    pha
    tya
    clc
    adc tpl_sig
    tax
    pla
    cmp f:$7E0004,x
    bne @out
    iny
    iny
    cpy #6                      ; (R2-R5, the sprites' banks: assigned anew at a patch)
    bne :-
    lda #0
@out:
    rts
.endproc

.proc tpl_start_store
    .a16
    ldy #0
:   tyx
    jsr tpl_start_value
    pha
    tya
    clc
    adc tpl_sig
    tax
    pla
    sta f:$7E0004,x
    iny
    iny
    cpy #10
    bne :-
    rts
.endproc

; the buffer's template but the start's vertical scroll, and no scroll
; entry from a record: its scroll channel written anew from the frame start
; (the entries build_picture makes: the start's, then one at each of the
; NES's vertical wraps), its patch list and compiled lists with them (all
; from the start), the signature's start word this frame's (A16)
.proc tpl_vscroll
    .a16
    lda rt_split_on - 1
    and #$FF00
    beq @current
    lda rt_split_start
    sta b_tmp
    lda rt_split_start + 2
    bra @state
@current:
    lda rt_t
    sta b_tmp
    lda rt_fine_x
@state:
    and #$0007
    sta vs_h
    lda b_tmp
    and #$7BE0
    ldx tpl_sig
    sta f:$7E0004,x             ; (the signature's start word, tpl_start_value 0)
    lda b_tmp
    jsr v_to_x
    ora vs_h
    and #$03FF
    sta vs_h
    lda b_tmp
    jsr v_to_y
    stz b_lbase
    jsr compute_wrap
    lda b_y0
    clc
    adc #6 - 1
    and #$03FF
    sta vs_v
    stz vs_line
    phb
    sep #$20
    .a8
    lda #$7E
    pha
    plb
    rep #$20
    .a16
    ldx tpl_patch
    stz a:$0000,x               ; (no entries yet)
    lda b_buf
    clc
    adc #CH_SCROLL
    tay                         ; Y: the next entry
@wrap:
    lda b_wrap                  ; the wraps above the picture's end
    cmp #SNES_LINES + 6
    bcs @last
    lda b_y0                    ; (apply_wrap: the row after the wrap)
    and #$00FF
    cmp #240
    lda b_y0
    bcs :+
    eor #$0100
:   and #$0100
    sta b_y0
    lda b_wrap
    sta b_lbase
    jsr compute_wrap
    lda b_y0
    sec
    sbc b_lbase
    clc
    adc #6 - 1
    and #$03FF
    pha                         ; the new VOFS
    lda b_lbase
    sec
    sbc #6
    bpl :+
    lda #0
:   cmp vs_line
    beq @replace                ; (the same line: it replaces the pending one)
    lda 1,s
    cmp vs_v
    beq @same                   ; (the same value: the entry goes on)
    lda b_lbase
    sec
    sbc #6
    jsr @entries                ; the pending entry down to that line
    lda b_lbase
    sec
    sbc #6
    sta vs_line
@replace:
    pla
    sta vs_v
    bra @wrap
@same:
    pla
    bra @wrap
@last:
    lda #SNES_LINES
    jsr @entries
    sep #$20
    .a8
    lda #0
    sta a:$0000,y               ; the end mark
    rep #$20
    .a16
    tya                         ; (the table's end: tpl_other)
    sec
    sbc b_buf
    ldx tpl_sig
    sta a:TPL_CHLEN,x
    stz a:TPL_BAND,x            ; (no band entries)
    ; the compiled lists (tpl_compile): no kind 1 entries, all from the start
    ldx #TPL_FAST_A
    lda #.loword(TPL_CODE_A)
    ldy tpl_patch
    cpy #TPL_PAT_A
    beq :+
    ldx #TPL_FAST_B
    lda #.loword(TPL_CODE_B)
:   stx np_fast
    tay
    lda #$006B                  ; (rtl)
    sta a:$0000,y
    stz a:$0000,x
    ldy tpl_patch
    lda a:$0000,y
    sta a:TPL_SLOW,x
    beq @done
    sta tpl_end
@copy:
    lda a:$0002,y               ; offset, source
    sta a:TPL_SLOW + 2,x
    lda a:$0004,y
    sta a:TPL_SLOW + 4,x
    iny
    iny
    iny
    iny
    inx
    inx
    inx
    inx
    dec tpl_end
    bne @copy
@done:
    plb
    rts

; the pending entry (vs_h, vs_v) from line vs_line to line A, at Y, in
; entries of at most 127 lines, each in the patch list (data bank $7E)
@entries:
    sec
    sbc vs_line
    sta we_lines
@more:
    lda we_lines
    beq @out
    cmp #128
    bcc :+
    lda #127
:   sta b_tmp + 2
    sep #$20
    .a8
    sta a:$0000,y               ; line count
    rep #$20
    .a16
    lda vs_h
    sta a:$0001,y
    lda vs_v
    sta a:$0003,y
    ldx tpl_patch               ; the patch entry: offset, from the start
    lda a:$0000,x
    inc a
    sta a:$0000,x
    asl
    asl
    clc
    adc tpl_patch
    dec a
    dec a                       ; (not $0000 - 2,x: that is in the next bank)
    tax
    tya
    inc a
    sec
    sbc b_buf
    sta a:$0000,x
    lda #SRC_START
    sta a:$0002,x
    tya
    clc
    adc #5
    tay
    lda we_lines
    sec
    sbc b_tmp + 2
    sta we_lines
    bra @more
@out:
    rts
.endproc

; A16 = the offset in the buffer (from b_buf) where a scroll entry's HOFS
; is: recorded with the pending entry's source
.proc tpl_entry
    .a16
    pha
    lda tpl_rec
    and #$00FF
    beq @no
    phx
    ldx tpl_patch
    lda f:$7E0000,x             ; entries so far
    cmp #255
    bcs @full
    inc a
    sta f:$7E0000,x
    asl
    asl
    clc
    adc tpl_patch
    tax                         ; (entry n at patch + 4n - 2: + 4 (n+1) - 4 + 2)
    lda 3,s
    sec
    sbc b_buf
    sta f:$7E0000 - 2,x
    lda ch_owner
    sta f:$7E0000,x
    plx
@no:
    pla
    rts
@full:
    lda #1
    sta tpl_abort
    plx
    pla
    rts
.endproc

; A16 = record X's line and kind as the shape keeps them: kind 2's fine X
; (bits 4-6) left out, it is patched
.proc tpl_rec_key
    .a16
    lda f:RT_SPLITS,x
    pha
    and #$0700
    cmp #$0200
    bne :+
    pla
    and #$8FFF
    rts
:   pla
    rts
.endproc

; the same, data bank $7E
.proc tpl_rec_key_b
    .a16
    lda .loword(RT_SPLITS),x
    pha
    and #$0700
    cmp #$0200
    bne :+
    pla
    and #$8FFF
    rts
:   pla
    rts
.endproc

; tpl_compile (data bank $7E): rt_bands' records of this frame (bc_x to
; bc_xend), when each is the source of one scroll entry, in their order, 5
; bytes apart: the template's TPL_BAND (records, the first one's offset, the
; first band, the first entry's offset), their values left to rt_tpl_bands
; (ppu.asm: from the band state when the frame's bands are the same); tb_s0,
; tb_len the records' indexes (tb_len 0: none, the code reads the records)
.proc tpl_band_run
    .a16
    .i16
    ldx tpl_sig
    stz a:TPL_BAND,x
    stz tb_len
.ifndef RT_TEST
    lda bk_n                    ; (rt_bands_keep: before the window)
    bne :+
@oj:
    jmp @out
:   sta tb_cnt                  ; (scratch: the records)
    lda bk_x0
    lsr a
    lsr a
    sta tb_s0
    stz tb_i
    ldx tpl_patch
    lda a:$0000,x
    beq @oj
    sta tb_len                  ; (scratch: the entries left)
@scan:
    inx
    inx
    lda a:$0002,x               ; the source
    sec
    sbc tb_s0
    cmp tb_cnt
    bcs @next                   ; (not one of them; SRC_START too)
    cmp tb_i
    bne @bad                    ; (out of order, or in two entries)
    lda tb_i
    bne :+
    lda a:$0000,x
    sta tb_off
    bra @ok
:   asl a
    asl a
    clc
    adc tb_i
    adc tb_off
    cmp a:$0000,x
    bne @bad
@ok:
    inc tb_i
@next:
    inx
    inx
    dec tb_len
    bne @scan
    lda tb_i
    cmp tb_cnt
    bne @bad
    sta tb_len
    ldx tpl_sig
    lda tb_off
    jsl rt_tpl_band_set
    rts
@bad:
    stz tb_len
@out:
.endif
    rts
.endproc

; the patch: the horizontal scroll replayed through the records (kinds 1,
; 2, 6), then every scroll entry's HOFS from its source
TPL_HX = $A800                  ; (bank $7E) the scroll after each record
; the patch list of this build (tpl_patch) compiled for tpl_apply: its kind
; 1 entries as (HOFS address, record value address) in bank $7E, the others
; (the frame start's, kinds 2 and 6) as they are (A16)
.proc tpl_compile
    .a16
    .i16
    phb
    sep #$20
    .a8
    lda #$7E
    pha
    plb
    rep #$20
    .a16
    ldx #TPL_FAST_A
    ldy #.loword(TPL_CODE_A)
    lda tpl_patch
    cmp #TPL_PAT_A
    beq :+
    ldx #TPL_FAST_B
    ldy #.loword(TPL_CODE_B)
:   stx np_fast
    sty np_code
    stz a:$0000,x               ; (counts)
    stz a:TPL_SLOW,x
    txa
    inc a
    inc a
    sta np_key                  ; (scratch: the next fast entry, the next slow one)
    clc
    adc #TPL_SLOW
    sta np_line
    stz np_scrolls
    jsr tpl_band_run
    ldx tpl_patch
    lda a:$0000,x
    bne :+
    jmp @done
:   sta tpl_end
@entry:
    inx
    inx
    lda a:$0002,x               ; the source
    cmp #SRC_START
    beq @slow
    inc np_scrolls
    pha
    sec
    sbc tb_s0
    cmp tb_len
    pla
    bcc @next                   ; (a band record: rt_tpl_bands)
    asl
    asl
    tay
    lda .loword(RT_SPLITS_C),y  ; (the build's copy)
    and #$0700
    cmp #$0100
    bne @slow
    phx
    tya
    clc
    adc #.loword(RT_SPLITS) + 2
    pha
    lda a:$0000,x               ; the HOFS's offset in the buffer
    clc
    adc b_buf
    ldx np_code                 ; as code: lda value; and #$03FF; sta HOFS
    sta a:$0007,x
    lda #$00AD                  ; (lda abs)
    sta a:$0000,x
    pla                         ; (the record value's address)
    sta a:$0001,x
    lda #$FF29                  ; and #$03FF
    sta a:$0003,x
    lda #$8D03                  ; (sta abs)
    sta a:$0005,x
    txa
    clc
    adc #9
    sta np_code
    plx
    bra @next
@slow:
    phx
    lda a:$0000,x
    pha
    lda a:$0002,x
    ldx np_line
    sta a:$0002,x
    pla
    sta a:$0000,x
    txa
    clc
    adc #4
    sta np_line
    ldx np_fast
    inc a:TPL_SLOW,x
    plx
@next:
    inx
    inx
    dec tpl_end
    beq @done
    jmp @entry
@done:
    ldx np_code
    lda #$006B                  ; rtl
    sta a:$0000,x
    ldx tpl_sig
    lda np_scrolls
    sta a:TPL_SCROLLS,x
    plb
    rts
.endproc

.proc tpl_apply
    .a16
    ; the frame-start horizontal scroll
    lda rt_split_on - 1
    and #$FF00
    beq :+
    lda rt_split_start
    jsr v_to_x
    sta b_tmp
    lda rt_split_start + 2
    bra :++
:   lda rt_t
    jsr v_to_x
    sta b_tmp
    lda rt_fine_x
:   and #$0007
    ora b_tmp
    sta b_tmp                   ; (the start's)
    phb
    sep #$20
    .a8
    lda #$7E                    ; (data bank $7E: the splits, the lists, the
    pha                         ; buffer and the low WRAM, all absolute)
    plb
    rep #$20
    .a16
    ; the kind 1 entries: the record's value, by the code tpl_compile made
.ifndef RT_TEST
    ldx tpl_sig                 ; (no band entries, rt_bands' values deferred:
    lda a:TPL_BAND,x            ; the code reads them from the records)
    bne :+
    lda bd_pend
    beq :+
    jsl rt_bands_flush
:
.endif
    ldx #TPL_FAST_A
    lda tpl_patch
    cmp #TPL_PAT_A
    bne :+
    stx np_fast
    jsl TPL_CODE_A
    bra @bands
:   ldx #TPL_FAST_B
    stx np_fast
    jsl TPL_CODE_B
@bands:
.ifndef RT_TEST
    ldx tpl_sig                 ; the band entries (ppu.asm, from the bands' state)
    lda a:TPL_BAND,x
    beq @slow_list
    jsl rt_tpl_bands
.endif
@slow_list:
    ldx np_fast
    lda a:TPL_SLOW,x
    bne :+
    jmp @done
:   sta tpl_end
    txa
    clc
    adc #TPL_SLOW
    tax
@entry:
    inx
    inx
    lda a:$0002,x               ; the source
    cmp #SRC_START
    bne :+
    lda b_tmp
    bra @put
:   asl
    asl
    tay                         ; its record
.ifndef RT_TEST
    lda bd_pend                 ; (kind 6 reads the kind 1 records before it:
    beq :+                      ; the bands' values, if deferred and after them)
    cpy bc_x
    bcc :+
    jsl rt_bands_flush
:
.endif
    jsr tpl_hx                  ; kinds 2, 6
@put:
    and #$03FF
    pha
    lda a:$0000,x               ; the HOFS's offset in the buffer
    clc
    adc b_buf
    tay
    pla
    sta a:$0000,y
    inx
    inx
    dec tpl_end
    bne @entry
@done:
    plb
    rts
.endproc


; A16 = the horizontal scroll after record Y (kind 2 or 6; data bank $7E,
; b_tmp the start's): kind 2 from its v and fine X; kind 6 its fine X over
; the coarse X of the nearest kind 1 or 2 before it (or the start)
.proc tpl_hx
    .a16
    lda .loword(RT_SPLITS),y
    and #$0700
    cmp #$0200
    bne @six
@two:
    lda .loword(RT_SPLITS),y    ; fine X in the kind's bits 4-6
    and #$7000
    xba
    lsr
    lsr
    lsr
    lsr
    sta we_ptr
    lda .loword(RT_SPLITS) + 2,y
    phx
    jsr v_to_x
    plx
    ora we_ptr
    rts
@six:
    lda .loword(RT_SPLITS) + 2,y
    sta sc_line                 ; (scratch: the fine X)
@back:
    dey
    dey
    dey
    dey
    bmi @start
    lda .loword(RT_SPLITS),y
    and #$0700
    cmp #$0100
    beq @one
    cmp #$0200
    bne @back
    jsr @two
    bra @fine
@one:
    lda .loword(RT_SPLITS) + 2,y
    bra @fine
@start:
    lda b_tmp
@fine:
    and #$FFF8
    ora sc_line
    rts
.endproc


; A16 = the offset in the buffer (absolute in bank $7E) of an OBSEL entry's
; value: recorded with its set (ch_data, the pending entry's)
.proc tpl_obj_entry
    .a16
    pha
    lda tpl_rec
    and #$00FF
    beq @no
    phx
    ldx tpl_obj
    lda f:$7E0000,x
    cmp #63
    bcs @full
    inc a
    sta f:$7E0000,x
    asl
    asl
    clc
    adc tpl_obj
    tax
    lda 3,s
    sec
    sbc b_buf
    sta f:$7E0000 - 2,x
    lda ch_data + 12            ; (channel 3's pending data: its set)
    and #$00FF
    sta f:$7E0000,x
    plx
@no:
    pla
    rts
@full:
    lda #1
    sta tpl_abort
    plx
    pla
    rts
.endproc

; at a patch: the sprites' sets as the template's, the first (the frame
; start's) with this frame's R2-R5, their images assigned anew, and every
; OBSEL entry given its set's image
.proc tpl_apply_obj
    .a16
    ldx tpl_sig
    txa
    clc
    adc #TPL_OBJCFG
    tax
    lda f:$7E0000,x
    sta n_obj
    asl
    asl
    sta b_tmp                   ; (the sets' bytes: the rest is not read)
    ldy #0
    bra :++
:   lda f:$7E0002,x
    sta obj_cfg,y
    inx
    inx
    iny
    iny
:   cpy b_tmp
    bcc :--
    lda rt_split_on - 1
    and #$FF00
    beq :+
    lda rt_split_start + 7      ; R2, R3; R4, R5
    sta obj_cfg
    lda rt_split_start + 9
    sta obj_cfg + 2
    bra :++
:   lda rt_chr + 2
    sta obj_cfg
    lda rt_chr + 4
    sta obj_cfg + 2
:   sep #$20
    .a8
    jsr assign_obj
    rep #$20
    .a16
    ; the sets' images as the entries have them (most frames): nothing to write
    ldx tpl_sig
.repeat 4, k
    lda cfg_slot + 8 + 2 * k
    cmp f:$7E0000 + TPL_OBJIMG + 2 * k,x
    bne @images
.endrepeat
    rts
@images:
.repeat 4, k
    lda cfg_slot + 8 + 2 * k
    sta f:$7E0000 + TPL_OBJIMG + 2 * k,x
.endrepeat
    ldx tpl_obj
    lda f:$7E0000,x
    beq @done
    sta b_tmp + 2
@entry:
    inx
    inx
    lda f:$7E0002,x             ; the set
    clc
    adc #8
    tay
    lda cfg_slot,y              ; its image
    and #$0007
    tay
    phx
    tyx
    lda f:obj_obsel,x
    sta b_tmp                   ; its OBSEL value
    plx
    lda f:$7E0000,x             ; the entry's offset
    clc
    adc b_buf
    phx
    tax
    sep #$20
    .a8
    lda b_tmp
    sta f:$7E0000,x
    rep #$20
    .a16
    plx
    inx
    inx
    dec b_tmp + 2
    bne @entry
@done:
    rts
.endproc

; after a full build: the template stands (the CHR images as now) unless it
; could not be one
.proc tpl_done
    .a8
    .i16
    lda tpl_rec
    beq @out
    stz tpl_rec
    rep #$20
    .a16
    ldx tpl_sig
    lda tpl_abort
    and #$00FF
    beq @keep
    lda #$FFFF
    sta f:$7E0000,x
    sep #$20
    .a8
@out:
    rts
@keep:
    .a16
    lda img_epoch
    sta f:$7E0002,x
    jsr tpl_compile
    ldx tpl_sig
    txa
    clc
    adc #TPL_OBJCFG
    tax
    lda n_obj
    sta f:$7E0000,x
    ldy #0
@cfg:
    lda obj_cfg,y
    sta f:$7E0002,x
    inx
    inx
    iny
    iny
    cpy #32
    bne @cfg
    ldx tpl_sig                 ; (the BG sets and images, for tpl_bg_patch: not
    lda tpl_bgdep               ; when a record changes one of R0/R1 alone, its set
    and #$00FF                  ; following from the start's)
    bne @no_bg
    lda n_bg
    cmp #6
    bcc @bg_sets
@no_bg:
    lda #0
@bg_sets:
    sta f:$7E0000 + TPL_BGCFG,x
.repeat 5, k
    lda bg_cfg + 2 * k
    sta f:$7E0000 + TPL_BGCFG + 2 + 2 * k,x
.endrepeat
    lda ln_bad
    and #$00FF
    eor #$0001
    sta f:$7E0000 + TPL_LINES,x
    lda cfg_slot
    sta f:$7E0000 + TPL_BGIMG,x
    lda cfg_slot + 2
    sta f:$7E0000 + TPL_BGIMG + 2,x
    lda cfg_slot + 3
    sta f:$7E0000 + TPL_BGIMG + 3,x
                                ; (the OBJ sets' images the OBSEL entries got)
.repeat 4, k
    lda cfg_slot + 8 + 2 * k
    sta f:$7E0000 + TPL_OBJIMG + 2 * k,x
.endrepeat
.repeat 5, k                    ; (the tables' ends: tpl_other copies them)
    lda ch_ptr + 2 * k
    sta f:$7E0000 + TPL_CHLEN + 2 * k,x
.endrepeat
    sep #$20
    .a8
    rts
.endproc

; --- the CHR images -----------------------------------------------------------------
; Each set gets an image: the one (not taken by another set this frame) that
; holds most of its blocks; the missing blocks are queued within the budget.
; Then the BG12NBA / OBSEL tables get the images' values instead of the sets'
; indexes.
.proc assign_images
    .a8
    .i16
    ; the same sets as the last frame, each in its image whole: the same
    ; images, nothing to load (most frames)
    rep #$20
    .a16
    bra @begin
@tofull:
    jmp @full
@begin:
    lda n_bg
    cmp last_n_bg
    bne @tofull
    lda n_obj
    cmp last_n_obj
    bne @tofull
    ldx #0
    ldy #0                      ; the set
@same_bg:
    cpy n_bg
    beq @bg_ok
    lda bg_cfg,x
    cmp last_bg_cfg,x
    bne @tofull
    sta b_tmp
    lda cfg_slot,y
    and #$0007
    asl
    phx
    tax
    lda bg_slot,x
    plx
    cmp b_tmp
    bne @tofull
    inx
    inx
    iny
    bra @same_bg
@bg_ok:
    ldx #0
    ldy #0
@same_obj:
    cpy n_obj
    beq @fast
    lda obj_cfg,x
    cmp last_obj_cfg,x
    bne @tofull
    lda obj_cfg + 2,x
    cmp last_obj_cfg + 2,x
    bne @tofull
    lda cfg_slot + 8,y
    and #$0007
    asl
    asl
    phx
    tax
    lda obj_slot,x
    sta b_tmp
    lda obj_slot + 2,x
    plx
    cmp obj_cfg + 2,x
    bne @tofull
    lda b_tmp
    cmp obj_cfg,x
    bne @tofull
    inx
    inx
    inx
    inx
    iny
    bra @same_obj
@fast:
    sep #$20
    .a8
    ldy #2
    jsr fix_table
    ldy #3
    jsr fix_table
    rts
@full:
    .a16
    ; (the BG images as they were: templates made before stay right if
    ; they still are after this, img_epoch)
    ldx #8
:   lda bg_slot,x
    sta bg_before,x
    lda cfg_slot,x
    sta bg_before + 10,x
    dex
    dex
    bpl :-
    ; (kept for the next frame's test)
    lda n_bg
    sta last_n_bg
    lda n_obj
    sta last_n_obj
    ldx #14
:   lda bg_cfg,x
    sta last_bg_cfg,x
    dex
    dex
    bpl :-
    ldx #30
:   lda obj_cfg,x
    sta last_obj_cfg,x
    dex
    dex
    bpl :-
    sep #$20
    .a8
    ; the OBJ sets first: their blocks go with the objects (rt_frame_end
    ; queues both for one vblank), so a budget too short for every block
    ; leaves a BG block for the next vblank rather than an OBJ block
    ; (tests/test_snes_oam_chr.py)
    jsr assign_obj
    ldx #7
:   stz slot_used,x
    dex
    bpl :-
    ldx #0                      ; BG sets
@bg:
    cpx n_bg
    beq @bg_done
    phx
    jsr bg_set
    plx
    inx
    bra @bg
@bg_done:
    rep #$20
    .a16
    ldx #8
:   lda bg_slot,x
    cmp bg_before,x
    bne @bg_changed
    lda cfg_slot,x
    cmp bg_before + 10,x
    bne @bg_changed
    dex
    dex
    bpl :-
    bra :+
@bg_changed:
    inc img_epoch               ; (templates made before are stale)
:   sep #$20
    .a8
    ; the tables: index -> image value
    ldy #2
    jsr fix_table
    ldy #3
    jsr fix_table
    rts
.endproc

; the OBJ sets' images (n_obj, obj_cfg), loading what is missing
.proc assign_obj
    .a8
    .i16
    ; the same sets as the last time, each in its image whole: nothing to do
    rep #$20
    .a16
    lda n_obj
    cmp ao_n
    bne @full
    lda ao_ok - 1               ; (high byte)
    and #$FF00
    beq @full
    ldx #0
    ldy #0                      ; the set
@same:                          ; (the images hold the last pass's sets whole:
    cpy n_obj                   ; only obj_set's passes change them)
    beq @fast
    lda obj_cfg,x
    cmp ao_cfg,x
    bne @full
    lda obj_cfg + 2,x
    cmp ao_cfg + 2,x
    bne @full
    inx
    inx
    inx
    inx
    iny
    bra @same
@fast:
    sep #$20
    .a8
    rts
@full:
    .a16
    lda n_obj
    sta ao_n
    ldx #30
:   lda obj_cfg,x
    sta ao_cfg,x
    dex
    dex
    bpl :-
    sep #$20
    .a8
    lda #1                      ; (obj_block clears it for a block deferred)
    sta ao_ok
    ldx #7
:   stz slot_used,x
    dex
    bpl :-
    ldx #0
@obj:
    cpx n_obj
    beq @obj_done
    phx
    jsr obj_set
    plx
    inx
    bra @obj
@obj_done:
    rts
.endproc

; X = BG set: its image (cfg_slot,x), loading what is missing
.proc bg_set                   ; X = BG set: its image (cfg_slot,x), loading what is missing
    .a8
    .i16
    stx b_tmp + 3               ; (the set, < 8)
    rep #$20
    .a16
    txa
    asl
    tax
    lda bg_cfg,x                ; the set's two blocks
    sta b_tmp
    sep #$20
    .a8
    ; the free image holding most of it (score = 1 + blocks held)
    stz b_tmp + 2
    lda #$FF
    sta best
    ldy #0
@try:
    lda slot_used,y
    bne @skip
    rep #$20
    .a16
    tya
    asl
    tax
    sep #$20
    .a8
    lda #1
    sta best + 1
    lda bg_slot,x
    cmp b_tmp
    bne :+
    inc best + 1
:   lda bg_slot + 1,x
    cmp b_tmp + 1
    bne :+
    inc best + 1
:   lda best + 1
    cmp b_tmp + 2
    bcc @skip
    beq @skip
    sta b_tmp + 2
    tya
    sta best
@skip:
    iny
    cpy #5
    bne @try
    lda best
    rep #$20
    .a16
    and #$0007
    tax
    sep #$20
    .a8
    lda #1
    sta slot_used,x
    txa
    pha
    lda b_tmp + 3
    rep #$20
    .a16
    and #$0007
    tay
    sep #$20
    .a8
    pla
    sta cfg_slot,y
    ; the blocks
    stz b_tmp + 2
    jsr bg_block
    lda #1
    sta b_tmp + 2
    jsr bg_block
    rts
.endproc

; block A (0, 1) of the BG image Y/2 from the set in b_tmp
.proc bg_block                 ; block b_tmp + 2 (0, 1) of BG image best from the set in b_tmp
    .a8
    .i16
    lda best
    asl
    clc
    adc b_tmp + 2
    rep #$20
    .a16
    and #$00FF
    tax                         ; bg_slot index
    sep #$20
    .a8
    lda b_tmp + 2
    beq :+
    lda b_tmp + 1
    bra :++
:   lda b_tmp
:   cmp bg_slot,x
    beq @done
    pha
    rep #$20
    .a16
    lda budget
    cmp #2048
    sep #$20
    .a8
    pla
    bcc @defer
    sta bg_slot,x
    rep #$20                    ; the bank pair's 2bpp data
    .a16
    and #$00FF
    sta vb_tmp
    asl
    adc vb_tmp
    tax
    lda f:rt_chr_bg,x
    sta q_src
    sep #$20
    .a8
    lda f:rt_chr_bg + 2,x
    sta q_src + 2
    lda best                    ; to the image's VRAM + block * $400 words
    asl
    rep #$20
    .a16
    and #$00FF
    tax
    lda f:bg_vram,x
    sta vb_tmp
    lda b_tmp + 2
    and #$00FF
    beq :+
    lda #$0400
:   clc
    adc vb_tmp
    sta vb_tmp
    sep #$20
    .a8
    ldx #2048
    lda #Q_VRAM
    jsr q_add
    bra @done
@defer:
    lda #$FF
    sta bg_slot,x               ; (loaded later: the image holds neither)
    jsr defer
    lda #1                      ; (and not by a template patched next frame,
    sta tpl_abort               ; which assigns no image: a full build)
@done:
    rts
.endproc

; X = OBJ set: the free image holding most of its blocks (score 1 + the
; blocks held, the first best), then its blocks (obj_block where one is not
; there yet). Inline, as obj_score and four obj_block calls left the
; images, the queue and the scratch bytes (best, b_tmp, ch_new, vb_row,
; vb_nt, vb_run)
.proc obj_set                  ; X = OBJ set
    .a8
    .i16
    stx b_tmp + 3
    rep #$20
    .a16
    txa
    asl
    asl
    tax
    lda obj_cfg,x
    sta b_tmp                   ; blocks 0, 1 in b_tmp, 2, 3 in ch_new (free now)
    lda obj_cfg + 2,x
    sta ch_new
    sep #$20
    .a8
    stz b_tmp + 2
    lda #$FF
    sta best
    ; (the first free image holding all four blocks is the one the scores
    ; pick, and nothing is loaded: most full passes)
    rep #$20
    .a16
    ldx #0
    ldy #0
@whole_try:
    lda slot_used,y
    and #$00FF
    bne :+
    lda obj_slot,x
    cmp b_tmp
    bne :+
    lda obj_slot + 2,x
    cmp ch_new
    bne :+
    tyx
    jmp @whole
:   inx
    inx
    inx
    inx
    iny
    cpy #3
    bne @whole_try
    sep #$20
    .a8
    ldx #0                      ; obj_slot index
    ldy #0                      ; the image
@try:
    lda slot_used,y
    bne @skip
    lda #1
    sta best + 1                ; the score
    lda obj_slot,x
    cmp b_tmp
    bne :+
    inc best + 1
:   lda obj_slot + 1,x
    cmp b_tmp + 1
    bne :+
    inc best + 1
:   lda obj_slot + 2,x
    cmp ch_new
    bne :+
    inc best + 1
:   lda obj_slot + 3,x
    cmp ch_new + 1
    bne :+
    inc best + 1
:   lda best + 1
    cmp b_tmp + 2
    bcc @skip
    beq @skip
    sta b_tmp + 2
    tya
    sta best
@skip:
    inx
    inx
    inx
    inx
    iny
    cpy #3
    bne @try
    lda best
    rep #$20
    .a16
    and #$0007
    tax
    sep #$20
    .a8
    lda #1
    sta slot_used,x
    txa
    pha
    lda b_tmp + 3
    rep #$20
    .a16
    and #$0007
    tay
    sep #$20
    .a8
    pla
    sta cfg_slot + 8,y
    rep #$20
    .a16
    lda best
    and #$0007
    asl
    asl
    tax                         ; obj_slot index of block 0
    sep #$20
    .a8
    ldy #0
@block:
    cpy #2
    bcs :+
    lda b_tmp,y
    bra :++
:   lda ch_new - 2,y
:   cmp obj_slot,x
    beq @there
    phx
    phy
    rep #$20
    .a16
    txa
    lsr
    lsr
    tax                         ; the image
    sep #$20
    .a8
    jsr obj_block
    ply
    plx
    bra @next
@there:
    cpy #3                      ; (the last: obj_block's scratch as it leaves it)
    bne @next
    sta vb_run
    sty vb_nt
    rep #$20
    .a16
    txa
    lsr
    lsr
    sta vb_row
    sep #$20
    .a8
@next:
    inx
    iny
    cpy #4
    bne @block
    rep #$20
    .a16
    txa
    lsr
    lsr
    dec a                       ; (X the image, Y 4: as the loop of calls left them)
    tax
    sep #$20
    .a8
    rts
@whole:                         ; X = the image (A 16 bits)
    sep #$20
    .a8
    txa
    sta best
    lda #5
    sta b_tmp + 2               ; (its score; best + 1, the last free image's
    lda #1                      ; score, is not read after)
    sta slot_used,x
    lda b_tmp + 3
    rep #$20
    .a16
    and #$0007
    tay
    sep #$20
    .a8
    txa
    sta cfg_slot + 8,y
    lda ch_new + 1              ; (obj_block's scratch, as block 3 leaves it)
    sta vb_run
    stx vb_row
    ldy #3
    sty vb_nt
    iny
    rts
.endproc

; block Y (0-3) of OBJ image X
.proc obj_block
    .a8
    .i16
    stx vb_row                  ; (scratch)
    sty vb_nt
    cpy #2
    bcs :+
    lda b_tmp,y
    bra :++
:   lda ch_new - 2,y
:   sta vb_run                  ; the bank
    rep #$20
    .a16
    lda vb_row
    asl
    asl
    clc
    adc vb_nt
    tax                         ; obj_slot index
    sep #$20
    .a8
    lda vb_run
    cmp obj_slot,x
    beq @done
    rep #$20
    .a16
    lda budget
    cmp #2048
    sep #$20
    .a8
    bcc @defer
    lda vb_run
    sta obj_slot,x
    rep #$20
    .a16
    and #$00FF
    sta vb_tmp
    asl
    adc vb_tmp
    tax
    lda f:rt_chr_obj,x
    sta q_src
    sep #$20
    .a8
    lda f:rt_chr_obj + 2,x
    sta q_src + 2
    rep #$20
    .a16
    lda vb_row
    asl
    tax
    lda f:obj_vram,x
    sta vb_tmp
    lda vb_nt
    xba
    asl
    asl                         ; block * $400 words
    clc
    adc vb_tmp
    sta vb_tmp
    sep #$20
    .a8
    ldx #2048
    lda #Q_VRAM
    jsr q_add
    bra @done
@defer:
    lda #$FF
    sta obj_slot,x
    cmp vb_run                  ; (bank $FF: assign_obj's test takes the mark
    beq :+                      ; for the bank, as before)
    stz ao_ok
:   jsr defer
    lda #1                      ; (as bg_block)
    sta tpl_abort
@done:
    rts
.endproc

; channel Y (2: BG12NBA, 3: OBSEL): each entry's set index -> its image's register value
.proc fix_table
    .a8
    .i16
    phy
    rep #$20
    .a16
    tya
    asl
    tay
    tyx
    lda f:ch_base,x
    clc
    adc b_buf
    tax
    sep #$20
    .a8
    ply
@entry:
    lda f:$7E0000,x
    beq @done
    phx
    lda f:$7E0001,x
    rep #$20
    .a16
    and #$0007
    cpy #3
    bne :+
    ora #$0008                  ; OBJ sets' images at cfg_slot + 8
:   tax
    sep #$20
    .a8
    lda cfg_slot,x
    rep #$20
    .a16
    and #$00FF
    tax
    sep #$20
    .a8
    cpy #3
    beq :+
    lda f:bg_nba,x
    bra :++
:   lda f:obj_obsel,x
:   plx
    sta f:$7E0001,x
    inx
    inx
    bra @entry
@done:
    rts
.endproc
