#!/usr/bin/env python3
"""BRR (the S-DSP's sample format) encoding and decoding for the SNES port's
sound (docs/snes-port.md 3.7).

A BRR block is 9 bytes: a header (shift << 4 | filter << 2 | loop << 1 | end)
and 16 4-bit samples. `decode` is copied from the contra3 disassembly (same
owner; tools/brr.py there: the DSP's arithmetic, checked there against
snes9x's DSP); `encode` is new: per block, every filter and shift is tried
against that decoder and the one with the least squared error is kept.

    from tools.snes import brr
    data = brr.encode(pcm16, loop=None)      # list of 16-bit samples -> bytes
    pcm = brr.decode(data)
"""

def _clamp16(v):
    return -32768 if v < -32768 else 32767 if v > 32767 else v


def decode(data, loop=None, seconds=1.0, rate=32000):
    """16-bit samples of a BRR sample: once through, then, if the last block
    has the loop flag, the loop again until `seconds` have been played."""
    # as blargg's SPC_DSP (snes9x, bsnes): the history holds the doubled
    # samples; p1 is the last one, p2 half the one before
    out = []
    h1 = h2 = 0
    blocks = [data[k:k + 9] for k in range(0, len(data), 9)]
    order = list(range(len(blocks)))
    if loop is not None and blocks[-1][0] & 2:
        again = list(range(loop // 9, len(blocks)))
        while len(order) * 16 < seconds * rate:
            order += again
    for b in order:
        block = blocks[b]
        header = block[0]
        shift = header >> 4
        filt = header & 0x0C
        for byte in block[1:]:
            for nib in (byte >> 4, byte & 15):
                s = nib - 16 if nib >= 8 else nib
                s = (s << shift) >> 1
                if shift >= 13:
                    s = -2048 if s < 0 else 0
                p1, p2 = h1, h2 >> 1
                if filt >= 8:
                    s += p1 - p2
                    if filt == 8:
                        s += (p2 >> 4) + ((p1 * -3) >> 6)
                    else:
                        s += ((p1 * -13) >> 7) + ((p2 * 3) >> 4)
                elif filt:
                    s += (p1 >> 1) + ((-p1) >> 5)
                s = _clamp16(s)
                s = (s * 2) & 0xFFFF
                s = s - 0x10000 if s & 0x8000 else s
                h2, h1 = h1, s
                out.append(s)
    return out


def _predict(filt, h1, h2):
    p1, p2 = h1, h2 >> 1
    if filt == 0:
        return 0
    if filt == 1:
        return (p1 >> 1) + ((-p1) >> 5)
    if filt == 2:
        return p1 - p2 + (p2 >> 4) + ((p1 * -3) >> 6)
    return p1 - p2 + ((p1 * -13) >> 7) + ((p2 * 3) >> 4)


def _try_block(target, filt, shift, h1, h2):
    """(error, nibbles, h1, h2) of one block encoded with filter and shift."""
    err = 0
    nibs = []
    step = (1 << shift) >> 1 or 1
    for t in target:
        pred = _predict(filt, h1, h2)
        want = (t >> 1) - pred
        n = int(round(want / step)) if shift else want
        n = -8 if n < -8 else 7 if n > 7 else n
        s = _clamp16(((n << shift) >> 1) + pred)
        s = (s * 2) & 0xFFFF
        s = s - 0x10000 if s & 0x8000 else s
        err += (s - t) ** 2
        nibs.append(n & 15)
        h2, h1 = h1, s
    return err, nibs, h1, h2


def block(nibbles, shift, filt=0, end=False, loop=False):
    """One 9-byte block from 16 nibbles (0-15)."""
    out = bytearray([shift << 4 | filt << 2 | (2 if loop else 0) | (1 if end else 0)])
    for k in range(0, 16, 2):
        out.append(nibbles[k] << 4 | nibbles[k + 1])
    return bytes(out)


def encode(pcm, loop=False, filters=(0, 1, 2, 3)):
    """BRR of 16-bit samples (padded with zeros to whole blocks). The last
    block has the end flag, and the loop flag if `loop` (the loop then
    starts at the first block)."""
    pcm = [_clamp16(int(v)) for v in pcm]
    pcm += [0] * (-len(pcm) % 16)
    out = bytearray()
    h1 = h2 = 0
    nblocks = len(pcm) // 16
    for b in range(nblocks):
        target = pcm[16 * b:16 * b + 16]
        best = None
        for filt in (filters if b else (0,)):     # the first block has no history
            for shift in range(13):
                r = _try_block(target, filt, shift, h1, h2)
                if best is None or r[0] < best[0][0]:
                    best = (r, filt, shift)
        (err, nibs, h1, h2), filt, shift = best
        out += block(nibs, shift, filt, end=b == nblocks - 1, loop=loop and b == nblocks - 1)
    return bytes(out)
