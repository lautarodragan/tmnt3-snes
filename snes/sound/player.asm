; player.asm -- standalone test of the sound program (tools/snes/apu_test.py):
; uploads build/snes/apu.bin to the sound CPU through the IPL loader, then,
; once the harness sets go, sends one recorded frame's messages per frame (at
; the start of vblank: the sound driver's requests and runs, snes/sound/
; tick.s) until they run out, and in between the ring's data when the sound
; program asks for it (snes/sound/ring.s; the game's: snes/runtime/apu.asm
; rt_snd_feed).
;
; ROM data (tools/snes/apu_test.py): $C1:0000 a header (image size, load
; address, start address, number of frames, the ring's blocks, FILL0's blocks
; and its offset in the bank: seven words), the image from $C1:0010; the ring's sample from
; $C2:0000; the frames from $C3:0000 on, 64 bytes each: how many messages
; (at most 2), then 28 bytes a message: its length, a multiple of 3, and the
; message.

.p816
.smart

APUIO0 = $2140
APUIO1 = $2141
APUIO2 = $2142
APUIO3 = $2143
HVBJOY = $4212
NMITIMEN = $4200
INIDISP = $2100
SLOT = 64
IMAGE = $C10010
RING_BLOCKS = $C10008
FILL0_BLOCKS = $C1000A
FILL0_AT = $C1000C
STREAM = $C20000
K = 4                   ; blocks to a data message (apu_build.py ST_K)

.segment "ZEROPAGE"
go:      .res 1         ; $00: set by the harness to start the frames
msgs:    .res 1         ; $01: messages left in the frame
frame:   .res 2         ; $02: frames sent
token:   .res 1         ; $04
src:     .res 3         ; $05: long pointer to the next frame
size:    .res 2         ; $08
count:   .res 2         ; $0A: frames in the ROM
ready:   .res 1         ; $0C: 1 once the sound program answered and has its data
cur:     .res 2         ; $0D: feed: the block the next message starts with
fill:    .res 1         ; $0F:   1: of the fill (FILL0, then the ring)
ptr:     .res 3         ; $10
tmp:     .res 2

.segment "CODE"
reset:
    sei
    clc
    xce
    rep #$10
    sep #$20
    .a8
    .i16
    ldx #$1FFF
    txs
    lda #$00
    pha
    plb
    pea $0000
    pld
    stz NMITIMEN
    lda #$80
    sta INIDISP
    ldx #0
:   stz $00,x
    inx
    cpx #$0200
    bne :-

    ; --- IPL upload of the image ($C1:0010, size and load address in the header)
    rep #$20
    .a16
    lda f:$C10000
    sta size
    lda f:$C10006
    sta count
    sep #$20
    .a8
    ldx #$BBAA
:   cpx APUIO0              ; the IPL announces itself with $AA, $BB
    bne :-
    rep #$20
    .a16
    lda f:$C10002
    sta APUIO2              ; load address
    sep #$20
    .a8
    lda #$01
    sta APUIO1              ; a transfer
    lda #$CC
    sta APUIO0
:   cmp APUIO0
    bne :-
    ldy #0
@byte:
    tyx
    lda f:IMAGE,x
    sta APUIO1
    tya                     ; low byte of the index
    sta APUIO0
:   cmp APUIO0
    bne :-
    iny
    cpy size
    bne @byte
    ; start: the start address, port 1 = 0, port 0 = last index + 2 (not 0)
    rep #$20
    .a16
    lda f:$C10004
    sta APUIO2
    sep #$20
    .a8
    stz APUIO1
    tya
    inc a
    bne :+
    inc a
:   sta APUIO0
    sta token
    ; the program says "OK" on ports 1 and 2
:   lda APUIO1
    cmp #'O'
    bne :-
    lda APUIO2
    cmp #'K'
    bne :-
    ; the fill: what the image's upload leaves to the ring's messages
@fill:
    jsr feed
    bcs @fill
    lda APUIO1              ; (ready, nothing asked for: done)
    and #$17
    cmp #$12
    bne @fill
    lda #1
    sta ready

    lda #$C3
    sta src + 2
    stz src
    stz src + 1

@wait_go:
    lda go
    beq @wait_go

@frame:
    rep #$20
    .a16
    lda frame
    cmp count
    sep #$20
    .a8
    bcs @done
    ; the start of vblank (the ring's data meanwhile)
:   jsr feed
    lda HVBJOY
    bmi :-
:   jsr feed
    lda HVBJOY
    bpl :-
    lda [src]
    sta msgs
    ldy #1
@message:
    lda msgs
    beq @sent
    dec msgs
    phy
:   lda APUIO1              ; the sound program ready
    and #$10
    beq :-
    lda [src],y
    sta size
@xfer:
    iny
    lda [src],y
    sta APUIO1
    iny
    lda [src],y
    sta APUIO2
    iny
    lda [src],y
    sta APUIO3
    jsr send
    lda size
    sec
    sbc #3
    sta size
    bne @xfer
    rep #$21
    .a16
    pla
    adc #28
    tay
    sep #$20
    .a8
    bra @message
@sent:
    rep #$21
    .a16
    lda src
    adc #SLOT
    sta src
    inc frame
    sep #$20
    .a8
    bcc @frame
    inc src + 2
    bra @frame
@done:
    jsr feed
    bra @done

; the token after a transfer's ports, and its echo
send:
    inc token
    lda token
    sta APUIO0
:   cmp APUIO0
    bne :-
    rts

; a data message if the sound program asks for one (C set: sent)
feed:
    .a8
    .i16
    lda APUIO1
    cmp APUIO1
    bne feed
    and #$17
    cmp #$13                ; $13 the next, $14 from block 0, $15 from the ring's
    bcs :+                  ; count, $16 the fill from its block 0
    rts
:   beq @next
    ldx #0
    stz fill
    cmp #$14
    beq @set
    cmp #$15
    bne :+
    rep #$20
    .a16
    lda f:RING_BLOCKS
    tax
    sep #$20
    .a8
    bra @set
:   inc fill
@set:
    stx cur
@next:
    lda #$40                ; the header: $40, the block
    sta APUIO1
    ldx cur
    stx APUIO2
    ; the source: FILL0's blocks in the image, the ring's in the sample
    rep #$20
    .a16
    lda cur
    ldy #.loword(STREAM)
    sty tmp
    ldy #^STREAM
    pha
    lda fill
    and #$00FF
    beq @ring
    lda 1,s
    cmp f:FILL0_BLOCKS
    bcs @past
    lda f:FILL0_AT
    sta tmp
    ldy #^IMAGE
    bra @ring
@past:
    sbc f:FILL0_BLOCKS
    sta 1,s
@ring:
    pla
    pha
    asl
    asl
    asl
    clc
    adc 1,s                 ; (9 bytes a block)
    clc
    adc tmp
    sta ptr
    pla
    sep #$20
    .a8
    tya
    sta ptr + 2
    jsr send
    ldy #0
@data:
    lda [ptr],y
    sta APUIO1
    iny
    lda [ptr],y
    sta APUIO2
    iny
    lda [ptr],y
    sta APUIO3
    iny
    jsr send
    cpy #9 * K
    bne @data
    rep #$21
    .a16
    lda cur
    adc #K
    sta cur
    sep #$20
    .a8
    sec
    rts

.segment "HEADER"
    .byte "TMNT3 APU TEST       "
    .byte $31, $00, $00, $00, $01, $00, $00
    .word $FFFF, $0000
.segment "VECTORS"
    .word $FFFF, $FFFF, $FFFF, $FFFF, $FFFF, $FFFF, $FFFF, $FFFF
    .word $FFFF, $FFFF, $FFFF, $FFFF, $FFFF, $FFFF
    .addr reset
    .word $FFFF
