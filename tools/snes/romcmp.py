"""Compare two builds of the SNES ROM byte for byte, leaving out what names
the build rather than the game: the build id (tools/snes/build_id.py,
$7FE0-$7FFF) and the header checksum words (tools/snes/mkrom.py, $FFDC-$FFDF
of each view's bank), which follow from it. Each ROM's checksum is checked
on its own (its words must be what mkrom computes for its bytes).

    python3 -m tools.snes.romcmp A.sfc B.sfc

Exit 0 when everything else is identical; the differing offsets otherwise.
"""
import argparse
import sys

from . import build_id

TAG = range(build_id.ROM_OFFSET, build_id.ROM_OFFSET + build_id.SIZE)


def checksum_sites(rom):
    """The offsets of the checksum words mkrom wrote ($FFDC of the banks
    holding the total), and whether they hold the ROM's checksum."""
    image = bytearray(rom)
    sites = [b * 0x10000 + 0xFFDC for b in range(len(rom) // 0x10000)
             if rom[b * 0x10000 + 0xFFDC:b * 0x10000 + 0xFFE0] == rom[0xFFDC:0xFFE0]]
    for at in sites:
        image[at:at + 4] = b"\xFF\xFF\x00\x00"
    total = sum(image) & 0xFFFF
    want = bytes([~total & 0xFF, (~total >> 8) & 0xFF, total & 0xFF, total >> 8])
    return sites, rom[0xFFDC:0xFFE0] == want


def compare(a, b):
    """(differing offsets outside the masked bytes, masked offsets, notes)."""
    notes = []
    if len(a) != len(b):
        return [None], [], ["sizes differ: %d, %d" % (len(a), len(b))]
    masked = set(TAG)
    for name, rom in (("A", a), ("B", b)):
        sites, ok = checksum_sites(rom)
        if not ok:
            notes.append("%s: the checksum words don't match its bytes" % name)
        for at in sites:
            masked.update(range(at, at + 4))
    diff = [i for i in range(len(a)) if a[i] != b[i] and i not in masked]
    differing_masked = sorted(i for i in masked if a[i] != b[i])
    return diff, differing_masked, notes


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("a")
    ap.add_argument("b")
    args = ap.parse_args(argv)
    a, b = open(args.a, "rb").read(), open(args.b, "rb").read()
    diff, masked, notes = compare(a, b)
    for n in notes:
        print(n)
    print("A build id: %s" % " ".join(build_id.find_ids(a[TAG.start:TAG.stop])) or "none")
    print("B build id: %s" % " ".join(build_id.find_ids(b[TAG.start:TAG.stop])) or "none")
    print("differing in the build id and checksum words: %d bytes" % len(masked))
    if diff:
        print("DIFFERENT: %d bytes elsewhere, first at $%06X" % (len(diff), diff[0]))
        return 1
    if notes:
        return 1
    print("identical but for the build id and the checksum (%d bytes)" % len(a))
    return 0


if __name__ == "__main__":
    sys.exit(main())
