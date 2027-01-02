; loader.s -- the sound program's own loader (tools/snes/apu_build.py), which
; the IPL loads into the ring (the .org: apu_build.py). Port 0 a counter (the next value: the IPL's
; last one + 1), each transfer ports 1-3; a chunk: a header (ARAM address,
; transfers: at most FAST_CHUNK; 0: start the program at LOAD), then its
; transfers of 3 bytes; each echoed on port 0
loader:
	mov a, $F4
	mov x, a
	inc x
	mov $F5, #$4C           ; "L": ready
ld_chunk:
	cmp x, $F4
	bne ld_chunk
	mov a, $F5
	mov $00, a
	mov a, $F6
	mov $01, a
	mov a, $F7
	mov $02, a
	mov $F4, x
	inc x
	mov a, $02
	beq ld_start
	mov y, #0
ld_xfer:
	cmp x, $F4
	bne ld_xfer
	mov a, $F5
	mov [$00]+y, a
	inc y
	mov a, $F6
	mov [$00]+y, a
	inc y
	mov a, $F7
	mov [$00]+y, a
	inc y
	mov $F4, x
	inc x
	dbnz $02, ld_xfer
	bra ld_chunk
ld_start:
	jmp !$0200
