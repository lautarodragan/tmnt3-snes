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
;                  (the frame's IRQs, rt_irq_rest, then rt_frame_end) follows
;
; The NES vectors are read from the program's bank 31: the NMI handler at
; $FFFA, the reset handler at $FFF8 (the SNES build keeps a copy there: $FFFC
; is the SNES reset vector; snes/program.cfg).

.p816
.smart

.include "rt.inc"

.export rt_sound_take, rt_sound_owe, rt_boot_game, rt_nmi, rt_game_on, rt_nmis, rt_nmi_deferred, rt_priv_sp, rt_nes_sp
.export rt_nmi_depth, rt_nmi_lost, rt_late, rt_nes_nmi
.export nmi_pending, nmi_pend_state, nmi_state_now   ; (for the debugging tools' labels)
.import vs_nes_t, VS_T_PRE
.import rt_init, rt_apu_upload, rt_vblank, rt_frame_end, rt_apu_pump, rt_wave_fix
.import rt_bank_select, rt_nmi_prologue
.import rt_ctrl, rt_views_on, rt_view_bank, rt_prg, rt_split_on, rt_split_count, rt_verify_take_rng, hud_frame
.import rt_irq_frame, rt_irq_due, rt_irq_rest, rt_nmitimen, rt_irq_init, rt_in_irq, rt_irq_soon, rt_nmi_writes, rt_irq_vblank_done

.segment "BSS"
rt_game_on:     .res 1
rt_nmis:        .res 2      ; SNES NMIs since start-up
rt_nmi_depth:   .res 1      ; rt_nmi's nesting (an NMI in the NES handler of a lagging frame)
rt_nes_nmi:     .res 1      ; the NES NMI handlers running (nmi_body; ppu.asm rt_wave)
rt_nmi_vec:     .res 3      ; the NES NMI handler in the current view (JML [])
rt_reset_vec:   .res 3
nmi_a:          .res 2      ; (GLUE_ENTER / GLUE_LEAVE's words)
nmi_s:          .res 2
nmi_x:          .res 2
rt_priv_sp:     .res 2      ; the interrupts' own stack (rt.inc)
rt_nes_sp:      .res 2
nmi_pending:    .res 1      ; an NMI came in the runtime: the rest waits (rt_nmi_deferred)
nmi_state_now:  .res 1      ; the game's NMIs at the vblank nmi_body runs for (nmi_state)
nmi_pend_state: .res 1      ; the same, of the vblanks a waiting one stands for
rt_sound_owed:  .res 1      ; runs of the sound driver owed for vblanks whose NES NMI handler never ran
rt_late:        .res 1      ; the NES NMI handler running and the vblank: 0 none since it
                            ; began, 1 the next handler waits for its end (nmi_pending),
                            ; 2 a second one came: this frame lags, as on the NES
rt_nmi_lost:    .res 1      ; vblanks with the game's NMIs off (ppu.asm rt_vram_screen counts them)
SOUND_OWED_MAX = 8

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
    lda #$81
    sta rt_nmitimen
    sta NMITIMEN            ; NMIs, the auto-joypad read (ppu.asm, rt_read_pads)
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
    ; handler (irq.asm). The runtime's code in WRAM (bank $7E: the
    ; templates' scroll entries compiled by split.inc's tpl_compile, called
    ; from rt_frame_end) is the runtime too: an NMI there that ran the NES
    ; NMI handler would run it inside rt_frame_end, and every NES NMI handler
    ; after it nested (no frame end until one of them ends before a vblank:
    ; stage 2 2P showed no new picture for 16 frames)
    ldy #4
    lda (12,s),y            ; the interrupted code's bank (the interrupt's frame)
    cmp #^rt_nmi
    beq @later
    cmp #$7E
    beq @later
    cmp #$DF                ; (RUNTIME2: the native draw_objects, oam.asm)
    beq @later
    lda rt_in_irq           ; the game's IRQ handler: the NES NMI handler waits for
    bmi @later              ; it too (on the NES the IRQs are long done by the vblank)
    lda rt_nmi_depth        ; and an NMI in the NES NMI handler of a lagging frame
    cmp #2
    bcs @later
    ; an NMI in a frame's own NES NMI handler: its logic runs past the vblank.
    ; On the NES the frame lags (nmi_lagged: the logic does not advance). Here
    ; the next NES NMI handler waits for the end of this one and runs then
    ; (rt_nmi_deferred), late but not lost: a frame over the budget takes its
    ; excess from the next one's idle time, and only what the frames
    ; together do not have room for lags. One vblank only: at a second one in
    ; the same handler (a screen load with the NMIs on) the frame lags as on
    ; the NES, the run of the sound driver of the first one owed
    lda rt_nes_nmi
    beq @now
    lda rt_late
    bne @again
    jsr nmi_state           ; (the game's NMIs off: a vblank lost, as on the NES)
    bpl @now
    inc rt_late
    bra @later
@again:
    dec a
    bne @now
    inc rt_late
    stz nmi_pending
    stz nmi_pend_state
    jsr owe
    bra @now
@later:
    jsl rt_vblank
    jsl rt_irq_soon
    lda nmi_pending         ; one waiting already: this vblank's NES NMI handler
    beq @pend               ; will not run. On the NES it would have run, or its
    lda rt_late
    dec a
    bne :+
    inc rt_late             ; (one that waited for the handler still running: that
    stz nmi_pend_state      ; frame lags, rt_nmi_deferred has this one)
    jsr owe
    bra @pend
:
    lda rt_game_on          ; lagging path, and either runs the sound driver:
    beq @pend               ; that run is owed (rt_sound_owed), if the game's
    jsr nmi_state           ; NMIs are on (or off only in the NES NMI handler's
    bne @owe                ; start, rt_nmi_prologue)
    inc rt_nmi_lost         ; (off: a vblank lost, as on the NES)
    bra @pend
@owe:
    jsr owe
@pend:
    jsr nmi_state           ; (the deferred one runs the NES NMI handler if the
    tsb nmi_pend_state      ; game's NMIs were on at one of its vblanks)
    lda #1
    sta nmi_pending
    bra @out
@now:
    jsr nmi_state
    sta nmi_state_now
    lda #1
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

; A8 = the game's NMIs now: bit 7 on (PPUCTRL), bit 6 off but in the NES NMI
; handler's start (rt_nmi_prologue). DB 0
.proc nmi_state
    .a8
    lda rt_nmi_prologue
    beq :+
    lda #$40
:   ora rt_ctrl
    and #$C0
    bpl :+
    lda #$80
:   cmp #0
    rts
.endproc

; one more run of the sound driver owed (DB 0, 8-bit A; A kept)
.proc owe
    .a8
    pha
    lda rt_sound_owed
    cmp #SOUND_OWED_MAX
    bcs :+
    inc rt_sound_owed
:   pla
    rts
.endproc

; from the SNES build's update_sound and update_sound_lagged, after the
; sound driver's run: carry set if one more run is owed (and taken). A
; second NMI while one waits for the runtime (rt_nmi) is a vblank whose NES
; NMI handler never runs; on the NES each vblank runs the sound driver once
; (nmi_handler or nmi_lagged), so the music would fall a frame behind
.proc rt_sound_take
    php
    sep #$20
    .a8
    lda f:rt_sound_owed
    beq @none
    dec a
    sta f:rt_sound_owed
    plp
    sec
    rtl
@none:
    plp
    clc
    rtl
.endproc

; from the SNES build's update_sound_lagged when the sound driver is busy:
; one more run owed (keeps every register)
.proc rt_sound_owe
    php
    sep #$20
    .a8
    pha
    lda f:rt_sound_owed
    cmp #SOUND_OWED_MAX
    bcs :+
    inc a
    sta f:rt_sound_owed
:   pla
    plp
    rtl
.endproc

; from irq.asm: the NMI's work the runtime was in the way of
.proc rt_nmi_deferred
    php
    sep #$20
    .a8
    pha
    lda f:nmi_pending       ; (none: most calls)
    bne :+
    pla
    plp
    rtl
:   pla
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
    lda rt_nes_nmi          ; (in a frame's own: when it is done too, unless it has
    beq @run                ; run past a second vblank: rt_nmi)
    lda nmi_pend_state
    bpl @run
    lda rt_late
    cmp #2
    beq @run
    lda #1
    sta rt_late
    bra :+
@run:
    stz nmi_pending
    TLOG 9
    lda nmi_pend_state
    sta nmi_state_now
    stz nmi_pend_state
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
    lda rt_nmi_depth        ; (not nested: the NES NMI handler to come has not
    bne :+                  ; met a vblank)
    stz rt_late
:   inc rt_nmi_depth
    lda rt_in_irq           ; (not in the game's IRQ handler: rt_nmi waits for its end)
    pha
    stz rt_in_irq
    ; the NES frame ends: its last IRQs, then its records (for the next
    ; vblank: this one has been used)
    lda rt_game_on
    beq :+
    jsl rt_irq_frame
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
    bne @game_on
    jmp done
@game_on:
    ; the game's NMIs at the vblank (nmi_state_now; for one that waited for
    ; the runtime, at its vblank: on the NES an NMI the PPUCTRL bit holds
    ; back past the vblank is lost) and now
    lda nmi_state_now
    bne :+
    inc rt_nmi_lost
    jmp done                ; off: no NES NMI, as on the NES
:   bmi :+
    ; off, but in the NES NMI handler's start (from its PPUCTRL write without
    ; the NMI bit to set_scroll's, rt_nmi_prologue), where the NES never sees
    ; a vblank: only the SNES's PPU writes are that slow. The sound driver's
    ; run of that vblank is owed
    jsr owe
    jmp done
:   lda rt_ctrl
    bmi @nmi_on
    jsr owe                 ; (on then, off now: the NES ran it at the vblank)
    jmp done
@nmi_on:
    lda rt_view_bank
    sta rt_nmi_vec + 2
    pha
    plb                     ; the data bank on the view, as the game expects
    lda #$80                ; (its vblank part: irq.asm, rt_nmi_writes)
    sta rt_nmi_writes
    jsl rt_verify_take_rng  ; (VERIFY builds: the harness's RNG for this frame)
    lda #1
    sta rt_nmi_prologue     ; (until a PPUCTRL write with the NMI bit, ppu.asm)
    lda f:rt_nmi_depth      ; (not nested: the NES's time from its vblank for
    dec a                   ; the screens it draws, ppu.asm rt_vram_screen)
    bne :+
    rep #$20
    .a16
    lda #VS_T_PRE
    sta f:vs_nes_t
    sep #$20
    .a8
:   TLOG 13
    lda f:rt_nes_nmi
    inc a
    sta f:rt_nes_nmi
    CALL_NES rt_nmi_vec, nmi_back
    sep #$20
    .a8
    lda f:rt_nes_nmi
    dec a
    sta f:rt_nes_nmi
    jsl rt_wave_fix         ; (its IRQs' records from the RAM its logic left)
    lda #0
    sta f:rt_nmi_prologue
    jsl rt_irq_vblank_done  ; (if the handler did not read the joypads)
    TLOG 2
    lda f:rt_nmi_depth
    cmp #2
    bcs @apu                ; nested (a lagging frame): the outer one prepares the vblank
    jsl rt_irq_due
    bcc :+
    jsl rt_irq_rest         ; (IRQs to come: now)
:   lda f:rt_nmi_depth      ; (the frame end's window lets the next NES NMI
    dec a                   ; handler in: it is not nested in this one)
    sta f:rt_nmi_depth
    jsl rt_frame_end
    lda f:rt_nmi_depth
    inc a
    sta f:rt_nmi_depth
@apu:
    jsl rt_apu_pump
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
