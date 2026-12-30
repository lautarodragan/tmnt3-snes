; nmi.asm -- the game on the SNES: start-up into the NES reset handler and
; the NMI that runs the NES NMI handler (docs/snes-port.md 3.2, 3.9).
;
;   rt_boot_game   after the SNES start-up (snes/boot.asm): the runtime, the
;                  sound program, then the NES reset handler in view 0, in
;                  native mode with 8-bit registers and the stack in page 1
;   rt_nmi         the SNES NMI: the NES frame's end (its IRQs still due,
;                  irq.asm), the vblank's transfers (rt_vblank); then, once
;                  the game runs and its PPUCTRL has NMIs on, the NES NMI
;                  handler, entered as an interrupt would enter it: its RTI
;                  comes back here, and the frame's work for the next vblank
;                  (rt_frame_end: after the frame's last IRQ if it has IRQs
;                  to come, rt_irq_end) and the sound packet follow
;
; The NES vectors are read from the program's bank 31: the NMI handler at
; $FFFA, the reset handler at $FFF8 (the SNES build keeps a copy there: $FFFC
; is the SNES reset vector; snes/program.cfg).

.p816
.smart

.include "rt.inc"

.export rt_boot_game, rt_nmi, rt_game_on, rt_nmis, rt_irq_end, rt_nmi_deferred, rt_priv_sp, rt_nes_sp
.import rt_init, rt_apu_upload, rt_vblank, rt_frame_end, rt_apu_frame
.import rt_bank_select
.import rt_ctrl, rt_views_on, rt_view_bank, rt_prg, rt_split_on, rt_split_count, rt_verify_take_rng, hud_frame
.import rt_irq_frame, rt_irq_due, rt_nmitimen, rt_irq_init, rt_in_irq, rt_irq_soon, rt_nmi_writes, rt_irq_vblank_done

.segment "BSS"
rt_game_on:     .res 1
rt_nmis:        .res 2      ; SNES NMIs since start-up
rt_nmi_depth:   .res 1      ; rt_nmi's nesting (an NMI in the NES handler of a lagging frame)
rt_nmi_vec:     .res 3      ; the NES NMI handler in the current view (JML [])
rt_reset_vec:   .res 3
nmi_a:          .res 2      ; (GLUE_ENTER / GLUE_LEAVE's words)
nmi_s:          .res 2
nmi_x:          .res 2
rt_priv_sp:     .res 2      ; the interrupts' own stack (rt.inc)
rt_nes_sp:      .res 2
end_pending:    .res 1      ; the frame's IRQs are still to come: rt_frame_end waits
nmi_pending:    .res 1      ; an NMI came in the runtime: the rest waits (rt_nmi_deferred)

.segment "CODE"

.proc rt_boot_game
    sep #$20
    rep #$10
    .a8
    .i16
    jsl rt_init
    jsl rt_irq_init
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
    ldx #RT_STACK
    stx rt_priv_sp
    lda #$80
    sta rt_nmitimen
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
    GLUE_ENTER nmi_a, nmi_s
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
    TLOG 1
    ; the runtime is not reentrant: an NMI in it (the interrupted bank is
    ; the runtime's) does the vblank's transfers only (they take a frame's
    ; work only once it is complete) and leaves the rest to an SNES IRQ
    ; taken as soon as the runtime is left, or to the end of the game's IRQ
    ; handler (irq.asm)
    ldy #4
    lda (12,s),y            ; the interrupted code's bank (the interrupt's frame)
    cmp #^rt_nmi
    beq @later
    lda rt_in_irq           ; the game's IRQ handler: the NES NMI handler waits for
    bmi @later              ; it too (on the NES the IRQs are long done by the vblank)
    lda rt_bank_select      ; hw_map_pair's remap (bank 31, bit 7): an NMI handler that
    bmi @later              ; maps the pair being mapped would find rt_prg ahead of the view
    lda rt_nmi_depth        ; and an NMI in the NES NMI handler of a lagging frame
    cmp #2                  ; (one in the frame's own: its lagging path, nmi_lagged,
    bcc :+                  ; which on the NES is done long before the next vblank)
@later:
    jsl rt_vblank
    jsl rt_irq_soon
    lda #1
    sta nmi_pending
    bra @out
:   lda #1
    jsr nmi_body
    jsl rt_nmi_deferred     ; (one that waited for the NES NMI handler)
@out:
    sep #$20
    rep #$10
    lda #0
    pha
    plb
    VIEW_RETURN
    GLUE_LEAVE nmi_x
.endproc

; from irq.asm: the NMI's work the runtime was in the way of
.proc rt_nmi_deferred
    php
    rep #$30
    phb
    phd
    sep #$20
    .a8
    lda #0
    pha
    plb
    pea $0000
    pld
@again:
    lda nmi_pending
    beq :+
    lda rt_nmi_depth        ; (in the NES NMI handler of a lagging frame: later,
    cmp #2                  ; when it is done)
    bcs :+
    stz nmi_pending
    TLOG 9
    lda #0
    jsr nmi_body
    bra @again
:   rep #$30
    pld
    plb
    plp
    rtl
.endproc

; the vblank's transfers (A = 1: from the NMI; 0: deferred, they were done
; then), the NES frame's end and the NES NMI handler.
; Called with DB 0, D 0, 8-bit A, I set.
.proc nmi_body
    .a8
    beq :+
    jsl rt_vblank           ; (first: the transfers must be done in the vblank)
:   pha
    inc rt_nmi_depth
    lda rt_in_irq           ; (not in the game's IRQ handler: rt_nmi waits for its end)
    pha
    stz rt_in_irq
    ; the NES frame ends: its last IRQs, then its records (for the next
    ; vblank: this one has been used)
    lda rt_game_on
    beq :+
    jsl rt_irq_frame
    lda end_pending
    beq @drop
    stz end_pending
    TLOG 7
    jsl rt_frame_end
    TLOG 8
    bra :+
@drop:
    ; records with no rt_frame_end to take them: a lagging frame's IRQs (its
    ; NES NMI handler is still running). They would pile up frame after
    ; frame: dropped (the NES shows that frame's picture again)
    stz rt_split_on
    stz hud_frame
    rep #$20
    .a16
    stz rt_split_count
    sep #$20
    .a8
:   lda rt_game_on
    beq done
    lda rt_ctrl
    bpl done                ; the game's NMIs are off
    lda rt_view_bank
    sta rt_nmi_vec + 2
    pha
    plb                     ; the data bank on the view, as the game expects
    lda #$80                ; (its vblank part: irq.asm, rt_nmi_writes)
    sta rt_nmi_writes
    jsl rt_verify_take_rng  ; (VERIFY builds: the harness's RNG for this frame)
    CALL_NES rt_nmi_vec, nmi_back
    sep #$20
    .a8
    jsl rt_irq_vblank_done  ; (if the handler did not read the joypads)
    TLOG 2
    lda f:rt_nmi_depth
    cmp #2
    bcs @apu                ; nested (a lagging frame): the outer one prepares the vblank
    jsl rt_irq_due
    bcc :+
    lda #1                  ; IRQs to come: after the last one (irq.asm), or at the
    sta f:end_pending       ; next NMI
    bra @apu
:   jsl rt_frame_end
@apu:
    jsl rt_apu_frame
done:
    sep #$20
    .a8
    lda #0
    pha
    plb
    pla
    sta rt_in_irq
    dec rt_nmi_depth
    pla
    rts
.endproc

; from irq.asm after an IRQ handler, when the frame has no IRQ left: the
; frame's work for the next vblank, if the NMI left it for then
.proc rt_irq_end
    php
    sep #$20
    .a8
    lda f:end_pending
    beq :+
    lda #0
    sta f:end_pending
    ; (an NMI meanwhile, in the runtime, leaves the NES NMI handler for
    ; after: rt_nmi)
    TLOG 3
    jsl rt_frame_end
    TLOG 4
:   plp
    rtl
.endproc
