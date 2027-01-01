# The SNES port's tools. tools/ has no __init__.py, here or in the
# disassembly: it is a namespace package, so with the disassembly on
# sys.path (after this repository) `tools.emu` is the disassembly's harness
# and `tools.snes` this package. Where the disassembly is: tools/snes/disasm.py
# (the same rule, kept here so that `python3 -m tools.snes.disasm` runs it
# fresh).
import os as _os
import sys as _sys

_root = _os.path.dirname(_os.path.dirname(_os.path.dirname(_os.path.abspath(__file__))))
_disasm = _os.path.abspath(_os.environ.get("TMNT3_DISASM") or _os.path.join(_root, "..", "tmnt3-disassembly"))

if _disasm not in _sys.path and _os.path.isdir(_os.path.join(_disasm, "tools")):
    _sys.path.append(_disasm)
