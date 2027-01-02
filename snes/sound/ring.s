; ring.s -- the longest DMC sample from a ring (assembled after tick.s:
; tools/snes/apu_build.py).
;
; The sample RING_SRCN ($BB's BRR, ST_NB blocks) plays from a ring of ST_RB
; blocks at RING: the first ST_RB blocks are there (the last with the loop
; flag: the DSP goes on at RING), and while it plays, the 65816 sends the
; blocks from ST_RB on, each written where the DSP has played the one ST_RB
; before it (by timer 0 since the key-on: ST_PACE blocks a count, ST_MARGIN
; behind). When it ends or another sample takes the voice, the 65816 sends
; the ring's first blocks again ("restore"). At start-up the loader does not
; load the ring nor FILL0 (bank $1C's songs: none plays before the intro's
; music, long after): the 65816 sends them first ("fill": FILL0's ST_F0
; blocks, then the ring's ST_RB). The 65816 sends when port 1 asks for it
; (st_stat): $13 the next ST_K blocks, $14 the first of a restore (block 0),
; $15 the first of a play (block ST_RB), $16 the first of the fill; $12
; nothing (bit 4: ready for a message; bits 3, 5, 6: snd_flags). A data message: a header
; (wire+0 $40, +1, +2 the index of its first block), then ST_XF transfers of
; 3 bytes (ST_K blocks), received here straight into the ring; taken only if
; it is the one asked for (else into ST_SINK).
st_on = $90                    ; 0 the ring as it starts, 1 playing, 2 restoring, 3 the fill
st_wrap = $91                  ; 1 until the DSP has passed the ring's loop point
st_first = $92                 ; 1 until the first message of a play or restore
st_time = $93                  ; timer 0's counts since the key-on (at most 255)
st_stat = $94                  ; port 1 at main
st_next = $96                  ; word: the block the next message starts with
st_wp = $98                    ; word: where it goes
st_need = $9A                  ; word: ring blocks the DSP must have played for it
st_sent = $9C                  ; word: messages taken in this play
st_left = $9E                  ; word: messages left (the play's, or the restore's)
st_hi = $A0                   ; word: messages the next restore must send again
st_mrg = $A2                  ; word: ST_MARGIN
st_dst = $A4                  ; word: where a data message goes
st_cnt = $A6                  ; its transfers left
st_rl = $A8                   ; word: the fill's messages left for FILL0

; every message: the time, then port 1's request
st_status:
	mov a, $FD
	clrc
	adc a, st_time
	bcc st_status_t
	mov a, #$FF
st_status_t:
	mov st_time, a
	mov st_stat, #$12
	movw ya, st_left
	beq st_status_out
	mov a, st_on
	beq st_status_out
	cmp a, #1
	bne st_status_want      ; (a restore: as fast as it comes)
	mov a, st_time
	mov y, #ST_PACE
	mul ya
	subw ya, st_mrg
	bcc st_status_out       ; (the DSP not that far yet)
	cmpw ya, st_need
	bcc st_status_out
st_status_want:
	mov st_stat, #$13
	mov a, st_first
	beq st_status_out
	mov st_stat, #$14
	mov a, st_on
	cmp a, #2
	beq st_status_out
	mov st_stat, #$15
	cmp a, #1
	beq st_status_out
	mov st_stat, #$16
st_status_out:
	mov a, st_stat
	or a, snd_fl
	mov st_stat, a
	ret

; a data message (wire+0 $40: its header received), from main or while an
; apply waits (tick_wait)
st_data:
	call !st_data_sub
	jmp !main
st_data_sub:
	mov st_dst, #<ST_SINK
	mov st_dst+1, #>ST_SINK
	mov a, st_on
	beq st_rx_go
	mov a, wire+1
	cmp a, st_next
	bne st_rx_go
	mov a, wire+2
	cmp a, st_next+1
	bne st_rx_go
	movw ya, st_wp
	movw st_dst, ya
st_rx_go:
	mov y, #0
	mov st_cnt, #ST_XF
st_rx:
	mov a, $F4
	cmp a, tok
	beq st_rx
	mov tok, a
	mov a, $F5
	mov [st_dst]+y, a
	inc y
	mov a, $F6
	mov [st_dst]+y, a
	inc y
	mov a, $F7
	mov [st_dst]+y, a
	inc y
	mov a, tok
	mov $F4, a
	dbnz st_cnt, st_rx
	movw ya, st_dst
	cmpw ya, st_wp
	bne st_data_out         ; (not the one asked for)
	mov a, #ST_KB
	clrc
	adc a, st_wp
	mov st_wp, a
	adc st_wp+1, #0
	mov a, #ST_K
	clrc
	adc a, st_next
	mov st_next, a
	adc st_next+1, #0
	mov st_first, #0
	mov a, st_on
	cmp a, #3
	bne st_data_not_fill
	decw st_rl              ; (the fill: FILL0 done, the ring next)
	bne st_data_restore
	mov st_wp, #<RING
	mov st_wp+1, #>RING
	bra st_data_restore
st_data_not_fill:
	cmp a, #1
	bne st_data_restore
	mov a, #ST_K
	clrc
	adc a, st_need
	mov st_need, a
	adc st_need+1, #0
	incw st_sent
	decw st_left
	bra st_data_out
st_data_restore:
	decw st_left
	bne st_data_out
	mov st_on, #0           ; (the ring as it starts)
	mov st_hi, #0
	mov st_hi+1, #0
st_data_out:
	jmp !st_status

; the DMC voice keyed on with srcn (dmc_found): the ring's sample or another
st_keyon:
	mov a, srcn
	cmp a, #RING_SRCN
	beq st_start
	jmp !st_stop
st_start:
	mov a, st_on
	cmp a, #3
	bne st_start_go
	ret                     ; (the fill not done: the ring as it is, no play)
st_start_go:
	call !st_stop           ; (again while playing: what it wrote, restored after)
	mov st_on, #1
	mov st_wrap, #ST_WRAP
	mov st_first, #1
	mov st_next, #<ST_RB
	mov st_next+1, #>ST_RB
	mov st_wp, #<RING
	mov st_wp+1, #>RING
	mov st_need, #ST_K
	mov st_need+1, #0
	mov st_sent, #0
	mov st_sent+1, #0
	mov st_left, #<ST_MSGS
	mov st_left+1, #>ST_MSGS
	mov a, $FD              ; (the time from now)
	mov st_time, #0
	ret

; the ring's sample is done (its end, a stop, another sample): the restore
st_stop:
	mov a, st_on
	cmp a, #1
	bne st_stop_out
	movw ya, st_sent
	cmpw ya, st_hi
	bcc st_stop_hi
	movw st_hi, ya
st_stop_hi:
	movw ya, st_hi
	movw st_left, ya
	mov st_on, #2
	mov st_first, #1
	mov st_next, #0
	mov st_next+1, #0
	mov st_wp, #<RING
	mov st_wp+1, #>RING
	movw ya, st_left
	bne st_stop_out
	mov st_on, #0           ; (nothing written)
st_stop_out:
	ret

; ENDX had the DMC voice (dmc_play's end): C set if that is the ring's loop
; point, the sample still playing; else the end (the ring's sample keyed off
; too, in case the DSP would loop it)
st_endx:
	mov a, st_on
	cmp a, #1
	bne st_endx_end
	mov a, st_wrap
	beq st_endx_stop
	mov st_wrap, #0
	setc
	ret
st_endx_stop:
	call !st_stop
	or kof, #$10
st_endx_end:
	clrc
	ret
tick_end:
