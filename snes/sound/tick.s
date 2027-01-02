; tick.s -- the 65816's messages: the sound driver's requests and runs
; (assembled after apu.s: tools/snes/apu_build.py).
;
; The wire form: wire+0 the number of items (1-8), wire+1, +2 0, then 3 bytes
; an item, in the game's order (snes/runtime/apu.asm): 1 id
; (sound_start), 2 (sound_stop_all), 3 id (sound_channel_id+4 := id), 4 (clear
; $07C0-$07FB: clear_game_ram), 5 reg value (an APU store from outside the
; driver), 6 game_paused (a run of sound_frame). The stores go to pkt and its
; written bits, which the packet's apply (tick_apply) then plays: one apply a
; message, a message ending at its run. wire+0 = $40: the header of a message
; of the ring's data (ring.s). wire+0 = $20: a run alone, most frames'
; message, in this one transfer: wire+1 game_paused; $21: one sound_start
; before it, of the id wire+2.
snd_nreq = $8A
snd_rp = $8B
snd_p1 = $8C
snd_p2 = $8D
lk_hi = $8E

tick_len:
	mov a, wire+0
	bbs wire+0.6, tick_len_data
	bbs wire+0.5, tick_len_data
	and a, #$0F
	mov y, a
	mov a, !tick_lens+y
	mov wlen, a
	ret
tick_len_data:
	mov wlen, #3
	ret
tick_lens:
	.byte 3, 6, 9, 12, 15, 18, 21, 24, 27

tick:
	mov MASK0, #0
	mov MASK1, #0
	mov MASK2, #0
	mov DMCCMD, #0
	bbs wire+0.5, tick_alone
	mov a, wire+0
	and a, #$0F
	mov snd_nreq, a
	mov snd_rp, #3
tick_next:
	mov a, snd_nreq
	bne tick_req
	ret
tick_alone:
	bbc wire+0.0, tick_alone_run
	mov a, wire+2
	call !sound_start
tick_alone_run:
	mov a, wire+1
	mov snd_paused, a
	mov snd_sel, #0
	mov snd_ran, #1
	jmp !sound_frame
tick_req:
	dec snd_nreq
	mov x, snd_rp
	mov a, wire+1+x
	mov snd_p1, a
	mov a, wire+2+x
	mov snd_p2, a
	mov a, wire+x
	push a
	mov a, x
	clrc
	adc a, #3
	mov snd_rp, a
	pop a
	cmp a, #6
	bne tick_not_run
	mov a, snd_p1
	mov snd_paused, a
	mov snd_sel, #0
	mov snd_ran, #1
	call !sound_frame
	jmp !tick_next
tick_not_run:
	cmp a, #1
	bne tick_not_start
	mov a, snd_p1
	call !sound_start
	jmp !tick_next
tick_not_start:
	cmp a, #2
	bne tick_not_stop
	call !sound_stop_all
	jmp !tick_next
tick_not_stop:
	cmp a, #3
	bne tick_not_ch4
	mov a, snd_p1
	mov !$0110, a
	jmp !tick_next
tick_not_ch4:
	cmp a, #4
	bne tick_not_clear
	mov x, #$3B
	mov a, #0
tick_clear:
	mov !SND_RAM7+x, a
	dec x
	bpl tick_clear
	jmp !tick_next
tick_not_clear:
	mov a, snd_p1
	cmp a, #$15
	bne tick_reg
	mov a, snd_p2
	call !snd_w4015
	jmp !tick_next
tick_reg:
	cmp a, #$14
	bcs tick_skip
	mov x, a
	mov a, snd_p2
	call !snd_wx0
tick_skip:
	jmp !tick_next

; the apply of a message with a run at a fixed time after it came (timer 1:
; TICK_PER counts of 8 kHz), not when the driver is done (2-11 ms): the
; audio's latency constant, without the driver's
; time in it; at once if the next message is already coming
snd_ran = $EB
tick_t1:
	mov $F1, #$81           ; (timer 1 off and on: from 0; timer 0 runs on)
	mov $F1, #$83
	mov a, $FE
	mov snd_ran, #0
	ret
; after the items: the echo (sound_channel_id+4, +5), port 1's flags and
; request; ready for the next message (port 1) while the apply waits
tick_post:
	mov a, !$0110
	mov $F6, a
	mov a, !$0111
	mov $F7, a
	call !snd_flags
	call !st_status
	mov a, st_stat
	mov $F5, a
	ret
; (the ring's data messages are taken while it waits: not the apply's time)
tick_wait:
	mov a, snd_ran
	beq tick_wait_out
tick_wait_loop:
	mov a, $F4
	cmp a, tok
	beq tick_wait_t
	mov a, $F5
	cmp a, #$40
	bne tick_wait_out       ; (the next message: the apply now, then that)
	mov a, $F4
	mov tok, a
	mov a, $F5
	mov wire+0, a
	mov a, $F6
	mov wire+1, a
	mov a, $F7
	mov wire+2, a
	mov a, tok
	mov $F4, a
	mov $F5, #0
	call !st_data_sub
	mov a, st_stat
	mov $F5, a
	bra tick_wait_loop
tick_wait_t:
	mov a, $FE
	beq tick_wait_loop
tick_wait_out:
	ret

; after a message's run: port 1's bits for bank_select_copy (snes/runtime/apu.asm
; rt_snd_sel): 3 the run stored $46 there; 5 the next run will (a channel's id
; not 0 after this run, the fade's next step done: 1 stops everything, 2 ends
; channels 2 and 3), if its message starts or stops nothing; 6 the fade at
; those steps
snd_fl = $EA
snd_flags:
	mov snd_fl, #0
	mov a, snd_sel
	beq snd_flags_p
	mov snd_fl, #$08
snd_flags_p:
	mov a, !FADE_STEPS
	beq snd_flags_ids
	cmp a, #3
	bcs snd_flags_ids
	or snd_fl, #$40
snd_flags_ids:
	mov y, a
	cmp y, #1
	beq snd_flags_out
	mov x, #5
snd_flags_loop:
	mov a, !SND_IDS+x
	beq snd_flags_next
	cmp y, #2
	bne snd_flags_any
	cmp x, #2
	beq snd_flags_next
	cmp x, #3
	beq snd_flags_next
snd_flags_any:
	or snd_fl, #$20
	ret
snd_flags_next:
	dec x
	bpl snd_flags_loop
snd_flags_out:
	ret
