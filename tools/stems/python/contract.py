"""The model I/O contract `cac-stft-htdemucs-v1` (00-review.md ruling #8).

One source of truth for the metadata keys written into every package, the
human-readable `contract.json` mirror, and the checker that compares a real
package against both.
"""

from __future__ import annotations

import json
from pathlib import Path

import htdemucs_core as h

METADATA_KEYS = (
    "homerec.io",
    "homerec.sampleRate",
    "homerec.segmentFrames",
    "homerec.nfft",
    "homerec.hop",
    "homerec.overlap",
    "homerec.sources",
    "homerec.framing",
)

# coremltools stamps the conversion date into the package; dropping it keeps
# two conversions of the same weights byte-identical.
VOLATILE_METADATA_KEYS = ("com.github.apple.coremltools.conversion_date",)


def metadata() -> dict[str, str]:
    """User-defined metadata embedded in every variant. Values are strings (Core ML's type)."""
    return {
        "homerec.io": h.CONTRACT_ID,
        "homerec.sampleRate": str(h.SAMPLE_RATE),
        "homerec.segmentFrames": str(h.SEGMENT_FRAMES),
        "homerec.nfft": str(h.NFFT),
        "homerec.hop": str(h.HOP),
        "homerec.overlap": str(h.OVERLAP),
        "homerec.sources": ",".join(h.SOURCES),
        "homerec.framing": h.FRAMING,
    }


def tensors() -> dict[str, dict[str, list[dict]]]:
    S, C2, Fq, T, L = len(h.SOURCES), 2 * h.AUDIO_CHANNELS, h.FREQ_BINS, h.SPEC_FRAMES, h.SEGMENT_FRAMES
    return {
        "inputs": [
            {"name": h.INPUT_MIX, "dtype": "float32", "shape": [1, h.AUDIO_CHANNELS, L],
             "layout": "[batch, channel(L,R), sample]; whole-track-normalised audio, one padded chunk"},
            {"name": h.INPUT_SPEC, "dtype": "float32", "shape": [1, C2, Fq, T],
             "layout": "[batch, cac(L.re, L.im, R.re, R.im), freq(0..2047), frame]; _magnitude(_spec(mix))"},
        ],
        "outputs": [
            {"name": h.OUTPUT_SPEC, "dtype": "float32", "shape": [1, S, C2, Fq, T],
             "layout": "[batch, source, cac(L.re, L.im, R.re, R.im), freq, frame]; de-normalised"},
            {"name": h.OUTPUT_WAVE, "dtype": "float32", "shape": [1, S, h.AUDIO_CHANNELS, L],
             "layout": "[batch, source, channel(L,R), sample]; de-normalised time branch"},
        ],
    }


def contract_document() -> dict:
    """The `contract.json` mirror. Human-readable; the package metadata is authoritative."""
    return {
        "id": h.CONTRACT_ID,
        "note": "Human-readable mirror of the metadata embedded in the .mlpackage. "
                "Swift validates against the package, not this file.",
        "metadata": metadata(),
        **tensors(),
        "sources": list(h.SOURCES),
        "sampleRate": h.SAMPLE_RATE,
        "audioChannels": h.AUDIO_CHANNELS,
        "segment": {"seconds": f"{h.SEGMENT.numerator}/{h.SEGMENT.denominator}",
                    "frames": h.SEGMENT_FRAMES},
        "stft": {
            "nfft": h.NFFT, "hop": h.HOP, "window": "hann, length nfft, periodic",
            "normalized": True, "center": True, "padMode": "reflect",
            "framing": h.FRAMING,
            "forward": "le = ceil(L/hop); pad = hop//2*3 (1536); reflect-pad (pad, pad + le*hop - L); "
                       "torch.stft(center=True, reflect); drop the last bin (2049 -> 2048); "
                       "keep frames [2, 2+le); cac = view_as_real(z).permute(0,1,4,2,3).reshape(B, 4, F, T)",
            "inverse": "spec_out.view(B,S,C,2,F,T).permute(0,1,2,4,5,3) -> complex; pad 1 bin at the end, "
                       "2 frames each side; le = hop*ceil(L/hop) + 2*pad; torch.istft(normalized, center, "
                       "length=le); slice [pad, pad+L); add wave_out",
            "framesPerSegment": h.SPEC_FRAMES,
            "freqBins": h.FREQ_BINS,
        },
        "overlapAdd": {
            "overlap": h.OVERLAP,
            "transitionPower": h.TRANSITION_POWER,
            "stride": int((1 - h.OVERLAP) * h.SEGMENT_FRAMES),
            "weights": "cat(arange(1, L//2+1), arange(L - L//2, 0, -1)) / max, ** transitionPower",
            "chunkPadding": "demucs.apply.TensorChunk.padded: centred, real neighbouring samples, "
                            "zero only outside the track; output center_trim'd",
        },
        "trackNormalisation": "ref = wav.mean(channels); out = model((wav - ref.mean()) / (ref.std(ddof=1) + 1e-8)) "
                              "* (ref.std(ddof=1) + 1e-8) + ref.mean()",
        "inGraphNormalisation": "spectral mean/std over (C,F,T), temporal mean/std over (C,t), unbiased, "
                                "eps 1e-5 added to std; both de-normalised inside the graph",
        "computeUnits": "cpuAndGPU in production (never .all); cpuOnly in tests",
        "reference": "demucs 4.1.0, htdemucs (signature 955717e8), models[0]",
    }


def write_contract_json(path: Path) -> None:
    path.write_text(json.dumps(contract_document(), indent=2, sort_keys=False) + "\n")


def check_package(spec, contract: dict | None = None) -> list[str]:
    """Compare a Core ML model spec with the contract. Returns a list of problems (empty = pass)."""
    contract = contract or contract_document()
    problems: list[str] = []
    desc = spec.description
    meta = dict(desc.metadata.userDefined)
    for key, want in contract["metadata"].items():
        got = meta.get(key)
        if got != want:
            problems.append(f"metadata {key}: package={got!r} contract={want!r}")
    for kind, features in (("inputs", desc.input), ("outputs", desc.output)):
        by_name = {f.name: f for f in features}
        want_names = [t["name"] for t in contract[kind]]
        if sorted(by_name) != sorted(want_names):
            problems.append(f"{kind}: package={sorted(by_name)} contract={sorted(want_names)}")
        for t in contract[kind]:
            f = by_name.get(t["name"])
            if f is None:
                continue
            arr = f.type.multiArrayType
            shape = list(arr.shape)
            if shape != t["shape"]:
                problems.append(f"{kind} {t['name']} shape: package={shape} contract={t['shape']}")
            # ArrayDataType: FLOAT32 = 65568, FLOAT16 = 65552
            dtype = {65568: "float32", 65552: "float16", 65600: "float64", 131104: "int32"}.get(arr.dataType)
            if dtype != t["dtype"]:
                problems.append(f"{kind} {t['name']} dtype: package={dtype} contract={t['dtype']}")
    # The contract itself against the constants derived from the demucs source.
    if contract["metadata"] != metadata():
        problems.append("contract.json metadata differs from htdemucs_core constants")
    return problems
