; snes.inc -- SNES hardware registers used by the port's runtime (snes/).
; Absolute addresses: valid with the data bank at $00-$3F or $80-$BF.

INIDISP  = $2100   ; forced blank (bit 7), brightness (bits 0-3)
OBSEL    = $2101
OAMADDL  = $2102
OAMADDH  = $2103
OAMDATA  = $2104
BGMODE   = $2105
MOSAIC   = $2106
BG1SC    = $2107
BG2SC    = $2108
BG3SC    = $2109
BG4SC    = $210A
BG12NBA  = $210B
BG34NBA  = $210C
BG1HOFS  = $210D
BG1VOFS  = $210E
BG2HOFS  = $210F
BG2VOFS  = $2110
VMAIN    = $2115
VMADDL   = $2116
VMADDH   = $2117
VMDATAL  = $2118
VMDATAH  = $2119
CGADD    = $2121
CGDATA   = $2122
TM       = $212C
TS       = $212D
CGWSEL   = $2130
CGADSUB  = $2131
COLDATA  = $2132
SETINI   = $2133
WMDATA   = $2180
WMADDL   = $2181
WMADDM   = $2182
WMADDH   = $2183

NMITIMEN = $4200   ; NMI (bit 7), auto-joypad read (bit 0)
WRIO     = $4201
MDMAEN   = $420B
HDMAEN   = $420C
MEMSEL   = $420D   ; bit 0: FastROM in banks $80-$FF
RDNMI    = $4210
TIMEUP   = $4211
HVBJOY   = $4212   ; bit 0: auto-joypad read in progress
JOY1L    = $4218
JOY2L    = $421A

; DMA channel n registers: DMAPn + $10 * n
DMAP0    = $4300   ; mode
BBAD0    = $4301   ; B-bus register ($21xx low byte)
A1T0L    = $4302   ; source address
A1B0     = $4304   ; source bank
DAS0L    = $4305   ; byte count (0 = 65536)
SLHV     = $2137   ; read: latch the beam position
OPVCT    = $213D   ; latched V position (two reads: low, then bit 8)
STAT78   = $213F   ; read: resets the OPVCT read toggle
W12SEL   = $2123
WOBJSEL  = $2125
WH0      = $2126
WH1      = $2127
WBGLOG   = $212A
WOBJLOG  = $212B
TMW      = $212E
