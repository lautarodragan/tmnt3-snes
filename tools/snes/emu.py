"""The SNES side of the harness: runs the SNES port (build/tmnt3-snes.sfc)
in a libretro SNES core, behind the same interface as retro.Console, so that
the disassembly's tools/emu/game.py and tools/emu/plays.py drive it unchanged
(docs/snes-port.md, 4.2).

    from tools.emu import plays
    from tools.snes import emu as snes
    c = snes.Console("build/tmnt3-snes.sfc")          # snes9x
    c = snes.Console(rom, core=snes.BSNES)             # bsnes, second opinion
    for played in plays.run(c, plays.PLAYS["stage2_2p"], every=600):
        ...

Cores: cores/build.sh snes9x (with the contra3 disassembly's CDL patch and
our cores/patches/snes9x-mem.patch) and cores/build.sh bsnes (work RAM only).

* RAM: the SNES port keeps the NES RAM at WRAM $0000-$07FF, the same
  addresses, so `ram`, `peek`, `peek16` and `write_ram` take NES addresses
  ($0000-$07FF) as retro.Console does; any WRAM offset up to $1FFFF works.
* Buttons: `hold`/`press` take the NES names (a, b, select, start, d-pad)
  and press the SNES buttons the port maps to them (docs/snes-port.md, 3.8:
  SNES Y -> NES B, SNES B -> NES A); `hold_snes` takes SNES names.
* `vram()`, `cgram()`, `oam()`, `regs()`: snes9x through retro_snes_*
  (snes9x-mem.patch); `vram()` on bsnes is not available (RuntimeError).
* Frames: one `run(1)` is one SNES frame; the plays advance by the game's
  frame counter, so a timing difference between the machines does not
  change which inputs the game sees.
"""
import ctypes
import os

from tools.emu import retro

from . import disasm

ROOT = disasm.ROOT
CORES = os.path.join(ROOT, "build", "cores")        # cores/build.sh snes9x | bsnes
SNES9X = os.path.join(CORES, "snes9x_libretro.so")
BSNES = os.path.join(CORES, "bsnes_libretro.so")
SNES_ROM = os.path.join(ROOT, "build", "tmnt3-snes.sfc")
SNES_LABELS = os.path.join(ROOT, "build", "tmnt3-snes.lbl")

# RETRO_DEVICE_JOYPAD ids
SNES_BUTTONS = dict(retro.BUTTONS)
# NES button -> SNES button (docs/snes-port.md, 3.8)
NES_TO_SNES = {"a": "b", "b": "y", "select": "select", "start": "start",
               "up": "up", "down": "down", "left": "left", "right": "right"}

CORE_OPTIONS = {
    # as in the contra3 disassembly: 100% gamma so that bsnes matches snes9x
    # at 15 bits, no WRAM entropy so that runs are reproducible
    "bsnes": {"bsnes_video_gamma": "100", "bsnes_entropy": "None"},
}

SPACE_WRAM, SPACE_VRAM, SPACE_CGRAM, SPACE_OAM, SPACE_ROM, SPACE_ARAM, SPACE_DSP = range(7)
HEIGHT = 224
MEMORY_VIDEO_RAM = 3
NES_RAM = 0x800


def default_core():
    return os.environ.get("TMNT3_SNES_CORE") or SNES9X


def runtime_label(name, labels=SNES_LABELS):
    """A runtime label's WRAM address (build/tmnt3-snes.lbl)."""
    for line in open(labels):
        t = line.split()
        if len(t) == 3 and t[2].lstrip(".") == name:
            return int(t[1], 16) & 0x1FFFF
    raise RuntimeError("no %s in %s (make snes)" % (name, labels))


class Console(retro.Console):
    """One emulated SNES running the port. Same interface as
    retro.Console: run, hold, press, reset, save/load state, ram, peek,
    peek16, write_ram, image; plus vram, cgram, oam, regs."""

    def __init__(self, rom=None, core=None, options=None, audio=False):
        opts = dict(CORE_OPTIONS.get(self._library_of(core), {}), **(options or {}))
        super().__init__(rom or SNES_ROM, core=core or default_core(), options=opts, audio=audio)
        L = self.lib
        self.has_mem_api = hasattr(L, "retro_snes_read")
        if self.has_mem_api:
            L.retro_snes_read.restype = ctypes.c_size_t
            L.retro_snes_read.argtypes = [ctypes.c_int, ctypes.c_uint32, ctypes.c_void_p, ctypes.c_size_t]
            L.retro_snes_regs.argtypes = [ctypes.POINTER(ctypes.c_uint32)]

    @staticmethod
    def _library_of(core):
        path = os.path.basename(core or default_core())
        return "bsnes" if path.startswith("bsnes") else "Snes9x"

    # VERIFY builds (docs/snes-port.md 5.2, snes/runtime/verify.asm): the
    # mailboxes tools.emu.sync's Feeder writes are the runtime's
    @property
    def rng_mailbox(self):
        return runtime_label("rt_verify_rng")

    @property
    def verify_pad_mailbox(self):
        return runtime_label("rt_verify_pads")

    @property
    def verify_base_mailbox(self):
        return runtime_label("rt_verify_base")

    def _declare_api(self):
        # retro.Console calls this when the core has retro_cdl_enable: the
        # snes9x CDL patch has one too, with another API (contra3's
        # tools/c3emu/retro.py). Nothing of the NES API applies here.
        pass

    def close(self):
        if not self._closed:
            self._closed = True
            self.lib.retro_unload_game()
            self.lib.retro_deinit()

    # -- input ---------------------------------------------------------------

    def hold(self, *names, port=0):
        """NES buttons held from now on, as the port maps them."""
        self.held[port] = {SNES_BUTTONS[NES_TO_SNES[n]] for n in names}
        self.pad_names[port] = tuple(names)

    def hold_snes(self, *names, port=0):
        """SNES buttons held from now on (b, y, select, start, d-pad, a, x, l, r)."""
        self.held[port] = {SNES_BUTTONS[n] for n in names}
        back = {v: k for k, v in NES_TO_SNES.items()}
        self.pad_names[port] = tuple(back[n] for n in names if n in back)

    # -- memory ----------------------------------------------------------------

    def _mem(self, which):
        base = self.lib.retro_get_memory_data(which)
        total = self.lib.retro_get_memory_size(which)
        if not base or not total:
            raise RuntimeError("this core does not expose memory id %d" % which)
        return base, total

    def ram(self, address=0, length=None):
        """WRAM from `address` (an NES RAM address below $0800 is the same
        byte); default length: to the end of the NES RAM, or of WRAM."""
        base, total = self._mem(retro.MEMORY_SYSTEM_RAM)
        if length is None:
            length = (NES_RAM if address < NES_RAM else total) - address
        if address + length > total:
            raise ValueError("read past the end of WRAM")
        return ctypes.string_at(base + address, length)

    def peek(self, address):
        return self.ram(address, 1)[0]

    def peek16(self, address):
        b = self.ram(address, 2)
        return b[0] | b[1] << 8

    def write_ram(self, address, data):
        base, total = self._mem(retro.MEMORY_SYSTEM_RAM)
        if isinstance(data, int):
            data = bytes([data])
        data = bytes(data)
        if address + len(data) > total:
            raise ValueError("write past the end of WRAM")
        ctypes.memmove(base + address, data, len(data))

    def read(self, space, address=0, length=1):
        """Bytes of a space (SPACE_WRAM, _VRAM, _CGRAM, _OAM, _ROM, _ARAM: the
        sound CPU's RAM, _DSP: the DSP's 128 registers), snes9x only."""
        if not self.has_mem_api:
            raise RuntimeError("%s has no retro_snes_read (cores/patches/snes9x-mem.patch)" % self.core_path)
        buf = ctypes.create_string_buffer(length)
        n = self.lib.retro_snes_read(space, address, buf, length)
        return buf.raw[:n]

    def vram(self):
        """64 KB of VRAM."""
        if self.has_mem_api:
            return self.read(SPACE_VRAM, 0, 0x10000)
        base, total = self._mem(MEMORY_VIDEO_RAM)
        return ctypes.string_at(base, total)

    def cgram(self):
        """CGRAM: 256 BGR555 words."""
        raw = self.read(SPACE_CGRAM, 0, 512)
        return [raw[i] | raw[i + 1] << 8 for i in range(0, 512, 2)]

    def palette(self):
        return self.cgram()

    def oam(self):
        """OAM: 544 bytes (512 + the high table)."""
        return self.read(SPACE_OAM, 0, 544)

    def regs(self):
        """65816 registers and the beam position."""
        if not self.has_mem_api:
            raise RuntimeError("%s has no retro_snes_regs" % self.core_path)
        out = (ctypes.c_uint32 * 12)()
        self.lib.retro_snes_regs(out)
        names = ("pc", "a", "x", "y", "s", "d", "db", "p", "emulation",
                 "scanline", "line_cycle", "frame")
        return dict(zip(names, out))

    def sample_rate(self):
        """The core's audio sample rate (snes9x: 32040 Hz)."""
        info = retro.AvInfo()
        self.lib.retro_get_system_av_info(ctypes.byref(info))
        return info.sample_rate

    # -- video ------------------------------------------------------------------

    def image(self):
        """The last frame, RGB, cropped to HEIGHT (224) lines."""
        img = super().image()
        w, h = img.size
        top = max(0, (h - HEIGHT) // 2)
        return img.crop((0, top, w, top + min(h, HEIGHT)))
