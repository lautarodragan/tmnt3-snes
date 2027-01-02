; irq.asm -- the MMC3 IRQ on the SNES (docs/snes-port.md 3.6): a model of the
; MMC3's scanline counter, fed by the game's $C000-$E001 writes, raises an
; SNES V-timer IRQ at the SNES line that shows the NES line of the IRQ; that
; enters the game's IRQ handler (through its JMP in RAM, as on the NES),
; whose picture writes are tagged with the NES line they take effect at:
; the IRQ's line plus the delta snes/irq_sites.inc gives the write's site.
;
;   rt_mmc3_irq_C000/C001/E000/E001   the MMC3 IRQ registers (src/hw.inc)
;   rt_irq          the SNES IRQ (native vector, snes/boot.asm)
;   rt_irq_frame    rt_nmi, before the vblank: runs the IRQs still due in the
;                   frame (late ones), clocks the counter to line 239 and
;                   starts the next frame; the frame's mid-frame records are
;                   complete then
;   rt_irq_due      after the NES NMI handler: C set if the frame still has
;                   an IRQ to come (the frame's records are not complete)
;   rt_site         from the stubs of the picture writes (src/hw.inc): in an
;                   IRQ handler, rt_split_line / rt_split_line_late with the
;                   write's line
;
; The counter: clocked once per rendered NES line (-1 to 239); a clock
; reloads it from the latch when it is 0 or a reload was asked ($C001),
; else decrements it; it raising the IRQ when it is 0 after the clock with
; IRQs enabled ($E001). The model keeps the last line clocked (irq_clk; -2
; at the frame's start) and is brought up to the current line before each
; register write: the NES line now is the IRQ's own in a handler, else it
; follows the SNES beam (SNES line s shows NES line s + 6; the vblank
; before line 250 is before the NES frame's line -1), but for the NES NMI
; handler's writes before the frame's first IRQ: those are the vblank's, as
; on the NES, wherever the SNES runs the handler.
;
; The handler's writes carry their own lines, so when it runs only matters
; to the game's RAM: the IRQs of a frame come when the NES NMI handler's
; logic is done (rt_irq_rest), as on the NES without lag, where it ends before
; the first one's line; a logic that runs past the vblank gets them at their
; lines (an IRQ whose line the beam has passed comes at once; those of NES
; lines past 214 at SNES line 208, LAST_V, before the vblank and the NMI).

.p816
.smart

.include "rt.inc"

.export rt_mmc3_irq_C000, rt_mmc3_irq_C001, rt_mmc3_irq_E000, rt_mmc3_irq_E001
.export rt_irq_vblank_done, irq_cur, irq_clk, irq_cnt, rt_irq_mark, rt_irq_mark_late, rt_irq_skip, rt_nmi_writes, rt_irq_init, rt_irq, rt_irq_frame, rt_irq_soon, rt_irq_due, rt_irq_rest, rt_site, rt_in_irq
.export rt_irq_window, rt_irq_cnt, site_line, site_first, irq_frame_n
rt_irq_cnt = irq_cnt           ; (src/hw.inc, HW_STUB_IRQ)
.export rt_irq_latch, rt_irq_reload, rt_irq_enabled, rt_irq_count, rt_irq_line, rt_irq_hw, site_want, irq_tmp
.import fe_win, nmi_pending, rt_late, rt_nes_nmi
.import rt_split_line, rt_split_line_late, rt_split_cur, rt_split_late, rt_split_on, rt_view_bank, rt_nmi_deferred, rt_nmitimen

VTIMEL  = $4209
WRDIVL  = $4204
WRDIVB  = $4206
RDMPYL  = $4216

SITES   = $80E000           ; snes/irq_sites.inc, at $E000 of bank 31 (every view)
NONE    = $7FFF             ; irq_line: no IRQ due in the frame
CHAIN_GAP = 48              ; an IRQ this close below the last runs right after it
MAX_IRQS = 32               ; the IRQs run in a frame at most (a guard: the handlers
                            ; with long chains are batched in the SNES build)
FE_LATE = 30                ; lines from the vblank's start: an NMI that comes in
FE_LATE_V = (225 + FE_LATE) .MOD 262 ; rt_frame_end's window runs the NES NMI
                            ; handler no earlier (rt_irq): until then the frame
                            ; end may end first, and late_flush send its picture
                            ; (a V-timer at line 261 never fires in snes9x)
LAST_V  = 208               ; the latest SNES line an IRQ comes at: a handler is done
                            ; before the vblank (its writes carry their own lines)

.segment "BSS"
rt_irq_latch:   .res 1
rt_irq_reload:  .res 1
rt_irq_enabled: .res 1
irq_cnt:        .res 1      ; the counter after the last clock
irq_clk:        .res 2      ; the last NES line clocked (-2: none yet this frame)
rt_irq_line:    .res 2      ; the NES line of the next IRQ, or NONE
rt_in_irq:      .res 1      ; $80 in the game's IRQ handler (the stubs test bit 7)
rt_nmi_writes:  .res 1      ; $80: the game's NMI handler is in its vblank part (from its
                            ; start, nmi.asm, to its joypad read, src/hw.inc): its MMC3
                            ; IRQ writes are the vblank's, and no IRQ comes meanwhile
irq_cur:        .res 2      ; its IRQ's line
rt_irq_count:   .res 2      ; game IRQs run (tests)
rt_irq_hw:      .res 2      ; SNES timer IRQs taken (tests)
irq_tmp:        .res 2
irq_vec:        .res 3      ; the game's IRQ JMP in RAM in the current view
irq_frame_n:    .res 1      ; IRQs run in the frame
irq_a:          .res 2      ; (GLUE_ENTER / GLUE_LEAVE's words)
irq_s:          .res 2
irq_x:          .res 2
site_want:      .res 2      ; rt_site: the address looked for
site_lo:        .res 2      ;   the binary search's range and middle
site_hi:        .res 2
site_mid:       .res 2

.segment "CODE"

; --- the register writes ------------------------------------------------------

.segment "CODE2"           ; (start-up only)
.proc rt_irq_init
    php
    rep #$30
    .a16
    .i16
    lda #NONE
    sta f:rt_irq_line
    lda #$FFFE
    sta f:irq_clk
    lda #$00E3                  ; (the game's IRQ vector ($FFFE): its JMP in RAM)
    sta f:irq_vec
    ; the site table hashed: slot (address ^ address >> 7) & $FF, the next
    ; free one on a collision (256 slots for at most 255 sites)
    ldx #0
    lda #0
:   sta f:RT_SITE_HASH,x
    inx
    inx
    cpx #1024
    bne :-
    ; the direct table of the sites at $E000-$FFFF (rt_mmc3_data_irq):
    ; cleared by a DMA of one zero byte to WRAM
    sep #$20
    .a8
    lda #0
    sta f:WMADDL
    lda #$E0
    sta f:WMADDM
    lda #1
    sta f:WMADDH
    lda #$08                ; (fixed source, one register)
    sta f:DMAP0
    lda #<WMDATA
    sta f:BBAD0
    rep #$20
    .a16
    lda #.loword(zero_byte)
    sta f:A1T0L
    lda #$2000
    sta f:DAS0L
    sep #$20
    .a8
    lda #^zero_byte
    sta f:A1B0
    lda #1
    sta f:MDMAEN
    rep #$20
    .a16
    lda f:SITES
    and #$00FF
    beq @done
    sta f:site_hi           ; (entries left)
    ldy #0                  ; the entry's offset
@entry:
    tyx
    lda f:SITES + 1,x
    sta f:site_want
    jsr site_hash_i          ; X = the slot
@probe:
    lda f:RT_SITE_HASH,x
    beq @free
    txa
    clc
    adc #4
    and #$03FC
    tax
    bra @probe
@free:
    lda f:site_want
    sta f:RT_SITE_HASH,x
    phx
    tyx
    lda f:SITES + 3,x       ; delta, late
    plx
    sta f:RT_SITE_HASH + 2,x
    pha                     ; (the direct table: the word delta | late << 8)
    lda f:site_want
    cmp #$E000
    bcc @not_direct
    phx
    tax
    lda 3,s
    sta f:RT_SITE_DIRECT,x
    plx
@not_direct:
    pla
    tya
    clc
    adc #4
    tay
    lda f:site_hi
    dec a
    sta f:site_hi
    bne @entry
@done:
    plp
    rtl
.endproc

zero_byte: .byte 0

; (site_hash, below, in this bank)
.proc site_hash_i
    .a16
    .i16
    pha
    asl                     ; (address >> 7: the high byte and bit 7, shifted)
    xba
    and #$00FF
    eor 1,s
    and #$00FF
    asl
    asl
    tax
    pla
    rts
.endproc
.segment "CODE"

; A (16) = a site's address: X = its slot's offset in RT_SITE_HASH
.proc site_hash
    .a16
    .i16
    pha
    asl                     ; (address >> 7: the high byte and bit 7, shifted)
    xba
    and #$00FF
    eor 1,s
    and #$00FF
    asl
    asl
    tax
    pla
    rts
.endproc

.macro IRQ_ENTER
    php
    rep #$30
    pha
    phx
    phy
    phb
    sep #$20
    .a8
    .i16
    pha
    lda #$80
    pha
    plb                     ; (the runtime's variables: any bank $80-$BF)
    pla
.endmacro

.macro IRQ_LEAVE
    rep #$30
    plb
    ply
    plx
    pla
    plp
    rtl
.endmacro

; In the game's IRQ handler (most of these writes) the counter is at its line
; already and the timer is set after it: only the register's state changes,
; without the full entry (IRQ_FAST: P and A8 pushed, the slow way restores
; them first)
.macro IRQ_FAST slow
    php
    sep #$20
    .a8
    pha
    lda f:rt_in_irq
    bmi :+
    ; the NES NMI handler's vblank part (its frame's first IRQ set up): the
    ; slow way's catch_up clocks nothing there (the frame not begun: irq_clk
    ; -2) and its schedule turns the timer off: when it is off already, only
    ; the register's state changes too
    lda f:rt_nmi_writes
    bpl slow
    lda f:rt_nmitimen
    and #$20
    bne slow
    lda f:irq_clk + 1
    inc a
    bne slow
    lda f:irq_clk
    cmp #$FE
    bne slow
:
.endmacro

.proc rt_mmc3_irq_C000
    IRQ_FAST @slow
    lda 1,s
    sta f:rt_irq_latch
    pla
    plp
    rtl
@slow:
    pla
    plp
    IRQ_ENTER
    pha
    bit rt_in_irq           ; (in the handler the counter is at its line already)
    bmi :+
    jsr catch_up
:
    pla
    sta rt_irq_latch
    bit rt_in_irq
    bmi :+                  ; (in the handler: the timer is set after it)
    jsr schedule
:   IRQ_LEAVE
.endproc

.proc rt_mmc3_irq_C001
    IRQ_FAST @slow
    lda #1
    sta f:rt_irq_reload
    lda #0
    sta f:irq_cnt
    pla
    plp
    rtl
@slow:
    pla
    plp
    IRQ_ENTER
    bit rt_in_irq           ; (in the handler the counter is at its line already)
    bmi :+
    jsr catch_up
:
    lda #1
    sta rt_irq_reload
    stz irq_cnt
    bit rt_in_irq
    bmi :+                  ; (in the handler: the timer is set after it)
    jsr schedule
:   IRQ_LEAVE
.endproc

.proc rt_mmc3_irq_E000
    IRQ_FAST @slow
    lda #0
    sta f:rt_irq_enabled
    pla
    plp
    rtl
@slow:
    pla
    plp
    IRQ_ENTER
    bit rt_in_irq           ; (in the handler the counter is at its line already)
    bmi :+
    jsr catch_up
:
    stz rt_irq_enabled
    bit rt_in_irq
    bmi :+                  ; (in the handler: the timer is set after it)
    jsr schedule
:   IRQ_LEAVE
.endproc

.proc rt_mmc3_irq_E001
    IRQ_FAST @slow
    lda #1
    sta f:rt_irq_enabled
    pla
    plp
    rtl
@slow:
    pla
    plp
    IRQ_ENTER
    bit rt_in_irq           ; (in the handler the counter is at its line already)
    bmi :+
    jsr catch_up
:
    lda #1
    sta rt_irq_enabled
    bit rt_in_irq
    bmi :+                  ; (in the handler: the timer is set after it)
    jsr schedule
:   IRQ_LEAVE
.endproc

; --- the counter model ----------------------------------------------------------

; clock the counter up to the NES line now
.proc catch_up
    .a8
    .i16
    jsr now_line
    jmp advance
.endproc

; A (16) = the last NES line clocked by now
.proc now_line
    .a8
    .i16
    lda rt_nmi_writes       ; the NES NMI handler (until the frame's first IRQ): in
    beq :+                  ; the vblank, whenever the SNES runs it (-2: nothing
    rep #$20                ; clocked yet)
    .a16
    lda #$FFFE
    sep #$20
    .a8
    rts
:   lda rt_in_irq
    beq :+
    rep #$20
    .a16
    lda irq_cur
    sep #$20
    .a8
    rts
:   jsr beam_v
    .a16
    cmp #225
    bcs :+
    adc #5                  ; SNES line s: NES line s + 6, clocked to s + 5
    bra @out
:   cmp #250
    bcs :+
    lda #$FFFE              ; the vblank: the NES frame has not begun (-2)
    bra @out
:   sec
    sbc #257                ; 250-261: NES lines -6 to 5, clocked to the one before
@out:
    sep #$20
    .a8
    rts
.endproc

; A (16) = the SNES beam's line; returns with A 16-bit
.proc beam_v
    .a8
    lda STAT78
    lda SLHV
    lda OPVCT
    xba
    lda OPVCT
    and #$01
    xba
    rep #$20
    .a16
    rts
.endproc

; the counter's value after the first clock to come (A 8-bit), without
; clocking: the latch if it is 0 or a reload is asked, else one less
.proc first_clock
    .a8
    lda rt_irq_reload
    bne :+
    lda irq_cnt
    beq :+
    dec a
    rts
:   lda rt_irq_latch
    rts
.endproc

; clock the counter through NES line A (16, signed; at most 239)
.proc advance
    .a8
    .i16
    rep #$20
    .a16
    cmp #240
    bmi :+
    lda #239
:   sec
    sbc irq_clk             ; clocks to give
    beq @done
    bmi @done
    dec a                   ; k: the clocks after the first
    sta irq_tmp
    clc
    adc irq_clk
    inc a
    sta irq_clk
    sep #$20
    .a8
    jsr first_clock         ; c1
    stz rt_irq_reload
    rep #$20
    .a16
    and #$00FF
    cmp irq_tmp
    bcc @wraps
    sec
    sbc irq_tmp             ; c1 >= k: c1 - k
    sep #$20
    .a8
    sta irq_cnt
    rts
@wraps:
    .a16
    ; c1 < k: 0 at clock c1, then a reload every latch + 1 clocks
    eor #$FFFF
    sec
    adc irq_tmp             ; k - c1
    dec a                   ; r: the clocks after reaching 0
    sta irq_tmp
    sep #$20
    .a8
    lda rt_irq_latch
    bne :+
    stz irq_cnt             ; latch 0: stays 0
    rts
:   inc a
    beq @mod256             ; latch 255
    rep #$20
    .a16
    pha
    lda irq_tmp
    sta f:WRDIVL
    pla
    sep #$20
    .a8
    sta f:WRDIVB
    nop                     ; (16 cycles for the division)
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    lda f:RDMPYL            ; r mod (latch + 1)
    bra @sub
@mod256:
    lda irq_tmp
@sub:
    eor #$FF
    sec
    adc rt_irq_latch        ; latch - (r mod (latch + 1))
    sta irq_cnt
    rts
@done:
    .a16
    sep #$20
    .a8
    rts
.endproc

; rt_irq_line = the NES line of the next IRQ (A 16 too), or NONE
.proc next_line
    .a8
    .i16
    lda rt_irq_enabled
    beq @none
    lda irq_frame_n
    cmp #MAX_IRQS
    bcs @none               ; (too many for the frame: the rest are left out)
    jsr first_clock
    rep #$20
    .a16
    and #$00FF
    sec                     ; the first clock's line, + c1 for c1 > 0
    adc irq_clk
    cmp #240
    bpl @none16
    sta rt_irq_line
    sep #$20
    .a8
    rts
@none:
    rep #$20
@none16:
    .a16
    lda #NONE
    sta rt_irq_line
    sep #$20
    .a8
    rts
.endproc

; A (16) = the position (frame_pos) of the SNES line rt_irq_line's IRQ
; comes at, or NONE
.proc target_pos
    .a8
    rep #$20
    .a16
    lda rt_irq_line
    cmp #NONE
    beq @out
    sec
    sbc #6                  ; the SNES line that shows it
    bpl :+
    clc
    adc #262                ; NES lines 0-5: the vblank's end
    bra :++
:   cmp #LAST_V + 1
    bcc :+
    lda #LAST_V             ; (the handler must be done before the vblank)
:   jsr frame_pos
@out:
    sep #$20
    .a8
    rts
.endproc

; the SNES V-timer IRQ for the next IRQ (next_line)
.proc schedule
    .a8
    .i16
    bit rt_nmi_writes       ; the NES NMI handler's vblank part: no IRQ yet
    bmi @off
    jsr next_line
    lda rt_nes_nmi          ; nor while its logic runs: the frame's IRQs come when
    beq :+                  ; it is done (rt_irq_rest), as on the NES without lag
    lda rt_late             ; (past the vblank, at their lines or at once)
    bne :+
@off:
    lda rt_nmitimen
    and #$DF
    sta rt_nmitimen
    sta f:NMITIMEN
    rts
:
    jsr target_pos
    rep #$20
    .a16
    cmp #NONE
    bne :+
    sep #$20
    .a8
    lda rt_nmitimen
    and #$DF
    bra @set
:   .a16
    sta irq_tmp             ; the target's position
    sep #$20
    .a8
    jsr beam_v
    .a16
    jsr frame_pos           ; the beam's
    cmp irq_tmp
    bcc @at                 ; still to come
    inc a                   ; passed: at once (the next line)
    bra :+
@at:
    lda irq_tmp
:   jsr pos_line
    sta f:VTIMEL
    sep #$20
    .a8
    lda rt_nmitimen
    ora #$20                ; V-timer IRQ
@set:
    sta rt_nmitimen
    sta f:NMITIMEN
    lda nmi_pending         ; an NMI came meanwhile (in the runtime): the IRQ it
    beq :+                  ; asked for its work (rt_irq_soon) is undone by this:
    lda rt_late             ; again (not while it waits for the NES NMI handler
    bne :+                  ; still running, whose end runs it)
    jsl rt_irq_soon
:   rts
.endproc

; from rt_nmi: an SNES IRQ at the next line, for the NMI's work the
; runtime was in the way of (rt_irq takes it, then the timer is set again)
.proc rt_irq_soon
    php
    sep #$20
    rep #$10
    .a8
    .i16
    phb
    lda #$80
    pha
    plb
    jsr beam_v
    .a16
    inc a
    cmp #262
    bcc :+
    lda #0
:   ldx fe_win - 1          ; (an NMI in rt_frame_end's window, vblank.asm: the
    cpx #$0100              ; NES NMI handler at FE_LATE, rt_irq)
    bcc :+
    lda #FE_LATE_V
:   sta f:VTIMEL
    sep #$20
    .a8
    lda rt_nmitimen
    ora #$20
    sta rt_nmitimen
    sta f:NMITIMEN
    plb
    plp
    rtl
.endproc

; from rt_frame_end's window (vblank.asm, fe_open) when an NMI waits
; (nmi_pending): the timer IRQ that runs its NES NMI handler in the window,
; at the next line, or at FE_LATE if that is still to come. The one
; rt_irq_soon set at the NMI is gone by then when the frame's last IRQs ran
; after it: their schedule found no IRQ left and turned the timer off (so
; the handler waited for the end of the whole frame end: a full build, 100
; lines and more, then lost its frame)
.proc rt_irq_window
    php
    sep #$20
    rep #$10
    .a8
    .i16
    phb
    lda #$80
    pha
    plb
    jsr beam_v
    .a16
    jsr frame_pos
    cmp #FE_LATE
    bcs :+
    lda #FE_LATE_V
    bra @set
:   inc a                   ; (the next line; not 261: a V-timer there never
    jsr pos_line            ; fires in snes9x)
    cmp #261
    bcc @set
    lda #0
@set:
    sta f:VTIMEL
    sep #$20
    .a8
    lda rt_nmitimen
    ora #$20
    sta rt_nmitimen
    sta f:NMITIMEN
    plb
    plp
    rtl
.endproc

; A (16) = position of SNES line A (16) from the vblank's start
.proc frame_pos
    .a16
    clc
    adc #262 - 225
    cmp #262
    bcc :+
    sbc #262
:   rts
.endproc

; A (16) = the SNES line at position A (16)
.proc pos_line
    .a16
    clc
    adc #225
    cmp #262
    bcc :+
    sbc #262
:   rts
.endproc

; --- running the game's IRQ handler -------------------------------------------------

; the IRQ of rt_irq_line: the counter clocked to it (0 after the clock), the
; game's handler entered as an interrupt enters it (its RTI comes back)
.proc run_handler
    .a8
    .i16
    rep #$20
    .a16
    lda rt_irq_line
    sta irq_cur
    sep #$20
    .a8
    ; the clocks up to the IRQ's line: the counter is 0 there after them when
    ; the line is the one the state gives (next_line: the first clock's line
    ; + c1; most IRQs), else advance works it out
    jsr first_clock
    rep #$20
    .a16
    and #$00FF
    sec
    adc irq_clk
    cmp irq_cur
    bne rh_general
    sta irq_clk
    sep #$20
    .a8
    stz irq_cnt
    stz rt_irq_reload
    bra rh_clocked
rh_general:
    .a16
    lda irq_cur
    sep #$20
    .a8
    jsr advance
rh_clocked:
    lda #$80
    sta rt_in_irq
    stz rt_nmi_writes
    inc irq_frame_n
    TLOG 5
    rep #$20
    .a16
    inc rt_irq_count
    sep #$20
    .a8
    lda rt_view_bank            ; (irq_vec: the game's IRQ vector ($FFFE), its JMP
    sta irq_vec + 2             ; in RAM at $00E3, rt_irq_init; in the view)
    pha
    plb
    CALL_NES irq_vec, back      ; (the handler's RTI comes back)
    sep #$20
    .a8
    lda #$80
    pha
    plb
    stz rt_in_irq
    TLOG 6
    ; the next IRQ close below (a chain of splits: the status bar's three):
    ; run at once, without going back to the interrupted code and the timer
    ; (the handler's writes carry their own lines). next_line inline: the
    ; first clock's line, + c1 for c1 > 0
    lda rt_irq_enabled
    beq rh_sched
    lda irq_frame_n
    cmp #MAX_IRQS
    bcs rh_sched                  ; (too many for the frame: the rest are left out)
    lda rt_irq_reload
    bne :+
    lda irq_cnt
    beq :+
    dec a
    bra :++
:   lda rt_irq_latch
:   rep #$20
    .a16
    and #$00FF
    sec
    adc irq_clk
    cmp #240
    bpl rh_sched16
    sta rt_irq_line
    sec
    sbc irq_cur
    cmp #CHAIN_GAP + 1
    bcs rh_sched16
    ; the chain: the counter is 0 at that line after its clocks, as next_line
    ; computed it (the general check above is not needed)
    lda rt_irq_line
    sta irq_cur
    sta irq_clk
    sep #$20
    .a8
    stz irq_cnt
    stz rt_irq_reload
    jmp rh_clocked
rh_sched16:
    sep #$20
rh_sched:
    .a8
    jmp schedule                ; (next_line again: rt_irq_line, or NONE)
.endproc

.proc rt_irq
    GLUE_ENTER irq_a, irq_s
    sep #$20
    .a8
    lda #$80
    pha
    plb
    pea $0000
    pld
    lda TIMEUP              ; (acknowledges the timer IRQ)
    rep #$20
    .a16
    inc rt_irq_hw
    sep #$20
    .a8
    lda fe_win              ; (in rt_frame_end's window, vblank.asm: the NES NMI
    beq @deferred           ; handler not before FE_LATE, the frame end may be
    lda nmi_pending         ; done in the vblank yet: late_flush)
    beq @deferred
    jsr beam_v
    .a16
    jsr frame_pos
    cmp #FE_LATE
    bcs :+
    lda #FE_LATE_V
    sta f:VTIMEL
    sep #$20
    .a8
    bra @out
:   sep #$20
    .a8
@deferred:
    jsl rt_nmi_deferred     ; (an NMI's work left for here, if any)
    lda #$80
    pha
    plb
    bit rt_nmi_writes       ; (the NES NMI handler's vblank part: later)
    bmi @arm
    jsr target_pos          ; the game's IRQ, if its line has come
    rep #$20
    .a16
    cmp #NONE
    beq @arm
    sta irq_tmp
    sep #$20
    .a8
    jsr beam_v
    .a16
    jsr frame_pos
    cmp irq_tmp
    bcc @arm                ; not yet (an early IRQ: for the NMI's work)
    sep #$20
    .a8
    jsr run_handler         ; (sets the timer again)
    jsl rt_nmi_deferred     ; (an NMI that came in the handler)
    bra @out
@arm:
    sep #$20
    .a8
    jsr schedule
@out:
    sep #$20
    rep #$10
    VIEW_RETURN
    GLUE_LEAVE irq_x
.endproc

; from rt_nmi (the frame's end): the IRQs still due, the counter to line
; 239, the next frame's start
.proc rt_irq_frame
    php
    sep #$20
    rep #$10
    .a8
    .i16
    phb
    lda #$80
    pha
    plb
@late:
    rep #$20
    .a16
    lda rt_irq_line
    cmp #NONE
    sep #$20
    .a8
    beq :+
    jsr run_handler
    bra @late
:   rep #$20
    .a16
    lda #239
    sep #$20
    .a8
    jsr advance
    rep #$20
    .a16
    lda #$FFFE
    sta irq_clk
    sep #$20
    .a8
    stz irq_frame_n
    jsr schedule
    plb
    plp
    rtl
.endproc

; from nmi.asm when the NES NMI handler's logic is done and IRQs of its frame
; are still to come: all of them, now. Their writes carry their own lines, so
; the picture is the same, and the game's RAM is as on the NES without lag,
; whose logic is done before the frame's first IRQ; the frame's work for the
; next vblank (rt_frame_end) then has the rest of the frame, not what is left
; after the last IRQ's line (the status bar's, at 208 or below: a picture
; built anew there missed its vblank)
.proc rt_irq_rest
    php
    sep #$20
    rep #$10
    .a8
    .i16
    phb
    lda #$80
    pha
    plb
@next:
    rep #$20
    .a16
    lda rt_irq_line
    cmp #NONE
    sep #$20
    .a8
    beq :+
    jsr run_handler
    bra @next
:   plb
    plp
    rtl
.endproc

; C set if an IRQ is still to come in the frame
.proc rt_irq_due
    php
    rep #$20
    .a16
    lda f:rt_irq_line
    cmp #NONE
    beq :+
    plp
    sec
    rtl
:   plp
    clc
    rtl
.endproc

; --- the picture writes' lines ----------------------------------------------------

; called by the stub of a picture write in an IRQ handler (JSL): 1-3,s our
; return, 4,s the stub's P, 5-6,s the stub's JSR return: the site. Sites at
; $E000 and up (bank 31: the IRQ handlers' own) from the direct table, the
; others from the hashed one (rt_irq_init); then rt_split_line's work, inline
; but for the frame's first record (its start state)
.proc rt_site
    php
    rep #$30
    pha
    phx
    lda 10,s                ; the site's JSR return address (after 5 bytes pushed here)
    jsr site_first
    plx
    pla
    plp
    rtl
.endproc

; rt_site's work for site A16 (its JSR return address): site_line, and for
; the frame's first record its start state (rt_split_line); A16, I16 on return
.proc site_first
    .a16
    .i16
    jsr site_line
    .a8
    lda rt_split_on
    beq @first
@out:
    rep #$30
    rts
@first:
    lda rt_split_late       ; the frame's first record: its start state too
    bne :+
    lda rt_split_cur
    jsl rt_split_line
    bra @out
:   lda rt_split_cur
    jsl rt_split_line_late
    bra @out
.endproc

; A16 = a site's JSR return address (16-bit index): its line (the IRQ's line
; + the site's delta, at most 240) in rt_split_cur and A (8-bit on return),
; its late flag (0, 1) in rt_split_late, as rt_split_line keeps them; X
; used. The data bank: one the low WRAM is in (the callers': a view). Also
; the IRQ handlers' fused writes (ppu.asm, rt_ppu_write_2005_irq ...) and
; rt_mmc3_data_irq
.proc site_line
    .a16
    .i16
    cmp #$E000
    bcc @hash
    tax
    lda f:RT_SITE_DIRECT,x  ; delta | late << 8; 0: not a site
    beq @default
@have:
    sep #$20
    .a8
    xba
    sta rt_split_late
    xba
    clc
    adc irq_cur
    bcs :+
    cmp #240
    bcc :++
:   lda #240
:   sta rt_split_cur
    rts
@default:
    .a16
    lda #1                  ; not in the table: the next line, not late
    bra @have
@hash:
    sta site_want
    jsr site_hash
@find:
    lda f:RT_SITE_HASH,x
    beq @default            ; an empty slot: not in the table
    cmp site_want
    beq @found
    txa
    clc
    adc #4
    and #$03FC
    tax
    bra @find
@found:
    lda f:RT_SITE_HASH + 2,x ; the delta, the late flag
    bra @have
.endproc

; TLOG: A = id
.segment "BSS"
tlog_pos:       .res 1
.segment "CODE2"
.proc rt_tlog
    php
    rep #$30
    pha
    phx
    sep #$20
    .a8
    pha
    lda f:tlog_pos
    clc
    adc #4
    sta f:tlog_pos
    rep #$20
    .a16
    and #$00FC
    tax
    sep #$20
    .a8
    pla
    sta f:RT_TIME_LOG,x
    lda f:$000C00 + 0       ; (placeholder: frame below)
    lda f:STAT78
    lda f:SLHV
    lda f:OPVCT
    sta f:RT_TIME_LOG + 2,x
    lda f:OPVCT
    and #$01
    sta f:RT_TIME_LOG + 3,x
    .import rt_nmis
    lda f:rt_nmis
    sta f:RT_TIME_LOG + 1,x
    rep #$30
    plx
    pla
    plp
    rtl
.endproc
.export rt_tlog, tlog_pos

.segment "CODE"

; --- for the SNES build's batched handlers (bank_1F.asm) ---------------------

; A = delta: the following picture writes act at the IRQ's line + delta
.proc rt_irq_mark
    php
    rep #$30
    pha
    and #$00FF
    clc
    adc f:irq_cur
    cmp #240
    bcc :+
    lda #240
:   sep #$20
    jsl rt_split_line
    rep #$30
    pla
    plp
    rtl
.endproc

; the same, written after cycle 257 of the line before (rt_split_line_late)
.proc rt_irq_mark_late
    php
    rep #$30
    pha
    and #$00FF
    clc
    adc f:irq_cur
    cmp #240
    bcc :+
    lda #240
:   sep #$20
    jsl rt_split_line_late
    rep #$30
    pla
    plp
    rtl
.endproc

; in a handler: on to the IRQ the counter gives next (the latch + 1 lines
; on), as if it had been taken; C set if that is past the picture
.proc rt_irq_skip
    php
    rep #$30
    pha
    phx
    phy
    phb
    sep #$20
    .a8
    lda #$80
    pha
    plb
    lda rt_irq_latch
    rep #$20
    .a16
    and #$00FF
    sec
    adc irq_cur
    cmp #240
    bcs @past
    sta irq_cur
    sta irq_clk             ; (the counter clocked to that line: 0 there)
    sep #$20
    .a8
    stz irq_cnt
    stz rt_irq_reload
    rep #$30
    plb
    ply
    plx
    pla
    plp
    clc
    rtl
@past:
    rep #$30
    plb
    ply
    plx
    pla
    plp
    sec
    rtl
.endproc

; the NES NMI handler's vblank part is over (its joypad read, src/hw.inc; or
; its end): the frame's IRQs may come, the timer is set
.proc rt_irq_vblank_done
    php
    rep #$30
    pha
    phx
    phy
    phb
    sep #$20
    .a8
    lda #$80
    pha
    plb
    lda rt_nmi_writes
    beq :+
    stz rt_nmi_writes
    jsr schedule
:   rep #$30
    plb
    ply
    plx
    pla
    plp
    rtl
.endproc
