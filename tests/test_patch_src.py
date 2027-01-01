"""tools/snes/patch_src.py: the SNES build's changes to the disassembly's
source, as hunks anchored at labels (README: Patches)."""
import os

import pytest

from tools.snes import disasm, patch_src

SRC = ["; head", "start:", "    lda #1", "    sta $00", "next:", "    lda #2", "    sta $01",
       "    rts", ""]


def hunk(text):
    return patch_src.parse(text, "t.patch")


def test_apply_and_make_round_trip():
    new = list(SRC)
    new[5] = "    lda #3"
    new.insert(3, "    nop")
    text = patch_src.make_patch("t.asm", SRC, new)
    assert text.count("@@ start @@") == 1
    assert patch_src.apply(SRC, hunk(text)) == new


def test_old_text_must_match():
    with pytest.raises(patch_src.PatchError, match="not found"):
        patch_src.apply(SRC, hunk("@@ next @@\n-    lda #9\n+    lda #3\n"))


def test_match_must_start_in_the_anchor_scope():
    # "    lda #2" is after next:, not between start: and next:
    with pytest.raises(patch_src.PatchError, match="not found"):
        patch_src.apply(SRC, hunk("@@ start @@\n-    lda #2\n+    lda #3\n"))


def test_unknown_or_repeated_label():
    with pytest.raises(patch_src.PatchError, match="defined 0 times"):
        patch_src.apply(SRC, hunk("@@ nowhere @@\n-    rts\n+    rtl\n"))
    with pytest.raises(patch_src.PatchError, match="defined 2 times"):
        patch_src.apply(SRC + ["start:"], hunk("@@ start @@\n-    lda #1\n+    lda #0\n"))


def test_ambiguous_old_text():
    src = ["a:", "    nop", "    nop", "b:"]
    with pytest.raises(patch_src.PatchError, match="found 2 times"):
        patch_src.apply(src, hunk("@@ a @@\n-    nop\n+    brk\n"))


def test_overlapping_hunks():
    text = "@@ start @@\n     lda #1\n-    sta $00\n+    stx $00\n@@ start @@\n-    lda #1\n+    lda #0\n"
    with pytest.raises(patch_src.PatchError, match="not found|overlaps"):
        patch_src.apply(SRC, hunk(text))


def test_bad_line():
    with pytest.raises(patch_src.PatchError):
        hunk("@@ start @@\n*    lda #1\n")


def test_the_patches_apply_to_the_disassembly(tmp_path):
    """Every patch of snes/patches/ fits the disassembly checkout, and the
    copy leaves out what snes/include/ replaces."""
    out = str(tmp_path / "src")
    patch_src.build(out)
    assert not os.path.exists(os.path.join(out, "hw.inc"))
    for pf in patch_src.patch_files():
        target = pf[:-len(".patch")]
        assert open(os.path.join(out, target)).read() != open(os.path.join(disasm.SRC, target)).read()


def test_patches_are_what_make_writes(tmp_path):
    """The patch files are in the form --make writes from the patched copy
    (so editing a copy and regenerating them is the way to change one)."""
    out = str(tmp_path / "src")
    patch_src.build(out)
    for pf in patch_src.patch_files():
        target = pf[:-len(".patch")]
        a = open(os.path.join(disasm.SRC, target)).read().split("\n")
        b = open(os.path.join(out, target)).read().split("\n")
        text = open(os.path.join(disasm.PATCHES, pf)).read()
        assert any(text == patch_src.make_patch(target, a, b, ctx) for ctx in range(2, 21)), pf
