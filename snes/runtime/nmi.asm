; nmi.asm -- the game on the SNES: start-up into the NES reset handler and
; the NMI that runs the NES NMI handler (docs/snes-port.md 3.2, 3.9).
;
;   rt_boot_game   after the SNES start-up (snes/boot.asm): the runtime, the
;                  sound program, then the NES reset handler in view 0, in
;                  native mode with 8-bit registers and the stack in page 1
;   rt_nmi         the SNES NMI: the vblank's transfers (rt_vblank); then,
;                  once the game runs and its PPUCTRL has NMIs on, the NES
;                  NMI handler, entered as an interrupt would enter it: its
;                  RTI comes back here, and the frame's work for the next
;                  vblank (rt_frame_end) and the sound packet follow
;
; The NES vectors are read from the program's bank 31: the NMI handler at
; $FFFA, the reset handler at $FFF8 (the SNES build keeps a copy there: $FFFC
; is the SNES reset vector; snes/program.cfg).

.p816
.smart

.include "rt.inc"

.export rt_boot_game, rt_nmi, rt_game_on, rt_nmis
.import rt_init, rt_apu_upload, rt_vblank, rt_frame_end, rt_apu_frame
.import rt_ctrl, rt_views_on, rt_view_bank, rt_prg

.segment "BSS"
rt_game_on:     .res 1
rt_nmis:        .res 2      ; SNES NMIs since start-up
rt_nmi_depth:   .res 1      ; rt_nmi's nesting (an NMI in the NES handler of a lagging frame)
rt_nmi_vec:     .res 3      ; the NES NMI handler in the current view (JML [])
rt_reset_vec:   .res 3

.segment "CODE"

.proc rt_boot_game
    sep #$20
    rep #$10
    .a8
    .i16
    jsl rt_init
    jsl rt_apu_upload
    lda #$80
    pha
    plb
    ldx $FFFA               ; (bank $80: view 0's bank 31)
    stx rt_nmi_vec
    ldx $FFF8
    stx rt_reset_vec
    lda #$80
    sta rt_view_bank
    sta rt_reset_vec + 2
    lda #1                  ; view 0 holds banks 0 and 1: R7 = 0, R6 = 1
    sta rt_prg
    stz rt_prg + 1
    lda #1
    sta rt_views_on
    sta rt_game_on
    lda #$80
    sta NMITIMEN            ; NMIs (no auto-joypad read: the game reads the pads itself)
    pea $0000
    pld
    ldx #$01FF
    txs
    sep #$30
    .a8
    .i8
    jml [rt_reset_vec]
.endproc

.proc rt_nmi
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
    lda #$00
    pha
    plb
    pea $0000
    pld
    lda RDNMI
    rep #$20
    .a16
    inc rt_nmis
    sep #$20
    .a8
    inc rt_nmi_depth
    jsl rt_vblank
    lda rt_game_on
    beq done
    lda rt_ctrl
    bpl done                ; the game's NMIs are off
    lda rt_view_bank
    sta rt_nmi_vec + 2
    pha
    plb                     ; the data bank on the view, as the game expects
    sep #$30
    .i8
    phk                     ; an interrupt's frame: bank, address, P
    pea nmi_back
    sei
    php
    jml [rt_nmi_vec]
nmi_back:                   ; (the NES NMI handler's RTI)
    lda f:rt_nmi_depth
    cmp #2
    bcs :+                  ; nested (a lagging frame): the outer one prepares the vblank
    jsl rt_frame_end
:   jsl rt_apu_frame
done:
    lda f:rt_nmi_depth
    dec a
    sta f:rt_nmi_depth
    rep #$30
    .a16
    .i16
    pld
    plb
    ply
    plx
    pla
    rti
.endproc
