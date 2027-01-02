; init.asm -- rt_init: the runtime's state and the PPU set-up after power-on
; (the caller has done the SNES start-up: native mode, registers, WRAM and
; VRAM cleared, forced blank).

.p816
.smart

.export rt_init
.import rt_ppu_init, rt_oam_init, rt_vblank_init

.import rt_edge_init
.segment "CODE"
.proc rt_init
    jsl rt_ppu_init
    jsl rt_oam_init
    jsl rt_vblank_init
    jsl rt_edge_init
    rtl
.endproc
