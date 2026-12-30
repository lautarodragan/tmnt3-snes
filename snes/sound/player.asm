; player.asm -- standalone test of the sound program (tools/snes/apu_test.py):
; uploads build/snes/apu.bin to the sound CPU through the IPL loader, then,
; once the harness sets go, sends one recorded packet per frame (at the
; start of vblank) until they run out.
;
; ROM data (tools/snes/apu_test.py): $C1:0000 a header (image size, load
; address, start address, number of packets: four words), the image from
; $C1:0008; the packets from $C2:0000 on, 27 bytes each: the wire form
; (tools/snes/apu_packets.py, wire(): with the running, DMC and mute bytes
; always, the mute at byte 5), byte 26 its length in transfers of 3 bytes.

.p816
.smart

APUIO0 = $2140
APUIO1 = $2141
APUIO2 = $2142
APUIO3 = $2143
HVBJOY = $4212
NMITIMEN = $4200
INIDISP = $2100
PACKET = 27

.segment "ZEROPAGE"
go:      .res 1         ; $00: set by the harness to start the packets
mute:    .res 1         ; $01: debug mute mask, put in every packet (wire byte 5)
frame:   .res 2         ; $02: packets sent
token:   .res 1         ; $04
src:     .res 3         ; $05: long pointer to the next packet
size:    .res 2         ; $08
count:   .res 2         ; $0A: packets in the ROM
ready:   .res 1         ; $0C: 1 once the sound program answered

.segment "BSS"
buf:     .res PACKET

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

    ; --- IPL upload of the image ($C1:0008, size and load address in the header)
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
    lda f:$C10008,x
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
    lda #1
    sta ready

    lda #$C2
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
    ; the start of vblank
:   lda HVBJOY
    bmi :-
:   lda HVBJOY
    bpl :-
    ; the packet into buf, the mute mask into its byte 5
    ldy #0
:   lda [src],y
    sta buf,y
    iny
    cpy #PACKET
    bne :-
    lda mute
    sta buf + 5
    ; transfers of 3 bytes, each announced by a new token
    lda buf + 26
    sta size
    stz size + 1
    ldx #0
@xfer:
    lda buf,x
    sta APUIO1
    lda buf + 1,x
    sta APUIO2
    lda buf + 2,x
    sta APUIO3
    inc token
    lda token
    sta APUIO0
:   cmp APUIO0
    bne :-
    inx
    inx
    inx
    cpx size
    bne @xfer
    ; next packet
    rep #$20
    .a16
    lda src
    clc
    adc #PACKET
    sta src
    sep #$20
    .a8
    bcc :+
    inc src + 2
:   rep #$20
    .a16
    inc frame
    sep #$20
    .a8
    bra @frame
@done:
    bra @done

.segment "HEADER"
    .byte "TMNT3 APU TEST       "
    .byte $31, $00, $00, $00, $01, $00, $00
    .word $FFFF, $0000
.segment "VECTORS"
    .word $FFFF, $FFFF, $FFFF, $FFFF, $FFFF, $FFFF, $FFFF, $FFFF
    .word $FFFF, $FFFF, $FFFF, $FFFF, $FFFF, $FFFF
    .addr reset
    .word $FFFF
