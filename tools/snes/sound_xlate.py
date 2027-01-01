#!/usr/bin/env python3
"""The NES sound driver (the disassembly's src/bank_1A.asm, bank 26's code)
translated to SPC700 code, instruction by instruction (docs/snes-native.md
6, "the sound driver on the SPC700").

    python3 -m tools.snes.sound_xlate --out build/snes/sound_driver.s

The SPC700 has the 6502's registers, flags and most of its addressing
modes, so most instructions become one SPC700 instruction with the same
effect on A, X, Y, the flags and the memory (Sony syntax, assembled by
tools/snes/spcasm.py with snes/sound/apu.s). Where there is no such
instruction, a short sequence with the same effect:

* `inc`/`dec`/`asl`/`lsr`/`rol`/`ror` abs,X: through A, saved on the stack
  (the flags are the operation's, as on the 6502);
* `pla`: `pop a` and `or a, #0` (the 6502's PLA sets N and Z);
* `jmp (sound_temp)` and `sound_dispatch_jump_table` (the inline jump
  tables after a JSR): written for the SPC700's CALL, which pushes the
  address of the next instruction where JSR pushes the address minus one;
* the APU stores (`apu_sta REG[, x]`, `apu_sty REG`): the register's value
  into the packet and its written bit, and the length-counter and $4015
  rules of the 65816 side (snes/runtime/apu.asm apu_store), inline or by
  a call that keeps every register and the flags;
* the MMC3 map of a channel's data bank in sound_frame (`mmc3_bank_sta
  MMC3_BANK_DATA`): `snd_map`, which selects the channel bank's place in
  ARAM for the stream reads; the bank select store is dropped and
  bank_select_copy's goes to snd_sel (the 65816 keeps the NES-visible side,
  told whether the run stored it: apu_build.py TICK, docs);
* `lda (sound_stream),y`: through `snd_xs`, the stream pointer as an ARAM
  address (sound_stream itself keeps the NES address: its stores also
  write snd_xs, the high byte through the bank's offset).

Addresses: the driver's zero page ($D0-$DA) and page 1 ($0100-$01AD) are
the same in ARAM; $07C0-$07FB at SND_RAM7; game_paused ($45) at snd_paused
(sent with each tick); bank $1A's data (from note_periods_low) at its NES
address; the channel banks' data where the ARAM layout puts them
(snd_bank_delta, by bank).

Branches whose target is out of the SPC700's range (the code is longer
than the 6502's) become the opposite branch over a JMP.
"""
import argparse
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, ROOT)

from tools.snes import disasm  # noqa: E402

FIRST = "sound_start"           # the code: from here ...
END = "note_periods_low"        # ... up to the data
SKIP = ("sound_dispatch_jump_table",)   # written by hand (HAND below)

SND_RAM7 = 0x0EA0               # ARAM of $07C0-$07FB
DP = {                          # the SPC700 direct page of the driver's extra state
    "snd_paused": 0xE2,         # game_paused, from the tick
    "snd_delta": 0xE3,          # the mapped bank's high-byte offset (snd_map)
    "snd_xs": 0xE4,             # word: sound_stream as an ARAM address
    "snd_apu_en": 0xE6,         # the last $4015 & $0F (apu_store's apu_enabled)
    "snd_bank": 0xE7,           # the last bank mapped (snd_map)
    "snd_sel": 0xE8,            # sound_frame's store of $46 to bank_select_copy, this run (the tick)
}
MASK = (0x24, 0x25, 0x26)       # apu.s MASK0-2 (pkt+20..22)
PKT = 0x10                      # apu.s pkt
ACTIVE = 0x27

BRANCH = {"bpl": "bmi", "bmi": "bpl", "bvc": "bvs", "bvs": "bvc", "bcc": "bcs",
          "bcs": "bcc", "bne": "beq", "beq": "bne"}
ALU = {"lda": "mov a,", "and": "and a,", "ora": "or a,", "eor": "eor a,",
       "adc": "adc a,", "sbc": "sbc a,", "cmp": "cmp a,"}
RMW = ("inc", "dec", "asl", "lsr", "rol", "ror")
IMPLIED = {"clc": "clrc", "sec": "setc", "clv": "clrv", "sei": "di", "cli": "ei",
           "tax": "mov x, a", "tay": "mov y, a", "txa": "mov a, x", "tya": "mov a, y",
           "inx": "inc x", "iny": "inc y", "dex": "dec x", "dey": "dec y",
           "rts": "ret", "pha": "push a", "nop": "nop",
           "tsx": "mov x, sp", "txs": "mov sp, x"}

HAND = """\
; sound_dispatch_jump_table (by hand): A = the index into the .word table
; after the CALL; X and Y kept; jumps to the entry with A its high byte and
; the flags of the load of Y, as the 6502 code leaves them
sound_dispatch_jump_table:
\tmov sound_save_x, x
\tmov sound_save_y, y
\tasl a
\tmov y, a                ; (the 6502's INY: JSR pushes the address - 1)
\tpop a
\tmov sound_temp, a
\tpop a
\tmov sound_temp+1, a
\tmov a, [sound_temp]+y
\tmov x, a
\tinc y
\tmov a, [sound_temp]+y
\tmov sound_temp+1, a
\tmov sound_temp, x
\tmov !snd_jmp+1, x
\tmov !snd_jmp+2, a
\tmov x, sound_save_x
\tmov y, sound_save_y
snd_jmp:
\tjmp !$0000             ; (its address written above: jmp (sound_temp))
"""


class XlateError(Exception):
    pass


def symbols():
    """The disassembly's constants and RAM names: name -> value."""
    out = {}
    for f in ("ram.inc", "nes.inc"):
        for line in open(os.path.join(disasm.SRC, f)):
            m = re.match(r"^\s*([A-Za-z_]\w*)\s*=\s*\$([0-9A-Fa-f]+)", line)
            if m:
                out[m.group(1)] = int(m.group(2), 16)
    return out


def label_banks():
    """Global label -> the 8 KB bank of the file that defines it."""
    out = {}
    for f in os.listdir(disasm.SRC):
        m = re.match(r"bank_([0-9A-F]{2})\.asm$", f)
        if not m:
            continue
        for line in open(os.path.join(disasm.SRC, f)):
            m2 = re.match(r"^([A-Za-z_]\w*):", line)
            if m2:
                out[m2.group(1)] = int(m.group(1), 16)
    return out


_LABELS = {}


def data_labels(path=None):
    """The NES addresses of bank $1A's labels: from the NES build's debug
    information (tools/snes/nesdbg.py), or an ld65 -Ln file."""
    if path:
        out = {}
        for line in open(path):
            p = line.split()
            if len(p) >= 3 and p[0] == "al" and not p[2].startswith(".@"):
                a = int(p[1], 16)
                if 0xA000 <= a <= 0xBFFF:
                    out[p[2].lstrip(".")] = a
        return out
    if not _LABELS:
        from tools.snes import nesdbg
        for name, off in nesdbg.load().symbols.items():
            if off >> 13 == 0x1A:
                _LABELS[name] = 0xA000 + (off & 0x1FFF)
    return dict(_LABELS)


def read_source(defines):
    """[(lineno, text)] of bank_1A.asm from FIRST to END, comments off, the
    .ifdef blocks resolved."""
    path = os.path.join(disasm.SRC, "bank_1A.asm")
    out, on, stack, started = [], True, [], False
    for n, raw in enumerate(open(path), 1):
        line = raw.split(";")[0].rstrip()
        s = line.strip()
        if s.startswith(FIRST + ":"):
            started = True
        if s.startswith(END + ":"):
            break
        if not started:
            continue
        if s.startswith(".ifdef") or s.startswith(".ifndef"):
            name = s.split()[1]
            cond = (name in defines) == s.startswith(".ifdef")
            stack.append((on, cond))
            on = on and cond
            continue
        if s == ".else":
            outer, cond = stack[-1]
            on = outer and not cond
            continue
        if s == ".endif":
            on = stack.pop()[0]
            continue
        if on and s and not s.startswith(".assert"):
            out.append((n, s))
    return out


class Translator:
    def __init__(self, lbl=None, defines=()):
        self.sym = symbols()
        self.banks = label_banks()
        self.data = data_labels(lbl)
        self.src = read_source(set(defines))
        self.code_labels = set()
        glob = None
        for _, s in self.src:
            m = re.match(r"^(@?\w+):", s)
            if m:
                name = m.group(1)
                if name.startswith("@"):
                    self.code_labels.add(glob + "__" + name[1:])
                else:
                    glob = name
                    self.code_labels.add(name)
        self.long = set()           # source lines whose branch needs a JMP

    # -- operands ----------------------------------------------------------------
    def value(self, expr, glob):
        """An expression's value: an int (RAM, constants, data), or a code
        label's SPC name (str) with an offset."""
        expr = expr.replace(" ", "")
        m = re.match(r"^<\.bank\((\w+)\)$", expr)
        if m:
            return self.banks[m.group(1)]
        total, label = 0, None
        for sign, term in re.findall(r"([-+]?)(@?\w+|\$[0-9A-Fa-f]+)", expr):
            if term.startswith("$"):
                v = int(term[1:], 16)
            elif term.isdigit():
                v = int(term)
            elif term.startswith("@") or term in self.code_labels:
                name = glob + "__" + term[1:] if term.startswith("@") else term
                if name not in self.code_labels:
                    raise XlateError("unknown local label %s" % term)
                if label or sign == "-":
                    raise XlateError("label arithmetic: %s" % expr)
                label = name
                continue
            elif term in self.sym:
                v = self.sym[term]
            elif term in self.data:
                v = self.data[term]
            else:
                raise XlateError("unknown symbol %s" % term)
            total += -v if sign == "-" else v
        if label:
            return label + ("+%d" % total if total else "")
        return total

    @staticmethod
    def aram(a):
        """The ARAM address of a NES address the driver uses as data."""
        if a < 0x100:
            if 0xD0 <= a <= 0xDF:               # (sound_channel_flags: $DA-$DF)
                return a
            if a == 0x45:                       # game_paused
                return DP["snd_paused"]
            raise XlateError("zero page $%02X" % a)
        if 0x100 <= a <= 0x1AD:
            return a
        if 0x7C0 <= a <= 0x7FB:
            return SND_RAM7 + a - 0x7C0
        if 0xA000 <= a <= 0xBFFF:
            return a                            # bank $1A's data, at its NES address
        raise XlateError("address $%04X" % a)

    # -- instructions ---------------------------------------------------------------
    def operand(self, text, glob):
        """(mode, value) of a 6502 operand: imp, acc, imm, zp, abs, zpx, absx,
        zpy, absy, izy, label (a code label: jmp/jsr/branches)."""
        t = text.replace(" ", "")
        if t == "":
            return "imp", None
        if t.lower() == "a":
            return "acc", None
        if t.startswith("#"):
            return "imm", self.value(t[1:], glob)
        m = re.match(r"^\((\w+)\),y$", t, re.I)
        if m:
            return "izy", self.value(m.group(1), glob)
        m = re.match(r"^\((\w+)\)$", t)
        if m:
            return "ind", self.value(m.group(1), glob)
        idx = ""
        m = re.match(r"^(.*),([xy])$", t, re.I)
        if m:
            t, idx = m.group(1), m.group(2).lower()
        v = self.value(t, glob)
        if isinstance(v, str):
            if idx:
                return "label" + idx, v
            return "label", v
        base = "zp" if v < 0x100 else "abs"
        return base + idx, v

    def ea(self, mode, v):
        """The SPC700 operand text of a memory operand."""
        a = self.aram(v)
        if mode in ("zp", "zpx", "zpy"):
            if a >= 0x100:
                raise XlateError("zero page operand at $%04X" % a)
            return {"zp": "$%02X" % a, "zpx": "$%02X+x" % a, "zpy": "$%02X+y" % a}[mode]
        return {"abs": "!$%04X" % a, "absx": "!$%04X+x" % a, "absy": "!$%04X+y" % a}[mode]

    def insn(self, mnem, opnd, glob, n):
        """[SPC700 lines] of one 6502 instruction (source line n)."""
        mode, v = self.operand(opnd, glob)
        if mnem in BRANCH:
            if n in self.long:
                skip = "xl_%d" % n
                return ["%s %s" % (BRANCH[mnem], skip), "jmp !%s" % v, "%s:" % skip]
            return ["%s %s" % (mnem, v)]
        if mnem == "jmp":
            if mode == "ind":
                raise XlateError("jmp (ind) outside sound_dispatch_jump_table")
            return ["jmp !%s" % v]
        if mnem == "jsr":
            return ["call !%s" % v]
        if mnem in IMPLIED and mode == "imp":
            return [IMPLIED[mnem]]
        if mnem == "pla":
            return ["pop a", "or a, #$00"]
        if mnem in ALU:
            op = ALU[mnem]
            if mode == "imm":
                return ["%s #$%02X" % (op, v & 0xFF)]
            if mode == "labelx" or mode == "label":
                return ["%s !%s%s" % (op, v, "+x" if mode == "labelx" else "")]
            if mode == "izy":
                if v == self.sym["sound_stream"]:
                    if mnem != "lda":
                        raise XlateError("%s (sound_stream),y" % mnem)
                    return ["mov a, [snd_xs]+y"]
                return ["%s [$%02X]+y" % (op, self.aram(v))]
            if mode == "zpy":
                mode, v = "absy", v
            return ["%s %s" % (op, self.ea(mode, v))]
        if mnem in ("sta", "stx", "sty"):
            r = mnem[2]
            if mode == "zpy" and r == "a":
                mode = "absy"
            if v == self.sym.get("bank_select_copy"):
                return ["mov snd_sel, %s" % r]         # (the 65816's, told after the run: the tick)
            if isinstance(v, int) and 0x4000 <= v <= 0x4017:
                raise XlateError("plain store to the APU")
            out = []
            if r == "a":
                out.append("mov %s, a" % self.ea(mode, v))
            else:
                if mode not in ("zp", "abs", "zpx", "zpy"):
                    raise XlateError("%s %s" % (mnem, opnd))
                out.append("mov %s, %s" % (self.ea(mode, v), r))
            ss = self.sym["sound_stream"]
            if v == ss:
                if r != "a" or mode != "zp":
                    raise XlateError("sound_stream store")
                out.append("mov snd_xs, a")
            elif v == ss + 1:
                if r != "a" or mode != "zp":
                    raise XlateError("sound_stream store")
                out.append("call !snd_xs_hi")
            return out
        if mnem in ("ldx", "ldy"):
            r = mnem[2]
            if mode == "imm":
                return ["mov %s, #$%02X" % (r, v & 0xFF)]
            if mode in ("zp", "abs"):
                return ["mov %s, %s" % (r, self.ea(mode, v))]
            if r == "x" and mode == "zpy" or r == "y" and mode == "zpx":
                return ["mov %s, %s" % (r, self.ea(mode, v))]
            raise XlateError("%s %s" % (mnem, opnd))
        if mnem in ("cpx", "cpy"):
            r = mnem[2]
            if mode == "imm":
                return ["cmp %s, #$%02X" % (r, v & 0xFF)]
            if mode in ("zp", "abs"):
                return ["cmp %s, %s" % (r, self.ea(mode, v))]
            raise XlateError("%s %s" % (mnem, opnd))
        if mnem in RMW:
            if mode == "acc":
                if mnem in ("inc", "dec"):
                    raise XlateError("inc a")
                return ["%s a" % mnem]
            if mode in ("zp", "zpx", "abs"):
                return ["%s %s" % (mnem, self.ea(mode, v))]
            if mode == "absx":
                e = self.ea(mode, v)
                return ["push a", "mov a, %s" % e, "%s a" % mnem, "mov %s, a" % e, "pop a"]
            raise XlateError("%s %s" % (mnem, opnd))
        if mnem in ("apu_sta", "apu_sty"):
            return self.apu(mnem[-1], mode, v)
        if mnem == "mmc3_bank_sta":
            if v == self.sym["MMC3_BANK_SELECT"]:
                return []
            if v == self.sym["MMC3_BANK_DATA"]:
                return ["call !snd_map"]
        raise XlateError("%s %s" % (mnem, opnd))

    def apu(self, r, mode, v):
        n = v - 0x4000
        if mode == "abs":
            if n == 0x15:
                if r != "a":
                    raise XlateError("sty $4015")
                return ["call !snd_w4015"]
            if not 0 <= n < 0x14:
                raise XlateError("APU store $%04X" % v)
            out = ["mov $%02X, %s" % (PKT + n, r),
                   "set1 $%02X.%d" % (MASK[n >> 3], n & 7)]
            if n & 3 == 3 and n < 0x10:
                skip = "xa_%d" % self.serial()
                out += ["bbc snd_apu_en.%d, %s" % (n >> 2, skip),
                        "set1 $%02X.%d" % (ACTIVE, n >> 2), "%s:" % skip]
            return out
        if mode == "absx" and r == "a" and 0 <= n < 4:
            return ["call !snd_wx%d" % n]
        raise XlateError("apu store %s %s" % (mode, v))

    _serial = 0

    def serial(self):
        Translator._serial += 1
        return Translator._serial

    # -- data ------------------------------------------------------------------------
    def directive(self, s, glob):
        word, _, rest = s.partition(" ")
        args = [a.strip() for a in rest.split(",")]
        if word == ".byte":
            return [".byte " + ", ".join("$%02X" % (self.value(a, glob) & 0xFF) for a in args)]
        if word in (".addr", ".word"):
            out = []
            for a in args:
                v = self.value(a, glob)
                out.append(".word %s" % (v if isinstance(v, str) else "$%04X" % v))
            return out
        raise XlateError("directive %s" % s)

    def translate(self):
        lines, glob, skipping = [], None, False
        Translator._serial = 0
        for n, s in self.src:
            m = re.match(r"^(@?\w+):\s*(.*)$", s)
            if m:
                name = m.group(1)
                if not name.startswith("@"):
                    glob = name
                    skipping = name in SKIP
                    if skipping:
                        lines.append((n, HAND.rstrip("\n").split("\n")))
                        continue
                if skipping:
                    continue
                lines.append((n, ["%s:" % (glob + "__" + name[1:] if name.startswith("@") else name)]))
                s = m.group(2)
                if not s:
                    continue
            if skipping:
                continue
            try:
                if s.startswith("."):
                    out = self.directive(s, glob)
                else:
                    mnem, _, opnd = s.partition(" ")
                    out = self.insn(mnem.lower(), opnd.strip(), glob, n)
            except (XlateError, KeyError) as e:
                raise XlateError("bank_1A.asm:%d: %s: %s" % (n, s, e))
            lines.append((n, out))
        return lines

    def text(self):
        out = ["; The NES sound driver (the disassembly's src/bank_1A.asm, %s up to" % FIRST,
               "; %s) in SPC700 code: generated by tools/snes/sound_xlate.py" % END,
               "; (do not edit). Each 6502 line's translation follows its line number.", ""]
        for name, a in DP.items():
            out.append("%s = $%02X" % (name, a))
        for name, a in sorted(self.sym.items()):
            if 0xD0 <= a <= 0xDA and name.startswith("sound_"):
                out.append("%s = $%02X" % (name, a))
        out.append("SND_RAM7 = $%04X" % SND_RAM7)
        out.append("")
        for n, block in self.translate():
            for i, t in enumerate(block):
                if t.endswith(":") or t.startswith(";") or "\n" in t:
                    out.append(t)
                else:
                    out.append("\t%s%s" % (t, "\t\t; %d" % n if i == 0 else ""))
        return "\n".join(out) + "\n"


SUPPORT = """
; --- the driver's support routines (tools/snes/sound_xlate.py) ------------------
; snd_xs_hi: A = sound_stream's new high byte: snd_xs+1 its ARAM page (the
; mapped bank's offset for $C000-$DFFF; bank $1A's data where it is). A and
; the flags kept
snd_xs_hi:
\tpush psw
\tpush a
\tcmp a, #$C0
\tbcc snd_xs_hi_id
\tclrc
\tadc a, snd_delta
snd_xs_hi_id:
\tmov snd_xs+1, a
\tpop a
\tpop psw
\tret

; snd_map: A = the bank sound_frame maps at $C000 for a channel. Every
; register and the flags kept
snd_map:
\tpush psw
\tpush a
\tpush x
\tmov snd_bank, a
\tand a, #$1F
\tmov x, a
\tmov a, !snd_bank_delta+x
\tmov snd_delta, a
\tpop x
\tpop a
\tpop psw
\tret

; snd_w4015: A = the $4015 value (apu_store's rules: the enabled channels,
; their running length counters, the DMC command). Every register and the
; flags kept
snd_w4015:
\tpush psw
\tpush a
\tmov $25, a            ; (placeholder, overwritten below)
\tpop a
\tpush a
\tand a, #$0F
\tmov snd_apu_en, a
\tand a, $27
\tmov $27, a
\tpop a
\tpush a
\tand a, #$10
\tbeq snd_w4015_stop
\tmov a, $28
\tand a, #$01
\tbeq snd_w4015_start
\tmov $28, #3
\tbra snd_w4015_done
snd_w4015_start:
\tmov $28, #2
\tbra snd_w4015_done
snd_w4015_stop:
\tmov $28, #1
snd_w4015_done:
\tpop a
\tpop psw
\tret
"""


def support():
    """The support routines; snd_w4015 without its placeholder line (kept
    for the reader: $4015 is not a register of the packet)."""
    text = SUPPORT.replace("\tmov $25, a            ; (placeholder, overwritten below)\n\tpop a\n\tpush a\n", "")
    for n in range(4):
        # snd_wxN: apu_sta $4000+N,x: the register, its written bit, a length load's running bit
        text += """
; snd_wx{n}: apu_sta ${a:04X},x (X = the channel's register offset: 0, 4, 8, $C)
snd_wx{n}:
\tpush psw
\tpush a
\tmov ${p:02X}+x, a
\tpush y
\tmov a, !snd_wbyte+{n}+x
\tmov y, a
\tmov a, !snd_wbit+{n}+x
\tor a, !$0024+y
\tmov !$0024+y, a
""".format(n=n, a=0x4000 + n, p=PKT + n)
        if n == 3:
            text += """\tmov a, !snd_lbit+x
\tand a, snd_apu_en
\tor a, $27
\tmov $27, a
"""
        text += "\tpop y\n\tpop a\n\tpop psw\n\tret\n"
    text += "\nsnd_wbyte:\n\t.byte " + ", ".join("$%02X" % (r >> 3) for r in range(0x14)) + "\n"
    text += "snd_wbit:\n\t.byte " + ", ".join("$%02X" % (1 << (r & 7)) for r in range(0x14)) + "\n"
    # snd_lbit+x for x = 0, 4, 8, $C (the length load of $4003+x)
    text += "snd_lbit:\n\t.byte " + ", ".join("$%02X" % ((1 << (x >> 2)) if x % 4 == 0 and x < 0x10 else 0)
                                           for x in range(0x10)) + "\n"
    return text


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--lbl", help="an ld65 -Ln file for bank $1A's labels (default: the NES build's)")
    ap.add_argument("--define", action="append", default=[], help="a .ifdef symbol (VERIFY)")
    ap.add_argument("--out", required=True)
    a = ap.parse_args(argv)
    t = Translator(a.lbl, a.define)
    with open(a.out, "w") as f:
        f.write(t.text())
        f.write(support())



def source(t, head="", tail=""):
    return head + t.text() + support() + tail


def assemble(path, t, head="", tail=""):
    """Writes head + the driver + tail to path and assembles it, turning the
    branches the SPC700 cannot reach into long ones until it assembles.
    (at, code, labels)."""
    from tools.snes import spcasm
    for _ in range(64):
        text = source(t, head, tail)
        with open(path, "w") as f:
            f.write(text)
        labels = {}
        try:
            at, code = spcasm.assemble(path, labels=labels)
            return at, code, labels
        except spcasm.AsmError as e:
            m = re.search(r"%s:(\d+): .*branch out of range" % re.escape(path), str(e))
            if not m:
                raise
            line = text.split("\n")[int(m.group(1)) - 1]
            m2 = re.search(r";\s*(\d+)\s*$", line)
            if not m2 or int(m2.group(1)) in t.long:
                raise
            t.long.add(int(m2.group(1)))
    raise XlateError("long branches: no fixed point")


if __name__ == "__main__":
    main(sys.argv[1:])
