; hw.inc -- every access the game makes to the NES hardware goes through one
; of these macros (docs/snes-port.md 4.1, docs/snes-hw-sites.md).
;
;   <class>_<instruction> REGISTER [, index]
;
; classes: ppu (PPUCTRL ... PPUDATA), oamdma, apu ($4000-$4015), joy
; (JOY1/JOY2), mmc3_bank ($8000/$8001), mmc3_mirroring ($A000/$A001),
; mmc3_irq ($C000-$E001).
;
; The NES build (`make`) assembles each macro to the one instruction it
; replaces, byte for byte (the build is checked against tmnt3.sha1). The
; SNES build (ca65 -D SNES, `make snes`) calls the runtime instead
; (snes/runtime/: JSL to an entry point that keeps A, X, Y, P and the data
; bank, or for a read returns the value with N and Z set). The joypads need
; no call: the SNES's $4016/$4017 serial interface answers the game's reads
; and strobe as the NES's does (SNES B, Y, Select, Start, pad: NES A, B ...).

.ifdef SNES

; a store of X or Y: through A
.macro hw_store_r reg_transfer, entry
    php
    pha
    reg_transfer
    jsl entry
    pla
    plp
.endmacro


.macro ppu_sta reg
    jsl .ident(.sprintf("rt_ppu_write_%04X", reg))
.endmacro
.macro ppu_stx reg
    hw_store_r txa, .ident(.sprintf("rt_ppu_write_%04X", reg))
.endmacro
.macro ppu_sty reg
    hw_store_r tya, .ident(.sprintf("rt_ppu_write_%04X", reg))
.endmacro
.macro ppu_lda reg
    jsl .ident(.sprintf("rt_ppu_read_%04X", reg))
.endmacro
.macro ppu_ldy reg
    jsl .ident(.sprintf("rt_ppu_read_%04X_y", reg))
.endmacro

.macro oamdma_sty reg
    hw_store_r tya, rt_oam_dma
.endmacro

.macro apu_sta reg, index
    .ifblank index
        jsl .ident(.sprintf("rt_apu_w%02x", reg - $4000))
    .else
        jsl .ident(.sprintf("rt_apu_x%02x", reg - $4000))
    .endif
.endmacro
.macro apu_sty reg
    hw_store_r tya, .ident(.sprintf("rt_apu_w%02x", reg - $4000))
.endmacro

.macro joy_lda reg
    lda reg
.endmacro
.macro joy_sta reg
    sta reg
.endmacro
.macro joy_sty reg
    sty reg
.endmacro

.macro mmc3_bank_sta reg
    .if reg = MMC3_BANK_SELECT
        jsl rt_mmc3_select
    .else
        jsl rt_mmc3_data
    .endif
.endmacro
.macro mmc3_bank_stx reg
    .if reg = MMC3_BANK_SELECT
        hw_store_r txa, rt_mmc3_select
    .else
        hw_store_r txa, rt_mmc3_data
    .endif
.endmacro
.macro mmc3_bank_sty reg
    .if reg = MMC3_BANK_SELECT
        hw_store_r tya, rt_mmc3_select
    .else
        hw_store_r tya, rt_mmc3_data
    .endif
.endmacro

.macro mmc3_mirroring_sta reg
    .if reg = MMC3_MIRRORING
        jsl rt_mmc3_mirror
    .endif
.endmacro
.macro mmc3_mirroring_sty reg
    .if reg = MMC3_MIRRORING
        hw_store_r tya, rt_mmc3_mirror
    .endif
.endmacro

.macro mmc3_irq_sta reg, index
    .ifblank index
        jsl .ident(.sprintf("rt_mmc3_irq_%04X", reg))
    .else
        jsl .ident(.sprintf("rt_mmc3_irq_%04X_y", reg))
    .endif
.endmacro
.macro mmc3_irq_sty reg
    hw_store_r tya, .ident(.sprintf("rt_mmc3_irq_%04X", reg))
.endmacro

.else   ; the NES: the instruction itself

.macro ppu_sta reg
    sta reg
.endmacro
.macro ppu_stx reg
    stx reg
.endmacro
.macro ppu_sty reg
    sty reg
.endmacro
.macro ppu_lda reg
    lda reg
.endmacro
.macro ppu_ldy reg
    ldy reg
.endmacro
.macro oamdma_sty reg
    sty reg
.endmacro
.macro apu_sta reg, index
    .ifblank index
        sta reg
    .else
        sta reg,index
    .endif
.endmacro
.macro apu_sty reg
    sty reg
.endmacro
.macro joy_lda reg
    lda reg
.endmacro
.macro joy_sta reg
    sta reg
.endmacro
.macro joy_sty reg
    sty reg
.endmacro
.macro mmc3_bank_sta reg
    sta reg
.endmacro
.macro mmc3_bank_stx reg
    stx reg
.endmacro
.macro mmc3_bank_sty reg
    sty reg
.endmacro
.macro mmc3_mirroring_sta reg
    sta reg
.endmacro
.macro mmc3_mirroring_sty reg
    sty reg
.endmacro
.macro mmc3_irq_sta reg, index
    .ifblank index
        sta reg
    .else
        sta reg,index
    .endif
.endmacro
.macro mmc3_irq_sty reg
    sty reg
.endmacro

.endif
