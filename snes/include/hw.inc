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
; SNES build (ca65 -D SNES, `make snes`) calls the runtime instead: a JSR
; (3 bytes, the size of the instruction it replaces: no bank changes size)
; to a stub in bank 31 (src/hw_stubs.inc, in every view), which JSLs to the
; runtime's entry point (snes/runtime/: it keeps A, X, Y, P and the data
; bank, or for a read returns the value with N and Z set; a store of X or Y
; goes to the entry point's _x / _y variant). The joypads need
; no call: the SNES's $4016/$4017 serial interface answers the game's reads
; and strobe as the NES's does (SNES B, Y, Select, Start, pad: NES A, B ...).

.ifdef SNES



.macro ppu_sta reg
    jsr .ident(.sprintf("hw_ppu_write_%04X", reg))
.endmacro
.macro ppu_stx reg
    jsr .ident(.sprintf("hw_ppu_write_%04X_x", reg))
.endmacro
.macro ppu_sty reg
    jsr .ident(.sprintf("hw_ppu_write_%04X_y", reg))
.endmacro
.macro ppu_lda reg
    jsr .ident(.sprintf("hw_ppu_read_%04X", reg))
.endmacro
.macro ppu_ldy reg
    jsr .ident(.sprintf("hw_ppu_read_%04X_y", reg))
.endmacro

.macro oamdma_sty reg
    jsr hw_oam_dma_y
.endmacro

.macro apu_sta reg, index
    .ifblank index
        jsr .ident(.sprintf("hw_apu_w%02x", reg - $4000))
    .else
        jsr .ident(.sprintf("hw_apu_x%02x", reg - $4000))
    .endif
.endmacro
.macro apu_sty reg
    jsr .ident(.sprintf("hw_apu_w%02x_y", reg - $4000))
.endmacro

.macro joy_lda reg
    .if reg = JOY1
        jsr hw_joy1_read
    .else
        jsr hw_joy2_read
    .endif
.endmacro
.macro joy_sta reg
    sta reg
.endmacro
.macro joy_sty reg
    sty reg
.endmacro

; the joypad reads: the SNES's serial bits as the NES reads them (bits 0-1,
; the rest $40 as the NES's open bus gives: SNES $4017 reads bits 2-4 set)
.macro HW_JOY_STUBS
hw_joy1_read:
    bit rt_nmi_writes       ; (the NMI handler's first joypad read ends its vblank
    bpl :+                  ; part: the frame's IRQs may come, rt_irq_vblank_done)
    php
    sei
    jsl rt_irq_vblank_done
    plp
:   lda JOY1
    and #$03
    ora #$40
    rts
hw_joy2_read:
    lda JOY2
    and #$03
    ora #$40
    rts
.endmacro

.macro mmc3_bank_sta reg
    .if reg = MMC3_BANK_SELECT
        sta a:rt_bank_select     ; (the runtime only keeps it: a store to its RAM, the same size)
    .else
        jsr hw_mmc3_data
    .endif
.endmacro
.macro mmc3_bank_stx reg
    .if reg = MMC3_BANK_SELECT
        stx a:rt_bank_select     ; (the runtime only keeps it: a store to its RAM, the same size)
    .else
        jsr hw_mmc3_data_x
    .endif
.endmacro
.macro mmc3_bank_sty reg
    .if reg = MMC3_BANK_SELECT
        sty a:rt_bank_select     ; (the runtime only keeps it: a store to its RAM, the same size)
    .else
        jsr hw_mmc3_data_y
    .endif
.endmacro

.macro mmc3_mirroring_sta reg
    .if reg = MMC3_MIRRORING
        jsr hw_mmc3_mirror
    .else
        nop                     ; ($A001, PRG RAM protect: nothing; the same size)
        nop
        nop
    .endif
.endmacro
.macro mmc3_mirroring_sty reg
    .if reg = MMC3_MIRRORING
        jsr hw_mmc3_mirror_y
    .endif
.endmacro

.macro mmc3_irq_sta reg, index
    .ifblank index
        jsr .ident(.sprintf("hw_mmc3_irq_%04X", reg))
    .else
        jsr .ident(.sprintf("hw_mmc3_irq_%04X_plus_y", reg))
    .endif
.endmacro
.macro mmc3_irq_sty reg
    jsr .ident(.sprintf("hw_mmc3_irq_%04X_y", reg))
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

; the stubs of src/hw_stubs.inc: hw_NAME calls rt_NAME with the SNES IRQ held
; off (the runtime is not reentrant: the game's IRQ handler, which an SNES
; timer IRQ enters, calls it too); the picture writes in an IRQ handler first
; tell the runtime their site (rt_site: the line they act at); the reads
; set N and Z from the value again after PLP
.macro HW_STUB name
.ident(.concat("hw_", name)):
    php
    sei
    jsl .ident(.concat("rt_", name))
    plp
    rts
.endmacro
.macro HW_STUB_SITE name
.ident(.concat("hw_", name)):
    php
    sei
    bit rt_in_irq           ; (bit 7: in the game's IRQ handler; DB is a view)
    bpl :+
    jsl rt_site
:   jsl .ident(.concat("rt_", name))
    plp
    rts
.endmacro
.macro HW_STUB_SITE_CHR name    ; (the same: in the IRQ handler one call does both)
.ident(.concat("hw_", name)):
    php
    sei
    bit rt_in_irq
    bpl :+
    jsl .ident(.concat("rt_", name, "_irq"))
    plp
    rts
:   jsl .ident(.concat("rt_", name))
    plp
    rts
.endmacro
.macro HW_STUB_IRQ name         ; (the MMC3 IRQ registers: in the game's IRQ handler,
.ident(.concat("hw_", name)):   ; where the counter is at its line and the timer is
    php                         ; set after it, only the register's state changes,
    bit rt_in_irq               ; as snes/runtime/irq.asm's IRQ_FAST does; DB is a view)
    bpl :+
    .if .xmatch(name, "mmc3_irq_C000")
        sta a:rt_irq_latch
    .elseif .xmatch(name, "mmc3_irq_C001")
        pha
        lda #1
        sta a:rt_irq_reload
        stz a:rt_irq_cnt
        pla
    .elseif .xmatch(name, "mmc3_irq_E000")
        stz a:rt_irq_enabled
    .else
        pha
        lda #1
        sta a:rt_irq_enabled
        pla
    .endif
    plp
    rts
:   sei
    jsl .ident(.concat("rt_", name))
    plp
    rts
.endmacro
.macro HW_STUB_READ name
.ident(.concat("hw_", name)):
    php
    sei
    jsl .ident(.concat("rt_", name))
    plp
    ora #0
    rts
.endmacro
.macro HW_STUB_READ_Y name
.ident(.concat("hw_", name)):
    php
    sei
    jsl .ident(.concat("rt_", name))
    plp
    iny
    dey
    rts
.endmacro
