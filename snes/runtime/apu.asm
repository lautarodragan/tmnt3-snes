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
;                        update_sound_lagged): queues the packet (its wire
;                        form: the written registers only), starts the next
;                        one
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
.ifdef SPC_DRIVER
.import rt_apu_fast, SND_RING_BLOCKS
.importzp RT_APU_FAST_CHUNK, SND_RING_K
.import SND_FILL0_BLOCKS
.import rt_apu_fill0: far
.endif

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
.ifdef SPC_DRIVER
apu_aram:       .res 2      ; rt_apu_upload's loader phase: the block's sound-RAM address
apu_n:          .res 2      ;   the chunk's transfers
.endif
apu_busy:       .res 1
apu_chunk:      .res 1      ; the next chunk of the packet on its way: its offset in
                            ; apu_fifo (0: none on its way)
apu_end:        .res 1      ;   the offset past its last chunk
apu_fifo:       .res 32 * 8 ; the queue: 8 slots (at most APU_QUEUE queued and one on
                            ; its way), each the length of the wire form (a multiple
                            ; of 3), then the wire form
apu_head:       .res 1
apu_tail:       .res 1
apu_queued:     .res 1
apu_last_act:   .res 1      ; bytes 23 and 25 as the sound program has them
apu_last_mute:  .res 1

.segment "CODE"

; --- register stores -----------------------------------------------------------
; A register's store in a few instructions: its value, its written bit, and
; for a length load ($4003/$4007/$400B/$400F) the channel's running bit if
; it is enabled (apu_store's work, folded for the register); $4015 and an
; indexed store past $4013 go through apu_store. A and P kept
.macro APU_W n
.ifdef SPC_DRIVER
    php
    phx
    ldx #n
    jmp snd_apu_req
.else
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
.endif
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
.ifdef SPC_DRIVER
    php
    phx
    ldx #n
    jmp snd_apu_req
.else
    php
    sep #$20
    sta f:apu_val
    lda #n
    jmp apu_store
.endif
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

APU_QUEUE = 4               ; packets (32 bytes apart in apu_fifo, 8 slots)

; The packets go in their wire form (snes/sound/README.md; tools/snes/
; apu_packets.py, wire()): the three written masks (bit 7 of the third: the
; running, DMC and mute bytes follow, sent when the DMC command is not 0 or
; the others changed), then the values of the written registers in register
; order; the sound program keeps the rest. Most packets are 2-3 transfers,
; not 9.

; the oldest queued packet's first chunk, if none is on its way and the
; sound program is ready (DB $80, 8-bit A, 16-bit X; X, Y not kept)
.proc start_next
    .a8
    .i16
    lda apu_chunk
    bne @out
    lda apu_queued
    beq @out
    lda APUIO1              ; the sound program still busy with the last packet
.ifdef SPC_DRIVER
    and #$10                ; (the driver build: bit 4, the rest its requests and
    beq @out                ; flags: rt_snd_feed, rt_snd_sel)
.else
    cmp #$52
    bne @out
.endif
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

; the next chunk of the packet on its way, or the next packet of the queue;
; called (JSL) by the runtime's entry points while apu_chunk or apu_queued is
; not 0 (APU_POLL). Keeps every register and the data bank
.proc rt_apu_poll
    php
.ifdef SPC_DRIVER
    sei                     ; (the driver build polls from rt_snd_tick and the idle
.endif                      ; loop too: an IRQ's NMI handler must not poll inside one)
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
    ; the wire form into the head slot (Y: its address; the bytes go at 1,y on)
    rep #$20
    .a16
    lda apu_head
    and #$0007
    asl
    asl
    asl
    asl
    asl
    adc #.loword(apu_fifo)  ; (carry clear: A < $100)
    tay
    pha
    sep #$20
    .a8
    lda rt_apu_packet + 20
    sta a:1,y
    lda rt_apu_packet + 21
    sta a:2,y
    lda rt_apu_packet + 24  ; the running, DMC and mute bytes: if the DMC has a
    bne @extras             ; command or the others changed
    lda rt_apu_packet + 23
    cmp apu_last_act
    bne @extras
    lda rt_apu_packet + 25
    cmp apu_last_mute
    bne @extras
    lda rt_apu_packet + 22
    sta a:3,y
    iny
    iny
    iny
    bra @values
@extras:
    lda rt_apu_packet + 22
    ora #$80
    sta a:3,y
    lda rt_apu_packet + 23
    sta a:4,y
    sta apu_last_act
    lda rt_apu_packet + 24
    sta a:5,y
    lda rt_apu_packet + 25
    sta a:6,y
    sta apu_last_mute
    rep #$20
    .a16
    tya
    clc
    adc #6
    tay
    sep #$20
    .a8
@values:
    ldx #$FFFF
    lda rt_apu_packet + 20
    beq :+
    jsr values
:   ldx #7
    lda rt_apu_packet + 21
    beq :+
    jsr values
:   ldx #15
    lda rt_apu_packet + 22
    beq :+
    jsr values
:   rep #$20                ; the length, rounded up to whole transfers, in
    .a16                    ; the slot's first byte
    tya
    sec
    sbc 1,s
    tax
    ply                     ; (Y: the slot's address)
    sep #$20
    .a8
    lda f:round3,x
    sta a:0,y
.ifndef RT_TEST
    lda apu_head
    inc a
    and #7
    sta apu_head
    inc apu_queued
    jsr start_next
.else
    ; (tests: sent at once)
    sta apu_left
@xfer:
    lda a:1,y
    sta APUIO1
    lda a:2,y
    sta APUIO2
    lda a:3,y
    sta APUIO3
    inc apu_token
    lda apu_token
    sta APUIO0
:   cmp APUIO0
    bne :-
    iny
    iny
    iny
    lda apu_left
    sec
    sbc #3
    sta apu_left
    bne @xfer
.endif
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

; the values of the registers whose bits A8 has (X: the first's index - 1)
; to the wire form at 1,y on (DB $80)
.proc values
    .a8
    .i16
@bit:
    inx
    lsr a
    bcc @next
    xba                     ; (the mask kept in B)
    lda rt_apu_packet,x
    sta a:1,y
    iny
    xba                     ; (Z: no bits left)
@next:
    bne @bit
    rts
.endproc

round3:                     ; a length rounded up to whole transfers of 3 bytes
.repeat 28, i
    .byte (i + 2) / 3 * 3
.endrepeat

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
.ifdef SPC_DRIVER
    jsl fast_upload             ; (the IPL loaded the loader: the rest through it)
.endif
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

.ifdef SPC_DRIVER
; the SPC700 driver build: the image but the ring through the loader the IPL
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
.endif

.ifndef RT_TEST
; --- the sound driver's multiplications (bank 26, the SNES build) ------------
; set_note_length's and scale_by_timer's loops (one add per unit of the
; multiplier, up to 16 and 256) by the multiplier: the same RAM as the loops
; leave it (sound_temp 0, sound_save_x the product's high byte >> 4), A as
; they return it; the flags as the callers need them (none: the next
; instruction sets them). Under SEI: the IRQ handler's division (irq.asm
; advance) shares RDMPY. Called from the game's code (A, X, Y 8 bits; D 0;
; the data bank a view, with the WRAM at $0000-$1FFF)
.export rt_note_length, rt_scale_by_timer
WRMPYA = $4202
WRMPYB = $4203
RDMPYL = $4216
SND_STREAM        = $D0         ; sound_stream (src/ram.inc)
SND_TEMP          = $D2         ; sound_temp
SND_SAVE_X        = $D4         ; sound_save_x
SND_BASE_LEN      = $0100       ; sound_base_len,x
SND_TIMER         = $0106       ; sound_timer,x
SND_RELEASE       = $018C       ; sound_release,x
SND_RELEASE_TIMER = $018F       ; sound_release_timer,x

.segment "CODE2"
; set_note_length but its last load: sound_timer = (the stream byte's low
; nibble, 0 = 16) x sound_base_len (8 bits); for channels 0-2
; sound_release_timer = scale_by_timer(sound_release & $0F) when not 0, else 0
.proc rt_note_length
    .a8
    .i8
    php
    sei
    lda (SND_STREAM),y
    and #$0F
    bne :+
    lda #$10
:   sta f:WRMPYA
    lda a:SND_BASE_LEN,x
    sta f:WRMPYB
    stz SND_TEMP            ; (the loop leaves it 0)
    nop                     ; (8 cycles for the product)
    nop
    lda f:RDMPYL
    sta a:SND_TIMER,x
    cpx #$03
    bcs @done
    lda a:SND_RELEASE,x
    and #$0F
    beq @set
    jsr snd_scale
@set:
    sta a:SND_RELEASE_TIMER,x
@done:
    plp
    rtl
.endproc

; scale_by_timer: A (0 = 256) x sound_timer,x >> 4
.proc rt_scale_by_timer
    .a8
    .i8
    php
    sei
    jsr snd_scale
    plp
    rtl
.endproc

; A x sound_timer,x (A 0: 256) >> 4: A its low byte, sound_save_x its high
; byte, sound_temp 0. A 8 bits (B not kept)
.proc snd_scale
    .a8
    .i8
    sta f:WRMPYA
    cmp #0
    beq @n256
    lda a:SND_TIMER,x
    sta f:WRMPYB
    stz SND_TEMP            ; (8 cycles for the product)
    rep #$20
    .a16
    nop
    lda f:RDMPYL
@shift:
    .a16
    lsr a
    lsr a
    lsr a
    lsr a
    sep #$20
    .a8
    xba
    sta SND_SAVE_X
    xba
    rts
@n256:                      ; (256 adds: t * 256)
    .a8
    stz SND_TEMP
    lda a:SND_TIMER,x
    xba
    lda #0
    rep #$20
    .a16
    bra @shift
.endproc
.endif


; --- the sound driver on the SPC700 (SPC_DRIVER; docs/snes-native.md 6) ------------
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
.ifdef SPC_DRIVER
.export rt_snd_start, rt_snd_stop, rt_snd_ch4, rt_snd_clear7, rt_snd_tick, rt_snd_sync, snd_items
.export rt_snd_feed, rt_snd_sel, rt_snd_sel_end, snd_drain
.import rt_bank_select
.import rt_irq_line, fe_win

SND_ITEMS = 32
TICK_WAIT = 64              ; rt_snd_tick's polls for its message, at most

.segment "BSS"
snd_items:      .res 3 * SND_ITEMS  ; a ring: type, p1, p2
snd_head:       .res 1
snd_count:      .res 1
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
rt_snd_tick:
    php
    phx
    phy
    sep #$30
    .a8
    .i8
    pha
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
.endif
