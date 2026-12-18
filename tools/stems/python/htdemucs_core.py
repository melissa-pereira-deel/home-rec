"""HTDemucs network body, cut out of `HTDemucs.forward` for Core ML conversion.

The converted graph holds only the network: it starts after `_spec` + `_magnitude`
and ends before `_mask` + `_ispec`. The two in-forward normalisations (spectral
mean/std over dims (1, 2, 3), temporal mean/std over dims (1, 2), both unbiased)
and their de-normalisations stay inside the graph. The whole-track
normalisation of `demucs.api.Separator.separate_tensor` and the STFT/iSTFT stay
outside: the app implements them in Swift (BL-189f1), and `reference_*` below
is the Python reference for them.

Body copied from demucs 4.1.0 `demucs/htdemucs.py`, `HTDemucs.forward`,
lines 540-657 (from `mag = self._magnitude(z)` to the line before `x = xt + x`).
The only edits: the input `spec` replaces `_magnitude(_spec(mix))`, the
`.to(mix.device)` / MPS branches are dropped, the frequency embedding is
broadcast rather than `expand_as`-ed (marked EDIT below), and the two
de-normalised branch outputs are returned instead of being masked, inverted
and summed. `check_core_matches_forward` proves the result equals
`HTDemucs.forward`.

Weights are never stored here or in any repo. `load_htdemucs()` fetches them
through demucs's own legacy remote repo (Meta's dl.fbaipublicfiles.com, hash
checked) into torch's hub cache.
"""

from __future__ import annotations

import math
from fractions import Fraction

import torch
from torch import nn

from einops import rearrange

CONTRACT_ID = "cac-stft-htdemucs-v1"
MODEL_NAME = "htdemucs"
MODEL_SIG = "955717e8"  # demucs/remote/htdemucs.yaml in demucs 4.1.0

# Fixed I/O contract (00-review.md ruling #8; chapter 01 BL-189a1 R4).
SAMPLE_RATE = 44100
SEGMENT = Fraction(39, 5)
SEGMENT_FRAMES = int(SEGMENT * SAMPLE_RATE)  # 343980
NFFT = 4096
HOP = NFFT // 4  # 1024
FREQ_BINS = NFFT // 2  # 2048 (the Nyquist bin is dropped)
SPEC_FRAMES = math.ceil(SEGMENT_FRAMES / HOP)  # 336
OVERLAP = 0.25
TRANSITION_POWER = 1.0
SOURCES = ("drums", "bass", "other", "vocals")
AUDIO_CHANNELS = 2
FRAMING = "htdemucs"

INPUT_SPEC = "spec"
INPUT_MIX = "mix"
OUTPUT_SPEC = "spec_out"
OUTPUT_WAVE = "wave_out"


def load_htdemucs() -> nn.Module:
    """Return `get_model("htdemucs").models[0].eval()`, loaded from Meta's server.

    demucs 4.1.0's `get_model` tries the Hugging Face hub first; this goes straight
    to the legacy remote repo the package ships (`demucs/remote/files.txt`), which
    is the source approved for this spike. Same signature, same weights file.
    """
    from demucs.pretrained import REMOTE_ROOT, _parse_remote_files
    from demucs.repo import AnyModelRepo, BagOnlyRepo, RemoteRepo
    from demucs.apply import BagOfModels
    from demucs.htdemucs import HTDemucs

    model_repo = RemoteRepo(_parse_remote_files(REMOTE_ROOT / "files.txt"))
    bag = AnyModelRepo(model_repo, BagOnlyRepo(REMOTE_ROOT, model_repo)).get_model(MODEL_NAME)
    assert isinstance(bag, BagOfModels) and len(bag.models) == 1, bag
    model = bag.models[0].eval()
    assert isinstance(model, HTDemucs), type(model)
    assert list(model.sources) == list(SOURCES), model.sources
    assert model.samplerate == SAMPLE_RATE and model.audio_channels == AUDIO_CHANNELS
    assert model.segment == SEGMENT and model.use_train_segment, model.segment
    assert model.nfft == NFFT and model.hop_length == HOP and model.cac
    assert model.wiener_iters == 0, model.wiener_iters
    # A single model in a bag with unit weights: the bag average is the identity.
    assert [list(w) for w in bag.weights] == [[1.0] * len(SOURCES)], bag.weights
    return model


class HTDemucsCore(nn.Module):
    """Network body: (`mix`, `spec`) -> (`spec_out`, `wave_out`), both de-normalised."""

    def __init__(self, model: nn.Module):
        super().__init__()
        self.m = model

    def forward(self, mix: torch.Tensor, spec: torch.Tensor):
        self = self.m  # noqa: PLW0642 -- keeps the copied body textually identical
        x = spec
        B, C, Fq, T = x.shape

        # unlike previous Demucs, we always normalize because it is easier.
        mean = x.mean(dim=(1, 2, 3), keepdim=True)
        std = x.std(dim=(1, 2, 3), keepdim=True)
        x = (x - mean) / (1e-5 + std)
        # x will be the freq. branch input.

        # Prepare the time branch input.
        xt = mix
        meant = xt.mean(dim=(1, 2), keepdim=True)
        stdt = xt.std(dim=(1, 2), keepdim=True)
        xt = (xt - meant) / (1e-5 + stdt)

        saved = []  # skip connections, freq.
        saved_t = []  # skip connections, time.
        lengths = []  # saved lengths to properly remove padding, freq branch.
        lengths_t = []  # saved lengths for time branch.
        for idx, encode in enumerate(self.encoder):
            lengths.append(x.shape[-1])
            inject = None
            if idx < len(self.tencoder):
                # we have not yet merged branches.
                lengths_t.append(xt.shape[-1])
                tenc = self.tencoder[idx]
                xt = tenc(xt)
                if not tenc.empty:
                    # save for skip connection
                    saved_t.append(xt)
                else:
                    # tenc contains just the first conv., so that now time and freq.
                    # branches have the same shape and can be merged.
                    inject = xt
            x = encode(x, inject)
            if idx == 0 and self.freq_emb is not None:
                # add frequency embedding to allow for non equivariant convolutions
                # over the frequency axis.
                frs = torch.arange(x.shape[-2], device=x.device)
                # EDIT: broadcast instead of `.expand_as(x)`. Same values; under a fixed
                # shape the tracer would otherwise fold the expanded [1, 48, 512, 336]
                # tensor into a 33 MB constant.
                emb = self.freq_emb(frs).t()[None, :, :, None]
                x = x + self.freq_emb_scale * emb

            saved.append(x)
        if self.crosstransformer:
            if self.bottom_channels:
                b, c, f, t = x.shape
                x = rearrange(x, "b c f t-> b c (f t)")
                x = self.channel_upsampler(x)
                x = rearrange(x, "b c (f t)-> b c f t", f=f)
                xt = self.channel_upsampler_t(xt)

            x, xt = self.crosstransformer(x, xt)

            if self.bottom_channels:
                x = rearrange(x, "b c f t-> b c (f t)")
                x = self.channel_downsampler(x)
                x = rearrange(x, "b c (f t)-> b c f t", f=f)
                xt = self.channel_downsampler_t(xt)

        for idx, decode in enumerate(self.decoder):
            skip = saved.pop(-1)
            x, pre = decode(x, skip, lengths.pop(-1))
            offset = self.depth - len(self.tdecoder)
            if idx >= offset:
                tdec = self.tdecoder[idx - offset]
                length_t = lengths_t.pop(-1)
                if tdec.empty:
                    assert pre.shape[2] == 1, pre.shape
                    pre = pre[:, :, 0]
                    xt, _ = tdec(pre, None, length_t)
                else:
                    skip = saved_t.pop(-1)
                    xt, _ = tdec(xt, skip, length_t)

        assert len(saved) == 0
        assert len(lengths_t) == 0
        assert len(saved_t) == 0

        S = len(self.sources)
        x = x.view(B, S, -1, Fq, T)
        x = x * std[:, None] + mean[:, None]

        training_length = mix.shape[-1]
        xt = xt.view(B, S, -1, training_length)
        xt = xt * stdt[:, None] + meant[:, None]
        return x, xt


# --- Reference pre/post-processing (what Swift implements in BL-189f1) -------------

def reference_spec(model: nn.Module, mix: torch.Tensor) -> torch.Tensor:
    """`_magnitude(_spec(mix))`: [B, 2, L] -> CaC [B, 4, 2048, 336]."""
    return model._magnitude(model._spec(mix))


def reference_wave(model: nn.Module, spec_out: torch.Tensor, wave_out: torch.Tensor) -> torch.Tensor:
    """`_ispec(_mask(z, spec_out)) + wave_out`: the tail of `HTDemucs.forward`."""
    zout = model._mask(None, spec_out)
    x = model._ispec(zout, wave_out.shape[-1])
    return wave_out + x


def check_core_matches_forward(model: nn.Module, seed: int = 0) -> float:
    """Max abs difference between `HTDemucs.forward` and spec -> core -> ispec, in torch."""
    g = torch.Generator().manual_seed(seed)
    mix = torch.randn(1, AUDIO_CHANNELS, SEGMENT_FRAMES, generator=g) * 0.3
    core = HTDemucsCore(model).eval()
    with torch.no_grad():
        ref = model(mix)
        spec_out, wave_out = core(mix, reference_spec(model, mix))
        got = reference_wave(model, spec_out, wave_out)
    return float((ref - got).abs().max())
