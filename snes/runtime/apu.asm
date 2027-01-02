; apu.asm -- the 65816 side of the sound (snes/sound/README.md): the sound
; program's upload, and the messages to it: the sound driver's requests and
; runs (the driver runs there, docs/snes-native.md 6) and the ring's data.
;
;   rt_apu_upload        at start-up: the sound program (build/snes/apu.bin)
;                        through the IPL loader and its own; returns when it
;                        says "OK"
;   rt_snd_start, rt_snd_stop, rt_snd_ch4, rt_snd_clear7, rt_apu_w10, rt_apu_w15
;                        a request (the game's calls of the driver, its stores
;                        to the driver's RAM, init_apu's stores)
;   rt_snd_tick          a run of the driver (update_sound, update_sound_lagged)
;   rt_snd_feed          from the idle loop: the ring's data
;   rt_apu_poll          the message on its way: its next transfer
;   rt_apu_pump          from the NMI: the next queued message, if it can go

.p816
.smart

.include "rt.inc"

.export rt_apu_poll, rt_apu_pump, apu_chunk, apu_queued, rt_apu_upload
.export rt_apu_w10, rt_apu_w15
.import rt_apu_blocks, RT_APU_START
.import rt_apu_fast, SND_RING_BLOCKS
.importzp RT_APU_FAST_CHUNK, SND_RING_K
.import SND_FILL0_BLOCKS
.import rt_apu_fill0: far

APUIO0 = $2140
APUIO1 = $2141
APUIO2 = $2142
APUIO3 = $2143

.segment "BSS"
apu_token:      .res 1
apu_ptr:        .res 3
apu_left:       .res 2
apu_blocks:     .res 1
apu_aram:       .res 2      ; rt_apu_upload's loader phase: the block's sound-RAM address
apu_n:          .res 2      ;   the chunk's transfers
apu_busy:       .res 1
apu_chunk:      .res 1      ; the next chunk of the message on its way: its offset in
                            ; apu_fifo (0: none on its way)
apu_end:        .res 1      ;   the offset past its last chunk
apu_fifo:       .res 32 * 8 ; the queue: 8 slots (at most APU_QUEUE queued and one on
                            ; its way), each the length of the wire form (a multiple
                            ; of 3), then the wire form
apu_head:       .res 1
apu_tail:       .res 1
apu_queued:     .res 1

.segment "CODE"

; init_apu's stores ($4010, $4015): requests. A and P kept
rt_apu_w10:
    php
    phx
    ldx #$10
    jmp snd_apu_req
rt_apu_w15:
    php
    phx
    ldx #$15
    jmp snd_apu_req

; --- the messages -----------------------------------------------------------------
; They wait in a queue of APU_QUEUE and go out one at a time, a transfer of 3
; bytes at a time while the frame goes on: the first when the sound program
; is ready, each next one when it has echoed the last (rt_apu_poll, from the
; runtime's frequent entry points, and rt_apu_pump, from the NMI).

APU_QUEUE = 4               ; messages (32 bytes apart in apu_fifo, 8 slots)

; the oldest queued message's first chunk, if none is on its way and the
; sound program is ready (DB $80, 8-bit A, 16-bit X; X, Y not kept)
.proc start_next
    .a8
    .i16
    lda apu_chunk
    bne @out
    lda apu_queued
    beq @out
    lda APUIO1              ; the sound program still busy with the last message
    and #$10                ; (bit 4, the rest its requests and
    beq @out                ; flags: rt_snd_feed, rt_snd_sel)
    rep #$20
    .a16
    lda apu_tail
    and #$0007
    asl
    asl
    asl
    asl
    asl
    tax                     ; X: the slot's offset in apu_fifo
    sep #$20
    .a8
    txa
    sec                     ; (its length, + 1: past the length byte)
    adc apu_fifo,x
    sta apu_end
    lda apu_fifo + 1,x
    sta APUIO1
    lda apu_fifo + 2,x
    sta APUIO2
    lda apu_fifo + 3,x
    sta APUIO3
    inc apu_token
    lda apu_token
    sta APUIO0
    txa
    clc
    adc #4
    sta apu_chunk
    lda apu_tail
    inc a
    and #7
    sta apu_tail
    dec apu_queued
@out:
    rts
.endproc

; the next chunk of the message on its way, or the next one of the queue;
; called (JSL) by the runtime's entry points while apu_chunk or apu_queued is
; not 0 (APU_POLL). Keeps every register and the data bank
.proc rt_apu_poll
    php
    sei                     ; (polled from rt_snd_tick and the idle
    sep #$20
    .a8
    pha
    lda f:apu_chunk
    bne @chunk
    lda f:apu_busy          ; (snd_send interrupted: the queue is not
    bne @out                ; consistent)
    rep #$10
    .i16
    phx
    phy
    phb
    lda #$80
    pha
    plb
    jsr start_next
    plb
    ply
    plx
    bra @out
@chunk:
    lda f:apu_token
    cmp f:APUIO0
    bne @out                ; (not yet)
    lda f:apu_chunk
    cmp f:apu_end
    bcc :+
    lda #0                  ; all sent
    sta f:apu_chunk
    bra @out
:   rep #$30
    .a16
    .i16
    phx
    and #$00FF
    tax
    sep #$20
    .a8
    lda f:apu_fifo,x
    sta f:APUIO1
    lda f:apu_fifo + 1,x
    sta f:APUIO2
    lda f:apu_fifo + 2,x
    sta f:APUIO3
    lda f:apu_token
    inc a
    sta f:apu_token
    sta f:APUIO0
    txa
    clc
    adc #3
    sta f:apu_chunk
    plx
@out:
    pla
    plp
    rtl
.endproc

; from the NMI: the queue's next message, if it can go (keeps every register)
.proc rt_apu_pump
    php
    sep #$20
    .a8
    pha
    lda f:apu_queued
    beq @out
    lda f:apu_busy
    bne @out
    jsl rt_apu_poll
@out:
    pla
    plp
    rtl
.endproc

; --- upload -------------------------------------------------------------------------
.segment "CODE2"           ; (start-up only)
.proc rt_apu_upload
    php
    phb
    phd
    sep #$20
    rep #$10
    .a8
    .i16
    lda #$80
    pha
    plb
    pea apu_ptr
    pld                         ; [$00] is apu_ptr
    ldx #$BBAA
:   cpx APUIO0                  ; the IPL loader's "ready"
    bne :-
    lda f:rt_apu_blocks
    sta apu_blocks
    ldy #1                      ; Y: offset in rt_apu_blocks
    lda #$CC                    ; the first block's kick
    sta apu_token
@block:
    tyx
    rep #$20
    .a16
    lda f:rt_apu_blocks,x       ; sound-RAM address
    sta APUIO2
    lda f:rt_apu_blocks + 2,x   ; size
    sta apu_left
    lda f:rt_apu_blocks + 4,x   ; ROM address
    sta apu_ptr
    sep #$20
    .a8
    lda f:rt_apu_blocks + 6,x
    sta apu_ptr + 2
    lda #1
    sta APUIO1                  ; a block follows
    lda apu_token
    sta APUIO0
:   cmp APUIO0
    bne :-
    phy
    ldy #0
@byte:
    lda [$00],y                 ; apu_ptr (the direct page is on it)
    sta APUIO1
    tya
    sta APUIO0
:   cmp APUIO0
    bne :-
    iny
    cpy apu_left
    bne @byte
    tya                         ; next kick: last index + 2, never 0
    clc
    adc #2
    bne :+
    inc a
:   sta apu_token
    ply
    iny
    iny
    iny
    iny
    iny
    iny
    iny
    dec apu_blocks
    bne @block
    ; start: the start address, port 1 = 0
    ldx #RT_APU_START
    stx APUIO2
    stz APUIO1
    lda apu_token
    sta APUIO0
:   cmp APUIO0
    bne :-
    jsl fast_upload             ; (the IPL loaded the loader: the rest through it)
:   lda APUIO1                  ; the program's "OK"
    cmp #'O'
    bne :-
    lda APUIO2
    cmp #'K'
    bne :-
    lda apu_token               ; the packets' tokens count on from here
    sta apu_token
    pld
    plb
    plp
    rtl
.endproc
.segment "CODE"

; the image but the ring through the loader the IPL
; started (tools/snes/apu_build.py LOADER): port 0 a counter, a chunk's header
; (sound-RAM address, transfers: at most RT_APU_FAST_CHUNK) then its transfers
; of 3 bytes, each echoed; a header of 0 transfers starts the program. DB $80,
; D on apu_ptr, 8-bit A, 16-bit X and Y (CODE2: no room in the runtime's bank)
.segment "CODE2"
.proc fast_upload
    .a8
    .i16
:   lda APUIO1                  ; the loader's "L"
    cmp #$4C
    bne :-
    lda apu_token               ; the counter it waits for
    inc a
    sta apu_token
    lda f:rt_apu_fast
    sta apu_blocks
    ldx #1                      ; X: offset in rt_apu_fast
@block:
    rep #$20
    .a16
    lda f:rt_apu_fast,x         ; sound-RAM address
    sta apu_aram
    lda f:rt_apu_fast + 2,x     ; transfers
    sta apu_left
    lda f:rt_apu_fast + 4,x     ; ROM address
    sta apu_ptr
    sep #$20
    .a8
    lda f:rt_apu_fast + 6,x
    sta apu_ptr + 2
    phx
    ldy #0                      ; Y: offset in the block
@chunk:
    rep #$20
    .a16
    tya
    clc
    adc apu_aram
    sta APUIO1                  ; ports 1, 2: the chunk's address
    lda apu_left
    cmp #RT_APU_FAST_CHUNK
    bcc :+
    lda #RT_APU_FAST_CHUNK
:   sta apu_n
    lda apu_left
    sec
    sbc apu_n
    sta apu_left
    sep #$20
    .a8
    lda apu_n
    sta APUIO3
    lda apu_token
    sta APUIO0
:   cmp APUIO0
    bne :-
    inc apu_token
    ; a transfer: ports 1-2 (X), then 3 and 0 (the counter: written last, by
    ; the 16-bit store at $2143, whose high byte is $2144, port 0's mirror);
    ; the next one's bytes read while the loader takes the last
    rep #$20
    .a16
    lda [$00],y                 ; apu_ptr (the direct page is on it)
    tax
    iny
    iny
    sep #$20
    .a8
    lda apu_token
    xba
    lda [$00],y
    iny
@xfer:
    stx APUIO1
    rep #$20
    .a16
    sta APUIO3
    sep #$20
    .a8
    inc apu_token
    dec apu_n
    beq @last
    rep #$20
    .a16
    lda [$00],y
    tax
    iny
    iny
    sep #$20
    .a8
    lda apu_token
    dec a                       ; (the counter just written: its echo)
:   cmp APUIO0
    bne :-
    inc a
    xba
    lda [$00],y
    iny
    bra @xfer
@last:
    lda apu_token
    dec a
:   cmp APUIO0
    bne :-
    rep #$20
    .a16
    lda apu_left
    sep #$20
    .a8
    beq :+
    jmp @chunk
:   rep #$20
    .a16
    pla
    clc
    adc #7
    tax
    sep #$20
    .a8
    dec apu_blocks
    beq :+
    jmp @block
:   stz APUIO3                  ; the end: the program starts
    lda apu_token
    sta APUIO0
:   cmp APUIO0
    bne :-
    rtl
.endproc

.segment "CODE"

; --- the sound driver on the SPC700 (docs/snes-native.md 6) ------------
; The driver runs in the sound program (tools/snes/sound_xlate.py); the 65816
; sends it items, in the order the game makes them: 1 id (play_sound's
; sound_start), 2 (stop_all_sounds), 3 id (bank 5's store to
; sound_channel_id+4), 4 (clear_game_ram's clear of $07C0-$07FB), 5 reg value
; (an APU store from outside the driver: init_apu), 6 game_paused (a run of
; sound_frame: update_sound, update_sound_lagged, the runs owed). They go in
; the packets' queue and wire protocol, at most 8 to a message, a message
; ending at its run (the sound program applies the writes of each message as
; one packet: one per run, as before). After each message the sound program
; has sound_channel_id+4 and +5 on ports 2 and 3 (rt_snd_sync).
.export rt_snd_start, rt_snd_stop, rt_snd_ch4, rt_snd_clear7, rt_snd_tick, rt_snd_sync, snd_items
.export rt_snd_feed, rt_snd_sel, rt_snd_sel_end, snd_drain
.import rt_bank_select
.import rt_irq_line, fe_win

SND_ITEMS = 32
TICK_WAIT = 64              ; rt_snd_tick's polls for its message, at most

.segment "BSS"
snd_items:      .res 3 * SND_ITEMS  ; a ring: type, p1, p2
snd_alone:      .res 1              ; (after it) 6 at each run sent alone (rt_snd_tick)
snd_head:       .res 1
snd_count:      .res 1
snd_alone_w:    .res 1              ;   its first byte
snd_busy:       .res 1              ; 1 while snd_put appends (an NMI's rt_snd_tick waits)
snd_late:       .res 1              ; a run the NMI left to snd_put, and its game_paused
snd_late_p:     .res 1
snd_paused_last: .res 1             ; sound_paused_last as the sound program has it
snd_t:          .res 1
snd_wp:         .res 2
snd_cur:        .res 2              ; rt_snd_feed: the block the next message starts with
snd_fill:       .res 1              ;   1: of the fill (FILL0, then the ring), 0: of the ring's sample
snd_hint:       .res 1              ; rt_snd_sel: what the items since the last run do to the
snd_run_hint:   .res 1              ;   channels (0 nothing, 1 one plays, 2 none, 3 not known); the last run's
snd_prev:       .res 1              ; port 1 before the last run (0: not ready then: not known)
snd_pstart:     .res 1              ; the last run starts a pause (no channel loop)
snd_nruns:      .res 1              ; runs since the last rt_snd_sel
snd_pend:       .res 1              ; rt_snd_sel left SEL_MARK: resolved at the next run or the frame's end

.segment "CODE"

; play_sound's sound_start: A = the id (X, Y and the flags kept)
rt_snd_start:
    php
    phx
    phy
    sep #$30
    tax
    lda #1
    bra snd_req
; stop_all_sounds' sound_stop_all
rt_snd_stop:
    php
    phx
    phy
    sep #$30
    lda #2
    bra snd_req
; bank 5's sta sound_channel_id+4: A = the value
rt_snd_ch4:
    php
    phx
    phy
    sep #$30
    tax
    lda #3
    bra snd_req
; clear_game_ram / clear_stage_ram: $07C0-$07FB cleared
rt_snd_clear7:
    php
    phx
    phy
    sep #$30
    lda #4
snd_req:
    .a8
    .i8
    pha
    jsr snd_put
    pla
    ply
    plx
    plp
    rtl

; (APU_W) an APU store from outside the driver: A = the value, X = the register
; (pushed: P, X)
snd_apu_req:
    phy
    php
    sep #$30
    .a8
    .i8
    pha
    tay
    lda #5
    jsr snd_put
    pla
    plp
    ply
    plx
    plp
    rtl

.segment "CODE2"           ; (no room in the runtime's bank)
; A (port 1 after the pending run: bit 3) into bank_select_copy and the bank
; select where they still have rt_snd_sel's mark (8-bit A, not kept)
.proc snd_sel_resolve
    .a8
    and #$08
    beq :+
    lda #$FF                ; ($46 - $47)
:   clc
    adc #$47
    pha
    lda f:BANK_SELECT_COPY
    cmp #SEL_MARK
    bne :+
    lda 1,s
    sta f:BANK_SELECT_COPY
:   lda f:rt_bank_select
    cmp #SEL_MARK
    bne :+
    lda 1,s
    sta f:rt_bank_select
:   pla
    lda #0
    sta f:snd_pend
    rtl
.endproc

; from the game's NMI handler before its logic frame ends (bank 31,
; nmi_handler): rt_snd_sel's mark resolved (waiting for the sound program's
; answer if it has not run the driver yet). Keeps every register and the flags
.proc rt_snd_sel_end
    php
    sep #$20
    .a8
    pha
    lda f:snd_pend
    beq :+
    jsl snd_wait
    lda f:APUIO1
    jsl snd_sel_resolve
:   pla
    plp
    rtl
.endproc

; every message sent played (the items not sent yet stay for their run): none on
; its way or queued, the sound program ready (8-bit A, not kept)
.proc snd_wait
    .a8
@wait:
    jsl rt_apu_poll
    lda f:apu_queued
    ora f:apu_chunk
    bne @wait
    lda f:APUIO1
    and #$10
    beq @wait
    rtl
.endproc
.segment "CODE"

; (rt_snd_tick, CODE2) for rt_snd_sel: one more run; port 1 before it if the
; sound program has played every message so far (else 0); no pause start yet.
; 8-bit A, not kept
.segment "CODE2"
.proc snd_tick_pre
    .a8
    lda f:snd_pend          ; (the last rt_snd_sel's answer: its run done now, or
    beq @go                 ; waited for, before this one goes)
    lda f:apu_chunk
    ora f:apu_queued
    bne :+
    lda f:APUIO1
    and #$10
    bne :++
:   jsl snd_wait
:   lda f:APUIO1
    jsl snd_sel_resolve
@go:
    lda f:snd_nruns         ; (rt_snd_sel: this run's, and port 1 before it if the
    inc a                   ; sound program has played every message so far)
    sta f:snd_nruns
    lda #0
    sta f:snd_pstart
    lda f:apu_chunk         ; (every message so far played: none on its way or
    ora f:apu_queued        ; queued, the sound program ready)
    bne @busy
    lda f:APUIO1
    and #$10
    beq @prev
    lda f:APUIO1
    bra @prev
@busy:
    lda #0
@prev:
    sta f:snd_prev
    rtl
.endproc
.segment "CODE"

; a run of sound_frame (the SNES build's sound_frames), with game_paused as now;
; if the NMI came in snd_put, the item waits for it (snd_late). Returns X and
; the carry as sound_frame leaves them (the game's code after update_sound
; runs with them): X = 6 and C = 1 from its channel loop, X kept where it
; silences the APU for a pause that starts (game_paused not 0 and not what
; the last run had: sound_paused_last, followed here)
.segment "CODE2"
snd_tick_slow:
    jml snd_tick_full
rt_snd_tick:
    php
    phx
    phy
    sep #$30
    .a8
    .i8
    pha
    ; nothing but the run to send (most frames), or one sound_start and the
    ; run, the wire free and the sound program ready: in one transfer
    ; (snes/sound/tick.s: $20 or $21, game_paused, the id), here and now:
    ; nothing queued, no echo to wait for (the polls see it, apu_chunk).
    ; What snd_tick_pre, snd_put, snd_hints and snd_send do for it, no more
    lda a:snd_busy
    ora a:snd_pend
    ora a:apu_chunk
    ora a:apu_queued
    ora a:apu_busy
    bne snd_tick_slow
    lda a:APUIO1
    bit #$10
    beq snd_tick_slow
    ldy #$20
    ldx a:snd_count
    beq @alone
    dex
    bne snd_tick_slow
    pha                     ; (one item: a sound_start?)
    lda a:snd_head
    asl a
    adc a:snd_head          ; (C clear)
    tax
    pla
    ldy a:snd_items,x
    dey
    bne snd_tick_slow
    ldy a:snd_items + 1,x
    sty a:APUIO3
    stz a:snd_count
    ldx a:snd_head
    inx
    cpx #SND_ITEMS
    bcc :+
    ldx #0
:   stx a:snd_head
    ldy #$21
@alone:
    sty a:snd_alone_w
    sta a:snd_prev          ; (rt_snd_sel's: this run, port 1 before it)
    inc a:snd_nruns
    stz a:snd_pstart
    lda a:snd_hint
    sta a:snd_run_hint
    stz a:snd_hint
    lda 4,s                 ; (X and the carry as below)
    ora #$01
    sta 4,s
    lda a:$0045             ; game_paused
    tay
    cmp a:snd_paused_last
    beq @alone_loop
    sta a:snd_paused_last
    cmp #0
    beq @alone_loop
    inc a:snd_pstart
    bra @alone_send
@alone_loop:
    lda #6
    sta 3,s
@alone_send:
    lda #6
    sta a:snd_alone         ; (for tools/snes/sound_ticks.py's watch)
    lda a:snd_alone_w
    sta a:APUIO1
    sty a:APUIO2
    stz a:apu_end           ; (one transfer: done at its echo, rt_apu_poll)
    lda #1
    sta a:apu_chunk
    lda a:apu_token
    inc a
    sta a:apu_token
    sta a:APUIO0
    pla
    ply
    plx
    plp
    rtl
.segment "CODE"
snd_tick_full:              ; (the registers pushed)
    .a8
    .i8
    jsl snd_tick_pre        ; (rt_snd_sel's: this run, port 1 before it)
    lda 4,s
    ora #$01                ; (C = 1: sound_frame's cpx #$06, or its cmp #$00)
    sta 4,s
    lda a:$0045             ; game_paused (the low RAM mirror; DB is the game's)
    cmp f:snd_paused_last
    beq @loop               ; (the same: the channel loop, X = 6)
    sta f:snd_paused_last
    cmp #0
    beq @loop
    lda #1                  ; (a pause starts: silence_apu, X kept)
    sta f:snd_pstart
    bra :+
@loop:
    lda #6
    sta 3,s
:   lda a:$0045
    tax
    lda f:snd_busy
    beq :+
    txa
    sta f:snd_late_p
    lda #1
    sta f:snd_late
    bra @out
:   lda #6
    jsr snd_put
    jsr snd_send
    ; the run's message on its way now, as the echoes come (the sound program
    ; runs it at this vblank, as the NES runs sound_frame here; the idle loop
    ; finds the wire free for the ring's data, rt_snd_feed), unless the sound
    ; program is busy with an earlier one (runs owed): then by the polls
    ldx #TICK_WAIT
@push:
    lda f:apu_chunk
    beq @out
    lda f:APUIO1
    beq @out
    jsl rt_apu_poll
    dex
    bne @push
@out:
    pla
    ply
    plx
    plp
    rtl

; appends the item A (type), X, Y (8 bits; DB any), then a run an NMI left
; (snd_late); sends when the ring is half full
.proc snd_put
    .a8
    .i8
    pha
    jsl snd_hints
    lda #1
    sta f:snd_busy
    lda f:snd_head
    clc
    adc f:snd_count
    and #SND_ITEMS - 1
    sta f:snd_t
    asl
    clc
    adc f:snd_t
    phx
    tax                     ; X: 3 * the index
    pla
    sta f:snd_items + 1,x
    tya
    sta f:snd_items + 2,x
    pla
    sta f:snd_items,x
    lda f:snd_count
    inc a
    sta f:snd_count
    lda #0
    sta f:snd_busy
    lda f:snd_late
    beq :+
    lda #0
    sta f:snd_late
    lda f:snd_late_p
    tax
    lda #6
    jsr snd_put
    jsr snd_send
:   lda f:snd_count
    cmp #SND_ITEMS / 2
    bcc :+
    jsr snd_send
:   rts
.endproc

; queues the ring's items as messages while the queue has room: at most 8
; items to a message, a message ending at a run (not while snd_put or the
; queue work is under way: the next call sends them)
.proc snd_send
    php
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
    lda snd_busy
    ora apu_busy
    beq @message
    jmp @out
@message:
    lda snd_count
    bne :+
    jmp @out
:   lda apu_queued
    cmp #APU_QUEUE
    bcc :+
    jmp @out
:   inc apu_busy
    rep #$20
    .a16
    lda apu_head
    and #$0007
    asl
    asl
    asl
    asl
    asl
    adc #.loword(apu_fifo)  ; (carry clear)
    tay                     ; Y: the slot (its wire form from 1,y)
    clc
    adc #4
    sta snd_wp              ; where the next item goes
    sep #$20
    .a8
    lda #0
    sta a:1,y               ; wire+0: the count; +1, +2: 0
    sta a:2,y
    sta a:3,y
@item:
    lda snd_head            ; X = 3 * the ring's head
    asl
    clc
    adc snd_head
    rep #$20
    .a16
    and #$00FF
    tax
    phy
    ldy snd_wp
    sep #$20
    .a8
    lda snd_items,x
    sta a:0,y
    sta snd_t
    lda snd_items + 1,x
    sta a:1,y
    lda snd_items + 2,x
    sta a:2,y
    rep #$20
    .a16
    tya
    clc
    adc #3
    sta snd_wp
    sep #$20
    .a8
    ply
    lda a:1,y
    inc a
    sta a:1,y
    lda snd_head
    inc a
    and #SND_ITEMS - 1
    sta snd_head
    dec snd_count
    lda snd_t
    cmp #6
    beq @end                ; a run ends the message
    lda a:1,y
    cmp #8
    beq @end
    lda snd_count
    bne @item
@end:
    lda a:1,y               ; the length: 3 + 3 * the count
    sta snd_t
    asl
    clc
    adc snd_t
    adc #3
    sta a:0,y
    lda apu_head
    inc a
    and #7
    sta apu_head
    inc apu_queued
    jsr start_next          ; (before apu_busy is cleared: the NMI's rt_apu_pump
    stz apu_busy            ; would start one too)
    jmp @message
@out:
    rep #$30
    plb
    ply
    plx
    pla
    plp
    rts
.endproc

; the ring's data (tools/snes/apu_build.py STREAM): from the game's idle loop
; (bank 31's reset_handler): the messages on their way, as the echoes come
; (rt_apu_poll: a run's message rt_snd_tick could not start goes on here, not
; at the next vblank); then a message of SND_RING_K blocks of rt_apu_stream when the
; sound program asks for it (port 1: $53 the next, $54 from block 0, $55 from
; block SND_RING_BLOCKS, $56 from the fill's block 0; bit 4: ready), the wire is free, and the beam is at least FEED_ROOM
; lines from the vblank's NMI and from the next IRQ (the message goes under
; SEI, about 13 lines: an NMI in it would find the runtime busy, nmi.asm, and
; wait for it). Keeps every register and the flags. (CODE2: the NMI sees it as
; the runtime's too)
SND_K = SND_RING_K
FEED_ROOM = 16
.segment "CODE2"
rt_apu_stream:              ; the ring's sample as the sound program has it (apu_build.py)
    .incbin "apu_stream.bin"
.proc rt_snd_feed
    php
    sep #$20
    .a8
    pha
    lda f:apu_chunk
    ora f:apu_queued
    bne @want
    lda f:APUIO1
    and #$17                ; (ready, asking: $13-$16)
    cmp #$13
    bcs @want
    pla
    plp
    rtl
@want:
    rep #$30
    phx
    phy
    phb
    sep #$20
    .a8
    .i16
    lda #$80
    pha
    plb
    sei
    lda apu_busy
    ora snd_busy
    ora fe_win
    bne @no
    lda apu_chunk
    ora apu_queued
    beq :+
    jsl rt_apu_poll         ; (a message on its way or queued: on with it, as the
    bra @no                 ; polls would; the ring's data when the wire is free)
:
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
    adc #FEED_ROOM
    cmp #225                ; (the vblank's NMI)
    bcs @no
    adc #6                  ; (the NES line the beam shows, FEED_ROOM lines later:
    cmp rt_irq_line         ; rt_pal_idle)
    bcs @no
    sep #$20
    .a8
    lda APUIO1
    cmp APUIO1
    bne @no
    and #$17
    cmp #$13
    bcc @no
    bra @go
@no:
    jmp @out
@go:
    ldx #0                  ; $14: a restore, from the ring's block 0
    ldy #0
    cmp #$14
    beq @cur
    ldx #SND_RING_BLOCKS    ; $15: a play, from block SND_RING_BLOCKS
    cmp #$15
    beq @cur
    ldx #0                  ; $16: the fill, from its block 0
    iny
    cmp #$16
    beq @cur
    ldx snd_cur             ; $13: the next
    ldy snd_fill
@cur:
    stx snd_cur
    tya
    sta snd_fill
    lda #$40                ; the header: $40, the block
    sta APUIO1
    rep #$20
    .a16
    txa
    sta APUIO2
    ; the source: FILL0's blocks in the image's ROM copy, the ring's in rt_apu_stream
    ldy #.loword(rt_apu_stream)
    lda snd_fill
    and #$00FF
    beq @ring
    txa
    sec
    sbc #SND_FILL0_BLOCKS
    tax
    bcs @ring               ; (the fill past FILL0: the ring's)
    txa
    adc #SND_FILL0_BLOCKS   ; (carry clear)
    tax
    ldy #.loword(rt_apu_fill0)
@ring:
    sty apu_n               ; (free after the upload)
    txa
    asl
    asl
    asl
    stx apu_aram
    clc
    adc apu_aram
    clc
    adc apu_n
    sta apu_ptr
    sep #$20
    .a8
    lda #^rt_apu_stream
    sta apu_ptr + 2
    lda snd_fill
    beq :+
    ldx snd_cur
    cpx #SND_FILL0_BLOCKS
    bcs :+
    lda #^rt_apu_fill0
    sta apu_ptr + 2
:
    lda apu_token
    inc a
    sta apu_token
    sta APUIO0
:   cmp APUIO0
    bne :-
    phd
    pea apu_ptr
    pld                     ; [$00] is apu_ptr
    ldy #0
@xfer:
    lda [$00],y
    sta APUIO1
    iny
    lda [$00],y
    sta APUIO2
    iny
    lda [$00],y
    sta APUIO3
    iny
    lda apu_token
    inc a
    sta apu_token
    sta APUIO0
:   cmp APUIO0
    bne :-
    cpy #9 * SND_K
    bne @xfer
    pld
    rep #$20
    .a16
    lda snd_cur
    clc
    adc #SND_K
    sta snd_cur
@out:
    rep #$30
    plb
    ply
    plx
    sep #$20
    .a8
    pla
    plp
    rtl
.endproc
.segment "CODE"

; (snd_put) what item A (X: its first byte) does to the channels' ids, for
; rt_snd_sel: a start of a song or an effect: one plays (its channels' ids are
; not 0: taken, or kept for a higher one); of a DMC sample: nothing; of 0 (not
; a header) or of the fade ($BC and up): not known; a stop: none; bank 5's store
; to channel 4's id: not known; a run: the hint is the run's, the next
; starts over. Keeps A, X, Y (CODE2: no room in the runtime's bank)
.segment "CODE2"
.proc snd_hints
    .a8
    .i8
    pha
    cmp #6
    bne @not_run
    lda f:snd_hint
    sta f:snd_run_hint
    lda #0
    bra @set
@not_run:
    cmp #2
    bne :+
    lda #2                  ; (stop: none)
    bra @set
:   cmp #3
    beq @unknown
    cmp #1
    bne @out
    lda f:snd_hint
    cmp #3
    beq @out                ; (not known already)
    txa
    beq @unknown
    cmp #$BC
    bcs @unknown
    cmp #$B3
    bcs @out                ; (a DMC sample)
    lda #1
    bra @set
@unknown:
    lda #3
@set:
    sta f:snd_hint
@out:
    pla
    rtl
.endproc

; from the SNES build's update_sound after its runs (bank 31: sound_frames_sel;
; CODE2):
; bank_select_copy as sound_frame leaves it on the NES: $46 (and the bank
; select) if its channel loop found a channel playing, else update_sound's $47.
; The sound program's answer (port 1 bit 3 after a run) comes when it has run
; the driver; so, from the run's items and port 1 before it (bit 5: the next
; run finds a channel playing if its items start or stop nothing; bit 6: the
; fade at its last two steps), without waiting where that tells (a single run,
; the hint known); else a mark ($4F: the bank select $47, bits 3-5 unused) in
; both, which the answer replaces at the next run or at the logic frame's end
; (rt_snd_sel_end) where nothing wrote them since (the game writes the two
; together; its IRQ handlers copy bank_select_copy to the bank select, the
; mark with it). Keeps every register and the flags
SEL_MARK = $4F
BANK_SELECT_COPY = $0000E9
.proc rt_snd_sel
    php
    rep #$30
    pha
    phx
    phy
    sep #$30
    .a8
    .i8
    lda f:snd_nruns
    tax
    lda #0
    sta f:snd_nruns
    cpx #1
    bne @wait               ; (runs owed: the last one's answer)
    lda f:snd_pstart
    bne @out                ; (a pause starts: no channel loop)
    lda f:snd_late
    bne @out                ; (the run not sent yet: never from update_sound, see snd_put)
    lda f:snd_prev
    beq @wait
    tax
    lda f:snd_run_hint
    beq @none
    cmp #2
    beq @out                ; (stopped: none)
    cmp #1
    bne @wait               ; (not known)
    txa
    and #$40
    bne @wait               ; (the fade's last steps: it may end them)
    bra @set
@none:
    txa
    and #$20
    bne @set
    bra @out
@wait:
    lda #SEL_MARK           ; (not known yet: a mark, resolved when the sound program
    sta f:BANK_SELECT_COPY  ; has answered, snd_sel_resolve)
    sta f:rt_bank_select
    lda #1
    sta f:snd_pend
    bra @out
@set:
    lda #$46
    sta f:BANK_SELECT_COPY
    sta f:rt_bank_select
@out:
    rep #$30
    ply
    plx
    pla
    plp
    rtl
.endproc
.segment "CODE"

; every item so far sent and played: the ring sent, the queue empty, the sound
; program ready (8-bit A; X, Y kept)
.proc snd_drain
    .a8
@wait:
    jsr snd_send
    jsl rt_apu_poll
    lda f:snd_count
    ora f:apu_queued
    ora f:apu_chunk
    bne @wait
    lda f:APUIO1
    and #$10
    beq @wait
    rtl
.endproc

.segment "CODE2"           ; (no room in the runtime's bank)
; the echo of the last message: sound_channel_id+4 and +5 into the game's RAM
; ($0110, $0111) once every item so far has been played (bank 8's
; area_clear_step_1 reads them): the ring sent, the queue empty, the sound
; program ready. Every register and the flags kept
rt_snd_sync:
    php
    rep #$30
    pha
    sep #$20
    .a8
    jsl snd_drain           ; (ready; port 1's other bits: rt_snd_feed's, rt_snd_sel's)
    lda f:APUIO2
    sta a:$0110
    lda f:APUIO3
    sta a:$0111
    rep #$30
    pla
    plp
    rtl
.segment "CODE"
