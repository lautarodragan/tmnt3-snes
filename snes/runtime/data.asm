; data.asm -- the tables tools/snes/layout.py generates (build/snes/layout.inc):
; where the CHR images and the sound program are in the ROM, the NES colours.

.p816

.export rt_chr_bg, rt_chr_obj, rt_nes_palette, rt_view_table, rt_pair_view
.ifndef RT_TEST             ; (the runtime's test ROM has no sound)
.export rt_apu_blocks, RT_APU_START, rt_apu_fast, RT_APU_FAST_CHUNK, SND_RING_BLOCKS, SND_RING_K, rt_apu_fill0, SND_FILL0_BLOCKS
.endif

.segment "RODATA"
.include "layout.inc"

rt_view_table:      ; tools/snes/views.py --table: the view of each R7 * 32 + R6
    .incbin "view_table.bin"

rt_pair_view:       ; the view of each pair, R7 and R7 + 1 (hw_map_pair, bank 31), as a bank
.repeat 32, r
    .incbin "view_table.bin", r * 32 + ((r + 1) & 31), 1
.endrepeat
