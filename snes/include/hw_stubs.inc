; hw_stubs.inc -- the SNES build's stubs of snes/include/hw.inc (in bank 31, so in every
; view): one per runtime entry point the game calls. Generated from the
; sites (python3 -m tools.snes.hw_sites --stubs); included by bank_1F.asm
; (snes/patches/bank_1F.asm.patch).

    HW_STUB         "apu_w10"
    HW_STUB         "apu_w15"
    HW_STUB_SITE_CHR "mmc3_data"
    HW_STUB_SITE_CHR "mmc3_data_x"
    HW_STUB_SITE_CHR "mmc3_data_y"
    HW_STUB_IRQ     "mmc3_irq_C000"
    HW_STUB         "mmc3_irq_C000_y"
    HW_STUB_IRQ     "mmc3_irq_C001"
    HW_STUB_IRQ     "mmc3_irq_E000"
    HW_STUB         "mmc3_irq_E000_plus_y"
    HW_STUB_IRQ     "mmc3_irq_E001"
    HW_STUB_SITE    "mmc3_mirror"
    HW_STUB_SITE    "mmc3_mirror_y"
    HW_STUB         "oam_dma_y"
    HW_STUB_READ    "ppu_read_2002"
    HW_STUB_READ_Y  "ppu_read_2002_y"
    HW_STUB_READ    "ppu_read_2007"
    HW_STUB_SITE    "ppu_write_2000"
    HW_STUB_SITE    "ppu_write_2001"
    HW_STUB         "ppu_write_2003_y"
    HW_STUB_SITE_CHR "ppu_write_2005"
    HW_STUB_SITE_CHR "ppu_write_2005_x"
    HW_STUB_SITE_CHR "ppu_write_2006"
    HW_STUB_SITE_CHR "ppu_write_2006_x"
    HW_STUB_SITE_CHR "ppu_write_2006_y"
    HW_STUB         "ppu_write_2007"
    HW_JOY_STUBS
