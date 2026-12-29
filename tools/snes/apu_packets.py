"""The per-frame packet the SNES port's 65816 side sends to the sound
program (snes/sound/apu.s, snes/sound/README.md), from the frame's APU
writes in order. This is the reference for the runtime's APU shadow
(milestone 3 on the 65816 side: the `apu_*` macros of src/hw.inc keep the
same state); the standalone test (tools/snes/apu_test.py) uses it on the
writes recorded from the NES (tools/snes/apu_log.py).

Packet, 27 bytes:
   0-19  $4000-$4013, the last value written (kept from earlier frames)
   20    bit n: $4000+n written this frame      21  $4008-$400F
   22    $4010-$4013 (bits 0-3)
   23    length counter running, after the frame: bit 0 pulse 1, 1 pulse 2,
         2 triangle, 3 noise. TMNT III halts the length counters, so a
         channel runs from a length load ($4003/$4007/$400B/$400F) while
         enabled until $4015 disables it (which zeroes the counter)
   24    DMC: 0 nothing, 1 stop ($4015 bit 4 clear), 2 start if idle ($4015
         bit 4 set: the NES restarts a sample only when it has ended), 3
         restart (cleared, then set, in the same frame)
   25    debug: bit n mutes DSP voice n (0 pulse 1, 1 pulse 2, 2 triangle,
         3 noise, 4 DMC)
   26    0
"""

PACKET = 27


class ApuShadow:
    def __init__(self, active=0):
        self.regs = bytearray(0x14)
        self.enabled = active
        self.active = active

    def frame(self, writes, mute=0):
        """The packet for one frame's [(register - $4000, value)]."""
        mask = 0
        dmc = 0
        for a, v in writes:
            if a < 0x14:
                self.regs[a] = v
                mask |= 1 << a
                if a in (3, 7, 0xB, 0xF) and self.enabled >> (a // 4) & 1:
                    self.active |= 1 << (a // 4)
            elif a == 0x15:
                self.enabled = v & 0x0F
                self.active &= self.enabled
                if v & 0x10:
                    dmc = 3 if dmc in (1, 3) else 2
                else:
                    dmc = 1
        return bytes(self.regs) + bytes([mask & 0xFF, mask >> 8 & 0xFF, mask >> 16 & 0x0F,
                                         self.active, dmc, mute, 0])


def packets(log, mute=0):
    sh = ApuShadow()
    return b"".join(sh.frame(w, mute) for w in log)
