#!/usr/bin/env python3
"""BL-189n2: reference values for the app's SC-Former transform (`SCFormerSpectrogram.swift`).

Every value comes from upstream's own code (`sc_former.py`, MIT) on synthetic input:

  * forward: upstream's `SCFormer.forward`, stopped at its first layer, so the frame count, the
    STFT and the channel order are upstream's and not a copy of them;
  * inverse: upstream's `SCFormer.istft`, on arbitrary tensors.

The model is built tiny and with random weights, for its window and methods only: no layer of it
runs, and no checkpoint is read. The inputs are f1's (`f1_make_dsp_fixtures.py`: `lcg`, `signal`),
which `HomeRecTests/Stems/F1Fixtures.swift` makes again bit for bit.

Usage (from the repo root; `--source` is the folder holding upstream's `sc_former.py`):
    <venv>/bin/python -I tools/stems/python/scformer_make_dsp_fixtures.py --source <folder> \
        [--out HomeRec/HomeRecTests/Stems/Fixtures]
"""

import argparse
import hashlib
import importlib.util
import json
import sys
from pathlib import Path

import numpy as np
import torch
from torch import nn

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from f1_make_dsp_fixtures import expand, lcg, signal, snr_db, write_f32  # noqa: E402

torch.use_deterministic_algorithms(True)
torch.set_num_threads(1)

DEFAULT_OUT = HERE.parents[2] / "HomeRec" / "HomeRecTests" / "Stems" / "Fixtures"


class Reached(Exception):
    """Raised at the network's first layer, holding what it was given."""


class Stop(nn.Module):
    def forward(self, x):
        raise Reached(x)


def upstream(source: Path, nfft: int, hop: int):
    spec = importlib.util.spec_from_file_location("sc_former_upstream", source / "sc_former.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    model = module.SCFormer(
        sources=["a", "b"], dims=[4, 8], nfft=nfft, hop_size=hop, band_SR=[0.05, 0.2, 0.2, 0.2, 0.35],
        band_stride=[1, 2, 4, 6, 10], band_kernel=[3, 2, 4, 6, 10], conv_depths=[1] * 5,
        conv_expansion=1, conv_kernel=3, num_dplayer=1, heads=1, dim_head=8, ff_mult=1).eval()
    model.first_conv = Stop()
    return model


def forward_cac(model, x: np.ndarray) -> np.ndarray:
    """[C, N] -> [2C, F, T], what upstream's network is given."""
    try:
        model(torch.from_numpy(x)[None])
    except Reached as reached:
        return reached.args[0][0].numpy().astype(np.float32)
    raise RuntimeError("upstream's forward no longer starts with first_conv")


def inverse_cac(model, m: np.ndarray, length: int) -> np.ndarray:
    """[S, 2C, F, T] -> [S, C, length], unpacked as upstream unpacks its masks."""
    t = torch.from_numpy(m)[None]
    t = t.view(1, t.shape[1], t.shape[2] // 2, 2, *t.shape[-2:])
    z = torch.view_as_complex(t.permute(0, 1, 2, 4, 5, 3).contiguous())
    return model.istft(z, length)[0].numpy().astype(np.float32)


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--source", type=Path, required=True)
    ap.add_argument("--out", type=Path, default=DEFAULT_OUT)
    args = ap.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    ref = dict(generator="tools/stems/python/scformer_make_dsp_fixtures.py", torch=torch.__version__,
               upstreamSha256=hashlib.sha256((args.source / "sc_former.py").read_bytes()).hexdigest(),
               spectrograms={})
    models = {n: upstream(args.source, n, n // 4) for n in (256, 4096)}

    def add_spec(name, nfft, length, seed, bin_ranges=None, frames=None, rt_ranges=None):
        """The STFT of a synthetic signal, and upstream's own way back from it."""
        x = signal(2, length, seed)
        m = forward_cac(models[nfft], x)
        bins = expand(bin_ranges) if bin_ranges else list(range(m.shape[1]))
        frames = list(range(m.shape[2])) if frames is None else frames
        back = inverse_cac(models[nfft], m[None], length)[0]
        samples = expand(rt_ranges) if rt_ranges else list(range(length))
        ref["spectrograms"][name] = dict(
            kind="forward", nfft=nfft, hop=nfft // 4, length=length, seed=seed, shape=list(m.shape),
            binRanges=bin_ranges, frames=frames, torchRoundTripSnrDb=snr_db(x, back),
            file=f"scformer_{name}.f32", roundTripFile=f"scformer_rt_{name}.f32", roundTripRanges=rt_ranges or [],
            sha256=write_f32(args.out / f"scformer_{name}.f32", m[:, bins][:, :, frames]),
            roundTripSha256=write_f32(args.out / f"scformer_rt_{name}.f32", back[:, samples]))

    def add_ispec(name, nfft, length, frames, stems, seed, keep_stems=None, sample_ranges=None):
        """The way back from values no STFT gives, as a network returns them: DC has an imaginary part."""
        m = lcg(seed, stems * 4 * (nfft // 2) * frames).reshape(stems, 4, nfft // 2, frames)
        y = inverse_cac(models[nfft], m, length)
        keep_stems = list(range(stems)) if keep_stems is None else keep_stems
        samples = expand(sample_ranges) if sample_ranges else list(range(length))
        ref["spectrograms"][name] = dict(
            kind="inverse", nfft=nfft, hop=nfft // 4, length=length, seed=seed, shape=list(m.shape),
            stems=keep_stems, sampleRanges=sample_ranges, file=f"scformer_{name}.f32",
            sha256=write_f32(args.out / f"scformer_{name}.f32", y[keep_stems][:, :, samples]))

    # 17 hops need 20 frames; 16 need 19, which upstream makes 20.
    add_spec("spec_even", 256, 1050, seed=41)
    add_spec("spec_odd", 256, 1000, seed=42)
    # Less than one hop: nearly all of what the transform reads is its own padding.
    add_spec("spec_tiny", 256, 50, seed=43)
    segment = 352_800
    add_spec("spec_segment", 4096, segment, seed=44,
             bin_ranges=[[0, 2048, 16], [1, 2, 1], [2047, 2048, 1]], frames=[0, 1, 2, 3, 173, 344, 345, 346, 347],
             rt_ranges=[[0, 1200, 1], [0, segment, 4999], [segment - 1200, segment, 1]])
    add_ispec("ispec_small", 256, 1000, frames=20, stems=3, seed=51)
    add_ispec("ispec_segment", 4096, segment, frames=348, stems=2, seed=52, keep_stems=[1],
              sample_ranges=[[0, 300, 1], [0, segment, 397], [segment - 300, segment, 1]])

    with open(args.out / "scformer_dsp_reference.json", "w") as fh:
        json.dump(ref, fh, sort_keys=True, separators=(",", ":"))
        fh.write("\n")
    total = sum(f.stat().st_size for f in args.out.glob("scformer_*"))
    print(f"wrote {total} bytes to {args.out}")
    for name, s in ref["spectrograms"].items():
        print(f"  {name}: {s['shape']}", f"round trip {s['torchRoundTripSnrDb']:.1f} dB" if "torchRoundTripSnrDb" in s else "")


if __name__ == "__main__":
    main()
