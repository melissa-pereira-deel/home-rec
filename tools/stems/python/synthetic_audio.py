"""Deterministic synthetic test audio for the BL-189a1 parity run.

No recorded, copyrighted or MUSDB audio: every signal here is generated from a
seed. `eval_set()` is the 10-track parity set (sines, a sweep, noise bursts and
seven synthetic "band" mixes of drums, bass, pads and a formant-synthesised
voice). `adversarial_set()` is the six G3 inputs from chapter 01, R11.

    python synthetic_audio.py --out <dir>   # writes the WAVs, for listening only
"""

from __future__ import annotations

import argparse
from pathlib import Path

import numpy as np
from scipy import signal

SR = 44100
EVAL_SECONDS = 20.0  # 4 chunks at the 5.85 s stride; the last one is short
ADVERSARIAL_SECONDS = 10.0


def _t(n: int) -> np.ndarray:
    return np.arange(n) / SR


def _peak_normalise(x: np.ndarray, dbfs: float = -1.0) -> np.ndarray:
    peak = np.abs(x).max()
    return x if peak == 0 else x * (10 ** (dbfs / 20) / peak)


def _pan(mono: np.ndarray, pos: float) -> np.ndarray:
    """Constant-power pan, pos in [-1, 1]."""
    a = (pos + 1) * np.pi / 4
    return np.stack([np.cos(a) * mono, np.sin(a) * mono])


def pink_noise(n: int, rng: np.random.Generator) -> np.ndarray:
    # Paul Kellet's economy filter on white noise: ~-3 dB/octave.
    b = [0.049922035, -0.095993537, 0.050612699, -0.004408786]
    a = [1, -2.494956002, 2.017265875, -0.522189400]
    return signal.lfilter(b, a, rng.standard_normal(n))


# --- Instruments ----------------------------------------------------------------------

def kick(n: int, hits: np.ndarray) -> np.ndarray:
    out = np.zeros(n)
    m = int(0.35 * SR)
    t = _t(m)
    f = 45 + 110 * np.exp(-t * 30)
    body = np.sin(2 * np.pi * np.cumsum(f) / SR) * np.exp(-t * 9)
    for s in hits:
        e = min(n, s + m)
        out[s:e] += body[: e - s]
    return out


def snare(n: int, hits: np.ndarray, rng: np.random.Generator) -> np.ndarray:
    out = np.zeros(n)
    m = int(0.25 * SR)
    t = _t(m)
    sos = signal.butter(2, [1500, 9000], btype="band", fs=SR, output="sos")
    for s in hits:
        noise = signal.sosfilt(sos, rng.standard_normal(m)) * np.exp(-t * 18)
        tone = 0.5 * np.sin(2 * np.pi * 190 * t) * np.exp(-t * 25)
        e = min(n, s + m)
        out[s:e] += (noise + tone)[: e - s]
    return out


def hats(n: int, hits: np.ndarray, rng: np.random.Generator) -> np.ndarray:
    out = np.zeros(n)
    m = int(0.06 * SR)
    t = _t(m)
    sos = signal.butter(4, 7000, btype="high", fs=SR, output="sos")
    for s in hits:
        e = min(n, s + m)
        out[s:e] += (signal.sosfilt(sos, rng.standard_normal(m)) * np.exp(-t * 70))[: e - s]
    return out


def bass(n: int, notes: list[tuple[int, int, float]]) -> np.ndarray:
    """notes: (start, length, frequency). Saw + sine, low-passed."""
    out = np.zeros(n)
    for s, length, f in notes:
        length = min(length, n - s)
        t = _t(length)
        phase = (f * t) % 1.0
        tone = 0.6 * (2 * phase - 1) + np.sin(2 * np.pi * f * t)
        env = np.minimum(1, t / 0.01) * np.exp(-t * 2.5)
        out[s : s + length] += tone * env
    sos = signal.butter(4, 400, btype="low", fs=SR, output="sos")
    return signal.sosfilt(sos, out)


def pad(n: int, chords: list[tuple[int, int, list[float]]], rng: np.random.Generator) -> np.ndarray:
    """Detuned saw chords through a slow low-pass: the 'other' stem."""
    out = np.zeros(n)
    for s, length, freqs in chords:
        length = min(length, n - s)
        t = _t(length)
        for f in freqs:
            for detune in (-0.004, 0.0, 0.004):
                ph = rng.uniform()
                out[s : s + length] += 2 * ((f * (1 + detune) * t + ph) % 1.0) - 1
        env = np.minimum(1, t / 0.3) * np.minimum(1, (length / SR - t) / 0.3)
        out[s : s + length] *= np.clip(env, 0, 1)
    sos = signal.butter(2, 2500, btype="low", fs=SR, output="sos")
    return signal.sosfilt(sos, out)


VOWELS = {  # first three formants (Hz)
    "a": (800, 1150, 2900), "e": (400, 1700, 2600), "i": (300, 2200, 3000),
    "o": (450, 800, 2830), "u": (325, 700, 2530),
}


def voice(n: int, phrases: list[tuple[int, int, float, str]], rng: np.random.Generator) -> np.ndarray:
    """Glottal pulse train with vibrato through three formant resonators, word-like envelopes."""
    out = np.zeros(n)
    for s, length, f0, vowel in phrases:
        length = min(length, n - s)
        t = _t(length)
        f = f0 * (1 + 0.012 * np.sin(2 * np.pi * 5.5 * t))
        phase = np.cumsum(f) / SR
        pulses = np.diff(np.floor(phase), prepend=0.0)  # one impulse per period
        src = signal.lfilter([1.0], [1.0, -0.97], pulses)  # spectral tilt
        src += 0.02 * rng.standard_normal(length)  # breath
        y = np.zeros(length)
        for k, fc in enumerate(VOWELS[vowel]):
            bw = 80 + 40 * k
            r = np.exp(-np.pi * bw / SR)
            a = [1, -2 * r * np.cos(2 * np.pi * fc / SR), r * r]
            y += signal.lfilter([1 - r], a, src) / (k + 1)
        syll = 0.5 * (1 - np.cos(2 * np.pi * np.minimum(1, t / 0.08)))  # onset
        syll *= np.minimum(1, np.maximum(0, (length / SR - t) / 0.1))
        out[s : s + length] += y * syll
    return out


# --- Tracks -----------------------------------------------------------------------------

def band_mix(seed: int, seconds: float = EVAL_SECONDS, parts=("drums", "bass", "other", "vocals")):
    """A synthetic song: returns (mix [2, N] float32, stems dict)."""
    rng = np.random.default_rng(seed)
    n = int(seconds * SR)
    bpm = rng.uniform(80, 140)
    beat = int(60 / bpm * SR)
    beats = np.arange(0, n, beat)
    root = 41.2 * 2 ** (rng.integers(0, 12) / 12)  # E1..D#2
    scale = np.array([0, 3, 5, 7, 10, 12])
    stems = {}
    if "drums" in parts:
        k = kick(n, beats[::2])
        sn = snare(n, beats[1::2], rng)
        hh = hats(n, np.arange(0, n, beat // 2), rng)
        stems["drums"] = _pan(k, 0.0) + _pan(sn, -0.1) * 0.6 + _pan(hh, 0.4) * 0.25
    if "bass" in parts:
        notes = [(int(s), beat, root * 2 ** (rng.choice(scale) / 12)) for s in beats]
        stems["bass"] = _pan(bass(n, notes), 0.0) * 0.5
    if "other" in parts:
        bar = 4 * beat
        chords = []
        for s in range(0, n, bar):
            r = root * 4 * 2 ** (rng.choice(scale[:4]) / 12)
            chords.append((s, bar, [r, r * 2 ** (3 / 12), r * 2 ** (7 / 12)]))
        stems["other"] = _pan(pad(n, chords, rng), rng.uniform(-0.6, 0.6)) * 0.12
    if "vocals" in parts:
        phrases = []
        s = int(rng.uniform(0.2, 1.0) * SR)
        while s < n:
            length = int(rng.uniform(0.25, 0.7) * SR)
            f0 = root * 8 * 2 ** (rng.choice(scale) / 12)
            phrases.append((s, length, f0, rng.choice(list(VOWELS))))
            s += length + int(rng.uniform(0.05, 0.6) * SR)
        stems["vocals"] = _pan(voice(n, phrases, rng), 0.05) * 1.2
    mix = sum(stems.values())
    scale_to = 10 ** (-1 / 20) / max(np.abs(mix).max(), 1e-12)
    return (mix * scale_to).astype(np.float32), {k: (v * scale_to).astype(np.float32) for k, v in stems.items()}


def sines(seconds: float = EVAL_SECONDS) -> np.ndarray:
    n = int(seconds * SR)
    t = _t(n)
    left = sum(np.sin(2 * np.pi * f * t) / (i + 1) for i, f in enumerate((110, 440, 1000, 3520)))
    right = sum(np.sin(2 * np.pi * f * t + 0.3) / (i + 1) for i, f in enumerate((220, 660, 2000, 7040)))
    return _peak_normalise(np.stack([left, right]), -3.0).astype(np.float32)


def sweep(seconds: float = EVAL_SECONDS) -> np.ndarray:
    n = int(seconds * SR)
    t = _t(n)
    left = signal.chirp(t, 20, seconds, 20000, method="logarithmic")
    right = signal.chirp(t, 20000, seconds, 20, method="logarithmic")
    return _peak_normalise(np.stack([left, right]), -3.0).astype(np.float32)


def noise_bursts(seed: int = 3, seconds: float = EVAL_SECONDS) -> np.ndarray:
    rng = np.random.default_rng(seed)
    n = int(seconds * SR)
    out = np.zeros((2, n))
    s = 0
    while s < n:
        length = int(rng.uniform(0.05, 1.5) * SR)
        e = min(n, s + length)
        kind = rng.integers(0, 3)
        burst = (rng.standard_normal((2, e - s)) if kind == 0 else
                 np.stack([pink_noise(e - s, rng), pink_noise(e - s, rng)]) * 8 if kind == 1 else
                 np.tile(rng.standard_normal(e - s), (2, 1)))
        out[:, s:e] = burst * rng.uniform(0.05, 0.5)
        s = e + int(rng.uniform(0.0, 1.0) * SR)
    return _peak_normalise(out, -1.0).astype(np.float32)


def eval_set() -> list[tuple[str, np.ndarray]]:
    tracks = [("sines", sines()), ("sweep", sweep()), ("noise_bursts", noise_bursts())]
    for seed in range(101, 106):
        tracks.append((f"band_{seed}", band_mix(seed)[0]))
    tracks.append(("band_instrumental", band_mix(201, parts=("drums", "bass", "other"))[0]))
    tracks.append(("band_acappella", band_mix(202, parts=("vocals",))[0]))
    return tracks


def adversarial_set() -> list[tuple[str, np.ndarray]]:
    n = int(ADVERSARIAL_SECONDS * SR)
    rng = np.random.default_rng(7)
    t = _t(n)
    pink = np.stack([pink_noise(n, rng), pink_noise(n, rng)])
    pink *= 10 ** (-90 / 20) / np.sqrt(np.mean(pink ** 2))  # -90 dBFS RMS
    square = np.tile(np.sign(np.sin(2 * np.pi * 100 * t)), (2, 1))
    song = band_mix(103, ADVERSARIAL_SECONDS)[0].astype(np.float64)
    left_only = song.copy()
    left_only[1] = 0
    return [
        ("silence", np.zeros((2, n), np.float32)),
        ("pink_-90dBFS", pink.astype(np.float32)),
        ("square_100Hz_fullscale", square.astype(np.float32)),
        ("dc_+0.5", np.full((2, n), 0.5, np.float32)),
        ("left_channel_only", left_only.astype(np.float32)),
        ("clipped_+12dB", np.clip(song * 10 ** (12 / 20), -1, 1).astype(np.float32)),
    ]


def main() -> None:
    import soundfile as sf
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", type=Path, required=True)
    args = ap.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    for name, x in eval_set() + adversarial_set():
        sf.write(args.out / f"{name}.wav", x.T, SR, subtype="FLOAT")
        print(name, x.shape, f"peak {np.abs(x).max():.3f}")


if __name__ == "__main__":
    main()
