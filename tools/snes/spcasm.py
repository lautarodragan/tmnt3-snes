#!/usr/bin/env python3
"""A small SPC700 assembler, for the SNES port's sound program
(snes/sound/apu.s; docs/snes-port.md 3.7).

Copied from the contra3 disassembly (same owner: github.com/lautarodragan/
contra3-disassembly, tools/spcasm.py) with its sequence include (.incseq)
and its driver-to-text converter removed; tools/snes/spc700.py is its
opcode table, copied unchanged.

It assembles the syntax that tools/spc700.py prints (Sony's: `mov a, $12`,
`mov a, !$1234+x`, `mov $12, #$34`, `bbs $12.3, label`, `mov1 c, $1234.5`),
one statement per line, `;` comments:

    label:                     a label (letters, digits, `_`)
    name = EXPR                a constant
    .org $0896 [, "why"]       zeros up to that address (an error if the
                               bytes before it already go past it, which
                               says why if given)
    .byte EXPR, ...            bytes;  .word EXPR, ...  little-endian words
    .zero N                    N zeros

An expression is terms joined by `+` and `-`: `$hex`, decimal, `%binary`,
a label or constant, `*` (the address of the statement); `<EXPR` and
`>EXPR` are its low and high byte. Direct page and absolute operands are
told apart by the syntax (`!` for absolute), so an instruction's size never
depends on a label, and the source is assembled in two passes.

    python3 -m tools.snes.spcasm build SRC OUT        assemble SRC to the binary OUT
    python3 -m tools.snes.spcasm space SRC            the room (zeros) before each .org
                                                 that has some or says why
"""
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import spc700  # noqa: E402

REGISTERS = {"a", "x", "y", "ya", "sp", "psw", "c"}
_TERM = r"(?:\$[0-9A-Fa-f]+|%[01]+|\d+|[A-Za-z_]\w*|\*)"
EXPR = r"[<>]?%s(?:\s*[-+]\s*%s)*" % (_TERM, _TERM)


class AsmError(Exception):
    pass


class _NoMatch(Exception):
    pass


# -- the instruction templates -----------------------------------------------
#
# Every opcode of tools/spc700.py's table becomes a regex over the operand
# text (spaces removed) and the list of fields it encodes, in byte order.

def _template(text):
    """(mnemonic, regex, fields) for an opcode's text in spc700.OPS. A field
    is (kind, group): d direct page, a absolute, i immediate, r relative,
    m mem.bit (with its bit group), u PCALL's upage."""
    mnem, _, ops = text.partition(" ")
    ops = ops.replace(" ", "")
    rx = ""
    fields = []
    g = 0
    k = 0

    def grp(kind):
        nonlocal g
        g += 1
        fields.append((kind, "e%d" % g))
        return "(?P<e%d>%s)" % (g, EXPR)
    while k < len(ops):
        c = ops[k]
        if ops.startswith("!a", k):
            rx += "!" + grp("a")
            k += 2
        elif ops.startswith("#i", k):
            rx += "#" + grp("i")
            k += 2
        elif c == "d":
            rx += grp("d")
            k += 1
        elif c == "r":
            rx += grp("r")
            k += 1
        elif c == "u":
            rx += grp("u")
            k += 1
        elif c == "m":
            rx += grp("m") + r"\.(?P<bit%d>[0-7])" % g
            k += 1
        elif c == "D":                       # mov D,S: stored S, D
            rx += grp("d")
            dst = fields.pop()
            k += 1
        elif c == "S":
            rx += grp("d")
            fields.append(dst)
            k += 1
        elif c == "I":                       # d,#i: stored i, d
            rx += grp("d") + ",#" + grp("i")
            fields[-2], fields[-1] = fields[-1], fields[-2]
            k += 1
        else:
            rx += re.escape(c)
            k += 1
    return mnem, re.compile("^" + rx + "$"), fields


TEMPLATES = {}      # mnemonic -> [(opcode, regex, fields)]
for _op, _text in spc700.OPS.items():
    _m, _rx, _f = _template(_text)
    TEMPLATES.setdefault(_m, []).append((_op, _rx, _f))


def _length(fields):
    return 1 + sum(2 if k in "am" else 1 for k, _ in fields)


# -- expressions ---------------------------------------------------------------

def evaluate(expr, symbols, pc=None, strict=True):
    """The value of an expression; None if a symbol is not known yet (and
    not strict). A register name raises _NoMatch (the operand is not an
    expression)."""
    expr = expr.replace(" ", "")
    part = None
    if expr[:1] in "<>":
        part, expr = expr[0], expr[1:]
    terms = re.findall(r"([-+]?)(%s)" % _TERM, expr)
    if any(t.lower() in REGISTERS for _, t in terms):
        raise _NoMatch
    total = 0
    for sign, term in terms:
        if term.startswith("$"):
            v = int(term[1:], 16)
        elif term.startswith("%"):
            v = int(term[1:], 2)
        elif term.isdigit():
            v = int(term)
        elif term == "*":
            v = pc
        elif term in symbols:
            v = symbols[term]
        elif strict:
            raise AsmError("unknown symbol %s" % term)
        else:
            return None
        total += -v if sign == "-" else v
    if part == "<":
        return total & 0xFF
    if part == ">":
        return (total >> 8) & 0xFF
    return total


def _match(mnem, ops):
    """[(opcode, match, fields)] of the templates the operands fit."""
    out = []
    for op, rx, fields in TEMPLATES.get(mnem, []):
        m = rx.match(ops)
        if not m:
            continue
        try:
            for _, g in fields:
                evaluate(m.group(g), {}, 0, strict=False)
        except _NoMatch:
            continue
        out.append((op, m, fields))
    return out


def encode(mnem, ops, pc, symbols):
    """The bytes of one instruction (symbols: every label, or {} in the
    first pass, when only the length counts)."""
    ops = ops.replace(" ", "")
    if mnem in ("jmp", "call") and not ops.startswith(("!", "[")):
        ops = "!" + ops                 # spc700.py's `jmp label`, `call label`
    found = _match(mnem, ops)
    if not found:
        raise AsmError("no such instruction: %s %s" % (mnem, ops))
    if len(found) > 1:
        raise AsmError("ambiguous: %s %s" % (mnem, ops))
    op, m, fields = found[0]
    out = bytearray([op])
    n = _length(fields)
    final = bool(symbols)
    for kind, g in fields:
        v = evaluate(m.group(g), symbols, pc, strict=final)
        if v is None:
            v = 0 if kind != "r" else pc + n
        if kind in "diu":
            if kind == "u" and v >= 0xFF00:
                v -= 0xFF00
            if not 0 <= v <= 0xFF:
                raise AsmError("%s: $%X is not a byte" % (m.group(g), v))
            out.append(v)
        elif kind == "a":
            if not 0 <= v <= 0xFFFF:
                raise AsmError("%s: $%X is not an address" % (m.group(g), v))
            out += v.to_bytes(2, "little")
        elif kind == "m":
            bit = int(m.group("bit" + g[1:]))
            if not 0 <= v < 0x2000:
                raise AsmError("%s: $%X is above $1FFF" % (m.group(g), v))
            out += (v | bit << 13).to_bytes(2, "little")
        elif kind == "r":
            d = v - (pc + n)
            if final and not -128 <= d <= 127:
                raise AsmError("%s: branch out of range (%d)" % (m.group(g), d))
            out.append(d & 0xFF)
    assert len(out) == n
    return bytes(out)


# -- the assembler ---------------------------------------------------------------

def _split_args(text):
    return [a.strip() for a in text.split(",")] if text.strip() else []


def _lines(path):
    for n, line in enumerate(open(path), 1):
        yield "%s:%d" % (path, n), line.split(";")[0].rstrip()


def assemble(path, layout=None, labels=None):
    """(start address, bytes) of the source file; `layout`, a list, gets
    (where, address, zeros added, reason) of each .org; `labels`, a dict,
    every label and constant with its value."""
    stmts = []
    for where, line in _lines(path):
        s = line.strip()
        if not s:
            continue
        m = re.match(r"^([A-Za-z_]\w*):\s*(.*)$", s)
        if m:
            stmts.append((where, "label", m.group(1)))
            s = m.group(2).strip()
            if not s:
                continue
        m = re.match(r"^([A-Za-z_]\w*)\s*=\s*(.+)$", s)
        if m:
            stmts.append((where, "=", (m.group(1), m.group(2))))
            continue
        word, _, rest = s.partition(" ")
        if True:
            stmts.append((where, word.lower() if not word.startswith(".") else word, rest.strip()))
    def run(symbols, emit):
        pc = None
        out = bytearray()
        for where, kind, rest in stmts:
            try:
                if kind == ".org":
                    m = re.match(r'^(.*?)(?:,\s*"([^"]*)")?$', rest)
                    a = evaluate(m.group(1), symbols, pc)
                    if pc is None:
                        pc = start = a
                    if a < pc:
                        raise AsmError(".org $%04X, but the bytes before it reach $%04X%s" % (
                            a, pc, ": " + m.group(2) if m.group(2) else ""))
                    if emit:
                        gaps.append((where, a, a - pc, m.group(2)))
                    out += bytes(a - pc)
                    pc = a
                    continue
                if pc is None:
                    raise AsmError("the first statement must be .org")
                if kind == "label":
                    if not emit:
                        if rest in symbols:
                            raise AsmError("%s defined twice" % rest)
                        symbols[rest] = pc
                    continue
                if kind == "=":
                    name, expr = rest
                    v = evaluate(expr, symbols, pc, strict=emit)
                    if not emit and v is not None:
                        symbols[name] = v
                    continue
                if kind == ".byte":
                    vals = [evaluate(a, symbols, pc, strict=emit) or 0 for a in _split_args(rest)]
                    for v in vals:
                        if not -128 <= v <= 0xFF:
                            raise AsmError("$%X is not a byte" % v)
                    b = bytes(v & 0xFF for v in vals)
                elif kind == ".word":
                    vals = [evaluate(a, symbols, pc, strict=emit) or 0 for a in _split_args(rest)]
                    b = b"".join((v & 0xFFFF).to_bytes(2, "little") for v in vals)
                elif kind == ".zero":
                    b = bytes(evaluate(rest, symbols, pc))
                elif kind.startswith("."):
                    raise AsmError("unknown directive %s" % kind)
                else:
                    b = encode(kind, rest, pc, symbols if emit else {})
            except AsmError as e:
                raise AsmError("%s: %s" % (where, e))
            out += b
            pc += len(b)
            if pc > 0x10000:
                raise AsmError("%s: past $FFFF" % where)
        return start, bytes(out)

    symbols = {}
    gaps = []
    run(symbols, False)
    result = run(symbols, True)
    if layout is not None:
        layout += gaps
    if labels is not None:
        labels.update(symbols)
    return result


def space(path):
    """Lines: each .org of the source, and the zeros it adds before itself
    (the room the bytes before it may still grow by)."""
    gaps = []
    assemble(path, gaps)
    return ["%s: .org $%04X, %d ($%X) bytes free before it%s" % (
        w, a, n, n, " (%s)" % why if why else "") for w, a, n, why in gaps if n or why]


def build(path):
    return assemble(path)[1]


def main(argv):
    cmd = argv[1] if len(argv) > 1 else ""
    try:
        if cmd == "build" and len(argv) == 4:
            data = build(argv[2])
            open(argv[3], "wb").write(data)
        elif cmd == "space" and len(argv) == 3:
            print("\n".join(space(argv[2])))
        else:
            sys.exit(__doc__)
    except AsmError as e:
        sys.exit(str(e))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
