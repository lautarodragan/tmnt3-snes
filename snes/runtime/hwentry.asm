; hwentry.asm -- the entry points src/hw.inc needs besides those of ppu.asm,
; oam.asm and apu.asm: the stores of X or Y (one JSL in the game's code, the
; register moved to A here).
;
; The MMC3 IRQ registers themselves are in irq.asm.

.p816
.smart

.include "rt.inc"

.import rt_ppu_write_2003, rt_ppu_write_2005, rt_ppu_write_2006, rt_oam_dma
.import rt_mmc3_select, rt_mmc3_mirror, rt_apu_w01, rt_apu_w05

.export rt_ppu_write_2003_y, rt_ppu_write_2005_x, rt_ppu_write_2006_x, rt_ppu_write_2006_y
.export rt_oam_dma_y, rt_mmc3_select_x, rt_mmc3_select_y, rt_mmc3_mirror_y
.export rt_apu_w01_y, rt_apu_w05_y
.export rt_mmc3_irq_C000_y, rt_mmc3_irq_E000_plus_y
.import rt_mmc3_irq_C000, rt_mmc3_irq_E000, rt_mmc3_irq_E001

.segment "CODE"

; name: a store of X or Y through entry point target (a store of A)
.macro FROM_X name, target
.proc name
    php
    sep #$20
    pha
    txa
    jsl target
    pla
    plp
    rtl
.endproc
.endmacro

.macro FROM_Y name, target
.proc name
    php
    sep #$20
    pha
    tya
    jsl target
    pla
    plp
    rtl
.endproc
.endmacro

FROM_Y rt_ppu_write_2003_y, rt_ppu_write_2003
FROM_X rt_ppu_write_2005_x, rt_ppu_write_2005
FROM_X rt_ppu_write_2006_x, rt_ppu_write_2006
FROM_Y rt_ppu_write_2006_y, rt_ppu_write_2006
FROM_Y rt_oam_dma_y, rt_oam_dma
FROM_X rt_mmc3_select_x, rt_mmc3_select
FROM_Y rt_mmc3_select_y, rt_mmc3_select
FROM_Y rt_mmc3_mirror_y, rt_mmc3_mirror
FROM_Y rt_apu_w01_y, rt_apu_w01
FROM_Y rt_apu_w05_y, rt_apu_w05

FROM_Y rt_mmc3_irq_C000_y, rt_mmc3_irq_C000

; sta MMC3_IRQ_DISABLE,y: Y = 0 disables, Y = 1 enables ($E000 + Y)
.proc rt_mmc3_irq_E000_plus_y
    php
    sep #$10
    cpy #0
    bne :+
    plp
    jml rt_mmc3_irq_E000
:   plp
    jml rt_mmc3_irq_E001
.endproc
