; verify.asm -- the VERIFY build's RNG mailbox (docs/snes-port.md 5.2).
;
; The game stirs its random number (random_hi, random_lo) in the idle loop
; of reset_handler, as many times as the frame leaves time for, so two
; machines with different timing roll different numbers. A VERIFY build
; (make VERIFY=1, make snes VERIFY=1: an .ifdef in src/, with the src/hw.inc
; pass) stops stirring there and, at the start of each logic frame, copies
; the mailbox into random_hi/random_lo; the harness writes the mailbox
; before each frame (tools/emu/sync.py: rng_mailbox), the same values on
; both machines, so their logic frames can be compared byte for byte.
;
;   SNES build: rt_verify_rng, 2 bytes of the runtime's RAM (the harness
;               finds it in the build's label file)
;   NES build:  $6000-$6001, the MMC3's PRG RAM (the game has none and never
;               touches $6000-$7FFF; Mesen maps it)
;
; The pads likewise (read_joypad_bits): rt_verify_pads on the SNES, $6002-$6003
; on the NES, pad 1 and pad 2 in the bit order of the NES's serial read (A
; in bit 7 ... Right in bit 0), written by the harness per logic frame.
;
; Each mailbox has two entries: the next logic frame's to start, and the one
; after it. The harness writes them after every emulated frame, and two
; logic frames can start before its next one: a late one (the one before it ran
; past the vblank, nmi.asm rt_late) and the next on time. rt_verify_base is
; the game's frame counter as the harness saw it: the entry is the second
; once the counter has passed it.
;
; rt_verify_take_rng copies the mailbox to the two bytes at $43, $44
; (random_hi, random_lo); nmi.asm calls it before every NES NMI handler (the
; idle loop that copies it in the VERIFY build does not run between lagging
; frames) but a lagging frame's (nmi_busy: its logic is running), and it does
; nothing while the mailbox is 0 (not a VERIFY run).

.p816
.smart

.export rt_verify_take_rng
.export rt_verify_rng
.export rt_verify_pads
.export rt_verify_base

.segment "BSS"
rt_verify_rng:  .res 4
rt_verify_pads: .res 4        ; pad 1, pad 2 (VERIFY builds: rt_read_pads_verify)
rt_verify_base: .res 1
GAME_FRAME = $23
NMI_BUSY   = $24
RANDOM_HI = $43
RANDOM_LO = $44

.segment "CODE2"
.proc rt_verify_take_rng
    php
    rep #$30
    .a16
    .i16
    pha
    phx
    lda f:rt_verify_rng     ; (0: not a VERIFY run, the harness never writes 0)
    beq @out
    sep #$20
    .a8
    lda f:NMI_BUSY
    bne @out
    ldx #0
    lda f:GAME_FRAME
    cmp f:rt_verify_base
    beq :+
    ldx #2
:   lda f:rt_verify_rng,x
    sta f:RANDOM_HI
    lda f:rt_verify_rng + 1,x
    sta f:RANDOM_LO
@out:
    rep #$30
    .a16
    plx
    pla
    plp
    rtl
.endproc
