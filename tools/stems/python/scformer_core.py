"""SC-Former network body for Core ML conversion (BL-189a6, exploratory).

SC-Former (`models/sc_former/sc_former.py` in ZFTurbo/Music-Source-Separation-Training, MIT) keeps
SCNet's banded encoder and decoder and replaces its LSTMs with rotary transformers. It is also
spectrogram-only, and it masks the input spectrogram. The converted graph takes the CaC
spectrogram and returns the masked spectrogram per source, so the app would only do the STFT and
the iSTFT. Sources leave the graph in Home Rec's order, not the checkpoint's.

Same rules as scnet_core.py: the upstream file is imported from a local copy. Weights are random
unless `weights` names a local checkpoint, which is only ever read as plain tensors.
"""

from __future__ import annotations

import importlib.util
import math
import sys
from pathlib import Path

import torch
from torch import nn

from scnet_core import INPUT_SPEC, OUTPUT_SPEC, MatrixIRFFT, MatrixRFFT  # noqa: F401 -- shared names

SEGMENT_FRAMES = 352800  # 8 s
NFFT, HOP = 4096, 1024
FREQ_BINS = NFFT // 2  # the Nyquist bin is dropped, as in HTDemucs
SOURCES = ("drums", "bass", "other", "vocals")
UPSTREAM_SOURCES = ("vocals", "bass", "drums", "other")

# ZFTurbo release v1.0.24, scformer_fp16_musdb_only_sdr_9.0584.yaml (the MUSDB+MoisesDB file has
# the same `model` section size: 20.0 M parameters).
CONFIG = dict(dims=[16, 32, 64, 128], nfft=NFFT, hop_size=HOP, band_SR=[0.05, 0.2, 0.2, 0.2, 0.35],
              band_stride=[1, 2, 4, 6, 10], band_kernel=[3, 2, 4, 6, 10], conv_depths=[3, 3, 3, 3, 3],
              conv_expansion=4, conv_kernel=3, num_dplayer=6, heads=8, dim_head=64, ff_mult=4)


def load_checkpoint(path: Path) -> dict[str, torch.Tensor]:
    """The checkpoint's tensors in FP32. The file is an untrusted pickle: `weights_only` makes torch
    refuse anything but plain data, and that refusal must never be worked around."""
    state = torch.load(path, map_location="cpu", weights_only=True)
    if not isinstance(state, dict) or not all(torch.is_tensor(v) for v in state.values()):
        raise ValueError(f"{path.name} is not a flat dictionary of tensors")
    return {name: value.float() for name, value in state.items()}


def build(source: Path, config: str = "sc-former-small", seed: int = 0, weights: Path | None = None,
          overrides: dict | None = None) -> nn.Module:
    """The upstream model: with a checkpoint (strict: no missing or unexpected tensor), or random."""
    spec = importlib.util.spec_from_file_location("sc_former_upstream", Path(source) / "sc_former.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    torch.manual_seed(seed)
    model = module.SCFormer(sources=list(UPSTREAM_SOURCES), **{**CONFIG, **(overrides or {})}).eval()
    if weights is not None:
        model.load_state_dict(load_checkpoint(weights), strict=True)
        return model
    # ConvNeXt's layer scale starts at 1e-6, which would hide the encoder blocks from a parity check.
    with torch.no_grad():
        for name, parameter in model.named_parameters():
            if name.endswith("gamma") and parameter.max() < 1e-3:
                parameter.fill_(0.5)
    return model


def spec_frames(frames: int = SEGMENT_FRAMES) -> int:
    n = math.ceil(frames / HOP) + NFFT // HOP - 1
    return n + n % 2


class ChunkedBatch(nn.Module):
    """Runs a transformer over its batch in `chunks` parts. Rows are independent, so values are
    unchanged. Measured on an M4 Max with 4 parts: peak memory fell by only about 9 %."""

    def __init__(self, layer: nn.Module, chunks: int):
        super().__init__()
        self.layer, self.chunks = layer, chunks

    def forward(self, x):
        return torch.cat([self.layer(part) for part in x.chunk(self.chunks)])


class FusedAttention(nn.Module):
    """Upstream's `Attention` without its redundant `scale` argument.

    Upstream passes `scale=dim_head ** -0.5`, which is what `scaled_dot_product_attention` uses anyway.
    But an explicit scale makes coremltools expand the op into matmul + softmax + matmul, and each time
    layer then materialises two 155 MB attention matrices. Without it Core ML gets its own fused op.
    """

    def __init__(self, attention: nn.Module, rotate):
        super().__init__()
        self.a, self.rotate = attention, rotate
        head = attention.to_qkv.out_features // 3 // attention.heads
        if attention.scale != head ** -0.5:
            raise ValueError("this attention's scale is not the default one")

    def forward(self, x):
        a = self.a
        x = a.norm(x)
        B, N, _ = x.shape
        q, k, v = a.to_qkv(x).reshape(B, N, 3, a.heads, -1).permute(2, 0, 3, 1, 4).unbind(0)
        q, k = self.rotate(a.rotary_embed, q, k)
        out = nn.functional.scaled_dot_product_attention(q, k, v)
        out = out * a.to_gates(x).permute(0, 2, 1)[..., None].sigmoid()
        return a.to_out(out.permute(0, 2, 1, 3).reshape(B, N, -1))


class SCFormerCore(nn.Module):
    """`spec` -> `spec_out`. Body of upstream `SCFormer.forward` between the STFT and the iSTFT."""

    def __init__(self, model: nn.Module, frames: int = SEGMENT_FRAMES, chunks: int = 1, fused: bool = False):
        super().__init__()
        self.m = model
        if fused:
            rotate = sys.modules[type(model).__module__].rotate_queries_and_keys_exact
            for block in model.separation_net.dp_modules:
                for transformer in (block.freq_layer, block.time_layer):
                    for layer in transformer.layers:
                        layer[0] = FusedAttention(layer[0], rotate)
        if chunks > 1:
            for block in model.separation_net.dp_modules:
                block.freq_layer = ChunkedBatch(block.freq_layer, chunks)
                block.time_layer = ChunkedBatch(block.time_layer, chunks)
        n = spec_frames(frames)
        conversions = model.separation_net.feature_conversion
        for i, conv in enumerate(conversions):
            conversions[i] = MatrixIRFFT(n, conv.channels) if conv.inverse else MatrixRFFT(n)

    def forward(self, spec):
        m = self.m
        x = m.first_conv(spec)
        saved = []
        for layer in m.encoder:
            x, skip, lengths, original = layer(x)
            saved.append((skip, lengths, original))
        return self.decode(spec, m.separation_net(x), saved)

    def decode(self, spec, x, saved):
        m = self.m
        out = []
        re, im = spec[:, 0::2], spec[:, 1::2]
        for source in SOURCES:
            y = x
            for level, (fusion, up) in enumerate(m.decoders[source]):
                skip, lengths, original = saved[len(saved) - 1 - level]
                y = up(fusion(y, skip), lengths, original)
            mask = nn.functional.glu(y, dim=1)  # L.re, L.im, R.re, R.im
            mask_re, mask_im = mask[:, 0::2], mask[:, 1::2]
            real, imag = re * mask_re - im * mask_im, re * mask_im + im * mask_re
            out.append(torch.stack([real[:, 0], imag[:, 0], real[:, 1], imag[:, 1]], dim=1))
        return torch.stack(out, dim=1)


def reference_spec(model: nn.Module, mix: torch.Tensor) -> torch.Tensor:
    z = model.stft(mix, spec_frames(mix.shape[-1]))
    return torch.view_as_real(z).permute(0, 1, 4, 2, 3).reshape(1, 4, z.shape[2], z.shape[3])


def reference_wave(model: nn.Module, spec_out: torch.Tensor, frames: int) -> torch.Tensor:
    _, S, _, Fq, T = spec_out.shape
    z = spec_out.reshape(1, S, 2, 2, Fq, T).permute(0, 1, 2, 4, 5, 3).contiguous()
    return model.istft(torch.view_as_complex(z), frames)


# --- The same body cut into stages -------------------------------------------------------------
#
# On the GPU in FP32, Core ML keeps every transformer block's intermediates alive until the whole
# prediction ends: about 200 MB a block, although run one op at a time the graph needs under 250 MB
# in all. A Core ML pipeline runs its stages one after the other, so each stage's memory is returned
# before the next one's is needed. Values are unchanged: the stages are the same ops.

class EncoderStage(nn.Module):
    """`spec` -> the bottleneck and the three skips."""

    def __init__(self, core: SCFormerCore):
        super().__init__()
        self.m = core.m

    def forward(self, spec):
        x, skips = self.m.first_conv(spec), []
        for layer in self.m.encoder:
            x, skip, _, _ = layer(x)
            skips.append(skip)
        return (x, *skips)


class TransformerStage(nn.Module):
    """Dual-path blocks `first ..< last`, each with its feature conversion."""

    def __init__(self, core: SCFormerCore, first: int, last: int):
        super().__init__()
        self.net, self.blocks = core.m.separation_net, range(first, last)

    def forward(self, x):
        for i in self.blocks:
            x = self.net.feature_conversion[i](self.net.dp_modules[i](x))
        return x


class DecoderStage(nn.Module):
    """The bottleneck, the skips and `spec` -> `spec_out`, for every source."""

    def __init__(self, core: SCFormerCore, lengths: list):
        super().__init__()
        self.core, self.lengths = core, lengths

    def forward(self, spec, x, *skips):
        saved = [(skip, *pair) for skip, pair in zip(skips, self.lengths)]
        return self.core.decode(spec, x, saved)


def band_lengths(core: SCFormerCore, spec: torch.Tensor) -> list:
    """Each encoder level's band lengths after and before downsampling (fixed by the bin count)."""
    x, lengths = core.m.first_conv(spec), []
    for layer in core.m.encoder:
        x, _, after, before = layer(x)
        lengths.append((after, before))
    return lengths
