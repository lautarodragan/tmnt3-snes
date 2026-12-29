; data.asm -- the tables tools/snes/layout.py generates (build/snes/layout.inc):
; where the CHR images and the sound program are in the ROM, the NES colours.

.p816

.export rt_chr_bg, rt_chr_obj, rt_apu_blocks, rt_nes_palette, RT_APU_START, rt_view_table

.segment "RODATA"
.include "layout.inc"

rt_view_table:      ; tools/snes/views.py --table: the view of each R7 * 32 + R6
    .incbin "view_table.bin"
