#!/usr/bin/env python3
"""BL-189f1: numeric reference fixtures for the stem engine's model-free DSP.

Every reference is produced by Demucs's *own* functions, called unbound on a duck-typed
`self` (no weights are loaded, nothing is downloaded):

  * `HTDemucs._spec` + `HTDemucs._magnitude`  -> forward STFT in the CaC layout
  * `HTDemucs._mask` + `HTDemucs._ispec`      -> inverse STFT of a CaC tensor
  * `demucs.apply.apply_model` (split=True, shifts=0) with a recording stand-in model
                                              -> segment plan, padding, trims, transition
                                                 weights and the overlap-add normalisation
  * NumPy float64, ddof=1                      -> whole-track statistics (`api.py` semantics)

Inputs are synthetic and defined in exact float32 integer arithmetic (an LCG plus a sawtooth),
so the Swift tests regenerate the identical samples instead of reading stored audio. Only
small numeric references are written (well under 200 KB in total).

Usage (from the repo root):
    .claude/stems/venv/bin/python -I tools/stems/python/f1_make_dsp_fixtures.py \
        [--out HomeRec/HomeRecTests/Stems/Fixtures]

The Swift side of the input generators lives in `HomeRecTests/Stems/F1Fixtures.swift`; the two
must change together.
"""

import argparse
import hashlib
import json
import math
import os
import types
from fractions import Fraction

import numpy as np
import torch

import demucs
from demucs.apply import apply_model
from demucs.htdemucs import HTDemucs

torch.use_deterministic_algorithms(True)
torch.set_num_threads(1)

DEFAULT_OUT = os.path.join(
    os.path.dirname(__file__), "..", "..", "..", "HomeRec", "HomeRecTests", "Stems", "Fixtures"
)


# --------------------------------------------------------------------------------------------
# Deterministic inputs (mirrored exactly in Swift)
# --------------------------------------------------------------------------------------------

def lcg(seed: int, count: int) -> np.ndarray:
    """Numerical Recipes LCG; each sample is the top 24 bits as a signed value / 2^23.

    Exactly representable in float32, so Swift's `Float` reproduces every bit.
    """
    out = np.empty(count, dtype=np.float32)
    state = seed & 0xFFFFFFFF
    scale = np.float32(1.0 / 8388608.0)
    for i in range(count):
        state = (1664525 * state + 1013904223) & 0xFFFFFFFF
        signed = state - (1 << 32) if state >= (1 << 31) else state
        out[i] = np.float32(signed >> 8) * scale
    return out


def signal(channels: int, length: int, seed: int) -> np.ndarray:
    """[channels, length] float32: 0.5*noise + 0.25*saw + dc, each op rounded to float32."""
    dc = [np.float32(0.0625), np.float32(-0.03125)]
    n = np.arange(length, dtype=np.int64)
    rows = []
    for c in range(channels):
        noise = lcg(seed + 7919 * c, length)
        saw = ((n * (37 + 11 * c)) % 1024 - 512).astype(np.float32) / np.float32(512)
        x = (np.float32(0.5) * noise + np.float32(0.25) * saw).astype(np.float32)
        x = (x + dc[c % 2]).astype(np.float32)
        rows.append(x)
    return np.stack(rows).astype(np.float32)


# --------------------------------------------------------------------------------------------
# Demucs functions on a duck-typed self
# --------------------------------------------------------------------------------------------

def ht_self(nfft: int, hop: int):
    return types.SimpleNamespace(
        hop_length=hop, nfft=nfft, cac=True, wiener_iters=0, training=False, end_iters=0
    )


def forward_cac(x: np.ndarray, nfft: int, hop: int) -> np.ndarray:
    """`_spec` then `_magnitude`: [C, N] -> [2C, F, T] float32."""
    me = ht_self(nfft, hop)
    z = HTDemucs._spec(me, torch.from_numpy(x)[None])
    m = HTDemucs._magnitude(me, z)
    return m[0].numpy().astype(np.float32)


def inverse_cac(m: np.ndarray, nfft: int, hop: int, length: int) -> np.ndarray:
    """`_mask` then `_ispec`: [S, 2C, F, T] -> [S, C, length] float32."""
    me = ht_self(nfft, hop)
    zout = HTDemucs._mask(me, None, torch.from_numpy(m)[None])
    x = HTDemucs._ispec(me, zout, length)
    return x[0].numpy().astype(np.float32)


def snr_db(ref: np.ndarray, test: np.ndarray) -> float:
    ref = ref.astype(np.float64)
    err = test.astype(np.float64) - ref
    return 10 * math.log10(np.sum(ref * ref) / max(np.sum(err * err), 1e-300))


# --------------------------------------------------------------------------------------------
# Segment plan via apply_model
# --------------------------------------------------------------------------------------------

class Recorder(torch.nn.Module):
    """Stand-in model: records every padded window it is given.

    mode 'identity': each source returns (source index + 1) * input, so overlap-add must
    reconstruct the mix exactly.
    mode 'constant': call k returns the constant k + 1, so the output is sum(w*c)/sum(w).
    """

    def __init__(self, segment_length: int, samplerate: int):
        super().__init__()
        self.samplerate = samplerate
        self.segment = Fraction(segment_length, samplerate)
        self.sources = ["a", "b"]
        self.audio_channels = 2
        self.segment_length = segment_length
        self.windows = []
        self.mode = "identity"

    def valid_length(self, length):
        assert length <= self.segment_length
        return self.segment_length

    def forward(self, x):
        assert x.shape[-1] == self.segment_length
        self.windows.append(x[0, 0].clone())
        if self.mode == "identity":
            return torch.stack([x, 2 * x], dim=1)
        k = len(self.windows)
        return torch.full((x.shape[0], 2, x.shape[1], x.shape[2]), float(k))


def plan_case(L: int, sr: int, N: int, overlap: float, power: float):
    model = Recorder(L, sr)
    n = torch.arange(1, N + 1, dtype=torch.float32)
    mix = torch.stack([n, -n])[None]
    assert float(N) < 2 ** 24, "marker samples must stay exact in float32"

    out = apply_model(model, mix, shifts=0, split=True, overlap=overlap,
                      transition_power=power)
    # Identity reconstructs the mix (sum w*x / sum w == x up to float32 rounding).
    assert torch.allclose(out[0, 0], mix[0], rtol=2e-6, atol=0), (L, N)
    assert torch.allclose(out[0, 1], 2 * mix[0], rtol=2e-6, atol=0), (L, N)

    # Formulae from demucs/apply.py, checked against what apply_model actually fed the model.
    stride = int((1 - overlap) * L)
    chunks = []
    for k, offset in enumerate(range(0, N, stride)):
        length = min(L, N - offset)
        delta = L - length
        start = offset - delta // 2
        src_start, src_end = max(0, start), min(N, start + L)
        pad_left, pad_right = src_start - start, start + L - src_end
        w = model.windows[k].numpy()
        nz = np.nonzero(w)[0]
        assert nz[0] == pad_left and nz[-1] == L - 1 - pad_right, (L, N, k)
        assert int(w[pad_left]) - 1 == src_start and int(w[nz[-1]]) == src_end, (L, N, k)
        chunks.append(dict(offset=offset, length=length, sourceStart=src_start,
                           sourceEnd=src_end, padLeft=pad_left, padRight=pad_right,
                           trimLeft=delta // 2, trimRight=delta - delta // 2))
    assert len(chunks) == len(model.windows)

    weight = torch.cat([torch.arange(1, L // 2 + 1), torch.arange(L - L // 2, 0, -1)])
    weight = (weight / weight.max()) ** power

    model.windows.clear()
    model.mode = "constant"
    const_out = apply_model(model, mix, shifts=0, split=True, overlap=overlap,
                            transition_power=power)[0, 0, 0].numpy()

    if L <= 64:
        w_idx = list(range(L))
    else:
        h = L // 2
        w_idx = sorted({0, 1, 2, h - 2, h - 1, h, h + 1, h + 2, L - 3, L - 2, L - 1,
                        L // 3, (2 * L) // 3, 12345 % L})
    if N <= 64:
        probes = list(range(N))
    else:
        probes = {0, 1, N - 2, N - 1, N // 2}
        for c in chunks:
            for edge in (c["offset"], c["offset"] + c["length"]):
                for d in (-2, -1, 0, 1, 2):
                    if 0 <= edge + d < N:
                        probes.add(edge + d)
        probes = sorted(probes)

    return dict(
        segmentLength=L, sampleRate=sr, totalFrames=N, overlap=overlap,
        transitionPower=power, stride=stride, chunks=chunks,
        weightIndices=w_idx, weights=[float(weight[i]) for i in w_idx],
        olaProbeFrames=probes, olaProbeValues=[float(const_out[i]) for i in probes],
    )


# --------------------------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------------------------

def expand(ranges):
    """Sorted union of [start, stop, step] ranges (the Swift tests expand them the same way)."""
    return sorted(set(i for a, b, c in ranges for i in range(a, b, c)))


def write_f32(path: str, array: np.ndarray) -> str:
    data = np.ascontiguousarray(array, dtype="<f4").tobytes()
    with open(path, "wb") as fh:
        fh.write(data)
    return hashlib.sha256(data).hexdigest()


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--out", default=DEFAULT_OUT)
    args = ap.parse_args()
    out_dir = os.path.abspath(args.out)
    os.makedirs(out_dir, exist_ok=True)
    ref = dict(generator="tools/stems/python/f1_make_dsp_fixtures.py",
               demucs=demucs.__version__, torch=torch.__version__, spectrograms={})

    def add_spec(name, nfft, hop, length, seed, bin_ranges=None, frames=None, rt_ranges=None):
        x = signal(2, length, seed)
        m = forward_cac(x, nfft, hop)  # [4, F, T]
        bins = expand(bin_ranges) if bin_ranges else list(range(m.shape[1]))
        frames = list(range(m.shape[2])) if frames is None else frames
        sel = m[:, bins][:, :, frames]
        sha = write_f32(os.path.join(out_dir, f"f1_{name}.f32"), sel)
        # Demucs's own round trip, for comparison with the Swift one.
        back = inverse_cac(m[None], nfft, hop, length)[0]
        entry = dict(
            kind="forward", nfft=nfft, hop=hop, length=length, seed=seed,
            shape=[4, m.shape[1], m.shape[2]], binRanges=bin_ranges, frames=frames,
            file=f"f1_{name}.f32", sha256=sha, torchRoundTripSnrDb=snr_db(x, back))
        if rt_ranges is not None:
            # Samples of _ispec(_spec(x)) itself, [2, len(samples)]; an empty
            # list of ranges means every sample.
            samples = expand(rt_ranges) if rt_ranges else list(range(length))
            entry.update(roundTripFile=f"f1_rt_{name}.f32", roundTripRanges=rt_ranges,
                         roundTripSha256=write_f32(os.path.join(out_dir, f"f1_rt_{name}.f32"),
                                                   back[:, samples]))
        ref["spectrograms"][name] = entry

    def add_ispec(name, nfft, hop, length, stems, seed, keep_stems=None, sample_ranges=None):
        F, T = nfft // 2, math.ceil(length / hop)
        m = lcg(seed, stems * 4 * F * T).reshape(stems, 4, F, T)
        y = inverse_cac(m, nfft, hop, length)  # [S, 2, length]
        keep_stems = list(range(stems)) if keep_stems is None else keep_stems
        samples = expand(sample_ranges) if sample_ranges else list(range(length))
        sel = y[keep_stems][:, :, samples]
        sha = write_f32(os.path.join(out_dir, f"f1_{name}.f32"), sel)
        ref["spectrograms"][name] = dict(
            kind="inverse", nfft=nfft, hop=hop, length=length, seed=seed,
            shape=[stems, 4, F, T], stems=keep_stems, sampleRanges=sample_ranges,
            file=f"f1_{name}.f32", sha256=sha)

    # Forward STFT.
    add_spec("spec_small", 256, 64, 1000, seed=11)
    # Shorter than the right-hand reflect pad: pad1d's zero-extension path.
    add_spec("spec_tiny", 256, 64, 100, seed=14, rt_ranges=[])
    add_spec("spec_htdemucs_tiny", 4096, 1024, 1000, seed=15,
             bin_ranges=[[0, 2048, 8], [2047, 2048, 1]], rt_ranges=[])
    add_spec("spec_htdemucs_short", 4096, 1024, 5000, seed=12,
             bin_ranges=[[0, 2048, 8], [1, 4, 1], [2045, 2048, 1]])
    add_spec("spec_htdemucs_segment", 4096, 1024, 343980, seed=13,
             bin_ranges=[[0, 2048, 16], [1, 2, 1], [2047, 2048, 1]],
             frames=[0, 1, 2, 167, 333, 334, 335],
             rt_ranges=[[0, 1600, 1], [0, 343980, 4999], [343980 - 1600, 343980, 1]])

    # Inverse STFT of arbitrary CaC tensors (as a network would emit, DC imag included).
    add_ispec("ispec_small", 256, 64, 1000, stems=3, seed=21)
    add_ispec("ispec_htdemucs_short", 4096, 1024, 3001, stems=2, seed=22, keep_stems=[1])
    add_ispec("ispec_htdemucs_segment", 4096, 1024, 343980, stems=1, seed=23,
              sample_ranges=[[0, 300, 1], [0, 343980, 397], [343980 - 300, 343980, 1]])

    # CaC layout with labelled values: _magnitude (pack) and _mask (unpack).
    C, F, T, S = 2, 3, 4, 2
    lab = torch.zeros(1, C, F, T, dtype=torch.complex64)
    for c in range(C):
        for f in range(F):
            for t in range(T):
                v = 100 * c + 10 * f + t
                lab[0, c, f, t] = complex(v, -v - 0.5)
    packed = HTDemucs._magnitude(ht_self(4, 1), lab)[0].reshape(-1)
    flat = torch.arange(S * 2 * C * F * T, dtype=torch.float32).reshape(1, S, 2 * C, F, T)
    unpacked = HTDemucs._mask(ht_self(4, 1), None, flat)[0]
    ref["cacLayout"] = dict(
        channels=C, bins=F, frames=T, sources=S,
        packed=[float(v) for v in packed],
        unpackedReal=[float(v) for v in unpacked.real.reshape(-1)],
        unpackedImag=[float(v) for v in unpacked.imag.reshape(-1)])

    # Segment plans: the HTDemucs segment, a 0.5 s synthetic segment, and tiny exhaustive ones.
    cases = []
    for N in (66150, 88200, 343980, 343981, 343980 * 2 + 17, 343980 * 5 + 12345):
        cases.append(plan_case(343980, 44100, N, 0.25, 1.0))
    for N in (1, 22049, 22050, 22051, 44100, 100000):
        cases.append(plan_case(22050, 44100, N, 0.25, 1.0))
    for N in (5, 8, 9, 23):
        cases.append(plan_case(8, 16, N, 0.25, 2.0))
    for N in (3, 7, 20):
        cases.append(plan_case(7, 16, N, 0.25, 1.0))
    ref["plans"] = cases

    # Whole-track statistics, api.py semantics: mono = mean over channels, unbiased std.
    x = signal(2, 66150, seed=31)
    mono = (x[0].astype(np.float64) + x[1].astype(np.float64)) / 2
    ref_t = torch.from_numpy(x).mean(0)
    ref["statistics"] = dict(
        seed=31, length=66150,
        mean=float(mono.mean()), std=float(mono.std(ddof=1)),
        peak=float(np.abs(x).max()),
        torchFloat32Mean=float(ref_t.mean()), torchFloat32Std=float(ref_t.std()))

    with open(os.path.join(out_dir, "f1_dsp_reference.json"), "w") as fh:
        json.dump(ref, fh, sort_keys=True, separators=(",", ":"))
        fh.write("\n")
    total = sum(os.path.getsize(os.path.join(out_dir, f))
                for f in os.listdir(out_dir) if f.startswith("f1_"))
    print(f"wrote f1 fixtures to {out_dir}: {total} bytes")
    for name, s in ref["spectrograms"].items():
        if "torchRoundTripSnrDb" in s:
            print(f"  {name}: torch round trip {s['torchRoundTripSnrDb']:.1f} dB")


if __name__ == "__main__":
    main()
