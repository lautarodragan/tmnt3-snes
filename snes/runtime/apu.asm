; apu.asm -- the 65816 side of the sound (docs/snes-port.md 3.7,
; snes/sound/README.md): the APU register shadow the src/hw.inc macros
; write, the per-frame packet to the sound program, and its upload.
;
;   rt_apu_upload        at start-up: the sound program (build/snes/apu.bin,
;                        in blocks: rt_apu_blocks) through the IPL loader,
;                        started at RT_APU_START; returns when it says "OK"
;   rt_apu_w00..rt_apu_w13, rt_apu_w15, rt_apu_w17
;                        a store of A to $4000+n
;   rt_apu_x00..rt_apu_x03
;                        a store of A to $4000+n+X (the driver's sta SQ1_VOL,x)
;   rt_apu_frame         after each run of the sound driver (update_sound,
;                        update_sound_lagged): queues the packet, starts the
;                        next one
;   rt_apu_pump          from the NMI: the next queued packet, if it can go
;
; The shadow is tools/snes/apu_packets.py in 65816: the last value of each
; register, which were written this frame, the channels whose length counter
; runs (a length load while enabled; $4015 clears the disabled ones), the
; DMC command (1 stop, 2 start if idle, 3 restart).

.p816
.smart

.include "rt.inc"

.export rt_apu_poll, rt_apu_pump, apu_chunk, apu_queued, rt_apu_upload, rt_apu_frame, rt_apu_mute, rt_apu_packet, rt_apu_frames
.export rt_apu_w00, rt_apu_w01, rt_apu_w02, rt_apu_w03, rt_apu_w04, rt_apu_w05
.export rt_apu_w06, rt_apu_w07, rt_apu_w08, rt_apu_w09, rt_apu_w0a, rt_apu_w0b
.export rt_apu_w0c, rt_apu_w0d, rt_apu_w0e, rt_apu_w0f, rt_apu_w10, rt_apu_w11
.export rt_apu_w12, rt_apu_w13, rt_apu_w15, rt_apu_w17
.export rt_apu_x00, rt_apu_x01, rt_apu_x02, rt_apu_x03
.import rt_apu_blocks, RT_APU_START

APUIO0 = $2140
APUIO1 = $2141
APUIO2 = $2142
APUIO3 = $2143
PACKET = 27

.segment "BSS"
rt_apu_packet:  .res PACKET     ; 0-19 registers, 20-22 written, 23 running, 24 DMC, 25 mute, 26 0
rt_apu_mute:    .res 1          ; debug: copied to byte 25
rt_apu_frames:  .res 2          ; packets sent
apu_enabled:    .res 1
apu_token:      .res 1
apu_val:        .res 1
apu_reg:        .res 1
apu_ptr:        .res 3
apu_left:       .res 2
apu_blocks:     .res 1
apu_busy:       .res 1
apu_chunk:      .res 1      ; the next chunk of apu_send to send (0: none on its way)
apu_send:       .res PACKET
apu_fifo:       .res 32 * 4      ; the queue (APU_QUEUE packets)
apu_head:       .res 1
apu_tail:       .res 1
apu_queued:     .res 1

.segment "CODE"

; --- register stores -----------------------------------------------------------
; A register's store in a few instructions: its value, its written bit, and
; for a length load ($4003/$4007/$400B/$400F) the channel's running bit if
; it is enabled (apu_store's work, folded for the register); $4015 and an
; indexed store past $4013 go through apu_store. A and P kept
.macro APU_W n
    php
    sep #$20
    sta f:rt_apu_packet + n
    pha
    lda f:rt_apu_packet + 20 + (n >> 3)
    ora #(1 << (n & 7))
    sta f:rt_apu_packet + 20 + (n >> 3)
.if (n & 3) = 3 && n < $10
    lda f:apu_enabled
    and #(1 << (n >> 2))
    ora f:rt_apu_packet + 23
    sta f:rt_apu_packet + 23
.endif
    pla
    plp
    rtl
.endmacro

.macro APU_X n
    .local slow
    php
    sep #$20
    .a8
    .i8
    cpx #$14 - n                ; (the index registers 8 bits: the game's)
    bcs slow
    sta f:rt_apu_packet + n,x
    phb
    pha
    phy
    lda #$80
    pha
    plb                         ; WRAM variables through $0000-$1FFF
    lda f:apu_wbyte + n,x
    tay
    lda f:apu_wbit + n,x
    ora a:rt_apu_packet + 20,y
    sta a:rt_apu_packet + 20,y
    lda f:apu_lbit + n,x
    beq :+
    and a:apu_enabled
    ora a:rt_apu_packet + 23
    sta a:rt_apu_packet + 23
:   ply
    pla
    plb
    plp
    rtl
slow:
    sta f:apu_val
    txa
    clc
    adc #n
    jmp apu_store
.endmacro

.macro APU_W_SLOW n
    php
    sep #$20
    sta f:apu_val
    lda #n
    jmp apu_store
.endmacro

rt_apu_w00: APU_W $00
rt_apu_w01: APU_W $01
rt_apu_w02: APU_W $02
rt_apu_w03: APU_W $03
rt_apu_w04: APU_W $04
rt_apu_w05: APU_W $05
rt_apu_w06: APU_W $06
rt_apu_w07: APU_W $07
rt_apu_w08: APU_W $08
rt_apu_w09: APU_W $09
rt_apu_w0a: APU_W $0A
rt_apu_w0b: APU_W $0B
rt_apu_w0c: APU_W $0C
rt_apu_w0d: APU_W $0D
rt_apu_w0e: APU_W $0E
rt_apu_w0f: APU_W $0F
rt_apu_w10: APU_W $10
rt_apu_w11: APU_W $11
rt_apu_w12: APU_W $12
rt_apu_w13: APU_W $13
rt_apu_w15: APU_W_SLOW $15
rt_apu_w17:                     ; the frame counter: nothing to do
    rtl
rt_apu_x00: APU_X $00
rt_apu_x01: APU_X $01
rt_apu_x02: APU_X $02
rt_apu_x03: APU_X $03

; per register $4000-$4013: its byte of the written bits (packet bytes
; 20-22), its bit there, the running bit its length load sets (0: none)
apu_wbyte:
.repeat $14, i
    .byte i >> 3
.endrepeat
apu_wbit:
.repeat $14, i
    .byte 1 << (i & 7)
.endrepeat
apu_lbit:
.repeat $14, i
    .if (i & 3) = 3 && i < $10
        .byte 1 << (i >> 2)
    .else
        .byte 0
    .endif
.endrepeat

; entered with P pushed (by the stub), A8 = register, apu_val = value
.proc apu_store
    .a8
    rep #$10
    .i16
    phx
    phy
    pha
    phb
    pha
    lda #$80
    pha
    plb                         ; WRAM variables through $0000-$1FFF
    pla
    sta apu_reg
    cmp #$14
    bcs @not_reg
    ; a register: value, written bit
    rep #$20
    .a16
    and #$001F
    tax
    sep #$20
    .a8
    lda apu_val
    sta rt_apu_packet,x
    rep #$20
    .a16
    txa
    lsr
    lsr
    lsr
    tay                         ; Y = byte of the written bits
    txa
    and #$0007
    tax                         ; X = bit
    sep #$20
    .a8
    lda f:bits,x
    ora rt_apu_packet + 20,y
    sta rt_apu_packet + 20,y
    ; a length load ($4003/$4007/$400B/$400F) while enabled: the counter runs
    lda apu_reg
    and #$03
    cmp #$03
    bne @done
    lda apu_reg
    cmp #$10
    bcs @done
    rep #$20
    .a16
    and #$000C
    lsr
    lsr
    tax
    sep #$20
    .a8
    lda f:bits,x
    and apu_enabled
    ora rt_apu_packet + 23
    sta rt_apu_packet + 23
    bra @done
@not_reg:
    cmp #$15
    bne @done
    lda apu_val
    and #$0F
    sta apu_enabled
    and rt_apu_packet + 23
    sta rt_apu_packet + 23
    lda apu_val
    and #$10
    beq @stop
    lda rt_apu_packet + 24      ; set: restart after a clear, else start if idle
    and #$01                    ; (1 or 3 -> 3)
    beq :+
    lda #3
    bra @dmc
:   lda #2
    bra @dmc
@stop:
    lda #1
@dmc:
    sta rt_apu_packet + 24
@done:
    plb
    pla
    rep #$10
    ply
    plx
    lda f:apu_val
    plp
    rtl
.endproc

bits: .byte $01, $02, $04, $08, $10, $20, $40, $80

; --- the packet -----------------------------------------------------------------
; One packet per run of the sound driver (rt_apu_frame, called by the SNES
; build's update_sound and update_sound_lagged right after sound_frame), so
; that each NES frame's writes reach the sound program as one packet, as the
; sound program's per-packet clocks (sweep, linear counter) expect. The
; packets wait in a queue of APU_QUEUE (no merging while it has room) and go
; out one at a time, a chunk at a time while the frame goes on: the first
; when the sound program is ready, each next one when it has echoed the last
; (rt_apu_poll, from the runtime's frequent entry points, and rt_apu_pump,
; from the NMI).

APU_QUEUE = 4               ; packets (32 bytes apart)

; the first chunk of apu_send (DB $80, 8-bit A, 16-bit X)
.proc send_chunk0
    .a8
    .i16
    lda apu_send
    sta APUIO1
    lda apu_send + 1
    sta APUIO2
    lda apu_send + 2
    sta APUIO3
    inc apu_token
    lda apu_token
    sta APUIO0
    lda #3
    sta apu_chunk
    rts
.endproc

; the oldest queued packet to apu_send and its first chunk, if none is on its
; way and the sound program is ready (DB $80, 8-bit A, 16-bit X; X, Y not kept)
.proc start_next
    .a8
    .i16
    lda apu_chunk
    bne @out
    lda apu_queued
    beq @out
    lda APUIO1              ; the sound program still busy with the last packet
    cmp #$52
    bne @out
    rep #$20
    .a16
    lda apu_tail
    and #$00FF
    asl
    asl
    asl
    asl
    asl
    adc #.loword(apu_fifo)  ; (carry clear: A < $100)
    tax
    ldy #.loword(apu_send)
    lda #PACKET - 1
    mvn #$7E, #$7E          ; (the runtime's variables: WRAM)
    sep #$20
    .a8
    lda #$80
    pha
    plb
    lda apu_tail
    inc a
    and #APU_QUEUE - 1
    sta apu_tail
    dec apu_queued
    jsr send_chunk0
@out:
    rts
.endproc

; the next chunk of the packet on its way, or the next packet of the queue;
; called (JSL) by the runtime's entry points while apu_chunk or apu_queued is
; not 0 (APU_POLL). Keeps every register and the data bank
.proc rt_apu_poll
    php
    sep #$20
    .a8
    pha
    lda f:apu_chunk
    bne @chunk
    lda f:apu_busy          ; (rt_apu_frame interrupted: its queue is not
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
    rep #$10
    .i16
    phx
    lda f:apu_chunk
    cmp #PACKET
    bcc :+
    lda #0                  ; all sent
    sta f:apu_chunk
    bra @done
:   rep #$20
    .a16
    and #$00FF
    tax
    sep #$20
    .a8
    lda f:apu_send,x
    sta f:APUIO1
    lda f:apu_send + 1,x
    sta f:APUIO2
    lda f:apu_send + 2,x
    sta f:APUIO3
    lda f:apu_token
    inc a
    sta f:apu_token
    sta f:APUIO0
    txa
    clc
    adc #3
    sta f:apu_chunk
@done:
    plx
@out:
    pla
    plp
    rtl
.endproc

; from the NMI: the queue's next packet, if it can go (keeps every register)
.proc rt_apu_pump
.ifndef RT_TEST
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
.endif
    rtl
.endproc

.proc rt_apu_frame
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
    lda apu_busy            ; an NMI in the middle of rt_apu_frame: these
    beq :+                  ; writes go with the next packet
    jmp @skip
.ifndef RT_TEST
:   lda apu_queued          ; the queue full: these writes go with the next
    cmp #APU_QUEUE          ; packet
    bcc :+
    jmp @skip
.else
:   lda APUIO1              ; (tests: sent at once, the sound program ready)
    cmp #$52
    beq :+
    jmp @skip
.endif
:   inc apu_busy
    lda rt_apu_mute
    sta rt_apu_packet + 25
    stz rt_apu_packet + 26
.ifndef RT_TEST
    rep #$20
    .a16
    lda apu_head
    and #$00FF
    asl
    asl
    asl
    asl
    asl
    adc #.loword(apu_fifo)  ; (carry clear: A < $100)
    tay
    ldx #.loword(rt_apu_packet)
    lda #PACKET - 1
    mvn #$7E, #$7E
    sep #$20
    .a8
    lda #$80
    pha
    plb
    lda apu_head
    inc a
    and #APU_QUEUE - 1
    sta apu_head
    inc apu_queued
    jsr start_next
    bra @sent
.endif
    ldx #0
@xfer:
    lda rt_apu_packet,x
    sta APUIO1
    lda rt_apu_packet + 1,x
    sta APUIO2
    lda rt_apu_packet + 2,x
    sta APUIO3
    inc apu_token
    lda apu_token
    sta APUIO0
:   cmp APUIO0
    bne :-
    inx
    inx
    inx
    cpx #PACKET
    bne @xfer
@sent:
.ifdef RT_TEST
    ; tests: every packet sent, at RT_APU_LOG + 27 * (frame & 255)
    rep #$20
    .a16
    lda rt_apu_frames
    and #$00FF
    sta f:RT_APU_LOG - 2        ; (scratch)
    asl
    asl
    asl
    asl
    asl                         ; * 32
    sec
    sbc f:RT_APU_LOG - 2
    sec
    sbc f:RT_APU_LOG - 2
    sec
    sbc f:RT_APU_LOG - 2
    sec
    sbc f:RT_APU_LOG - 2
    sec
    sbc f:RT_APU_LOG - 2        ; * 27
    tax
    sep #$20
    .a8
    ldy #0
:   lda rt_apu_packet,y
    sta f:RT_APU_LOG,x
    inx
    iny
    cpy #PACKET
    bne :-
.endif
    stz rt_apu_packet + 20      ; the next frame's: nothing written yet
    stz rt_apu_packet + 21
    stz rt_apu_packet + 22
    stz rt_apu_packet + 24
    rep #$20
    .a16
    inc rt_apu_frames
    sep #$20
    .a8
    stz apu_busy
@skip:
    rep #$30
    plb
    ply
    plx
    pla
    plp
    rtl
.endproc

; --- upload -------------------------------------------------------------------------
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
