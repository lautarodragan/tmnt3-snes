"""Debug information of the NES build: the disassembly's src/ assembled with ca65 -g and
linked with ld65 --dbgfile into a temporary directory (the build itself is
not touched), giving each source line's and each label's PRG ROM offset.

    from tools.snes import nesdbg
    info = nesdbg.load()
    info.symbols["dmc_samples"]     # PRG offset
    info.lines[0x3F7A8]             # ("src/bank_1F.asm", 2480)
"""
import os
import re
import subprocess
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
_REC = re.compile(r"^(\w+)\t(.*)$")


class DebugInfo:
    def __init__(self, lines, symbols):
        self.lines = lines          # PRG offset -> (file, line)
        self.symbols = symbols      # label -> PRG offset (labels in PRG ROM)


def parse(dbg):
    files, segs, spans, lines, syms = {}, {}, {}, [], []
    for text in open(dbg):
        m = _REC.match(text.rstrip("\n"))
        if not m:
            continue
        kv = dict(p.split("=", 1) for p in m.group(2).split(","))
        kind = m.group(1)
        if kind == "file":
            files[kv["id"]] = kv["name"].strip('"')
        elif kind == "seg" and "ooffs" in kv:
            segs[kv["id"]] = (int(kv["ooffs"]) - 16, int(kv["start"], 16))
        elif kind == "span":
            spans[kv["id"]] = (kv["seg"], int(kv["start"]))
        elif kind == "line" and "span" in kv and "type" not in kv:
            lines.append(kv)
        elif kind == "sym" and kv.get("type") == "lab" and "seg" in kv:
            syms.append(kv)
    out_lines = {}
    for kv in lines:
        for sp in kv["span"].split("+"):
            seg, start = spans[sp]
            if seg in segs and segs[seg][0] >= 0:
                out_lines[segs[seg][0] + start] = (files[kv["file"]], int(kv["line"]))
    out_syms = {}
    for kv in syms:
        if kv["seg"] in segs and segs[kv["seg"]][0] >= 0:
            ooffs, start = segs[kv["seg"]]
            out_syms[kv["name"].strip('"')] = ooffs + int(kv["val"], 16) - start
    return DebugInfo(out_lines, out_syms)


def load():
    """The NES build of the disassembly's src/ (tools/snes/disasm.py), its
    file names relative to the disassembly ("src/bank_1F.asm")."""
    from tools.snes import disasm
    disasm.require()
    with tempfile.TemporaryDirectory() as tmp:
        obj, dbg, rom = (os.path.join(tmp, n) for n in ("m.o", "m.dbg", "m.nes"))
        subprocess.check_call(["ca65", "-g", "-I", "src", "--bin-include-dir", "assets",
                               "-o", obj, "src/main.asm"], cwd=disasm.DISASM)
        subprocess.check_call(["ld65", "-C", "src/tmnt3.cfg", "--dbgfile", dbg, "-o", rom, obj],
                              cwd=disasm.DISASM)
        return parse(dbg)
