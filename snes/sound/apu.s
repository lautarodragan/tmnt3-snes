; apu.s -- the SNES port's sound program: the NES APU (2A03) on the SPC700
; and the S-DSP (docs/snes-port.md 3.7). Assembled by tools/snes/spcasm.py;
; tools/snes/apu_build.py adds the tables and samples it uses and makes the
; image the 65816 uploads (build/snes/apu.bin, loaded at $0200).
;
; Every frame the 65816 sends a packet (snes/sound/README.md; its wire form
; carries only the registers written in the frame): the
; APU registers $4000-$4013 as last written, which of them were written
; this frame, the channels whose length counter is running, the DMC command
; and a debug mute mask. This program turns it into DSP settings:
;
;   voice 0, 1  pulse 1, 2: looped one-period samples of the four duties,
;               at several lengths so that the DSP plays them at 16-32 kHz
;               (pitch table by period); a $4003/$4007 write keys the voice
;               on (the NES restarts the duty sequence there); the hardware
;               sweep is run here, two half-frame clocks per packet
;   voice 2     triangle: looped 32-step samples, same pitch table; the
;               linear counter is run here, four quarter-frame clocks per packet
;   voice 3     noise: the DSP's noise generator at the rate nearest the
;               NES noise period (long mode only: TMNT III never uses short)
;   voice 4     DMC: the game's samples, delta-decoded and BRR-encoded at
;               build time, keyed on by the DMC command
;
; Volumes: TMNT III always uses constant volume with the length counters
; halted (tools/snes/apu_log.py --stats), so the volume is the register's
; low nibble, through the tables of apu_build.py (the NES mixer's weights).
;
; The behaviour of the NES channels (duty sequences, sweep and its pulse-1
; negate quirk, triangle linear counter, noise periods, DMC rates) follows
; the NES APU as emulated by Mesen (build/src/mesen/Core/*Channel.h, read as
; a description of the hardware); the S-DSP's registers and noise rates as
; emulated by snes9x (apu/bapu/dsp) and documented on wiki.superfamicom.org.

	.org $0200               ; (constants first; the code starts at start:)

; --- direct page ------------------------------------------------------------
tok         = $00       ; last token seen on port 0
pkt         = $10       ; the packet: 27 bytes
MASK0       = $24       ; pkt+20: bit n = $4000+n written this frame
MASK1       = $25       ; pkt+21: $4008-$400F
MASK2       = $26       ; pkt+22: $4010-$4013
ACTIVE      = $27       ; pkt+23: length counter running: bit 0 pulse 1 .. bit 3 noise
DMCCMD      = $28       ; pkt+24: 0 none, 1 stop, 2 start if idle, 3 restart
MUTE        = $29       ; pkt+25: debug, bit n mutes voice n
per_lo      = $30       ; [2] pulse period (11 bits)
per_hi      = $32       ; [2]
sw_en       = $34       ; [2] sweep enabled (bit 7)
sw_per      = $36       ; [2] sweep divider period (P + 1)
sw_neg      = $38       ; [2] negate (bit 3)
sw_shift    = $3A       ; [2]
sw_div      = $3C       ; [2] sweep divider
sw_rel      = $3E       ; [2] sweep reload flag
tgt_lo      = $40       ; [2] sweep target period
tgt_hi      = $42       ; [2]
c_r0        = $44       ; the pulse being processed: its four registers
c_r1        = $45
c_r2        = $46
c_r3        = $47
c_mask      = $48       ; its written bits (bit n: register n), or MASK1 for the triangle
c_act       = $49
t_per_lo    = $4A       ; triangle period
t_per_hi    = $4B
t_ctrl      = $4C       ; $4008 bit 7
t_reload    = $4D       ; $4008 bits 0-6
t_lin       = $4E       ; linear counter
t_rflag     = $4F       ; linear counter reload flag
kon         = $50
kof         = $51
dmc_play    = $52
ptr         = $54       ; word: pitch table pointer (low byte 0)
tmp         = $56       ; word
tmp2        = $58       ; word
vbase       = $5A       ; DSP register base of the voice ($00, $10 ...)
pl          = $5B       ; pitch
ph          = $5C
thr         = $80       ; [5] words: the period each length level starts from (THR_1 ...)
k           = $5D       ; sample length level from the pitch table
srcn        = $5E
wire        = $60       ; the packet as received: at most 26 bytes (+ 2 of padding)
wlen        = $7C       ; its length (wire_len)

; --- tables (tools/snes/apu_build.py) ----------------------------------------
PULSE_VOL   = $0E00     ; [16] DSP volume by NES volume
NOISE_VOL   = $0E10     ; [16]
NOISE_FLG   = $0E20     ; [16] FLG value (echo writes off, noise rate) by $400E period
DMC_PL      = $0E30     ; [16] DSP pitch by DMC rate index
DMC_PH      = $0E40     ; [16]
TRI_VOL     = $0E50
DMC_VOL     = $0E51
DMC_COUNT   = $0E52
DMC_TAB     = $0E60     ; [DMC_COUNT] $4012 value, $4013 value, SRCN
DIR_PAGE    = $0F       ; sample directory at $0F00
PTAB_LO     = $10       ; pages: pitch low byte by period ($1000-$17FF)
                        ; +8: high byte ($1800), +16: length level ($2000)
SRC_TRI     = 24        ; SRCN of the triangle's shortest sample (pulse: duty * 6 + level)

; --- DSP registers ----------------------------------------------------------
DSP_KON     = $4C
DSP_KOF     = $5C
DSP_FLG     = $6C
DSP_ENDX    = $7C

start:
	mov x, #$EF
	mov sp, x
	mov a, #0
	mov x, #0
clear_dp:
	mov (x)+, a
	cmp x, #$F0
	bne clear_dp

	mov thr+0, #<THR_1
	mov thr+1, #>THR_1
	mov thr+2, #<THR_2
	mov thr+3, #>THR_2
	mov thr+4, #<THR_3
	mov thr+5, #>THR_3
	mov thr+6, #<THR_4
	mov thr+7, #>THR_4
	mov thr+8, #<THR_5
	mov thr+9, #>THR_5
	mov x, #$AE
	mov a, #0
clear_p1:
	mov !$00FF+x, a
	dec x
	bne clear_p1
	mov x, #$3C
clear_ram7:
	mov !SND_RAM7-1+x, a
	dec x
	bne clear_ram7
	mov st_mrg, #<ST_MARGIN
	mov st_mrg+1, #>ST_MARGIN
	mov st_on, #3
	mov st_first, #1
	mov st_wp, #<FILL0
	mov st_wp+1, #>FILL0
	mov st_left, #<ST_FILL
	mov st_left+1, #>ST_FILL
	mov st_rl, #<ST_F0M
	mov st_rl+1, #>ST_F0M
	mov $FA, #ST_PER
	mov $FB, #TICK_PER
	mov $F1, #$81
	mov a, $FD
	call !st_status
	mov x, #0
dsp_init_loop:
	mov a, !dsp_init+x
	cmp a, #$FF
	beq dsp_init_done
	mov $F2, a
	inc x
	mov a, !dsp_init+x
	mov $F3, a
	inc x
	bra dsp_init_loop
dsp_init_done:
	; voices 0-3 run all the time, silent until given a volume
	mov $F2, #DSP_KON
	mov $F3, #$0F
	mov tok, $F4
	mov $F5, #$4F           ; "OK": ready for packets
	mov $F6, #$4B

; --- receive a packet: its wire form (snes/sound/README.md) in transfers of
; 3 bytes, each announced by a new token on port 0 and acknowledged by
; echoing it. The first transfer is the three written masks (bit 7 of the
; third: the running, DMC and mute bytes follow); its bits say how many
; bytes follow: those, then the values of the written registers in order.
; The registers not written keep their last values in pkt ---------------
main:
	mov $F5, st_stat           ; "R": waiting for a packet (the 65816 sends only then)
	mov x, #0
recv:
	mov a, $F4
	cmp a, tok
	beq recv
	mov tok, a
	mov a, $F5
	mov wire+x, a
	inc x
	mov a, $F6
	mov wire+x, a
	inc x
	mov a, $F7
	mov wire+x, a
	inc x
	mov a, tok
	mov $F4, a
	cmp x, #3
	bne recv_more
	call tick_len
recv_more:
	cmp x, wlen
	bcc recv
	mov $F5, #0             ; busy with it
	bbs wire+0.6, tick_data
	call !tick_t1
	call !tick
	call !tick_post
	call !tick_wait
	jmp !tick_apply
tick_data:
	jmp !st_data

	; the packet from the wire form
	mov a, wire+0
	mov MASK0, a
	mov a, wire+1
	mov MASK1, a
	mov a, wire+2
	and a, #$0F
	mov MASK2, a
	mov DMCCMD, #0
	mov y, #3
	bbc wire+2.7, recv_regs
	mov a, wire+3
	mov ACTIVE, a
	mov a, wire+4
	mov DMCCMD, a
	mov a, wire+5
	mov MUTE, a
	mov y, #6
recv_regs:
	mov x, #0
	mov a, MASK0
	call scatter
	mov x, #8
	mov a, MASK1
	call scatter
	mov x, #16
	mov a, MASK2
	call scatter

tick_apply:
	mov kon, #0
	mov kof, #0
	mov $F2, #DSP_KOF
	mov $F3, #0

; --- pulse 1 and 2 ------------------------------------------------------------
	mov a, pkt+0
	mov c_r0, a
	mov a, pkt+1
	mov c_r1, a
	mov a, pkt+2
	mov c_r2, a
	mov a, pkt+3
	mov c_r3, a
	mov a, MASK0
	and a, #$0F
	mov c_mask, a
	mov a, ACTIVE
	and a, #$01
	mov c_act, a
	mov vbase, #$00
	mov x, #0
	call pulse

	mov a, pkt+4
	mov c_r0, a
	mov a, pkt+5
	mov c_r1, a
	mov a, pkt+6
	mov c_r2, a
	mov a, pkt+7
	mov c_r3, a
	mov a, MASK0
	xcn a
	and a, #$0F
	mov c_mask, a
	mov a, ACTIVE
	and a, #$02
	mov c_act, a
	mov vbase, #$10
	mov x, #1
	call pulse

; --- triangle -------------------------------------------------------------------
	mov a, MASK1
	mov c_mask, a
	bbc c_mask.0, tri_no_4008
	mov a, pkt+8
	mov y, a
	and a, #$80
	mov t_ctrl, a
	mov a, y
	and a, #$7F
	mov t_reload, a
tri_no_4008:
	bbc c_mask.2, tri_no_400a
	mov a, pkt+10
	mov t_per_lo, a
tri_no_400a:
	bbc c_mask.3, tri_no_400b
	mov a, pkt+11
	and a, #$07
	mov t_per_hi, a
	mov t_rflag, #1
tri_no_400b:
	mov x, #4               ; four quarter-frame clocks
tri_clock:
	mov a, t_rflag
	beq tri_count
	mov a, t_reload
	mov t_lin, a
	bra tri_flag
tri_count:
	mov a, t_lin
	beq tri_flag
	dec t_lin
tri_flag:
	mov a, t_ctrl
	bne tri_next
	mov t_rflag, #0
tri_next:
	dec x
	bne tri_clock

	mov vbase, #$20
	mov a, ACTIVE
	and a, #$04
	beq tri_mute
	mov a, t_lin
	beq tri_mute
	mov a, t_per_hi
	bne tri_on
	mov a, t_per_lo
	cmp a, #2
	bcc tri_mute
tri_on:
	mov a, !TRI_VOL
	bra tri_vol
tri_mute:
	mov a, #0
tri_vol:
	call set_vol
	mov a, t_per_lo
	mov y, a
	mov a, t_per_hi
	call lookup
	; a triangle step lasts two pulse steps of the same period: the sample
	; one level down has twice the samples per period at the same pitch
	mov a, k
	beq tri_k0
	dec a
	clrc
	adc a, #SRC_TRI
	mov srcn, a
	bra tri_set
tri_k0:
	mov srcn, #SRC_TRI
	asl pl
	rol ph
	mov a, ph
	cmp a, #$40
	bcc tri_set
	mov ph, #$3F
	mov pl, #$FF
tri_set:
	call set_pitch

; --- noise --------------------------------------------------------------------
	mov vbase, #$30
	mov a, ACTIVE
	and a, #$08
	beq noise_mute
	mov a, pkt+12
	and a, #$0F
	mov y, a
	mov a, !NOISE_VOL+y
	bra noise_vol
noise_mute:
	mov a, #0
noise_vol:
	call set_vol
	mov a, pkt+14
	and a, #$0F
	mov y, a
	mov a, !NOISE_FLG+y
	mov $F2, #DSP_FLG
	mov $F3, a

; --- DMC ----------------------------------------------------------------------
	mov $F2, #DSP_ENDX
	mov a, $F3
	and a, #$10
	beq dmc_cmd
	mov $F3, #0
	call !st_endx
	bcs dmc_cmd
	mov dmc_play, #0        ; the sample reached its end
dmc_cmd:
	mov a, DMCCMD
	cmp a, #1
	bne dmc_not_stop
	call !st_stop
	mov kof, #$10
	mov dmc_play, #0
	bra dmc_done
dmc_not_stop:
	cmp a, #2
	bne dmc_not_start
	mov a, dmc_play
	bne dmc_done            ; playing: the NES does not restart it
	bra dmc_start
dmc_not_start:
	cmp a, #3
	bne dmc_done
dmc_start:
	mov x, #0
	mov a, !DMC_COUNT
	beq dmc_done
	mov y, a
dmc_find:
	mov a, !DMC_TAB+x
	cmp a, pkt+18
	bne dmc_next
	mov a, !DMC_TAB+1+x
	cmp a, pkt+19
	beq dmc_found
dmc_next:
	inc x
	inc x
	inc x
	dbnz y, dmc_find
	bra dmc_done
dmc_found:
	mov a, !DMC_TAB+2+x
	mov srcn, a
	call !st_keyon
	mov kof, #0
	mov a, pkt+16
	and a, #$0F
	mov y, a
	mov a, !DMC_PL+y
	mov pl, a
	mov a, !DMC_PH+y
	mov ph, a
	mov vbase, #$40
	call set_pitch
	mov a, !DMC_VOL
	call set_vol
	or kon, #$10
	mov dmc_play, #1
dmc_done:

	mov $F2, #DSP_KOF
	mov a, kof
	mov $F3, a
	mov a, kon
	beq no_kon
	mov $F2, #DSP_KON
	mov $F3, a
no_kon:
	jmp !main

; --- pulse channel x (0, 1): c_r0-c_r3, c_mask, c_act, vbase ---------------------
pulse:
	bbc c_mask.1, pulse_no_sweep
	mov a, c_r1
	mov y, a
	and a, #$80
	mov sw_en+x, a
	mov a, y
	xcn a
	and a, #$07
	inc a
	mov sw_per+x, a
	mov a, y
	and a, #$08
	mov sw_neg+x, a
	mov a, y
	and a, #$07
	mov sw_shift+x, a
	mov a, #1
	mov sw_rel+x, a
pulse_no_sweep:
	bbc c_mask.2, pulse_no_lo
	mov a, c_r2
	mov per_lo+x, a
pulse_no_lo:
	bbc c_mask.3, pulse_no_hi
	mov a, c_r3
	and a, #$07
	mov per_hi+x, a
	mov a, x
	inc a
	or a, kon
	mov kon, a              ; the NES restarts the duty sequence
pulse_no_hi:
	call target
	call sweep_clock        ; two half-frame clocks
	call sweep_clock
	; silent: period < 8, or the sweep's target past $7FF (adding), or no length
	mov a, per_hi+x
	bne pulse_period_ok
	mov a, per_lo+x
	cmp a, #8
	bcc pulse_mute
pulse_period_ok:
	mov a, sw_neg+x
	bne pulse_target_ok
	mov a, tgt_hi+x
	cmp a, #8
	bcs pulse_mute
pulse_target_ok:
	mov a, c_act
	beq pulse_mute
	mov a, c_r0
	and a, #$0F
	mov y, a
	mov a, !PULSE_VOL+y
	bra pulse_vol
pulse_mute:
	mov a, #0
pulse_vol:
	call set_vol
	mov a, per_lo+x
	mov y, a
	mov a, per_hi+x
	call lookup
	mov a, c_r0             ; SRCN = duty * 6 + level
	xcn a
	lsr a
	lsr a
	and a, #$03
	mov y, #6
	mul ya
	clrc
	adc a, k
	mov srcn, a
	jmp !set_pitch

; the sweep target of pulse x: period +- (period >> shift), minus one more
; for pulse 1 when negating
target:
	mov a, per_lo+x
	mov tmp, a
	mov tmp2, a
	mov a, per_hi+x
	mov tmp+1, a
	mov tmp2+1, a
	mov a, sw_shift+x
	beq target_shifted
	mov y, a
target_shift:
	lsr tmp+1
	ror tmp
	dbnz y, target_shift
target_shifted:
	mov a, sw_neg+x
	beq target_add
	movw ya, tmp2
	subw ya, tmp
	movw tmp2, ya
	mov a, x
	bne target_store_tmp2
	mov tmp, #1
	mov tmp+1, #0
	movw ya, tmp2
	subw ya, tmp
	bra target_store
target_store_tmp2:
	movw ya, tmp2
	bra target_store
target_add:
	movw ya, tmp2
	addw ya, tmp
target_store:
	mov tgt_lo+x, a
	mov a, y
	mov tgt_hi+x, a
	ret

; one half-frame clock of pulse x's sweep
sweep_clock:
	mov a, sw_div+x
	dec a
	mov sw_div+x, a
	bne sweep_reload
	mov a, sw_shift+x
	beq sweep_divider
	mov a, sw_en+x
	beq sweep_divider
	mov a, per_hi+x
	bne sweep_period_ok
	mov a, per_lo+x
	cmp a, #8
	bcc sweep_divider
sweep_period_ok:
	mov a, tgt_hi+x
	cmp a, #8
	bcs sweep_divider
	mov a, tgt_lo+x
	mov per_lo+x, a
	mov a, tgt_hi+x
	mov per_hi+x, a
	call target
sweep_divider:
	mov a, sw_per+x
	mov sw_div+x, a
sweep_reload:
	mov a, sw_rel+x
	beq sweep_done
	mov a, sw_per+x
	mov sw_div+x, a
	mov a, #0
	mov sw_rel+x, a
sweep_done:
	ret

; pl, ph, k for the period y (low), a (high)
lookup:
	mov lk_hi, a
	clrc
	adc a, #PTAB_LO
	mov ptr+1, a
	mov ptr, #0
	mov a, [ptr]+y
	mov pl, a
	mov a, ptr+1
	clrc
	adc a, #8
	mov ptr+1, a
	mov a, [ptr]+y
	mov ph, a
	mov a, y
	mov y, lk_hi
	mov k, #0
	cmpw ya, thr+0
	bcc lookup_lv
	inc k
	cmpw ya, thr+2
	bcc lookup_lv
	inc k
	cmpw ya, thr+4
	bcc lookup_lv
	inc k
	cmpw ya, thr+6
	bcc lookup_lv
	inc k
	cmpw ya, thr+8
	bcc lookup_lv
	inc k
lookup_lv:
	mov y, a
	ret

; both volumes of voice vbase to a (0 if the debug mask mutes it)
set_vol:
	mov tmp, a
	mov a, vbase
	xcn a
	mov y, a
	mov a, !voice_bits+y
	and a, MUTE
	beq set_vol_write
	mov tmp, #0
set_vol_write:
	mov a, vbase
	mov $F2, a
	mov a, tmp
	mov $F3, a
	inc $F2
	mov $F3, a
	ret

; pitch pl/ph and source srcn of voice vbase
set_pitch:
	mov a, vbase
	or a, #$02
	mov $F2, a
	mov a, pl
	mov $F3, a
	inc $F2
	mov a, ph
	mov $F3, a
	inc $F2
	mov a, srcn
	mov $F3, a
	ret

; wlen = the wire form's length from its masks (wire+0..2): 3, 3 more for
; the running, DMC and mute bytes, one per written register
wire_len:
	mov a, #3
	bbc wire+2.7, wire_len_1
	mov a, #6
wire_len_1:
	mov wlen, a
	mov a, wire+0
	call pop_add
	mov a, wire+1
	call pop_add
	mov a, wire+2
	and a, #$0F
pop_add:                    ; wlen += the bits set in a
	mov tmp, a
	and a, #$0F
	mov y, a
	mov a, !pop4+y
	clrc
	adc a, wlen
	mov wlen, a
	mov a, tmp
	xcn a
	and a, #$0F
	mov y, a
	mov a, !pop4+y
	clrc
	adc a, wlen
	mov wlen, a
	ret

; the registers of mask a from register x on: the next wire bytes (from y)
scatter:
	mov tmp, a
	beq scatter_done
scatter_bit:
	lsr tmp
	bcc scatter_next
	mov a, !wire+y
	mov pkt+x, a
	inc y
scatter_next:
	inc x
	mov a, tmp
	bne scatter_bit
scatter_done:
	ret

pop4:
	.byte 0, 1, 1, 2, 1, 2, 2, 3, 1, 2, 2, 3, 2, 3, 3, 4

voice_bits:
	.byte $01, $02, $04, $08, $10, $20, $40, $80

; DSP register, value; $FF ends
dsp_init:
	.byte $6C, $60          ; FLG: mute, echo writes off (until set up)
	.byte $0C, $7F, $1C, $7F ; main volume
	.byte $2C, $00, $3C, $00 ; echo volume
	.byte $0D, $00, $2D, $00, $4D, $00 ; echo feedback, pitch modulation, echo on
	.byte $3D, $08          ; noise on voice 3
	.byte $5D, DIR_PAGE
	.byte $6D, $FF, $7D, $00 ; echo buffer (unused, writes off)
	.byte $5C, $00          ; key off: none
	.byte $00, $00, $01, $00, $04, 14, $05, $00, $07, $7F    ; voice 0: silent, duty 2, GAIN $7F
	.byte $10, $00, $11, $00, $14, 14, $15, $00, $17, $7F
	.byte $20, $00, $21, $00, $24, SRC_TRI, $25, $00, $27, $7F
	.byte $30, $00, $31, $00, $34, 14, $35, $00, $37, $7F
	.byte $40, $00, $41, $00, $44, 14, $45, $00, $47, $7F
	.byte $6C, $20          ; FLG: unmuted, echo writes off, noise rate 0
	.byte $FF
end_of_code:
