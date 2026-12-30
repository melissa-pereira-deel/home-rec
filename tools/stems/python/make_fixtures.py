#!/usr/bin/env python3
"""BL-189f3: the synthetic stand-in Core ML models the stem engine is tested with.

Every committed file in `HomeRec/HomeRecTests/Fixtures/Stems/` comes from this one script
(00-review.md ruling #9). The models are tiny analytic networks built directly in MIL: no
Demucs weights, nothing trained, nothing derived from a real model. They exist so CI can run
the real Core ML path (compile, contract check, load, async prediction, output backings) on
`.cpuOnly` without the research-only weights.

All but two have exactly the real converted model's interface (`cac-stft-htdemucs-v1`):

    inputs   mix       Float32 [1, 2, L]            (in this order, like the real model)
             spec      Float32 [1, 4, F, T]         CaC channels L.re, L.im, R.re, R.im
    outputs  spec_out  Float32 [1, S, 4, F, T]      5-D, sources x CaC channels
             wave_out  Float32 [1, S, 2, L]
    metadata homerec.io / .sampleRate / .segmentFrames / .nfft / .hop / .overlap /
             .sources (drums,bass,other,vocals: the real model's order) / .framing

with the real nfft (4096) and hop (1024) but a 0.5 s segment (L = 22 050, T = 22), so a short
fixture crosses several segment boundaries and the files stay small.

The set (ruling #9):

    standin-identity       spec_out[k] = spec, wave_out[k] = mix
    standin-gains          spec_out[k] = A[k] spec, wave_out[k] = B[k] mix; sum(A) + sum(B) = 1, A != B
    standin-bands          spec_out[k] = M[k] (.) spec, M = a binary partition of the 2048 bins;
                           wave_out = 0 (E's variant A)
    standin-mixer          HTDemucs-style in-graph normalisation (eps 1e-5, unbiased std), a fixed
                           non-symmetric 4x4 CaC mix W[k] and 2x2 channel mix V[k] per source, scaled
                           by g = 1 + tanh(mean|mix|) so the output depends on the segment
    standin-nan            identity, times NaN whenever mean(mix) > 0.5
    standin-shapeMismatch  identity with L + 1 samples, but metadata still saying L
    standin-corrupt        identity package whose model.mlmodel bytes are overwritten: compile fails
    standin-traversal      identity package plus an entry `../escape.txt` (path traversal)
    standin-staged         another family of model, which only the tests register: contract
                           `standin-staged-v1`, spec in and spec_out out with no waveform, its own
                           framing, FFT size and frame count, 50 % overlap, a loudness target, and
                           three stages in one Core ML pipeline; spec_out[k] = G[k] spec, sum(G) = 1
    standin-scformer       the interface of `cac-stft-scformer-v1` (converted by `scformer_real.py`):
                           spec in and spec_out out, 26 frames of the real FFT size, a loudness
                           target, three stages; spec_out[k] = H[k] spec, sum(H) = 1

`reference(name, mix, spec)` below is the analytic definition each Swift oracle mirrors; the
generator checks every model against it through Core ML (CPU only) before writing anything.

Determinism. Two runs write byte-identical files:
  * the protobuf spec is re-serialised with sorted maps, and coremltools' conversion date is
    dropped from the metadata;
  * `Manifest.json`'s random item identifiers are replaced by UUIDv5s of the item paths;
  * the `.aar` is written by this script, not by `aa`: AppleArchive `AA01` entries in sorted
    order carrying only type, path, mode and data (no owner, times or xattrs), in a `pbze`
    container with stored (uncompressed) blocks. Stored blocks are part of the format (`aa`
    itself stores a block that does not compress), they keep the bytes independent of the
    LZFSE encoder, and they are the only way to write the traversal entry, which `aa` refuses.

Usage (from the repo root, with the stems venv):

    <venv>/bin/python -I tools/stems/python/make_fixtures.py            # (re)write the fixtures
    <venv>/bin/python -I tools/stems/python/make_fixtures.py --check    # regenerate in a temp
                                                                        # dir, compare to MANIFEST
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import shutil
import struct
import sys
import tempfile
import uuid
from pathlib import Path

import numpy as np
import coremltools as ct
from coremltools.converters.mil import Builder as mb

# --- The contract (mirrors the real model; see 00-review.md ruling #8) ------------------------

CONTRACT_ID = "cac-stft-htdemucs-v1"
SAMPLE_RATE = 44100
SEGMENT_FRAMES = 22050          # 0.5 s, the stand-ins' segment (the real model: 343 980)
NFFT = 4096
HOP = NFFT // 4
FREQ_BINS = NFFT // 2           # the Nyquist bin is dropped
SPEC_FRAMES = math.ceil(SEGMENT_FRAMES / HOP)  # 22
OVERLAP = 0.25
SOURCES = ("drums", "bass", "other", "vocals")
FRAMING = "htdemucs"
AUDIO_CHANNELS = 2
CAC = 2 * AUDIO_CHANNELS
K = len(SOURCES)

INPUT_MIX, INPUT_SPEC, OUTPUT_SPEC, OUTPUT_WAVE = "mix", "spec", "spec_out", "wave_out"

# standin-staged: everything a second family may change, changed.
STAGED_CONTRACT_ID = "standin-staged-v1"
STAGED_FRAMING = "blocks"         # consecutive blocks of nfft / 2 samples: see StagedStandIn.swift
STAGED_SEGMENT_FRAMES = 11025
STAGED_NFFT = 1024
STAGED_BINS = STAGED_NFFT // 2
STAGED_SPEC_FRAMES = math.ceil(STAGED_SEGMENT_FRAMES / STAGED_BINS)   # 22
STAGED_OVERLAP = 0.5
STAGED_TARGET_RMS_DBFS = -20
STAGED_CUTS = "1,2"               # three stages: cut before the second and the third step

# standin-scformer: the numbers `scformer_real.py` writes, but a 0.5 s segment.
SCFORMER_CONTRACT_ID = "cac-stft-scformer-v1"
SCFORMER_FRAMING = "scformer"
SCFORMER_SPEC_FRAMES = 26         # 22 hops + 3, made even: see SCFormerSpectrogram.swift
SCFORMER_TARGET_RMS_DBFS = -16

PACKAGE_DIR = "model.mlpackage"   # the single top-level directory inside every .aar
FIXTURE_DIR = Path("HomeRec/HomeRecTests/Fixtures/Stems")
FILE_BUDGET = 1_600_000
FOLDER_BUDGET = 4_000_000


def metadata(segment_frames: int = SEGMENT_FRAMES) -> dict[str, str]:
    """String values, exactly as the real model carries them."""
    return {
        "homerec.io": CONTRACT_ID,
        "homerec.sampleRate": str(SAMPLE_RATE),
        "homerec.segmentFrames": str(segment_frames),
        "homerec.nfft": str(NFFT),
        "homerec.hop": str(HOP),
        "homerec.overlap": str(OVERLAP),
        "homerec.sources": ",".join(SOURCES),
        "homerec.framing": FRAMING,
    }


def staged_metadata() -> dict[str, str]:
    return {
        "homerec.io": STAGED_CONTRACT_ID,
        "homerec.sampleRate": str(SAMPLE_RATE),
        "homerec.segmentFrames": str(STAGED_SEGMENT_FRAMES),
        "homerec.nfft": str(STAGED_NFFT),
        "homerec.hop": str(STAGED_NFFT // 4),
        "homerec.overlap": str(STAGED_OVERLAP),
        "homerec.sources": ",".join(SOURCES),
        "homerec.framing": STAGED_FRAMING,
        "homerec.targetRMSDBFS": str(STAGED_TARGET_RMS_DBFS),
        "homerec.stages": STAGED_CUTS,
    }


def scformer_metadata() -> dict[str, str]:
    return {**metadata(), "homerec.io": SCFORMER_CONTRACT_ID, "homerec.framing": SCFORMER_FRAMING,
            "homerec.targetRMSDBFS": str(SCFORMER_TARGET_RMS_DBFS), "homerec.stages": STAGED_CUTS}


# --- Analytic constants (mirrored in HomeRecTests/Stems/StemFixtures.swift) -------------------

# gains: powers of two, so Core ML's multiply is exact. Sum(A) = Sum(B) = 0.5.
GAIN_A = np.array([0.125, 0.1875, 0.0625, 0.125], dtype=np.float32)
GAIN_B = np.array([0.0625, 0.125, 0.1875, 0.125], dtype=np.float32)

# bands: source k keeps bins [BAND_EDGES[k], BAND_EDGES[k+1]). Each bin belongs to exactly one band.
BAND_EDGES = (0, 64, 256, 768, FREQ_BINS)


def band_masks() -> np.ndarray:
    m = np.zeros((K, FREQ_BINS), dtype=np.float32)
    for k in range(K):
        m[k, BAND_EDGES[k]:BAND_EDGES[k + 1]] = 1
    return m


def mixer_w() -> np.ndarray:
    """W[k][c][j]: output CaC channel c of source k from input CaC channel j. Eighths, not symmetric."""
    w = np.array([[[((k * 7 + c * 3 + j * 5) % 9 - 4) / 8 for j in range(CAC)] for c in range(CAC)]
                  for k in range(K)], dtype=np.float32)
    assert all(not np.array_equal(w[k], w[k].T) for k in range(K)), "W must not be symmetric"
    return w


def mixer_v() -> np.ndarray:
    """V[k][c][j]: output audio channel c of source k from input channel j. Quarters, not symmetric."""
    v = np.array([[[((k * 5 + c * 7 + j * 3) % 7 - 3) / 4 for j in range(AUDIO_CHANNELS)]
                   for c in range(AUDIO_CHANNELS)] for k in range(K)], dtype=np.float32)
    assert all(not np.array_equal(v[k], v[k].T) for k in range(K)), "V must not be symmetric"
    return v


# staged: eighths, so exact; their sum is 1, so the stems add up to the mix.
STAGED_GAIN = np.array([0.25, 0.375, 0.125, 0.25], dtype=np.float32)
# scformer: sixteenths, all different, so two sources that change places show.
SCFORMER_GAIN = np.array([0.0625, 0.125, 0.3125, 0.5], dtype=np.float32)

EPS = 1e-5        # HTDemucs's in-graph epsilon
NAN_THRESHOLD = 0.5


# --- Reference (NumPy float64): what each model computes -------------------------------------

def _norm(x: np.ndarray):
    m = x.mean()
    s = x.std(ddof=1)
    return (x - m) / (EPS + s), m, s


def reference(name: str, mix: np.ndarray, spec: np.ndarray):
    mix64, spec64 = mix.astype(np.float64), spec.astype(np.float64)
    if name in ("identity", "shapeMismatch"):
        return np.repeat(spec64[:, None], K, axis=1), np.repeat(mix64[:, None], K, axis=1)
    if name == "nan":
        so, wo = reference("identity", mix, spec)
        factor = np.nan if mix64.mean() > NAN_THRESHOLD else 1.0
        return so * factor, wo * factor
    if name == "gains":
        return (spec64[:, None] * GAIN_A.astype(np.float64)[None, :, None, None, None],
                mix64[:, None] * GAIN_B.astype(np.float64)[None, :, None, None])
    if name == "bands":
        m = band_masks().astype(np.float64)
        return spec64[:, None] * m[None, :, None, :, None], np.zeros((1, K) + mix.shape[1:])
    if name == "mixer":
        g = 1 + math.tanh(np.abs(mix64).mean())
        z, m, s = _norm(spec64[0])                     # [C, F, T]
        y = np.einsum("kcj,jft->kcft", mixer_w().astype(np.float64), z) * g
        spec_out = (y * s + m)[None]
        zt, mt, st = _norm(mix64[0])                   # [C, L]
        yt = np.einsum("kcj,jl->kcl", mixer_v().astype(np.float64), zt) * g
        return spec_out, (yt * st + mt)[None]
    raise ValueError(name)


# --- The models (MIL) -------------------------------------------------------------------------

def _specs(segment_frames: int):
    return [mb.TensorSpec(shape=(1, AUDIO_CHANNELS, segment_frames)),
            mb.TensorSpec(shape=(1, CAC, FREQ_BINS, SPEC_FRAMES))]


def _per_source(x, rank: int):
    """[1, ...] -> [1, K, ...] by repeating x once per source."""
    return mb.tile(x=mb.expand_dims(x=x, axes=[1]), reps=[1, K] + [1] * (rank - 1))


def _unbiased_norm(x, axes: list[int], count: int):
    """HTDemucs: mean and unbiased std over `axes`; (x - m) / (eps + s). Returns (z, m, s)."""
    m = mb.reduce_mean(x=x, axes=axes, keep_dims=True)
    d = mb.sub(x=x, y=m)
    ss = mb.reduce_sum(x=mb.mul(x=d, y=d), axes=axes, keep_dims=True)
    s = mb.sqrt(x=mb.real_div(x=ss, y=np.float32(count - 1)))
    z = mb.real_div(x=d, y=mb.add(x=s, y=np.float32(EPS)))
    return z, m, s


def build_program(name: str):
    segment_frames = SEGMENT_FRAMES + 1 if name == "shapeMismatch" else SEGMENT_FRAMES

    @mb.program(input_specs=_specs(segment_frames), opset_version=ct.target.macOS15)
    def prog(mix, spec):
        if name in ("identity", "shapeMismatch", "nan"):
            so = _per_source(spec, 4)
            wo = _per_source(mix, 3)
            if name == "nan":
                big = mb.greater(x=mb.reduce_mean(x=mix, axes=[0, 1, 2], keep_dims=False),
                                 y=np.float32(NAN_THRESHOLD))
                factor = mb.select(cond=big, a=np.float32(np.nan), b=np.float32(1))
                so, wo = mb.mul(x=so, y=factor), mb.mul(x=wo, y=factor)
        elif name == "gains":
            so = mb.mul(x=_per_source(spec, 4), y=GAIN_A.reshape(1, K, 1, 1, 1))
            wo = mb.mul(x=_per_source(mix, 3), y=GAIN_B.reshape(1, K, 1, 1))
        elif name == "bands":
            so = mb.mul(x=_per_source(spec, 4), y=band_masks().reshape(1, K, 1, FREQ_BINS, 1))
            wo = mb.mul(x=_per_source(mix, 3), y=np.float32(0))
        elif name == "mixer":
            g = mb.add(x=mb.tanh(x=mb.reduce_mean(x=mb.abs(x=mix), axes=[0, 1, 2], keep_dims=False)),
                       y=np.float32(1))
            z, m, s = _unbiased_norm(spec, [1, 2, 3], CAC * FREQ_BINS * SPEC_FRAMES)
            flat = mb.reshape(x=z, shape=[CAC, FREQ_BINS * SPEC_FRAMES])
            y = mb.matmul(x=mixer_w().reshape(K * CAC, CAC), y=flat)
            y = mb.reshape(x=mb.mul(x=y, y=g), shape=[1, K, CAC, FREQ_BINS, SPEC_FRAMES])
            so = mb.add(x=mb.mul(x=y, y=mb.expand_dims(x=s, axes=[1])), y=mb.expand_dims(x=m, axes=[1]))
            zt, mt, st = _unbiased_norm(mix, [1, 2], AUDIO_CHANNELS * segment_frames)
            flat_t = mb.reshape(x=zt, shape=[AUDIO_CHANNELS, segment_frames])
            yt = mb.matmul(x=mixer_v().reshape(K * AUDIO_CHANNELS, AUDIO_CHANNELS), y=flat_t)
            yt = mb.reshape(x=mb.mul(x=yt, y=g), shape=[1, K, AUDIO_CHANNELS, segment_frames])
            wo = mb.add(x=mb.mul(x=yt, y=mb.expand_dims(x=st, axes=[1])), y=mb.expand_dims(x=mt, axes=[1]))
        else:
            raise ValueError(name)
        return mb.identity(x=so, name=OUTPUT_SPEC), mb.identity(x=wo, name=OUTPUT_WAVE)

    return prog, segment_frames


def to_model(prog):
    return ct.convert(prog, convert_to="mlprogram", compute_precision=ct.precision.FLOAT32,
                      minimum_deployment_target=ct.target.macOS15,
                      compute_units=ct.ComputeUnit.CPU_ONLY)


def describe(model, name: str, values: dict[str, str]) -> None:
    meta = model.user_defined_metadata
    meta.pop("com.github.apple.coremltools.conversion_date", None)
    for key, value in values.items():
        meta[key] = value
    model.short_description = f"Home Rec stem-engine test stand-in '{name}' (synthetic, no weights)"


def convert(name: str):
    prog, segment_frames = build_program(name)
    model = to_model(prog)
    describe(model, name, metadata())       # segmentFrames stays L, even for shapeMismatch
    return model, segment_frames


# The two spectrogram-only stand-ins: bins, frames, gain per source, metadata.
STAGED_MODELS = {
    "staged": (STAGED_BINS, STAGED_SPEC_FRAMES, STAGED_GAIN, staged_metadata),
    "scformer": (FREQ_BINS, SCFORMER_SPEC_FRAMES, SCFORMER_GAIN, scformer_metadata),
}


def convert_staged(name: str):
    """spec -> 2 spec -> G[k] (2 spec) -> half of it, each arrow a model of its own in one pipeline."""
    bins, frames, gain, values = STAGED_MODELS[name]
    spec_shape = (1, CAC, bins, frames)
    per_source = (1, K) + spec_shape[1:]

    @mb.program(input_specs=[mb.TensorSpec(shape=spec_shape)], opset_version=ct.target.macOS15)
    def first(spec):
        return mb.mul(x=spec, y=np.float32(2), name="x0")

    @mb.program(input_specs=[mb.TensorSpec(shape=spec_shape)], opset_version=ct.target.macOS15)
    def second(x0):
        return mb.mul(x=_per_source(x0, 4), y=gain.reshape(1, K, 1, 1, 1), name="x1")

    @mb.program(input_specs=[mb.TensorSpec(shape=per_source)], opset_version=ct.target.macOS15)
    def third(x1):
        return mb.mul(x=x1, y=np.float32(0.5), name=OUTPUT_SPEC)

    with tempfile.TemporaryDirectory() as folder:
        stages = []
        for k, prog in enumerate((first, second, third)):
            stage = to_model(prog)
            # Each stage carries the date too, and would make every run differ.
            stage.user_defined_metadata.pop("com.github.apple.coremltools.conversion_date", None)
            stage.save(f"{folder}/{k}.mlpackage")
            stages.append(ct.models.MLModel(f"{folder}/{k}.mlpackage", compute_units=ct.ComputeUnit.CPU_ONLY))
        model = ct.utils.make_pipeline(*stages, compute_units=ct.ComputeUnit.CPU_ONLY)
    describe(model, name, values())
    return model


def self_check_staged(name: str, model) -> str:
    bins, frames, gain, _ = STAGED_MODELS[name]
    rng = np.random.default_rng(1891)
    spec = rng.standard_normal((1, CAC, bins, frames)).astype(np.float32)
    out = model.predict({INPUT_SPEC: spec})
    assert sorted(out) == [OUTPUT_SPEC], sorted(out)
    ref = spec.astype(np.float64)[:, None] * gain.astype(np.float64)[None, :, None, None, None]
    assert out[OUTPUT_SPEC].shape == ref.shape
    snr = snr_db(ref, out[OUTPUT_SPEC])
    assert snr > 100, f"{name}: Core ML vs reference {snr:.1f} dB"
    return f"spec_out {snr:.1f} dB"


# --- Self-check through the real Core ML runtime ----------------------------------------------

def snr_db(ref: np.ndarray, test: np.ndarray) -> float:
    noise = np.sum((test.astype(np.float64) - ref) ** 2)
    signal = np.sum(ref ** 2)
    return math.inf if noise == 0 else 10 * math.log10(signal / noise)


def self_check(name: str, model, segment_frames: int) -> str:
    rng = np.random.default_rng(1891)
    mix = (rng.standard_normal((1, AUDIO_CHANNELS, segment_frames)) * 0.3 + 0.01).astype(np.float32)
    spec = (rng.standard_normal((1, CAC, FREQ_BINS, SPEC_FRAMES)) * 2).astype(np.float32)
    out = model.predict({INPUT_MIX: mix, INPUT_SPEC: spec})
    ref_so, ref_wo = reference(name, mix, spec)
    so, wo = out[OUTPUT_SPEC], out[OUTPUT_WAVE]
    assert so.shape == ref_so.shape and wo.shape == ref_wo.shape, name
    if name == "nan":
        assert np.isfinite(so).all() and np.isfinite(wo).all(), "nan: finite below the threshold"
        hot = mix + np.float32(1)
        out = model.predict({INPUT_MIX: hot, INPUT_SPEC: spec})
        assert np.isnan(out[OUTPUT_SPEC]).all() and np.isnan(out[OUTPUT_WAVE]).all(), "nan: NaN above"
    s1 = snr_db(ref_so, so)
    s2 = snr_db(ref_wo, wo) if np.any(ref_wo) else (math.inf if not np.any(wo) else -math.inf)
    assert min(s1, s2) > 100, f"{name}: Core ML vs reference {s1:.1f} / {s2:.1f} dB"
    return f"spec_out {s1:.1f} dB, wave_out {s2:.1f} dB"


# --- Deterministic package and archive --------------------------------------------------------

def canonicalise(package: Path) -> None:
    from coremltools.proto import Model_pb2
    spec_path = package / "Data" / "com.apple.CoreML" / "model.mlmodel"
    spec = Model_pb2.Model()
    spec.ParseFromString(spec_path.read_bytes())
    spec_path.write_bytes(spec.SerializeToString(deterministic=True))

    manifest_path = package / "Manifest.json"
    manifest = json.loads(manifest_path.read_text())
    renamed = {}
    for old, item in manifest["itemInfoEntries"].items():
        renamed[old] = str(uuid.uuid5(uuid.NAMESPACE_URL, "homerec-stems-fixture:" + item["path"])).upper()
    manifest["itemInfoEntries"] = {renamed[k]: v for k, v in manifest["itemInfoEntries"].items()}
    manifest["rootModelIdentifier"] = renamed[manifest["rootModelIdentifier"]]
    manifest_path.write_text(json.dumps(manifest, indent=4, sort_keys=True) + "\n")


def package_entries(package: Path) -> list[tuple[str, bytes | None]]:
    """(archive path, data or None for a directory), sorted, under PACKAGE_DIR."""
    entries = [(PACKAGE_DIR, None)]
    for p in sorted(package.rglob("*"), key=lambda q: q.relative_to(package).as_posix()):
        rel = PACKAGE_DIR + "/" + p.relative_to(package).as_posix()
        entries.append((rel, None if p.is_dir() else p.read_bytes()))
    return entries


def _field_blob(key: str, size: int) -> bytes:
    if size < 1 << 16:
        return key.encode() + b"A" + struct.pack("<H", size)
    if size < 1 << 32:
        return key.encode() + b"B" + struct.pack("<I", size)
    return key.encode() + b"C" + struct.pack("<Q", size)


def aa01_entry(path: str, data: bytes | None) -> bytes:
    raw_path = path.encode()
    fields = b"TYP1" + (b"D" if data is None else b"F")
    fields += b"PATP" + struct.pack("<H", len(raw_path)) + raw_path
    fields += b"MOD2" + struct.pack("<H", 0o755 if data is None else 0o644)
    if data is not None:
        fields += _field_blob("DAT", len(data))
    header = b"AA01" + struct.pack("<H", 6 + len(fields)) + fields
    return header + (data or b"")


def write_aar(entries: list[tuple[str, bytes | None]], out: Path) -> None:
    payload = b"".join(aa01_entry(p, d) for p, d in entries)
    block = 4 << 20
    container = b"pbze" + struct.pack(">Q", block)
    for start in range(0, len(payload), block):
        chunk = payload[start:start + block]
        container += struct.pack(">QQ", len(chunk), len(chunk)) + chunk   # stored block
    out.write_bytes(container)


# --- Driver -----------------------------------------------------------------------------------

MODELS = ("identity", "gains", "bands", "mixer", "nan", "shapeMismatch")
TRAVERSAL_SENTINEL = b"BL-189 traversal sentinel: this file must never be extracted.\n"


def generate(out_dir: Path, verbose: bool = True) -> dict[str, str]:
    out_dir.mkdir(parents=True, exist_ok=True)
    written: dict[str, str] = {}
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        packages: dict[str, Path] = {}
        for name in MODELS:
            model, segment_frames = convert(name)
            check = self_check(name, model, segment_frames)
            package = tmp / f"{name}.mlpackage"
            model.save(str(package))
            canonicalise(package)
            packages[name] = package
            write_aar(package_entries(package), out_dir / f"standin-{name}.aar")
            if verbose:
                print(f"standin-{name}.aar: Core ML (CPU) vs reference: {check}")

        for name in STAGED_MODELS:
            model = convert_staged(name)
            check = self_check_staged(name, model)
            package = tmp / f"{name}.mlpackage"
            model.save(str(package))
            canonicalise(package)
            write_aar(package_entries(package), out_dir / f"standin-{name}.aar")
            if verbose:
                print(f"standin-{name}.aar: Core ML (CPU) vs reference: {check}")

        # corrupt: identity with the spec bytes overwritten (same length), so compile fails.
        entries = package_entries(packages["identity"])
        spec_entry = PACKAGE_DIR + "/Data/com.apple.CoreML/model.mlmodel"
        entries = [(p, (b"not a Core ML model. " * 1000)[:len(d)] if p == spec_entry else d)
                   for p, d in entries]
        write_aar(entries, out_dir / "standin-corrupt.aar")

        # traversal: identity, then an entry that escapes the extraction directory.
        entries = package_entries(packages["identity"]) + [("../escape.txt", TRAVERSAL_SENTINEL)]
        write_aar(entries, out_dir / "standin-traversal.aar")

    names = sorted(p.name for p in out_dir.glob("standin-*.aar"))
    for n in names:
        written[n] = hashlib.sha256((out_dir / n).read_bytes()).hexdigest()
    return written


def write_manifest(out_dir: Path, hashes: dict[str, str]) -> None:
    lines = [f"{digest}  {name}" for name, digest in sorted(hashes.items())]
    (out_dir / "MANIFEST.sha256").write_text("\n".join(lines) + "\n")


def check_budget(out_dir: Path) -> None:
    sizes = {p.name: p.stat().st_size for p in out_dir.iterdir() if p.is_file()}
    for name, size in sorted(sizes.items()):
        assert size <= FILE_BUDGET, f"{name} is {size} B, over the {FILE_BUDGET} B budget"
        print(f"  {size:>9} B  {name}")
    total = sum(sizes.values())
    assert total <= FOLDER_BUDGET, f"folder is {total} B, over the {FOLDER_BUDGET} B budget"
    print(f"  {total:>9} B  total (budget {FOLDER_BUDGET})")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--out", type=Path, default=FIXTURE_DIR)
    parser.add_argument("--check", action="store_true",
                        help="regenerate into a temporary folder and compare with --out's MANIFEST.sha256")
    args = parser.parse_args()
    print(f"coremltools {ct.__version__}, numpy {np.__version__}, python {sys.version.split()[0]}")

    if args.check:
        with tempfile.TemporaryDirectory() as tmp:
            fresh = generate(Path(tmp), verbose=False)
        committed = {}
        for line in (args.out / "MANIFEST.sha256").read_text().splitlines():
            digest, name = line.split("  ", 1)
            committed[name] = digest
        if fresh != committed:
            for name in sorted(set(fresh) | set(committed)):
                if fresh.get(name) != committed.get(name):
                    print(f"DIFFERS: {name}: committed {committed.get(name)} fresh {fresh.get(name)}")
            return 1
        print(f"OK: {len(fresh)} fixtures regenerate byte-identically")
        return 0

    for stale in args.out.glob("standin-*.aar"):
        stale.unlink()
    hashes = generate(args.out)
    write_manifest(args.out, hashes)
    check_budget(args.out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
