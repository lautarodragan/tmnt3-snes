#!/usr/bin/env python3
"""The standalone test of the SPC700 sound driver (docs/snes-native.md 6):
the NES driver (bank 26, run by Mesen on the NES ROM) and its SPC700
translation (tools/snes/sound_xlate.py, run by tools/snes/spc_cpu.py) fed
the same requests and ticks; their APU register writes compared run for
run.

    python3 -m tools.snes.sound_harness record stage2 --frames 6000 --out out/sound/stage2.runs
    python3 -m tools.snes.sound_harness compare out/sound/stage2.runs

record: from power-on, a play of tools/emu/plays.py in Mesen with the write
watch on the APU and the driver's entry points; per run of sound_frame:
the requests made since the last run (play_sound's sound_start id,
stop_all_sounds, bank 5's store to sound_channel_id+4, bank 30's clear of
$0400-$07FF (clear_game_ram: the driver's $07C0-$07FB), APU stores from
outside the driver), game_paused as the run read it, and the APU writes
of its packet (those of the requests and the run's own: what the SNES
port's 65816 side sends as one packet). compare: the SPC700 driver from
a cleared RAM, each run's requests then sound_frame, its stores to the
packet's registers against the NES's writes, in order.
"""
import argparse
import os
import pickle
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, ROOT)

from tools.snes import disasm, sound_xlate  # noqa: E402

BANK_1A = 0x1A
# the harness's ARAM places of the channel banks (the ROM's layout: apu_build)
HARNESS_BANKS = {0x1B: 0xC000, 0x1C: 0xE000, 0x1D: 0x2000, 0x0F: 0x4000}
ORG = 0x6000


def nes_labels(lbl=None):
    """Bank $1A's labels: their NES addresses."""
    return sound_xlate.data_labels(lbl)


def record(play_name, frames, lbl, rom=None, audio=None):
    """[run] from power-on (audio, a list: gets each emulated frame's (runs so
    far, the core's audio) until `frames` of them): each {'req': [...], 'paused': v, 'writes': [(reg, v)]}."""
    from tools.emu import plays, retro
    from tools.emu.rom import rom_path
    L = nes_labels(lbl)
    sf = L["sound_frame"]
    stop_loop = L["sound_stop_all"] + 3          # its `sta sound_channel_id,x`
    c = retro.Console(rom_path(rom), audio=audio is not None)
    c.watch(0x4000, 0x16)
    for a in (0x45, 0x0110, 0x010C, 0x0120, 0x07C0):
        c.watch(a)
    c.watch(0x2A)
    c.watch(0xE9)
    c.watch_reads(0x45)
    runs, pend_req, pend_w = [], [], []
    st = {"run": None, "paused": 0}

    def bank(loc):
        return None if loc & 0x01000000 else (loc & 0xFFFFFF) >> 13

    def take():
        for pc, loc, addr, val, frame, dummy, is_read in c.watch_log(reads=True):
            if dummy:
                continue
            b = bank(loc)
            run = st["run"]
            if run is not None and not is_read and addr in (0x2A, 0xE9) and b == 0x1E:
                st["run"] = run = None      # (update_sound's dec sound_call_busy, update_sound_lagged's
                                            # store of bank_select_copy: IRQs come in the runs)
            if is_read:
                if addr == 0x45 and pc == sf:
                    run = {"req": pend_req[:], "paused": st["paused"], "writes": pend_w[:], "frame": frame}
                    pend_req.clear()
                    pend_w.clear()
                    runs.append(run)
                    st["run"] = run
                continue
            if 0x4000 <= addr <= 0x4015 and addr != 0x4014:
                w = (addr - 0x4000, val)
                if run is not None:
                    run["writes"].append(w)
                else:
                    pend_w.append(w)
                    if b != BANK_1A:
                        pend_req.append(("w",) + w)
            elif addr == 0x45:
                st["paused"] = val
            elif run is None and addr == 0x0120 and b == BANK_1A:
                pend_req.append(("start", val))
            elif run is None and addr == 0x010C and pc == stop_loop:
                pend_req.append(("stop",))
            elif addr == 0x0110 and b != BANK_1A:
                pend_req.append(("ch4", val))
            elif addr == 0x07C0 and b == 0x1E:
                pend_req.append(("clear7",))    # clear_game_ram, clear_stage_ram: $0400-$07FF

    run1 = c.run

    def run(n=1):
        for _ in range(n):
            run1(1)
            take()
            if audio is not None:
                audio.append((len(runs), bytes(c.take_audio())))
    c.run = run
    play = plays.PLAYS[play_name]
    p = plays.Play(play.name, play.stage, frames, play.seed, players=play.players,
                   menu=play.menu, aim=play.aim, scroll=play.scroll)
    done = 0
    for _ in plays.run(c, p, every=100):
        done += 1
        if len(runs) >= frames:
            break
    # (the core keeps the watches, not the console: off, for the next console
    # in this process)
    c.watch(0x4000, 0x16, on=False)
    for a in (0x45, 0x0110, 0x010C, 0x0120, 0x07C0, 0x2A, 0xE9):
        c.watch(a, on=False)
    c.watch_reads(0x45, on=False)
    c.close()
    return runs


class SpcDriver:
    """The translated driver in the Python SPC700 model, with the channel
    banks at HARNESS_BANKS and bank $1A's data at its NES address."""

    def __init__(self, lbl, scratch, nes=None, image=None):
        """image: (bytes, info) of tools/snes/apu_build.build (the
        ROM's sound program, at its layout) instead of the harness's."""
        from tools.snes import spc_cpu
        if image:
            data, info = image
            mem = bytearray(0x10000)
            mem[0x0200:0x0200 + len(data)] = data
            self.labels = info["labels"]
            self.at, self.code_end = info["driver"]
        else:
            t = sound_xlate.Translator(lbl)
            rom = open(nes or disasm.NES_ROM, "rb").read()[16:16 + 0x40000]
            delta = [0] * 32
            for b, at in HARNESS_BANKS.items():
                delta[b] = ((at >> 8) - 0xC0) & 0xFF
            tail = "snd_bank_delta:\n\t.byte " + ", ".join("$%02X" % d for d in delta) + "\n"
            self.at, code, self.labels = sound_xlate.assemble(scratch, t, "\t.org $%04X\n" % ORG, tail)
            mem = bytearray(0x10000)
            mem[self.at:self.at + len(code)] = code
            lo = nes_labels(lbl)[sound_xlate.END]
            mem[lo:0xC000] = rom[BANK_1A * 0x2000 + lo - 0xA000:(BANK_1A + 1) * 0x2000]
            for b, at in HARNESS_BANKS.items():
                mem[at:at + 0x2000] = rom[b * 0x2000:(b + 1) * 0x2000]
            self.code_end = self.at + len(code)
            assert self.code_end <= 0xA000 and lo >= 0xA000
        self.mem = mem
        self.cpu = spc_cpu.Spc(mem)
        self.out = []
        w4015 = self.labels["snd_w4015"]
        pkt = sound_xlate.PKT

        def store(a, v):
            if pkt <= a < pkt + 0x14:
                self.out.append((a - pkt, v))
            elif self.at <= a < self.code_end and a not in self.jmp_operand:
                raise RuntimeError("store into the code at $%04X" % a)

        def call(target, cpu):
            if target == w4015:
                self.out.append((0x15, cpu.a))
        self.jmp_operand = (self.labels["snd_jmp"] + 1, self.labels["snd_jmp"] + 2)
        self.cpu.on_store = store
        self.cpu.on_call = call

    def run(self, r):
        """The APU writes of one recorded run."""
        self.out = []
        L, mem = self.labels, self.mem
        for q in r["req"]:
            if q[0] == "start":
                self.cpu.call(L["sound_start"], a=q[1])
            elif q[0] == "stop":
                self.cpu.call(L["sound_stop_all"])
            elif q[0] == "ch4":
                mem[0x0110] = q[1]
            elif q[0] == "clear7":
                a = sound_xlate.SND_RAM7
                mem[a:a + 0x3C] = bytes(0x3C)
            elif q[0] == "w":
                self.out.append((q[1], q[2]))
        mem[sound_xlate.DP["snd_paused"]] = r["paused"]
        self.cpu.call(L["sound_frame"])
        return self.out


def compare(runs, lbl, scratch, verbose=5, image=None):
    d = SpcDriver(lbl, scratch, image=image)
    bad = 0
    d.run_cycles = []
    for i, r in enumerate(runs):
        c0 = d.cpu.cycles
        got = d.run(r)
        d.run_cycles.append(d.cpu.cycles - c0)
        if got != r["writes"]:
            bad += 1
            if bad <= verbose:
                print("run %d: requests %s paused %d\n  NES %s\n  SPC %s" % (
                    i, r["req"], r["paused"],
                    " ".join("%02X=%02X" % w for w in r["writes"]),
                    " ".join("%02X=%02X" % w for w in got)))
    return bad, d


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("cmd", choices=("record", "compare"))
    ap.add_argument("arg")
    ap.add_argument("--frames", type=int, default=6000)
    ap.add_argument("--out")
    ap.add_argument("--lbl", help="an ld65 -Ln file for bank $1A's labels (default: the NES build's)")
    ap.add_argument("--scratch", default=os.path.join(disasm.BUILD, "sound_harness.s"))
    ap.add_argument("--rom-layout", action="store_true",
                    help="compare: the sound program as the ROM has it (apu_build.build)")
    a = ap.parse_args(argv)
    if a.cmd == "record":
        runs = record(a.arg, a.frames, a.lbl)
        os.makedirs(os.path.dirname(os.path.abspath(a.out)), exist_ok=True)
        with open(a.out, "wb") as f:
            pickle.dump(runs, f)
        print("%d runs, %d requests, %d writes" % (len(runs), sum(len(r["req"]) for r in runs),
                                                   sum(len(r["writes"]) for r in runs)))
    else:
        runs = pickle.load(open(a.arg, "rb"))
        image = None
        if a.rom_layout:
            from tools.snes import apu_build
            image = apu_build.build(disasm.NES_ROM, disasm.CDL, a.lbl)
        bad, d = compare(runs, a.lbl, a.scratch, image=image)
        rc = sorted(d.run_cycles)
        print("%d runs, %d differ; SPC700 instructions %.0f a run; cycles a run: mean %.0f, "
              "99%% %d, max %d (of about 17000 a frame)" % (
                  len(runs), bad, d.cpu.steps / max(1, len(runs)), sum(rc) / max(1, len(rc)),
                  rc[len(rc) * 99 // 100], rc[-1]))
        sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main(sys.argv[1:])
