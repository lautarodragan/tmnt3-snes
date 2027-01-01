"""The SNES build's changes to the disassembly's source, by label
(README: Patches).

The disassembly (tools/snes/disasm.py) is the NES game and nothing else.
What the port changes in it lives here, in snes/patches/<file>.patch, one
per file of src/ it changes, as hunks anchored at labels:

    # comment lines (before the first hunk)
    @@ draw_metasprite @@ optional words
     a context line (kept)
    -a line of the disassembly (removed)
    +a line of the port (added)

`@@ LABEL @@` names a global label of the file (a line `LABEL:`, defined
once); `@@ ^ @@` is the start of the file. The hunk's old text (its context
and removed lines) must appear, exactly and once, starting between the
label's line and the next global label's: anything else is an error that
names the hunk, so a change in the disassembly under a patch stops the
build instead of assembling something else. Hunks apply in order and may
not overlap.

    python3 -m tools.snes.patch_src [--out build/snes/src]
        copy src/ of the disassembly to --out, without the files
        snes/include/ replaces (hw.inc), and apply snes/patches/
    python3 -m tools.snes.patch_src --make EDITED [--context 2]
        rewrite snes/patches/ from a copy of src/ edited by hand (EDITED,
        e.g. build/snes/src after changing it): the way to change a patch
"""
import argparse
import difflib
import os
import re
import shutil
import sys

from . import disasm

LABEL = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*):")
HUNK = re.compile(r"^@@ (\^|[A-Za-z_][A-Za-z0-9_]*) @@(.*)$")
HEADER = """\
# The SNES build's changes to src/%s of the disassembly, applied by
# tools/snes/patch_src.py (README: Patches): hunks anchored at labels, each
# line ' ' kept, '-' the disassembly's, '+' the port's. Regenerate with
# `python3 -m tools.snes.patch_src --make EDITED` after editing a copy.
"""


class PatchError(Exception):
    pass


def labels(lines):
    """[(index, name)] of the global label definitions."""
    out = []
    for i, line in enumerate(lines):
        m = LABEL.match(line)
        if m:
            out.append((i, m.group(1)))
    return out


def parse(text, name="patch"):
    """[(anchor, old_lines, new_lines, body)] of a patch file."""
    hunks = []
    cur = None
    for n, line in enumerate(text.split("\n"), 1):
        m = HUNK.match(line)
        if m:
            cur = (m.group(1), [], [], [])
            hunks.append(cur)
            continue
        if cur is None:
            if line.startswith("#") or not line.strip():
                continue
            raise PatchError("%s:%d: text before the first hunk" % (name, n))
        if line == "" and n == len(text.split("\n")):
            continue                            # (the file's last newline)
        tag, body = line[:1], line[1:]
        if tag == " ":
            cur[1].append(body)
            cur[2].append(body)
        elif tag == "-":
            cur[1].append(body)
        elif tag == "+":
            cur[2].append(body)
        else:
            raise PatchError("%s:%d: a hunk line starts with ' ', '-' or '+'" % (name, n))
        cur[3].append(line)
    return hunks


def apply(lines, hunks, name="patch"):
    """The lines with the hunks applied; PatchError if one does not fit."""
    labs = labels(lines)
    where = {}
    for i, lab in labs:
        where.setdefault(lab, []).append(i)
    out = []
    pos = 0                                     # next line of `lines` not yet copied
    for k, (anchor, old, new, _) in enumerate(hunks, 1):
        what = "%s hunk %d (@@ %s @@)" % (name, k, anchor)
        if anchor == "^":
            lo = 0
        else:
            if len(where.get(anchor, ())) != 1:
                raise PatchError("%s: label %s is defined %d times in the disassembly" % (
                    what, anchor, len(where.get(anchor, ()))))
            lo = where[anchor][0]
        nxt = [i for i, _ in labs if i > lo]
        hi = nxt[0] if nxt else len(lines)      # the match starts in [lo, hi]
        if not old:
            raise PatchError("%s: no old text to find" % what)
        starts = [s for s in range(lo, min(hi, len(lines) - len(old)) + 1)
                  if lines[s:s + len(old)] == old]
        if len(starts) != 1:
            raise PatchError("%s: its old text is %s after the label; the disassembly "
                             "changed under the patch" % (what, "not found" if not starts else
                                                          "found %d times" % len(starts)))
        s = starts[0]
        if s < pos:
            raise PatchError("%s: overlaps the hunk before it" % what)
        out += lines[pos:s] + new
        pos = s + len(old)
    return out + lines[pos:]


def patch_files():
    return sorted(f for f in os.listdir(disasm.PATCHES) if f.endswith(".patch"))


def build(out_dir):
    """Writes the patched copy of src/ into out_dir (replaced whole)."""
    disasm.require()
    overridden = set(os.listdir(disasm.INCLUDE))
    tmp = out_dir + ".tmp"
    shutil.rmtree(tmp, ignore_errors=True)
    os.makedirs(tmp)
    for f in sorted(os.listdir(disasm.SRC)):
        if f in overridden:
            continue
        shutil.copy(os.path.join(disasm.SRC, f), os.path.join(tmp, f))
    for pf in patch_files():
        target = pf[:-len(".patch")]
        path = os.path.join(tmp, target)
        if not os.path.exists(path):
            raise PatchError("snes/patches/%s: no src/%s in the disassembly" % (pf, target))
        with open(os.path.join(disasm.PATCHES, pf)) as f:
            hunks = parse(f.read(), "snes/patches/" + pf)
        with open(path) as f:
            lines = f.read().split("\n")
        lines = apply(lines, hunks, "snes/patches/" + pf)
        with open(path, "w") as f:
            f.write("\n".join(lines))
    shutil.rmtree(out_dir, ignore_errors=True)
    os.rename(tmp, out_dir)


def make_patch(name, a, b, context=2):
    """The patch text turning lines a (the disassembly's) into b."""
    labs = labels(a)
    sm = difflib.SequenceMatcher(None, a, b, autojunk=False)
    text = [HEADER % name]
    for group in sm.get_grouped_opcodes(context):
        i1 = group[0][1]
        anchor = "^"
        for i, lab in labs:
            if i <= i1:
                anchor = lab
        text.append("@@ %s @@" % anchor)
        for tag, a1, a2, b1, b2 in group:
            if tag == "equal":
                text += [" " + x for x in a[a1:a2]]
            if tag in ("replace", "delete"):
                text += ["-" + x for x in a[a1:a2]]
            if tag in ("replace", "insert"):
                text += ["+" + x for x in b[b1:b2]]
    return "\n".join(text) + "\n"


def make(edited, context=2):
    """Rewrites snes/patches/ from `edited`, a copy of src/ changed by hand."""
    disasm.require()
    overridden = set(os.listdir(disasm.INCLUDE))
    written = []
    for f in sorted(os.listdir(disasm.SRC)):
        if f in overridden or not os.path.exists(os.path.join(edited, f)):
            continue
        a = open(os.path.join(disasm.SRC, f)).read().split("\n")
        b = open(os.path.join(edited, f)).read().split("\n")
        pf = os.path.join(disasm.PATCHES, f + ".patch")
        if a == b:
            if os.path.exists(pf):
                os.remove(pf)
            continue
        ctx = context
        while True:
            text = make_patch(f, a, b, ctx)
            try:
                if apply(a, parse(text, f)) == b:
                    break
            except PatchError:
                pass
            ctx += 1                            # (a hunk's text was ambiguous)
            if ctx > 20:
                raise PatchError("%s: no unambiguous patch" % f)
        with open(pf, "w") as fh:
            fh.write(text)
        written.append(f)
    return written


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", default=disasm.PROGRAM_SRC)
    ap.add_argument("--make", metavar="EDITED", help="rewrite snes/patches/ from this edited copy of src/")
    ap.add_argument("--context", type=int, default=2)
    args = ap.parse_args(argv)
    try:
        if args.make:
            for f in make(args.make, args.context):
                print("snes/patches/%s.patch" % f)
        else:
            build(args.out)
    except PatchError as e:
        print("patch_src: %s" % e, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
