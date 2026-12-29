#!/usr/bin/env python3
"""Compares the SNES sound program's audio with the NES's
(tools/snes/apu_test.py makes the files; docs/snes-port.md 3.7).

    python3 -m tools.snes.apu_compare out/sound/stage2

NAME_nes.wav (Mesen, 48 kHz) against NAME_snes.wav (snes9x, 32040 Hz),
both resampled to 32 kHz mono, aligned by cross-correlating their loudness
per frame. Reported:

  * alignment: the offset found, in frames and milliseconds;
  * timing and envelope: the correlation of the loudness (dB) per frame;
  * timbre: the correlation of the log spectra (1/6-octave bands from
    60 Hz to 12 kHz) per frame, averaged; and the energy by octave band;
  * loudness: overall RMS of each, in dB;
  * pitch per voice (needs NAME_snes_<voice>.wav, from --solo): in frames
    where the channel is steady (period unchanged, sweep off, audible), the
    strongest spectral peak within a semitone of the frequency the
    registers give (pulse 1789773 / 16 (t + 1), triangle half that), its
    error in cents, and whether that peak holds the band's energy (an
    octave error would leave it empty).

Exact equality is not expected (another synthesis, DSP interpolation,
the NES's non-linear mixer and filters); the numbers say where they agree.
"""
import os
import sys
import wave

import numpy as np

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, ROOT)

RATE = 32000
FPS = 1789773 / 29780.5          # NTSC frame rate (both machines)
CPU = 1789773


def load(path):
    with wave.open(path) as w:
        rate, ch = w.getframerate(), w.getnchannels()
        data = np.frombuffer(w.readframes(w.getnframes()), dtype="<i2").astype(np.float64)
    data = data.reshape(-1, ch).mean(axis=1) / 32768.0
    t = np.arange(int(len(data) * RATE / rate)) * rate / RATE
    return np.interp(t, np.arange(len(data)), data)


def frames_rms(x):
    n = int(RATE / FPS)
    k = len(x) // n
    return np.sqrt((x[:k * n].reshape(k, n) ** 2).mean(axis=1) + 1e-12)


def db(v):
    return 20 * np.log10(np.maximum(v, 1e-6))


def align(a, b, max_frames=120):
    """Frames by which b lags a (b[i + lag] ~ a[i])."""
    ea, eb = db(frames_rms(a)), db(frames_rms(b))
    n = min(len(ea), len(eb)) - max_frames
    best = max(range(-max_frames, max_frames + 1),
               key=lambda L: np.corrcoef(ea[max_frames:n], eb[max_frames + L:n + L])[0, 1])
    return best


def bands():
    edges = 60 * 2 ** (np.arange(0, 6 * 7.65) / 6)
    return edges[edges < 12000]


def spectra(x, hop, nfft=2048):
    win = np.hanning(nfft)
    k = (len(x) - nfft) // hop
    freqs = np.fft.rfftfreq(nfft, 1 / RATE)
    edges = bands()
    idx = np.searchsorted(freqs, edges)
    out = np.zeros((k, len(edges) - 1))
    for i in range(k):
        s = np.abs(np.fft.rfft(x[i * hop:i * hop + nfft] * win)) ** 2
        out[i] = [s[idx[j]:idx[j + 1]].sum() + 1e-12 for j in range(len(edges) - 1)]
    return out


def compare_mix(nes, snes):
    lag = align(nes, snes)
    n = int(RATE / FPS)
    if lag >= 0:
        snes = snes[lag * n:]
    else:
        nes = nes[-lag * n:]
    m = min(len(nes), len(snes))
    nes, snes = nes[:m], snes[:m]
    ea, eb = db(frames_rms(nes)), db(frames_rms(snes))
    r_env_all = np.corrcoef(ea, eb)[0, 1]
    loud = (ea > -50) | (eb > -50)
    r_env = np.corrcoef(ea[loud], eb[loud])[0, 1]
    sa, sb = np.log(spectra(nes, n)), np.log(spectra(snes, n))
    rs = []
    for i in range(min(len(sa), len(sb))):
        if loud[min(i, len(loud) - 1)]:
            rs.append(np.corrcoef(sa[i], sb[i])[0, 1])
    rms_a, rms_b = np.sqrt((nes ** 2).mean()), np.sqrt((snes ** 2).mean())
    # energy by octave, each spectrum normalised to its total
    edges = bands()
    oct_a = np.exp(sa).sum(axis=0)
    oct_b = np.exp(sb).sum(axis=0)
    oct_a, oct_b = oct_a / oct_a.sum(), oct_b / oct_b.sum()
    octs = []
    for o in range(0, len(edges) - 1, 6):
        octs.append((edges[o], 10 * np.log10(oct_b[o:o + 6].sum() / oct_a[o:o + 6].sum())))
    return {"lag": lag, "env": r_env, "env_all": r_env_all, "spec": float(np.mean(rs)), "spec_p10": float(np.percentile(rs, 10)),
            "rms_nes": db(rms_a), "rms_snes": db(rms_b), "octaves": octs}


def expected(log):
    """Per frame and voice: (frequency, steady) from the registers, by the
    same rules as the program (tools/snes/apu_packets.py for the state)."""
    from tools.snes.apu_packets import ApuShadow
    sh = ApuShadow()
    out = []
    prev = {}
    for writes in log:
        p = sh.frame(writes)
        regs, active = p[:20], p[23]
        row = {}
        for v, base in (("pulse1", 0), ("pulse2", 4)):
            t = regs[base + 2] | (regs[base + 3] & 7) << 8
            sweep = regs[base + 1] & 0x80 and regs[base + 1] & 7
            vol = regs[base] & 15
            steady = (active >> (base // 4) & 1 and vol and t >= 8 and not sweep
                      and prev.get(v) == t)
            row[v] = (CPU / (16 * (t + 1)), bool(steady))
            prev[v] = t
        t = regs[10] | (regs[11] & 7) << 8
        steady = active & 4 and regs[8] & 0x80 and regs[8] & 0x7F and prev.get("tri") == t and t >= 2
        row["triangle"] = (CPU / (32 * (t + 1)), bool(steady))
        prev["tri"] = t
        out.append(row)
    return out


def pitch_errors(x, exp, voice, lag=0):
    """In windows (4 frames or 10 periods) holding one steady note: the period of the solo
    voice measured by autocorrelation (the peak within a semitone of the
    expected period, refined by a parabola), against the registers'."""
    n = int(RATE / FPS)
    errs, held = [], []
    for i, row in enumerate(exp):
        f, steady = row[voice]
        w = max(4, int(np.ceil(10 * FPS / f)))     # 4 frames, or 10 periods if longer
        if not steady or i < 2 or i + w >= len(exp) or \
                not all(exp[i + j][voice] == (f, True) for j in range(1, w)):
            continue        # the window must hold one steady note
        a = (i + lag) * n
        seg = x[a:a + w * n]
        if len(seg) < w * n or np.abs(seg).max() < 1e-3:
            continue
        seg = seg - seg.mean()
        period = RATE / f
        lo = max(2, int(period / 2 ** (1 / 12)))
        hi = int(period * 2 ** (1 / 12)) + 2
        if hi >= len(seg) // 2:
            continue
        lags = np.arange(lo - 1, hi + 2)
        r = np.array([np.dot(seg[:-L], seg[L:]) / (len(seg) - L) for L in lags])
        k = 1 + int(np.argmax(r[1:-1]))
        y0, y1, y2 = r[k - 1:k + 2]
        d = 0.5 * (y0 - y2) / (y0 - 2 * y1 + y2) if (y0 - 2 * y1 + y2) else 0
        measured = lags[k] + max(-1.0, min(1.0, d))
        errs.append(1200 * np.log2(period / measured))
        # an octave error: the autocorrelation at half the period as high
        half = int(round(period / 2))
        r_half = np.dot(seg[:-half], seg[half:]) / (len(seg) - half) if half >= 1 else 0
        held.append(y1 > 0 and r_half < 0.9 * y1)
    if not errs:
        return None
    e = np.abs(np.array(errs))
    return {"frames": len(errs), "median_cents": float(np.median(e)),
            "within_10c": float((e < 10).mean()), "peak_held": float(np.mean(held))}


VOICES = ("pulse1", "pulse2", "triangle", "noise", "dmc")


def voice_levels(name, nes, lag):
    """The gain (dB) each solo voice needs for the sum of their band
    energies per frame to fit the NES's: the voices' balance and level."""
    paths = ["%s_snes_%s.wav" % (name, v) for v in VOICES]
    if not all(os.path.exists(p) for p in paths):
        return None
    n = int(RATE / FPS)
    solos = [load(p) for p in paths]
    if lag < 0:
        nes = nes[-lag * n:]
    else:
        solos = [x[lag * n:] for x in solos]
    m = min(len(nes), *[len(x) for x in solos])
    cols = [spectra(x[:m], n) for x in solos]
    target = spectra(nes[:m], n)
    k = min(len(target), *[len(c) for c in cols])
    a = np.stack([c[:k].ravel() for c in cols], 1)
    g = np.linalg.lstsq(a, target[:k].ravel(), rcond=None)[0]
    return {v: 5 * np.log10(max(x, 1e-9)) for v, x in zip(VOICES, g)}


def main(argv):
    name = argv[0] if argv else os.path.join(ROOT, "out", "sound", "stage2")
    nes = load(name + "_nes.wav")
    snes = load(name + "_snes.wav")
    r = compare_mix(nes, snes)
    print("alignment: SNES %+d frames (%+.0f ms)" % (r["lag"], 1000 * r["lag"] / FPS))
    print("loudness per frame (dB), correlation: %.3f (all frames), %.3f (frames above -50 dB)"
          % (r["env_all"], r["env"]))
    print("log spectrum per frame, correlation: mean %.3f, 10th percentile %.3f" % (r["spec"], r["spec_p10"]))
    print("overall RMS: NES %.1f dB, SNES %.1f dB" % (r["rms_nes"], r["rms_snes"]))
    print("energy by octave, SNES vs NES (loudness-matched): " +
          ", ".join("%d Hz %+.1f dB" % (f, d) for f, d in r["octaves"]))
    gains = voice_levels(name, nes, r["lag"])
    if gains:
        print("level per voice to match the NES (least squares on band energies): " +
              ", ".join("%s %+.1f dB" % kv for kv in gains.items()))
    from tools.snes import apu_log
    log = apu_log.load(name + ".apulog")
    exp = expected(log)
    for voice in ("pulse1", "pulse2", "triangle"):
        path = "%s_snes_%s.wav" % (name, voice)
        if not os.path.exists(path):
            continue
        p = pitch_errors(load(path), exp, voice)
        if p:
            print("%-9s pitch: %d steady frames, median error %.1f cents, %.0f%% within 10 cents, "
                  "not an octave off %.0f%%" % (voice, p["frames"], p["median_cents"],
                                                        100 * p["within_10c"], 100 * p["peak_held"]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
