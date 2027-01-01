; enemy.asm -- update_enemies' loop over the enemy slots (src/bank_01.asm,
; loc_01D9B9) without a view switch per enemy (docs/snes-native.md 9.2).
;
; The SNES build's update_enemies runs its loop from bank 31
; (snes_enemy_loop, src/bank_1F.asm): banks 2/3 are pushed for the first
; enemy whose handler runs and stay mapped until an enemy needs bank 1's own
; code (a boss, types $C0 and up, the NES dispatch) or the loop ends, where
; the NES pushes and pops them around every handler and update_enemy_common.
; What bank 1 does for every enemy around the handler is here, a transcript
; of the NES code with every RAM write in its order: the timers and the
; type's checks before the handler (rt_enemy_pre), update_enemy_shadow and
; the checks after it (rt_enemy_post). JSL from bank 31 with A, X, Y 8 bits,
; D = 0, the data bank the view; X the slot, kept; Y kept by rt_enemy_post
; but where the NES code changes it (update_enemy_shadow's rare paths), by
; rt_enemy_pre for classes 0-2.

.p816
.smart

.include "rt.inc"
.include "ram.inc"                 ; (the disassembly's src/ram.inc: -I build/snes/src)

.export rt_enemy_pre, rt_enemy_post, rt_en_mapped

.segment "BSS"
rt_en_mapped:   .res 1          ; snes_enemy_loop: banks 2/3 pushed and mapped

.segment "CODE2"

; loc_01D9B9 up to the handler's dispatch. A = what is left for bank 31:
;   0  nothing (the enemy's end, from loc_01DA4E, done here)
;   1  a boss (enemy_flags_3 bit 5): bank 1 from its jsr far_update_boss
;   2  type $C0 and up: bank 1's loc_01DB7F
;   3  the NES dispatch (snes_enemy_handlers: types $50-$BF, or 5 and up in
;      state 0): bank 1's handler call, A the type
;   4  a handler of types 1-$4F (not state 0 of types 5 and up), banks 2/3
; ram_076C set as the NES sets it (3 and 4)
.proc rt_enemy_pre
    .a8
    .i8
    lda enemy_invuln_timer,x
    beq @timers
    dec enemy_invuln_timer,x
@timers:
    dec enemy_timer,x
    dec enemy_timer2,x
    lda enemy_flags_3,x
    and #$20
    beq @not_boss
    lda #1
    rtl
@not_boss:
    lda enemy_type,x
    beq @tail
    cmp #$C0
    bcc @below_c0
    lda #2
    rtl
@below_c0:
    cmp #$70
    bcs @check_state
    cmp #ENEMY_TYPE_DEFEATED
    beq @check_state
    lda enemy_flags_2,x
    and #$40
    beq @check_state
    lda #ENEMY_TYPE_DEFEATED
    sta enemy_type,x
    lda #$01
    sta enemy_state,x
    sta enemy_anim_timer,x
    lda enemy_flags_2,x
    and #$BF
    sta enemy_flags_2,x
@check_state:
    lda enemy_state,x
    beq @dispatch
    lda enemy_type,x
    cmp #$70
    bcs @run_handler
    lda scroll_mode
    bmi @entry_delay
    stz enemy_delay,x           ; (lda #0, sta: A is loaded again below)
@entry_delay:
    lda enemy_delay,x
    beq @run_handler
    dec enemy_delay,x
@tail:
    jmp tail_4e                 ; (its end: A 0, RTL)
@run_handler:
    lda enemy_state,x
@dispatch:
    sta ram_076C
    tay                         ; (Y: the state; bank 31 sets Y before any use)
    lda enemy_type,x
    cmp #$50
    bcs @nes
    cmp #$05
    bcc @fast
    cpy #0
    beq @nes
@fast:
    lda #4
    rtl
@nes:
    lda #3
    rtl
.endproc

; update_enemy_shadow, then loc_01DA4E to the slot's end (before dex), A 0
.proc rt_enemy_post
    lda enemy_type,x
    beq @animation
    lda enemy_x_hi,x
    ora enemy_y_hi,x
    ora enemy_z_hi,x
    bne @hidden
    lda enemy_flags_2,x
    and #$40
    bne @hidden
@check_visible:
    lda enemy_flags_2,x
    bpl @check_flag_c1
    lda obj_flags+18,x
    and #$7F
    bra @set_flags
@check_flag_c1:
    lda enemy_target,x
    bmi @shown
@hidden:
    lda #$80
    bra @or_flags
@shown:
    lda obj_flags+2,x
    and #$40
    sta zp_10
    lda obj_flags+18,x
    and #$3F
    ora zp_10
    sta obj_flags+18,x
    lda #$00
@or_flags:
    ora obj_flags+18,x
@set_flags:
    sta obj_flags+18,x
    lda obj_x+2,x
    sta obj_x+18,x
    lda obj_y+2,x
    sta obj_y+18,x
@animation:
    lda obj_flags+18,x
    and #$10
    beq @anim_1
    jmp @steps
@anim_1:
    lda obj_flags+18,x
    and #$0B
    beq @hidden_bit
    and #$08
    beq @anim_step
    lda obj_flags+18,x
    and #$F0
    ora #$02
    sta obj_flags+18,x
    lda #$08
    sta ram_074D,x
    bra @hidden_bit
@anim_step:
    lda obj_flags+18,x
    and #$03
    tay
    phx
    tyx
    lda f:anim_tab,x            ; (bank 1's bytes at loc_01DDAF,y)
    plx
    sta obj_sprite+18,x
    lda #$01
    sta obj_sprite_set+18,x
    lda ram_074D,x
    bne @done
    lda #$08
    sta ram_074D,x
    dec obj_flags+18,x
    lda obj_flags+18,x
    and #$03
    bne @done
    lda obj_flags+18,x
    and #$F0
    ora #$04
    sta obj_flags+18,x
    lda #$0A
    sta obj_sprite+18,x
    jmp @check_visible
@done:
    dec ram_074D,x
    lda obj_flags+18,x
    and #$7F
    sta obj_flags+18,x
@hidden_bit:
    lda obj_flags+18,x
    asl a
    asl a
    and #$80
    ora obj_flags+18,x
    sta obj_flags+18,x
    lda zp_A3
    bpl @ret
    lda obj_sprite+18,x
    beq @ret
    lda obj_z+18,x
    cmp #$20
    lda #$0A
    bcs @set_sprite
    lda #$5D
@set_sprite:
    sta obj_sprite+18,x
@ret:
    jmp tail_4e
@steps:                         ; (loc_01DDB2)
    lda obj_flags+18,x
    and #$01
    sta zp_10
    tay
    ora #$50                    ; (data_01DDF1,y: $50, $51)
    sta obj_sprite+18,x
    lda #$01
    sta obj_sprite_set+18,x
    lda ram_074D,x
    bne @copy_hidden
    dec zp_10
    bpl @next_step
    inc obj_flags+18,x
    inc obj_flags+18,x
@next_step:
    lda #$08
    sta ram_074D,x
    dec obj_flags+18,x
@copy_hidden:
    lda obj_flags+2,x
    and #$80
    sta zp_10
    lda obj_flags+18,x
    and #$7F
    ora zp_10
    sta obj_flags+18,x
    dec ram_074D,x
    jmp tail_4e
anim_tab:
    .byte $60,$56,$57,$BD       ; (rts, .byte $56,$57, then loc_01DDB2's lda abs,x)
.endproc

; loc_01DA4E and loc_01DA82 up to @next_enemy; the end of rt_enemy_pre (class
; 0) and rt_enemy_post: A 0, RTL
.proc tail_4e
    lda enemy_type,x
    cmp #$50
    bcs @t82
    lda enemy_x_hi,x
    bne @check_keep
    lda obj_y+2,x
    sec
    sbc obj_z+18,x
    lda enemy_y_hi,x
    sbc #$00
    beq @t82
@check_keep:
    lda enemy_flags_4,x
    and #$10
    bne @t82
    lda enemy_flags_2,x
    and #$30
    cmp #$10
    beq @t82
    lda enemy_flags_2,x
    and #$CF
    ora #$20
    sta enemy_flags_2,x
@t82:
    lda enemy_flags_2,x
    and #$40
    beq @check_x_hi
    lda obj_y+2,x
    sec
    sbc obj_z+2,x
    lda enemy_y_hi,x
    sbc enemy_z_hi,x
    beq @check_x_hi
    lda obj_flags+2,x
    ora #$80
    sta obj_flags+2,x
@check_x_hi:
    lda enemy_x_hi,x
    beq @check_boss
    lda obj_flags+2,x
    ora #$80
    sta obj_flags+2,x
    lda enemy_flags,x
    and #$7F
    sta enemy_flags,x
    lda #$80
    sta enemy_attack_box,x
@check_boss:
    lda boss_number
    bne @next
    lda enemy_type,x
    beq @next
    cmp #$70
    bcs @next
    cmp #$04
    beq @next
    lda enemy_hp,x
    bne @next
    asl enemy_body_box,x
    lsr enemy_body_box,x
    lda enemy_flags,x
    and #$EF
    sta enemy_flags,x
@next:
    lda #0
    rtl
.endproc
