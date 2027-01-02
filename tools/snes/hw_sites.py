#!/usr/bin/env python3
"""Every NES hardware access in src/, with the src/hw.inc macro the SNES
port proposes for it (docs/snes-port.md 4.1; the plan for the hw.inc pass,
not applied yet). Regenerate before applying: line numbers move with every
rename.

    python3 -m tools.snes.hw_sites                 markdown table to stdout
    python3 -m tools.snes.hw_sites --out FILE
    python3 -m tools.snes.hw_sites --watch         also run the game with the
                                                   core's write watch and list
                                                   writers the scan missed

Static scan: every instruction whose operand is a register of src/nes.inc
(PPU, APU, joypads, MMC3), plain or indexed, outside the data. Each site
gets:

  * the routine it is in (the last label at column 0 before it, not
    counting loc_ labels), and
    whether that routine is replaced whole under `.ifdef SNES` (REPLACED);
  * the proposed macro: `<class>_<mnemonic> REGISTER[, index]`, the class
    from the register: ppu, oamdma, apu, joy, mmc3_bank, mmc3_mirroring,
    mmc3_irq. In the NES build every macro is the same one instruction
    (byte-identical); under -D SNES the class decides what it becomes
    (a shadow store, a capture for the IRQ replay, a JSL into the runtime).

--watch (needs the ROM and the Mesen core) assembles src/ with debug info
(ca65 -g, ld65 --dbgfile) to map PRG offsets to file:line, plays the
attract mode and the first 3000 game frames of a few plays with the write
watch on $2000-$2007, $4000-$4017 and $8000-$FFFF, and checks that every
writer is a site of the scan (an indirect store to a register, or a
register written through a pointer, would show up here). Reads cannot be
watched; the scan is the only source for them.
"""
import argparse
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, ROOT)

from tools.snes import disasm  # noqa: E402

SRC = disasm.SRC                # the disassembly's src/ (tools/snes/disasm.py)
STUBS = os.path.join(disasm.INCLUDE, "hw_stubs.inc")

CLASSES = [
    ("ppu", ("PPUCTRL", "PPUMASK", "PPUSTATUS", "OAMADDR", "OAMDATA", "PPUSCROLL", "PPUADDR", "PPUDATA")),
    ("oamdma", ("OAMDMA",)),
    ("joy", ("JOY1", "JOY2")),
    ("mmc3_bank", ("MMC3_BANK_SELECT", "MMC3_BANK_DATA")),
    ("mmc3_mirroring", ("MMC3_MIRRORING", "MMC3_PRG_RAM_PROTECT")),
    ("mmc3_irq", ("MMC3_IRQ_LATCH", "MMC3_IRQ_RELOAD", "MMC3_IRQ_DISABLE", "MMC3_IRQ_ENABLE")),
]
APU_PREFIX = ("SQ1_", "SQ2_", "TRI_", "NOISE_", "DMC_", "SND_CHN", "APU_UNUSED_")
# Routines the design replaces whole under .ifdef SNES (docs/snes-port.md 4.1)
REPLACED = {"read_joypads", "push_bank_pair", "map_bank_pair", "pop_bank_pair",
            "push_bank_a000", "map_bank_a000", "pop_bank_a000", "sub_1E8763",
            "flush_ppu_queue"}
LABEL = re.compile(r"^([A-Za-z_@][\w@]*):")
INSN = re.compile(r"^\s+([a-z]{3})\s+([A-Z][A-Z0-9_]*)\s*(,\s*[xyXY])?\s*(;.*)?$")
# a site already through its src/hw.inc macro
MACRO = re.compile(r"^\s+(ppu|oamdma|apu|joy|mmc3_bank|mmc3_mirroring|mmc3_irq)_([a-z]{3})\s+"
                   r"([A-Z][A-Z0-9_]*)\s*(,\s*[xyXY])?\s*(;.*)?$")
WATCH = [(0x2000, 8), (0x4000, 0x18), (0x8000, 0x8000)]


def reg_class(name):
    for cls, names in CLASSES:
        if name in names:
            return cls
    if name.startswith(APU_PREFIX):
        return "apu"
    return None


applied = set()     # sites already written as their macro


def scan():
    """[(file, line, routine, mnemonic, register, index, class)]"""
    sites = []
    applied.clear()
    for fn in sorted(os.listdir(SRC)):
        if not fn.endswith(".asm"):
            continue
        routine = None
        with open(os.path.join(SRC, fn)) as f:
            for n, line in enumerate(f, 1):
                m = LABEL.match(line)
                if m and not m.group(1).startswith(("@", "loc_")):
                    routine = m.group(1)
                m = INSN.match(line)
                if not m:
                    mm = MACRO.match(line)
                    if mm:
                        index = mm.group(4).replace(" ", "").lstrip(",").lower() if mm.group(4) else ""
                        sites.append(("src/" + fn, n, routine, mm.group(2), mm.group(3), index,
                                      mm.group(1)))
                        applied.add(("src/" + fn, n))
                    continue
                cls = reg_class(m.group(2))
                if cls is None or m.group(2) == "BANK_NUMBER_A000":
                    continue
                index = m.group(3).replace(" ", "").lstrip(",").lower() if m.group(3) else ""
                sites.append(("src/" + fn, n, routine, m.group(1), m.group(2), index, cls))
    return sites


PPU_REGS = {"PPUCTRL": 0x2000, "PPUMASK": 0x2001, "PPUSTATUS": 0x2002, "OAMADDR": 0x2003,
            "OAMDATA": 0x2004, "PPUSCROLL": 0x2005, "PPUADDR": 0x2006, "PPUDATA": 0x2007}
IRQ_REGS = {"MMC3_IRQ_LATCH": 0xC000, "MMC3_IRQ_RELOAD": 0xC001, "MMC3_IRQ_DISABLE": 0xE000,
            "MMC3_IRQ_ENABLE": 0xE001}


def entry_name(site):
    """The runtime entry point a site calls in the SNES build (src/hw.inc),
    without its rt_ prefix; None for the joypads, $A001 and the sound driver's
    APU stores (bank $1A: it runs on the SPC700) (no call)."""
    path, _, _, op, reg, index, cls = site
    if cls == "ppu":
        a = PPU_REGS[reg]
        if op == "lda":
            return "ppu_read_%04X" % a
        if op == "ldy":
            return "ppu_read_%04X_y" % a
        return "ppu_write_%04X" % a if op == "sta" else "ppu_write_%04X_%s" % (a, op[2])
    if cls == "oamdma":
        return "oam_dma_y"
    if cls == "apu":
        if path.endswith("bank_1A.asm"):
            return None
        v = int(re.search(r"^%s\s*=\s*\$([0-9A-F]+)" % reg,
                          open(os.path.join(SRC, "nes.inc")).read(), re.M).group(1), 16) - 0x4000
        if op == "sta":
            return ("apu_x%02x" if index else "apu_w%02x") % v
        return "apu_w%02x_y" % v
    if cls == "mmc3_bank":
        base = "mmc3_select" if reg == "MMC3_BANK_SELECT" else "mmc3_data"
        return base if op == "sta" else base + "_" + op[2]
    if cls == "mmc3_mirroring":
        if reg != "MMC3_MIRRORING":
            return None
        return "mmc3_mirror" if op == "sta" else "mmc3_mirror_y"
    if cls == "mmc3_irq":
        v = IRQ_REGS[reg]
        if op == "sta":
            return ("mmc3_irq_%04X_plus_y" if index else "mmc3_irq_%04X") % v
        return "mmc3_irq_%04X_y" % v
    return None


def stubs_text(sites):
    names = sorted({n for n in map(entry_name, sites) if n and not n.startswith("mmc3_select")})
    out = ["; hw_stubs.inc -- the SNES build's stubs of snes/include/hw.inc (in bank 31, so in every",
           "; view): one per runtime entry point the game calls. Generated from the",
           "; sites (python3 -m tools.snes.hw_sites --stubs); included by bank_1F.asm",
           "; (snes/patches/bank_1F.asm.patch).", ""]
    def kind(n):
        if n.startswith("ppu_read_"):
            return "HW_STUB_READ_Y" if n.endswith("_y") else "HW_STUB_READ"
        if n.startswith("mmc3_data") or re.match(r"ppu_write_200[56]", n):
            return "HW_STUB_SITE_CHR"
        if re.fullmatch(r"mmc3_irq_(C000|C001|E000|E001)", n):
            return "HW_STUB_IRQ"
        if re.match(r"ppu_write_200[0156]|mmc3_mirror", n):
            return "HW_STUB_SITE"
        return "HW_STUB"
    out += ['    %-15s "%s"' % (kind(n), n) for n in names]
    out += ["    HW_JOY_STUBS"]
    return "\n".join(out) + "\n"


def macro(site):
    _, _, _, op, reg, index, cls = site
    return "%s_%s %s%s" % (cls, op, reg, (", " + index) if index else "")


def render(sites, missed=None):
    out = ["# NES hardware accesses in src/ and their src/hw.inc macros",
           "",
           "Generated by `python3 -m tools.snes.hw_sites` (see its docstring); the",
           "plan for the SNES port's `src/hw.inc` pass (docs/snes-port.md 4.1), not",
           "applied yet. Regenerate before applying: line numbers move with renames.",
           "REPLACED: the routine is replaced whole under `.ifdef SNES`; its sites",
           "need no macro.",
           ""]
    by_cls = {}
    for s in sites:
        by_cls.setdefault(s[6], []).append(s)
    files = {}
    for s in sites:
        files[s[0]] = files.get(s[0], 0) + 1
    out.append("%d sites: %s; in %s." % (
        len(sites), ", ".join("%s %d" % (c, len(v)) for c, v in sorted(by_cls.items())),
        ", ".join("%s %d" % (f, n) for f, n in sorted(files.items()))))
    rep = [s for s in sites if s[2] in REPLACED]
    out.append("%d written as their macro (src/hw.inc), %d not yet." % (
        sum(1 for x in sites if (x[0], x[1]) in applied),
        sum(1 for x in sites if (x[0], x[1]) not in applied)))
    out.append("%d of them in replaced routines (%s)." % (
        len(rep), ", ".join(sorted({s[2] for s in rep}))))
    out.append("")
    if missed is not None:
        if missed:
            out.append("Writers seen by the write watch that the scan does not list:")
            out += ["* %s" % m for m in missed]
        else:
            out.append("The write watch (attract mode and plays) saw no writer outside these sites.")
        out.append("")
    out += ["| site | routine | instruction | macro |", "|---|---|---|---|"]
    for s in sites:
        out.append("| %s:%d | `%s`%s | `%s %s%s` | `%s` |" % (
            s[0], s[1], s[2], " REPLACED" if s[2] in REPLACED else "", s[3], s[4],
            (", " + s[5]) if s[5] else "", macro(s)))
    return "\n".join(out) + "\n"


def watch_writers(rom):
    from tools.emu import plays, retro
    writers = {}
    runs = [("attract", None)] + [(p, plays.PLAYS[p]) for p in ("stage1", "stage2_2p", "stage3", "stage8")]
    for name, play in runs:
        c = retro.Console(rom)
        for addr, n in WATCH:
            c.watch(addr, n)

        def drain(c):
            for pc, loc, addr, value, frame, dummy in c.watch_log():
                if not dummy:
                    writers.setdefault(loc, set()).add(addr)

        if play is None:
            for _ in range(30):
                c.run(100)
                drain(c)
        else:
            p = plays.Play(play.name, play.stage, 3000, play.seed, players=play.players,
                           menu=play.menu, aim=play.aim, scroll=play.scroll)
            for _ in plays.run(c, p, every=50, on_frame=None):
                drain(c)
        drain(c)
        c.close()
    return writers


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out")
    ap.add_argument("--watch", action="store_true")
    ap.add_argument("--rom")
    ap.add_argument("--stubs", action="store_true", help="rewrite snes/include/hw_stubs.inc")
    args = ap.parse_args(argv)
    sites = scan()
    if args.stubs:
        with open(STUBS, "w") as f:
            f.write(stubs_text(sites))
        return 0
    missed = None
    if args.watch:
        from tools.emu.rom import rom_path
        from tools.snes import nesdbg
        lm = nesdbg.load().lines
        known = {(f, n) for f, n, *_ in sites}
        missed = []
        writers = watch_writers(rom_path(args.rom))
        print("write watch: %d writing instructions, %d of them sites of the scan" % (
            len(writers), sum(1 for loc in writers if lm.get(loc & 0xFFFFFF) in known)),
            file=sys.stderr)
        for loc, addrs in sorted(writers.items()):
            off = loc & 0xFFFFFF
            where = lm.get(off) if not loc & 0x01000000 else None
            if where not in known:
                missed.append("%s (PRG $%05X) writes %s" % (
                    "%s:%d" % where if where else "?", off,
                    " ".join("$%04X" % a for a in sorted(addrs))))
    text = render(sites, missed)
    if args.out:
        with open(args.out, "w") as f:
            f.write(text)
    else:
        sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
