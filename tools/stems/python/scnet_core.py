"""SCNet network body for Core ML conversion (BL-189a6, exploratory).

SCNet (https://github.com/starrytong/SCNet, MIT) is a spectrogram-only model: STFT, network,
iSTFT. As with HTDemucs, the converted graph holds the network only. It starts after the CaC
reshape in `SCNet.forward` and ends before `view_as_complex`; the in-forward spectral
normalisation stays inside.

The upstream source is not vendored. `load_modules()` imports the two model files from a local
clone, so the graph is the authors' code with two edits that keep the values. The separation
network calls rfft/irfft along the frame axis, and complex tensors do not convert: the frame
count is fixed, so both become products with constant DFT matrices. And the non-overlapping
transposed convolutions become pointwise ones (see `BandUpsample`).

No checkpoint is loaded anywhere here: weights are random, which settles op support, numerical
parity, size and speed, and says nothing about separation quality.
"""

from __future__ import annotations

import importlib.util
import math
import sys
import types
from pathlib import Path

import torch
from torch import nn

SAMPLE_RATE = 44100
SEGMENT_FRAMES = 485100  # 11 s: the training segment in the paper and in every public config
NFFT, HOP = 4096, 1024
FREQ_BINS = NFFT // 2 + 1  # 2049: unlike HTDemucs, the Nyquist bin is kept
SOURCES = ("drums", "bass", "other", "vocals")
INPUT_SPEC, OUTPUT_SPEC = "spec", "spec_out"

# Architecture settings of the public checkpoints, copied from their published configs.
CONFIGS = {
    # starrytong/SCNet conf/config.yaml
    "base": dict(dims=[4, 32, 64, 128], band_SR=[0.175, 0.392, 0.433], band_stride=[1, 4, 16],
                 band_kernel=[3, 4, 16], conv_depths=[3, 2, 1], num_dplayer=6),
    # ZFTurbo release v1.0.9, config_musdb18_scnet_large_starrytong.yaml
    "large": dict(dims=[4, 64, 128, 256], band_SR=[0.225, 0.372, 0.403], band_stride=[1, 4, 16],
                  band_kernel=[3, 4, 16], conv_depths=[3, 2, 1], num_dplayer=6),
    # ZFTurbo release v1.0.15, config_musdb18_scnet_xl_more_wide_v5.yaml
    "xl-ihf": dict(dims=[4, 64, 128, 256], band_SR=[0.230, 0.370, 0.400], band_stride=[1, 4, 4],
                   band_kernel=[3, 4, 4], conv_depths=[3, 3, 3], num_dplayer=8),
}


def load_modules(source: Path):
    """Import `SCNet.py` and `separation.py` from a clone, without running its `__init__`."""
    folder = Path(source) / "scnet"
    package = types.ModuleType("scnet_upstream")
    package.__path__ = [str(folder)]
    sys.modules["scnet_upstream"] = package
    loaded = {}
    for name in ("separation", "SCNet"):
        spec = importlib.util.spec_from_file_location(f"scnet_upstream.{name}", folder / f"{name}.py")
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        loaded[name] = module
    return loaded["SCNet"], loaded["separation"]


def build(source: Path, config: str, seed: int = 0) -> nn.Module:
    """The upstream model with random weights."""
    scnet, _ = load_modules(source)
    torch.manual_seed(seed)
    return scnet.SCNet(sources=list(SOURCES), **CONFIGS[config]).eval()


def padding(frames: int) -> int:
    """`SCNet.forward`'s end padding: whole hops, and an even frame count for the rfft."""
    pad = HOP - frames % HOP
    if (frames + pad) // HOP % 2 == 0:
        pad += HOP
    return pad


def spec_frames(frames: int) -> int:
    return (frames + padding(frames)) // HOP + 1


def reference_spec(model: nn.Module, mix: torch.Tensor) -> torch.Tensor:
    """[1, 2, L] -> CaC [1, 4 (L.re, L.im, R.re, R.im), 2049, T]. No window: upstream passes none."""
    x = nn.functional.pad(mix, (0, padding(mix.shape[-1])))[0]
    z = torch.stft(x, NFFT, HOP, NFFT, window=torch.ones(NFFT), center=True, normalized=True,
                   return_complex=True)
    return torch.view_as_real(z).permute(0, 3, 1, 2).reshape(1, 4, z.shape[-2], z.shape[-1])


def reference_wave(model: nn.Module, spec_out: torch.Tensor, frames: int) -> torch.Tensor:
    """[1, 4, 4, 2049, T] -> [1, 4 sources, 2, L]."""
    _, S, _, Fq, T = spec_out.shape
    x = spec_out.reshape(-1, 2, Fq, T).permute(0, 2, 3, 1).contiguous()
    x = torch.istft(torch.view_as_complex(x), NFFT, HOP, NFFT, window=torch.ones(NFFT), center=True,
                    normalized=True)
    return x.reshape(1, S, 2, -1)[..., :frames]


class MatrixRFFT(nn.Module):
    """`FeatureConversion(inverse=False)`: orthonormal rfft over the last axis, re and im stacked."""

    def __init__(self, n: int):
        super().__init__()
        angle = 2 * math.pi * torch.outer(torch.arange(n), torch.arange(n // 2 + 1)).double() / n
        self.register_buffer("re", (angle.cos() / math.sqrt(n)).float())
        self.register_buffer("im", (-angle.sin() / math.sqrt(n)).float())

    def forward(self, x):
        return torch.cat([torch.matmul(x, self.re), torch.matmul(x, self.im)], dim=1)


class MatrixIRFFT(nn.Module):
    """`FeatureConversion(inverse=True)`: the orthonormal inverse, back to n real frames."""

    def __init__(self, n: int, channels: int):
        super().__init__()
        self.half = channels // 2
        angle = 2 * math.pi * torch.outer(torch.arange(n // 2 + 1), torch.arange(n)).double() / n
        # Bins other than DC and Nyquist stand for themselves and their conjugate.
        weight = torch.full((n // 2 + 1, 1), 2.0, dtype=torch.float64)
        weight[0] = weight[-1] = 1.0
        self.register_buffer("re", (weight * angle.cos() / math.sqrt(n)).float())
        self.register_buffer("im", (-weight * angle.sin() / math.sqrt(n)).float())

    def forward(self, x):
        return torch.matmul(x[:, :self.half], self.re) + torch.matmul(x[:, self.half:], self.im)


class BandUpsample(nn.Module):
    """A `ConvTranspose2d` whose kernel equals its stride, as a pointwise convolution and a reshape.

    Same arithmetic: each input bin writes its own `k` output bins, with no overlap. Core ML's CPU
    compiler (BNNS) rejects the 16-bin transposed convolution of the base and large configs and
    falls back to a path that is about 20 dB less exact. Op placement does not change.
    """

    def __init__(self, layer: nn.ConvTranspose2d):
        super().__init__()
        self.k, self.out = layer.kernel_size[0], layer.out_channels
        self.conv = nn.Conv2d(layer.in_channels, self.out * self.k, 1)
        with torch.no_grad():
            self.conv.weight.copy_(layer.weight[..., 0].reshape(layer.in_channels, -1).t()[..., None, None])
            self.conv.bias.copy_(layer.bias.repeat_interleave(self.k))

    def forward(self, x):
        B, _, Fq, T = x.shape
        x = self.conv(x).reshape(B, self.out, self.k, Fq, T).permute(0, 1, 3, 2, 4)
        return x.reshape(B, self.out, Fq * self.k, T)


class SCNetCore(nn.Module):
    """`spec` -> `spec_out`. Body of upstream `SCNet.forward` between the STFT and the iSTFT."""

    def __init__(self, model: nn.Module, frames: int = SEGMENT_FRAMES):
        super().__init__()
        self.m = model
        n = spec_frames(frames)
        for _, up in model.decoder:
            for i, layer in enumerate(up.convtrs):
                if layer.kernel_size == layer.stride:
                    up.convtrs[i] = BandUpsample(layer)
        conversions = model.separation_net.feature_conversion
        for i, conv in enumerate(conversions):
            conversions[i] = MatrixIRFFT(n, conv.channels) if conv.inverse else MatrixRFFT(n)

    def forward(self, spec):
        m = self.m
        x = spec
        B, _, Fq, T = x.shape
        mean = x.mean(dim=(1, 2, 3), keepdim=True)
        std = x.std(dim=(1, 2, 3), keepdim=True)
        x = (x - mean) / (1e-5 + std)
        saved = []
        for layer in m.encoder:
            x, skip, lengths, original = layer(x)
            saved.append((skip, lengths, original))
        x = m.separation_net(x)
        for fusion, up in m.decoder:
            skip, lengths, original = saved.pop()
            x = up(fusion(x, skip), lengths, original)
        x = x.view(B, m.dims[0], -1, Fq, T)
        return x * std[:, None] + mean[:, None]
