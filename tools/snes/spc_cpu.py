#!/usr/bin/env python3
"""A small SPC700 CPU model in Python, for the standalone test of the sound
driver's translation (tools/snes/sound_harness.py): the instructions
tools/snes/sound_xlate.py emits, with the SPC700's flags (Sony's manual;
the direct page is page 0, P is never set). No timing, no DSP, no timers:
the I/O registers at $F0-$FF are plain memory. An instruction outside the
subset raises NotImplementedError with its address.

    cpu = Spc(mem)                  # mem: bytearray(0x10000)
    cpu.call(addr, a=.., x=.., y=..)   # runs until that call returns
    cpu.on_store = fn(addr, value)  # every data store (after it is done)
    cpu.on_call = fn(addr, cpu)     # every CALL (before it jumps)
"""
import re

from tools.snes import spc700

N, V, P, B, H, I, Z, C = 0x80, 0x40, 0x20, 0x10, 0x08, 0x04, 0x02, 0x01
RETURN = 0xFFFF     # the return address of Spc.call's frame


def _mode(s):
    if s in ("a", "x", "y", "sp", "psw"):
        return "r"
    if s.startswith("#"):
        return "i"
    if s.startswith("["):
        return "ind"
    if s.startswith("!"):
        return "ax" if "+" in s else "a"
    if s.startswith("$"):
        return "bit" if "." in s else ("dx" if "+" in s else "d")
    return "?"


_LOAD = {"i": 2, "d": 3, "dx": 4, "a": 4, "ax": 5, "ind": 6, "r": 2}
_STORE = {"d": 4, "dx": 5, "a": 5, "ax": 6, "ind": 7}
_RMW = {"r": 2, "d": 4, "dx": 5, "a": 5}


def cost(mnem, args):
    """SPC700 cycles of an instruction (the manual's table, by mnemonic and
    operand kinds; taken branches counted as not taken + 2 by the caller)."""
    if mnem in ("mov", "adc", "sbc", "cmp", "and", "or", "eor"):
        d, s = _mode(args[0]), _mode(args[1])
        if mnem == "mov" and d not in ("r",):
            return 5 if s == "i" else _STORE.get(d, 5)
        if d == "r" and s == "r":
            return 2
        return _LOAD.get(s, 4)
    if mnem in ("inc", "dec", "asl", "lsr", "rol", "ror"):
        return _RMW.get(_mode(args[0]), 5)
    return {"push": 4, "pop": 4, "call": 8, "ret": 5, "jmp": 3, "bra": 4,
            "bbc": 5, "bbs": 5, "set1": 4, "clr1": 4}.get(mnem, 2)


class Spc:
    def __init__(self, mem):
        self.mem = mem
        self.a = self.x = self.y = 0
        self.sp = 0xEF
        self.psw = 0
        self.pc = 0
        self.cache = {}
        self.on_store = None
        self.on_call = None
        self.steps = 0
        self.cycles = 0

    # -- memory --------------------------------------------------------------------
    def rd(self, a):
        return self.mem[a & 0xFFFF]

    def wr(self, a, v):
        a &= 0xFFFF
        self.mem[a] = v & 0xFF
        for pc in (a, a - 1, a - 2):    # (self-modified code: snd_jmp)
            self.cache.pop(pc, None)
        if self.on_store:
            self.on_store(a & 0xFFFF, v & 0xFF)

    def push(self, v):
        self.mem[0x100 + self.sp] = v & 0xFF
        self.sp = (self.sp - 1) & 0xFF

    def pop(self):
        self.sp = (self.sp + 1) & 0xFF
        return self.mem[0x100 + self.sp]

    def nz(self, v):
        v &= 0xFF
        self.psw = (self.psw & ~(N | Z)) | (v & N) | (0 if v else Z)
        return v

    # -- decoding ------------------------------------------------------------------
    def compile(self, pc):
        n, text, _ = spc700.decode(self.mem, pc)
        mnem, _, ops = text.partition(" ")
        ops = ops.replace(" ", "")
        args = ops.split(",") if ops else []
        nxt = (pc + n) & 0xFFFF
        return n, mnem, args, nxt

    def operand(self, s):
        """(kind, address or value) of an operand text."""
        if s in ("a", "x", "y", "sp", "psw", "c"):
            return s, None
        if s.startswith("#"):
            return "imm", int(s[2:], 16)
        m = re.match(r"^\[\$([0-9A-F]+)\]\+y$", s, re.I)
        if m:
            d = int(m.group(1), 16)
            return "mem", ((self.rd(d) | self.rd((d + 1) & 0xFF) << 8) + self.y) & 0xFFFF
        m = re.match(r"^\[\$([0-9A-F]+)\+x\]$", s, re.I)
        if m:
            d = (int(m.group(1), 16) + self.x) & 0xFF
            return "mem", self.rd(d) | self.rd((d + 1) & 0xFF) << 8
        m = re.match(r"^!\$([0-9A-F]+)(\+[xy])?$", s, re.I)
        if m:
            a = int(m.group(1), 16)
            if m.group(2):
                a += self.x if m.group(2)[1] == "x" else self.y
            return "mem", a & 0xFFFF
        m = re.match(r"^\$([0-9A-F]+)(\+[xy])?$", s, re.I)
        if m:
            a = int(m.group(1), 16)
            if m.group(2):
                a = (a + (self.x if m.group(2)[1] == "x" else self.y)) & 0xFF
            return "mem", a
        m = re.match(r"^\$([0-9A-F]+)\.(\d)$", s, re.I)
        if m:
            return "bit", (int(m.group(1), 16), int(m.group(2)))
        raise NotImplementedError(s)

    def get(self, s):
        k, v = self.operand(s)
        if k == "imm":
            return v
        if k == "mem":
            return self.rd(v)
        return getattr(self, k)

    def put(self, s, val):
        k, v = self.operand(s)
        if k == "mem":
            self.wr(v, val)
        else:
            setattr(self, k, val & 0xFF)

    # -- running -------------------------------------------------------------------
    def call(self, addr, a=None, x=None, y=None, limit=1000000):
        """Runs the routine at addr until it returns (RET to Spc.call's frame)."""
        if a is not None:
            self.a = a
        if x is not None:
            self.x = x
        if y is not None:
            self.y = y
        self.push(RETURN >> 8)
        self.push(RETURN & 0xFF)
        self.pc = addr
        for _ in range(limit):
            if self.pc == RETURN:
                return
            self.step()
        raise RuntimeError("no return from $%04X after %d steps" % (addr, limit))

    def branch(self, cond, target):
        if cond:
            self.pc = target
            self.cycles += 2

    def step(self):
        pc = self.pc
        if pc not in self.cache:
            self.cache[pc] = self.compile(pc)
        n, mnem, args, nxt = self.cache[pc]
        self.pc = nxt
        self.steps += 1
        self.cycles += cost(mnem, args)
        f = self.psw
        if mnem == "mov":
            d, s = args
            v = self.get(s)
            if d in ("a", "x", "y"):
                setattr(self, d, v)
                self.nz(v)
            elif d == "sp":
                self.sp = v
            else:
                k, addr = self.operand(d)
                if s in ("a", "x", "y") or k == "mem":
                    self.wr(addr, v)
                else:
                    raise NotImplementedError("mov %s" % args)
        elif mnem in ("adc", "sbc", "cmp"):
            d, s = args
            a = getattr(self, d) if d in ("a", "x", "y") else None
            if a is None:
                raise NotImplementedError("%s %s at $%04X" % (mnem, args, pc))
            b = self.get(s)
            if mnem == "cmp":
                r = a - b
                self.psw = (f & ~C) | (C if r >= 0 else 0)
                self.nz(r)
            else:
                if mnem == "sbc":
                    b ^= 0xFF
                c = f & C
                r = a + b + c
                h = ((a & 0x0F) + (b & 0x0F) + c) > 0x0F
                v = (~(a ^ b) & (a ^ r) & 0x80) != 0
                self.psw = (f & ~(C | V | H)) | (C if r > 0xFF else 0) | (V if v else 0) | (H if h else 0)
                self.a = self.nz(r)
        elif mnem in ("and", "or", "eor"):
            d, s = args
            b = self.get(s)
            a = self.a
            r = a & b if mnem == "and" else a | b if mnem == "or" else a ^ b
            self.a = self.nz(r)
        elif mnem in ("inc", "dec"):
            (d,) = args
            v = (self.get(d) + (1 if mnem == "inc" else -1)) & 0xFF
            self.put(d, v)
            self.nz(v)
        elif mnem in ("asl", "lsr", "rol", "ror"):
            (d,) = args
            v = self.get(d)
            c = f & C
            if mnem == "asl":
                out, r = v >> 7, v << 1
            elif mnem == "rol":
                out, r = v >> 7, v << 1 | c
            elif mnem == "lsr":
                out, r = v & 1, v >> 1
            else:
                out, r = v & 1, v >> 1 | c << 7
            self.psw = (f & ~C) | (C if out else 0)
            r &= 0xFF
            self.put(d, r)
            self.nz(r)
        elif mnem == "push":
            (r,) = args
            self.push(getattr(self, r))
        elif mnem == "pop":
            (r,) = args
            setattr(self, r, self.pop())
        elif mnem == "call":
            target = int(args[0].lstrip("!$"), 16)
            if self.on_call:
                self.on_call(target, self)
            self.push(nxt >> 8)
            self.push(nxt & 0xFF)
            self.pc = target
        elif mnem == "ret":
            lo = self.pop()
            self.pc = lo | self.pop() << 8
        elif mnem == "jmp":
            t = args[0]
            if not t.startswith("["):
                self.pc = int(t.lstrip("!$"), 16)
            else:
                raise NotImplementedError("jmp %s" % t)
        elif mnem in ("bpl", "bmi", "bvc", "bvs", "bcc", "bcs", "bne", "beq", "bra"):
            target = int(args[0][1:], 16)
            cond = {"bpl": not f & N, "bmi": f & N, "bvc": not f & V, "bvs": f & V,
                    "bcc": not f & C, "bcs": f & C, "bne": not f & Z, "beq": f & Z,
                    "bra": True}[mnem]
            self.branch(cond, target)
        elif mnem in ("bbc", "bbs"):
            (d, bit) = self.operand(args[0])[1]
            target = int(args[1][1:], 16)
            on = self.rd(d) >> bit & 1
            self.branch(on if mnem == "bbs" else not on, target)
        elif mnem in ("set1", "clr1"):
            (d, bit) = self.operand(args[0])[1]
            v = self.rd(d)
            self.wr(d, v | 1 << bit if mnem == "set1" else v & ~(1 << bit))
        elif mnem == "clrc":
            self.psw &= ~C
        elif mnem == "setc":
            self.psw |= C
        elif mnem == "clrv":
            self.psw &= ~(V | H)
        elif mnem in ("di", "ei", "nop"):
            pass
        else:
            raise NotImplementedError("%s %s at $%04X" % (mnem, args, pc))
