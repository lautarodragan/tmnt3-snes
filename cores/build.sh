#!/usr/bin/env bash
# Builds the libretro NES core from a pinned upstream commit.
#
#   cores/build.sh            -> build/cores/mesen_libretro.so (with the CDL tracer)
#   cores/build.sh mesen      (same)
#
# Mesen (the libretro port of Mesen 1, github.com/libretro/Mesen) is used for
# its accuracy (cycle-accurate 6502 and PPU, accurate MMC3 IRQ timing, DMC
# DMA stalls) and because every CPU access in it already carries its kind
# (opcode fetch, operand fetch, data read, dummy read, DMC fetch), which
# makes the CDL patch small: cores/patches/mesen-cdl.patch (see
# docs/cdl-format.md and tools/emu/retro.py).
#
# Sources are cloned into build/src/<name> (gitignored), reset to the pinned
# commit, patched with cores/patches/<name>-*.patch, and built. Re-running is
# cheap: the clone is reused and make only rebuilds what changed. Delete
# build/src/<name> to start from scratch.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
NAME=${1:-mesen}
JOBS=${JOBS:-$(nproc)}

case "$NAME" in
  mesen)
    REPO=https://github.com/libretro/Mesen.git
    COMMIT=db07fcfce64cb09e95b4c61bff39d94c457eeddb   # 2026-11-25
    SUBDIR=Libretro
    PRODUCT=mesen_libretro.so
    MAKEARGS=()
    ;;
  *)
    echo "unknown core: $NAME" >&2; exit 2 ;;
esac

SRC=$ROOT/build/src/$NAME
OUT=$ROOT/build/cores
mkdir -p "$ROOT/build/src" "$OUT"

if [ ! -d "$SRC/.git" ]; then
  git clone --filter=blob:none "$REPO" "$SRC"
fi
cd "$SRC"
if ! git cat-file -e "$COMMIT^{commit}" 2>/dev/null; then
  git fetch origin "$COMMIT"
fi

# Re-apply the patches only when they (or the commit) changed, so that an
# unchanged tree keeps its object files and make stays incremental.
STAMP=$( { cat "$ROOT"/cores/patches/"$NAME"-*.patch 2>/dev/null || true; } | sha1sum | cut -c1-40)-$COMMIT
if [ "$(cat .tmnt3-stamp 2>/dev/null)" != "$STAMP" ]; then
  git checkout -q -f "$COMMIT"
  git clean -q -fdx   # also the old stamp: mesen-cdl.patch creates one
  for p in "$ROOT"/cores/patches/"$NAME"-*.patch; do
    [ -e "$p" ] || continue
    echo "applying $(basename "$p")"
    git apply --whitespace=nowarn "$p"
  done
  echo "$STAMP" > .tmnt3-stamp
fi

make -C "$SUBDIR" "${MAKEARGS[@]}" -j"$JOBS"
cp "$SUBDIR/$PRODUCT" "$OUT/$PRODUCT"
echo "built $OUT/$PRODUCT"
