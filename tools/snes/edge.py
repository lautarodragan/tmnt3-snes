"""The right-edge scroll column: what the picture shows in its last 8 pixels
while the screen scrolls, against the area's map (docs/snes-native.md
9.4).

    python3 -m tools.snes.edge [stage1 stage3 ...] [--machine snes-lagfree] [--frames N]

The NES writes the map column and its attribute bytes when 4 and 8 pixels of
them are in the picture already, and its attribute blocks are 16 pixels wide.
For every emulated frame of a play this reads what the picture's right edge was
drawn from (SNES: the scroll in the HDMA tables and the tilemap in VRAM; NES:
the scroll the NMI wrote and the nametables) and compares, for each of the
playfield's rows, the cell at X = 255 and the one before it with the map's
(map_screens, map_blocks, map_block_attrs, as draw_map_column and
update_map_drawing read them):

    tile      the tile is not the map's
    palette   the tile is, its palette is not

It counts frames with the camera between two tiles (the edge cell partly in
the picture), by the camera's X mod 16. What the game itself draws over the map
(draw_map_block) differs from it too: the column before the edge shows how
much of that there is.
"""
import argparse
import os
import sys

from tools.emu import plays

from . import disasm, sync

SCROLL_Y, SCROLL_X, CTRL = 0xFC, 0xFD, 0xFF
CAMERA_X, CAMERA_Y = 0x7B, 0x7D
MAP_BANK, MAP_SCREENS, MAP_BLOCKS, MAP_ATTRS, MAP_WIDTH = 0x59, 0x86, 0x88, 0x8A, 0x8E
PLAY_STATE, GAME_MODE, MIRRORING = 0x40, 0x20, 0xEA
TOP, BOTTOM = 8, 184            # the playfield's picture lines looked at (the status bar starts at 186)
STEP = 4                        # one line in STEP


class Map:
    """The area's map, from the ROM and the game's pointers in RAM."""

    def __init__(self, prg, ram):
        self.prg = prg
        self.bank = ram[MAP_BANK] & 0x1F
        w = lambda a: ram[a] | ram[a + 1] << 8  # noqa: E731
        self.screens, self.blocks, self.attrs = w(MAP_SCREENS), w(MAP_BLOCKS), w(MAP_ATTRS)
        self.width = ram[MAP_WIDTH] + 1
        self.key = (self.bank, self.screens, self.blocks, self.attrs, self.width)
        self.cells = {}

    def byte(self, a):
        """$A000-$BFFF: the pair's first bank, $C000-$DFFF its second."""
        if 0xA000 <= a < 0xE000:
            return self.prg[(self.bank & 0x1E) * 0x2000 + a - 0xA000]
        return 0

    def cell(self, x, y):
        """(tile, palette) of the map's 8x8 cell at column x and row y (cells;
        30 rows a screen)."""
        k = (x, y)
        if k not in self.cells:
            screen = y // 30 * self.width + (x >> 5)
            row, col = y % 30, x & 31
            p = self.screens + 2 * screen
            grid = self.byte(p) | self.byte(p + 1) << 8
            block = self.byte(grid + (row >> 2) * 8 + (col >> 2))
            tile = self.byte(self.blocks + 16 * block + (row & 3) * 4 + (col & 3))
            attr = self.byte(self.attrs + block)
            self.cells[k] = tile, attr >> ((row & 2) << 1 | (col & 2)) & 3
        return self.cells[k]


def prg_rom():
    from tools.emu.rom import rom_path
    return open(rom_path(), "rb").read()[16:16 + 0x40000]


def snes_sample(c, front):
    """([(hofs, vofs row)] per picture line, cell(column, row) -> (tile,
    palette)) of the picture the SNES has just shown: the HDMA table the
    vblank before it took, the tilemap in VRAM."""
    t = c.ram(front(c), 0x500)
    lines, i, last = [], 0, None
    while i + 5 <= len(t) and t[i] and len(lines) < 224:
        n = t[i] & 0x7F
        if t[i] & 0x80:
            lines += [t[i + 1 + 4 * k:i + 5 + 4 * k] for k in range(n)]
            i += 1 + 4 * n
        else:
            lines += [t[i + 1:i + 5]] * n
            i += 5
        last = lines[-1]
    if last:
        lines += [last] * (224 - len(lines))
    vram = c.read(1, 0x3000, 0x1000)

    def cell(col, row):
        a = (row >> 5 & 1) * 0x800 + (row & 31) * 64 + (col & 31) * 2
        return vram[a], vram[a + 1] >> 2 & 7
    return [(v[0] | (v[1] & 1) << 8, ((v[2] | v[3] << 8) + s + 1) & 0x1FF)
            for s, v in enumerate(lines[:224])], cell


def nes_sample(c, scroll):
    """The same of the NES's picture (its lines from 6 on, as the SNES's
    picture), without the splits: scroll = (x, y, PPUCTRL) as the NMI wrote
    them."""
    x, y, ctrl = scroll
    nt = c.ppu_bus(0x2000, 0x1000)
    out = []
    for s in range(224):
        v = y + s + 6
        n = ctrl >> 1 & 1
        if v >= 240:
            v, n = v - 240, n ^ 1
        out.append((x | (ctrl & 1) << 8, n << 8 | v))

    def cell(col, row):
        b = (row >> 5 & 1) * 0x800
        row &= 31
        at = nt[b + 0x3C0 + (row >> 2) * 8 + (col >> 2 & 7)]
        return nt[b + row * 32 + (col & 31)], at >> ((row & 2) << 1 | (col & 2)) & 3
    return out, cell


def bands(lines, least=24):
    """Per picture line: is it in a band of at least `least` lines with one
    scroll? (Not the lines of a wave, whose scroll is the camera's now and
    then.)"""
    out, i = [], 0
    while i < len(lines):
        j = i + 1
        while j < len(lines) and lines[j][0] == lines[i][0] and lines[j][1] - lines[j - 1][1] in (1, 17, -495):
            j += 1
        out += [j - i >= least] * (j - i)
        i = j
    return out


class Scan:
    """Call it after every emulated frame (snes: the machine is the port)."""

    def __init__(self, c, snes, keep=None):
        self.c = c
        self.snes = snes
        self.prg = prg_rom()
        self.map = None
        self.before = None
        self.keep = keep            # keep(scan, x, y, bad rows): a bad frame (pictures)
        self.frames = 0             # frames with the camera between two tiles
        self.cells = 0
        self.tile = {}              # by camera X mod 16: cells
        self.pal = {}
        self.bad_frames = 0
        self.prev = [0, 0, 0]       # the column before it: cells, tiles, palettes
        self.left = [0, 0]          # the first column after the hidden one: tiles, palettes
        self.moves = set()
        self.others = {}            # frames between tiles out of the stages' maps: (mode, state, mirroring)
        if snes:
            from .emu import runtime_label
            at = runtime_label("hdma_front")
            self.front = lambda cc: cc.peek16(at)

    def __call__(self, c=None):
        c = self.c
        ram = c.ram(0, 0x800)
        before, self.before = self.before, ram
        if before is None:
            return
        if before[PLAY_STATE] != 14 or ram[PLAY_STATE] != 14 or ram[GAME_MODE] not in (3, 6) \
                or not ram[MIRRORING] & 1 or ram[MAP_SCREENS + 1] == 0:
            if before[SCROLL_X] & 7:
                k = ram[GAME_MODE], ram[PLAY_STATE] if ram[GAME_MODE] == 6 else ram[0x21], ram[MIRRORING] & 1
                self.others[k] = self.others.get(k, 0) + 1
            return
        if self.snes:
            lines, cell = snes_sample(c, self.front)
        else:
            lines, cell = nes_sample(c, (before[SCROLL_X], before[SCROLL_Y], before[CTRL]))
        m = Map(self.prg, ram)
        if self.map is None or m.key != self.map.key:
            self.map = m
        m = self.map
        cam = ram[CAMERA_X] | ram[CAMERA_X + 1] << 8
        row0 = (ram[CAMERA_Y + 1] * 240 + ram[CAMERA_Y]) >> 3
        seen = set()
        tall = bands(lines)
        bad = []
        shown = None
        for s in range(TOP, BOTTOM, STEP):
            h, v = lines[s]
            d = ((cam - h + 128) & 0xFF) - 128
            if h != lines[0][0] or abs(d) > 12 or not tall[s]:
                continue            # (a band with a scroll of its own)
            x, r = cam - d, v >> 3
            if x < 0 or not x & 7 or r in seen:
                continue
            seen.add(r)
            shown = x
            row = (r & 31) + (r >> 5) * 30
            y = row0 - 4 + (row - (row0 - 4)) % 60
            for k, col in ((0, (x + 255) >> 3), (1, (x + 247) >> 3), (2, (x + 8) >> 3)):
                want = m.cell(col, y)
                got = cell(col, r)
                if k == 2:
                    self.left[0] += got[0] != want[0]
                    self.left[1] += got[0] == want[0] and got[1] != want[1]
                    continue
                if k:
                    self.prev[0] += 1
                    self.prev[1] += got[0] != want[0]
                    self.prev[2] += got[0] == want[0] and got[1] != want[1]
                    continue
                self.cells += 1
                if got[0] != want[0]:
                    self.tile[x & 15] = self.tile.get(x & 15, 0) + 1
                    bad.append((s, "tile"))
                elif got[1] != want[1]:
                    self.pal[x & 15] = self.pal.get(x & 15, 0) + 1
                    bad.append((s, "palette"))
        if shown is not None:
            self.frames += 1
            self.moves.add((shown, row0))
            if bad:
                self.bad_frames += 1
                if self.keep:
                    self.keep(self, shown, row0, bad)

    def report(self):
        f = lambda d: " ".join("%d:%d" % k for k in sorted(d.items())) or "-"  # noqa: E731
        return ("%d frames between tiles, %d with a wrong edge cell; cells %d\n  tile    (x mod 16: cells) %s\n"
                "  palette (x mod 16: cells) %s\n  the column before it: %d cells, %d tiles, %d palettes; at the left %d, %d\n"
                "  elsewhere, (mode, state, mirroring): frames between tiles %s" % (
                    self.frames, self.bad_frames, self.cells, f(self.tile), f(self.pal), *self.prev, *self.left, self.others))


def scan(machine, rom, name, frames, keep=None):
    """A Scan of `frames` logic frames of play `name` ("attract": the first
    `frames` emulated frames from power-on, the intro and the demo). VERIFY builds (the RNG
    and pads from tools.emu.sync's Feeder): the same play on every machine."""
    c = sync.machine(machine, rom)
    feed = sync.Feeder(c)
    sc = Scan(c, machine.startswith("snes"), keep)

    def on(cc):
        feed()
        sc()
    if name == "attract":
        for _ in range(frames):
            c.run(1)
            on(c)
        c.close()
        return sc
    p = plays.PLAYS[name]
    p = plays.Play(p.name, p.stage, frames, p.seed, players=p.players, menu=p.menu, aim=p.aim, scroll=p.scroll)
    for _ in plays.run(c, p, every=1 << 30, on_frame=on,
                       start=lambda cc, stage, players, menu: sync.start_game(cc, stage, players, menu, on_frame=on)):
        pass
    c.close()
    return sc


def use_labels(path):
    """The runtime's labels (the mailboxes, hdma_front) of another build."""
    from . import emu
    if os.path.exists(path):
        emu.runtime_label.__defaults__ = (path,)


def main(argv):
    import tempfile
    from . import bench
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("plays", nargs="*", default=["stage1", "stage3"])
    ap.add_argument("--machine", action="append", choices=sync.MACHINES)
    ap.add_argument("--frames", type=int, default=3000)
    ap.add_argument("--roms", help="directory of verify.nes, verify.sfc and the build's tmnt3-snes.lbl (default: built)")
    args = ap.parse_args(argv)
    with tempfile.TemporaryDirectory() as tmp:
        if args.roms:
            nes, sfc = (os.path.join(args.roms, f) for f in ("verify.nes", "verify.sfc"))
            use_labels(os.path.join(args.roms, "tmnt3-snes.lbl"))
        else:
            nes, sfc = bench.verify_roms(tmp)
        for name in args.plays:
            for mach in args.machine or ["nes", "snes"]:
                sc = scan(mach, sfc if mach.startswith("snes") else nes, name, args.frames)
                print("%s %s: %s" % (name, mach, sc.report()), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
