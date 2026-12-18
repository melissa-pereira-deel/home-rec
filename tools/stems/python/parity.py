#!/usr/bin/env python
"""BL-189a1 parity: converted Core ML network vs PyTorch HTDemucs, on synthetic audio.

    python parity.py --models <models dir> --out <results dir>            # full run
    python parity.py --models <dir> --variants v1 --units cpu --perturb swap-stems
    python parity.py --self-test                                          # proves the gates can fail
    python parity.py --check-contract <pkg.mlpackage> [--contract contract.json]

How it measures (chapter 01, BL-189a1 R9): a shim `nn.Module` with the reference
model's `samplerate`, `segment`, `sources`, `audio_channels` and `valid_length`
runs torch `_spec/_magnitude` -> Core ML predict -> torch `_mask/_ispec`, and goes
through the same `demucs.apply.apply_model(shifts=0, split=True, overlap=0.25)`
as the reference, so chunking, padding and overlap-add are identical by
construction. Whole-track normalisation follows `demucs.api.Separator.separate_tensor`.
The reference is PyTorch on CPU in FP32 with deterministic algorithms.

Gates (chapter 01 §1.1, ruling #12):
    G1  v1: per-stem waveform SNR vs PyTorch >= 60 dB on every track, CPU and GPU
    G2  other variants: per-stem SNR mean >= 30 dB and worst track >= 25 dB
        (also reported, for information only: the same gate on the seven music-like
        `band_*` tracks, and each stem's error relative to the mixture energy)
    G3  0 NaN/Inf over 200 random segments + 6 adversarial inputs, per variant and unit
    G9  0 Neural Engine ops under cpuAndGPU (read from the convert step's compute plan)
Timings are a first, non-binding look on the machine that runs this; the speed
gates belong to BL-189a2 on an 8 GB M1.
"""

from __future__ import annotations

import argparse
import json
import math
import platform
import sys
import time
from pathlib import Path

import numpy as np
import torch
from torch import nn

import contract
import htdemucs_core as h
import synthetic_audio

G1_MIN_DB = 60.0
G2_MEAN_DB = 30.0
G2_WORST_DB = 25.0
SELF_TEST_MIN_DB = 120.0
NAN_SEGMENTS = 200
UNITS = {"cpu": "CPU_ONLY", "gpu": "CPU_AND_GPU"}
PERTURBATIONS = ("none", "noise40", "swap-stems", "cac-order", "skip-track-norm", "denorm-left-std")


# --- The shim and the pipeline ------------------------------------------------------------

class Shim(nn.Module):
    """Looks like HTDemucs to `apply_model`; runs the network body through `body`.

    `body(mix, spec) -> (spec_out, wave_out)` as numpy float32 arrays.
    """

    def __init__(self, ref: nn.Module, body, perturb: str = "none", seed: int = 0):
        super().__init__()
        self.ref = ref
        self.body = body
        self.perturb = perturb
        self.samplerate = ref.samplerate
        self.segment = ref.segment
        self.sources = ref.sources
        self.audio_channels = ref.audio_channels
        self.rng = np.random.default_rng(seed)
        self.calls = 0
        self.nonfinite = 0
        self.seconds: list[float] = []

    def valid_length(self, length: int) -> int:
        return self.ref.valid_length(length)

    def forward(self, mix: torch.Tensor) -> torch.Tensor:
        with torch.no_grad():
            spec = h.reference_spec(self.ref, mix).numpy()
        if self.perturb == "cac-order":
            spec = spec[:, [0, 2, 1, 3]]  # L.re, R.re, L.im, R.im: a plausible Swift packing bug
        t0 = time.perf_counter()
        spec_out, wave_out = self.body(mix.numpy(), np.ascontiguousarray(spec))
        self.seconds.append(time.perf_counter() - t0)
        self.calls += 1
        if not (np.isfinite(spec_out).all() and np.isfinite(wave_out).all()):
            self.nonfinite += 1
        if self.perturb == "swap-stems":
            order = [1, 0, 2, 3]  # drums <-> bass
            spec_out, wave_out = spec_out[:, order], wave_out[:, order]
        with torch.no_grad():
            out = h.reference_wave(self.ref, torch.from_numpy(np.ascontiguousarray(spec_out)),
                                   torch.from_numpy(np.ascontiguousarray(wave_out)))
        if self.perturb == "noise40":
            out = _add_noise_per_stem(out, -40.0, self.rng)
        return out


def _add_noise_per_stem(x: torch.Tensor, rel_db: float, rng) -> torch.Tensor:
    """White noise at `rel_db` below each stem's own RMS in this chunk."""
    a = x.numpy().astype(np.float64)
    rms = np.sqrt(np.mean(a ** 2, axis=(-2, -1), keepdims=True))
    noise = rng.standard_normal(a.shape) * rms * 10 ** (rel_db / 20)
    return torch.from_numpy((a + noise).astype(np.float32))


def separate(model: nn.Module, wav: np.ndarray, perturb: str = "none") -> np.ndarray:
    """`demucs.api.Separator.separate_tensor` with shifts=0, split=True, overlap=0.25.

    wav [2, N] -> stems [S, 2, N] (float64 numpy).
    """
    from demucs.apply import apply_model
    x = torch.from_numpy(np.ascontiguousarray(wav, dtype=np.float32))
    ref = x.mean(0)
    mean, std = ref.mean(), ref.std() + 1e-8
    if perturb == "skip-track-norm":
        mean, std = torch.tensor(0.0), torch.tensor(1.0)
    with torch.no_grad():
        out = apply_model(model, ((x - mean) / std)[None], shifts=0, split=True,
                          overlap=h.OVERLAP, transition_power=h.TRANSITION_POWER, progress=False)
    if perturb == "denorm-left-std":
        std = x[0].std() + 1e-8
    out = out * std + mean
    return out[0].double().numpy()


def snr_db(ref: np.ndarray, est: np.ndarray) -> float | None:
    """10 log10(sum ref^2 / sum (est - ref)^2), over both channels of one stem."""
    num = float(np.sum(ref.astype(np.float64) ** 2))
    den = float(np.sum((est.astype(np.float64) - ref) ** 2))
    if num == 0.0:
        return None
    if den == 0.0:
        return math.inf
    return 10 * math.log10(num / den)


def error_vs_mix_db(mix: np.ndarray, ref: np.ndarray, est: np.ndarray) -> float | None:
    """Diagnostic only: the stem's error relative to the *mixture* energy. Unlike per-stem SNR it
    does not blow up when the model puts almost nothing in a stem (pure tones, a cappella)."""
    num = float(np.sum(mix.astype(np.float64) ** 2))
    den = float(np.sum((est.astype(np.float64) - ref) ** 2))
    if num == 0.0:
        return None
    return math.inf if den == 0.0 else 10 * math.log10(num / den)


def all_finite(*arrays) -> bool:
    return all(np.isfinite(a).all() for a in arrays)


# --- Core ML ---------------------------------------------------------------------------------

def load_coreml(package: Path, unit: str):
    import coremltools as ct
    t0 = time.perf_counter()
    model = ct.models.MLModel(str(package), compute_units=getattr(ct.ComputeUnit, UNITS[unit]),
                              optimization_hints={"allowLowPrecisionAccumulationOnGPU": False})
    return model, time.perf_counter() - t0


def coreml_body(mlmodel):
    def run(mix: np.ndarray, spec: np.ndarray):
        out = mlmodel.predict({h.INPUT_MIX: mix.astype(np.float32), h.INPUT_SPEC: spec.astype(np.float32)})
        return out[h.OUTPUT_SPEC], out[h.OUTPUT_WAVE]
    return run


def torch_body(ref: nn.Module):
    core = h.HTDemucsCore(ref).eval()

    def run(mix: np.ndarray, spec: np.ndarray):
        with torch.no_grad():
            s, w = core(torch.from_numpy(mix), torch.from_numpy(spec))
        return s.numpy(), w.numpy()
    return run


# --- Measurements ---------------------------------------------------------------------------

def reference_outputs(ref: nn.Module, tracks) -> dict[str, np.ndarray]:
    torch.use_deterministic_algorithms(True)
    out = {}
    for name, wav in tracks:
        t0 = time.perf_counter()
        out[name] = separate(ref, wav)
        print(f"  reference {name}: {time.perf_counter() - t0:.1f} s", flush=True)
    return out


def parity_for(ref, body, tracks, refs, perturb="none") -> tuple[dict, Shim, dict]:
    shim = Shim(ref, body, perturb)
    per_track, outputs, vs_mix = {}, {}, {}
    for name, wav in tracks:
        est = separate(shim, wav, perturb)
        outputs[name] = est
        per_track[name] = {src: snr_db(refs[name][k], est[k]) for k, src in enumerate(h.SOURCES)}
        vs_mix[name] = {src: error_vs_mix_db(wav, refs[name][k], est[k]) for k, src in enumerate(h.SOURCES)}
    shim.error_vs_mix = vs_mix
    return per_track, shim, outputs


def gate_summary(per_track: dict, variant: str) -> dict:
    by_stem = {src: [v[src] for v in per_track.values() if v[src] is not None] for src in h.SOURCES}
    stems = {src: {"mean": float(np.mean(v)), "worst": float(np.min(v))} for src, v in by_stem.items()}
    worst = min(s["worst"] for s in stems.values())
    if variant == "v1":
        gate, ok = "G1", worst >= G1_MIN_DB
    else:
        gate = "G2"
        ok = all(s["mean"] >= G2_MEAN_DB and s["worst"] >= G2_WORST_DB for s in stems.values())
    return {"gate": gate, "pass": bool(ok), "worstDb": worst, "byStem": stems}


def nan_scan(ref, body, tracks, adversarial, seed: int = 1234) -> dict:
    """G3: 200 random whole-track-normalised segments + the adversarial set through the pipeline."""
    from demucs.apply import TensorChunk
    rng = np.random.default_rng(seed)
    L = h.SEGMENT_FRAMES
    bad_segments = []
    for i in range(NAN_SEGMENTS):
        name, wav = tracks[rng.integers(len(tracks))]
        x = torch.from_numpy(wav)
        mono = x.mean(0)
        x = (x - mono.mean()) / (mono.std() + 1e-8)
        offset = int(rng.integers(0, x.shape[-1]))
        chunk = TensorChunk(x[None], offset, L).padded(L)
        with torch.no_grad():
            spec = h.reference_spec(ref, chunk).numpy()
        s, w = body(chunk.numpy(), spec)
        if not all_finite(s, w):
            bad_segments.append(f"{name}@{offset}")
    adv = {}
    for name, wav in adversarial:
        shim = Shim(ref, body)
        est = separate(shim, wav)
        adv[name] = {"predictions": shim.calls, "nonFinitePredictions": shim.nonfinite,
                     "finalFinite": bool(np.isfinite(est).all())}
    clean = not bad_segments and all(a["nonFinitePredictions"] == 0 and a["finalFinite"] for a in adv.values())
    return {"segments": NAN_SEGMENTS, "nonFiniteSegments": bad_segments, "adversarial": adv, "pass": clean}


def run_to_run(body, ref, tracks, n: int = 3) -> float:
    """In-process repeatability: min SNR between two predictions of the same input (info)."""
    worst = math.inf
    for name, wav in tracks[:n]:
        x = torch.from_numpy(wav[:, : h.SEGMENT_FRAMES])[None].contiguous()
        spec = h.reference_spec(ref, x).numpy()
        a = body(x.numpy(), spec)
        b = body(x.numpy(), spec)
        for p, q in zip(a, b):
            v = snr_db(p, q)
            worst = min(worst, v if v is not None else math.inf)
    return worst


def timing(body, ref, warmup: int = 2, runs: int = 10) -> dict:
    g = torch.Generator().manual_seed(5)
    mix = torch.randn(1, 2, h.SEGMENT_FRAMES, generator=g) * 0.3
    spec = h.reference_spec(ref, mix).numpy()
    m = mix.numpy()
    first = time.perf_counter()
    body(m, spec)
    first = time.perf_counter() - first
    for _ in range(warmup - 1):
        body(m, spec)
    secs = []
    for _ in range(runs):
        t0 = time.perf_counter()
        body(m, spec)
        secs.append(time.perf_counter() - t0)
    secs.sort()
    return {"firstPredictionS": round(first, 4), "medianS": round(float(np.median(secs)), 4),
            "p90S": round(float(np.percentile(secs, 90)), 4), "maxS": round(secs[-1], 4), "runs": runs,
            "rtfMedian": round(float(np.median(secs)) / (int((1 - h.OVERLAP) * h.SEGMENT_FRAMES) / h.SAMPLE_RATE), 4)}


def machine() -> dict:
    import subprocess
    import coremltools as ct
    import demucs
    chip = subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True).stdout.strip()
    mem = int(subprocess.run(["sysctl", "-n", "hw.memsize"], capture_output=True, text=True).stdout.strip() or 0)
    return {"chip": chip, "memoryGB": round(mem / 2**30), "macOS": platform.mac_ver()[0],
            "python": platform.python_version(), "torch": torch.__version__, "coremltools": ct.__version__,
            "numpy": np.__version__, "demucs": demucs.__version__}


# --- Modes ------------------------------------------------------------------------------------

def full_run(args) -> int:
    ref = h.load_htdemucs()
    tracks = synthetic_audio.eval_set()
    adversarial = synthetic_audio.adversarial_set()
    print("reference (PyTorch CPU FP32, deterministic):", flush=True)
    refs = reference_outputs(ref, tracks)
    results = {"machine": machine(), "perturb": args.perturb, "tracks": [n for n, _ in tracks],
               "adversarial": [n for n, _ in adversarial], "variants": {}}
    status = 0
    for variant in args.variants:
        package = args.models / f"htdemucs-{variant}.mlpackage"
        convert_facts = _read_json(args.models / f"htdemucs-{variant}.convert.json")
        problems = contract.check_package(_spec(package), _read_json(args.models / "contract.json") or None)
        vres = {"package": package.name, "contractProblems": problems, "units": {},
                "sizes": {k: convert_facts.get(k) for k in ("packageBytes", "aarBytes", "packageSHA256")},
                "computePlanCpuAndGPU": convert_facts.get("computePlan", {}).get("cpuAndGPU", {}).get("preferred")}
        ane = (vres["computePlanCpuAndGPU"] or {}).get("ane", 0)
        vres["G9"] = {"aneOps": ane, "pass": vres["computePlanCpuAndGPU"] is not None and ane == 0}
        outputs_by_unit = {}
        for unit in args.units:
            print(f"{variant} on {unit}:", flush=True)
            try:
                mlmodel, load_s = load_coreml(package, unit)
            except Exception as exc:  # e.g. the compiler rejects the package
                vres["units"][unit] = {"loadError": str(exc).splitlines()[0][:300]}
                print(f"  load failed: {exc}", flush=True)
                status = 1
                continue
            body = coreml_body(mlmodel)
            per_track, shim, outputs = parity_for(ref, body, tracks, refs, args.perturb)
            outputs_by_unit[unit] = outputs
            summary = gate_summary(per_track, variant)
            music = {n: v for n, v in per_track.items() if n.startswith("band_")}
            ures = {"loadSeconds": round(load_s, 3), "perTrackDb": per_track, **summary,
                    "musicLikeSubset_info": gate_summary(music, variant),
                    "errorVsMixWorstDb_info": min(x for t in shim.error_vs_mix.values()
                                                  for x in t.values() if x is not None),
                    "perTrackErrorVsMixDb_info": shim.error_vs_mix,
                    "nonFinitePredictionsInParity": shim.nonfinite}
            if not args.skip_nan:
                ures["G3"] = nan_scan(ref, body, tracks, adversarial)
            if not args.skip_timing:
                ures["timing_nonBinding"] = timing(body, ref)
                ures["runToRunWorstDb"] = run_to_run(body, ref, tracks)
            vres["units"][unit] = ures
            print(f"  {summary['gate']} {'PASS' if summary['pass'] else 'FAIL'} worst {summary['worstDb']:.1f} dB; "
                  f"G3 {ures.get('G3', {}).get('pass')}; timing {ures.get('timing_nonBinding', {}).get('medianS')} s",
                  flush=True)
            failed = not summary["pass"] or not ures.get("G3", {"pass": True})["pass"]
            status |= int(failed)
        if "cpu" in outputs_by_unit and "gpu" in outputs_by_unit:
            vres["gpuVsCpuWorstDb"] = min(
                snr_db(outputs_by_unit["cpu"][n][k], outputs_by_unit["gpu"][n][k]) or math.inf
                for n in outputs_by_unit["cpu"] for k in range(len(h.SOURCES)))
        if problems or not vres["G9"]["pass"]:
            status = 1
        results["variants"][variant] = vres
    args.out.mkdir(parents=True, exist_ok=True)
    name = "parity.json" if args.perturb == "none" else f"parity-perturb-{args.perturb}.json"
    (args.out / name).write_text(json.dumps(results, indent=2, default=_json_default) + "\n")
    print(f"wrote {args.out / name}; overall {'PASS' if status == 0 else 'FAIL'}")
    return status


def self_test(args) -> int:
    """Proves the instrument: an exact body scores >= 120 dB, a -40 dB perturbation scores ~40 dB
    and fails G1, the NaN scan fires on one NaN, and the contract check rejects le = 335."""
    ref = h.load_htdemucs()
    tracks = synthetic_audio.eval_set()[:3]
    tracks = [(n, w[:, : int(9.0 * h.SAMPLE_RATE)]) for n, w in tracks]  # 2 chunks each
    refs = reference_outputs(ref, tracks)
    report, ok = {}, True

    per_track, _, _ = parity_for(ref, torch_body(ref), tracks, refs)
    worst = min(v for t in per_track.values() for v in t.values() if v is not None)
    report["exactBodyWorstDb"] = worst
    ok &= worst >= SELF_TEST_MIN_DB
    print(f"[1] torch body in the shim: worst {worst} dB (want >= {SELF_TEST_MIN_DB})")

    per_track, _, _ = parity_for(ref, torch_body(ref), tracks, refs, "noise40")
    summary = gate_summary(per_track, "v1")
    report["noise40"] = summary
    near40 = 34.0 <= summary["worstDb"] <= 46.0
    ok &= near40 and not summary["pass"]
    print(f"[2] -40 dB perturbation: worst {summary['worstDb']:.1f} dB, G1 {'PASS' if summary['pass'] else 'FAIL'} "
          f"(want ~40 dB and FAIL)")

    s, w = torch_body(ref)(*_one_segment(ref))
    fired_clean = not all_finite(s, w)
    w2 = w.copy()
    w2[0, 2, 1, 777] = np.nan
    fired_nan = not all_finite(s, w2)
    report["nanDetector"] = {"cleanFlagged": fired_clean, "injectedFlagged": fired_nan}
    ok &= fired_nan and not fired_clean
    print(f"[3] NaN scan: clean output flagged={fired_clean}, one injected NaN flagged={fired_nan}")

    good, bad, unstamped = _tiny_contract_models()
    pg, pb, pu = (contract.check_package(m.get_spec()) for m in (good, bad, unstamped))
    report["contractCheck"] = {"good": pg, "le335": pb, "noMetadata": pu[:3]}
    ok &= (not pg) and bool(pb) and bool(pu)
    print(f"[4] contract check: correct stand-in {pg or 'OK'}; le=335 -> {pb}; no metadata -> {len(pu)} problems")

    print("self-test", "PASS" if ok else "FAIL")
    if args.out:
        args.out.mkdir(parents=True, exist_ok=True)
        (args.out / "self-test.json").write_text(json.dumps(report, indent=2, default=_json_default) + "\n")
    return 0 if ok else 1


def check_contract_mode(args) -> int:
    doc = json.loads(args.contract.read_text()) if args.contract else None
    problems = contract.check_package(_spec(args.check_contract), doc)
    for p in problems:
        print("MISMATCH", p)
    print("contract", "OK" if not problems else "FAIL", args.check_contract)
    return 0 if not problems else 1


# --- Helpers ----------------------------------------------------------------------------------

def _one_segment(ref):
    g = torch.Generator().manual_seed(9)
    mix = torch.randn(1, 2, h.SEGMENT_FRAMES, generator=g) * 0.3
    return mix.numpy(), h.reference_spec(ref, mix).numpy()


def _tiny_contract_models():
    """Weight-free stand-ins with the contract's I/O, for proving the checker (not shipped)."""
    import coremltools as ct
    from coremltools.converters.mil import Builder as mb
    S, C2, Fq, L = len(h.SOURCES), 4, h.FREQ_BINS, h.SEGMENT_FRAMES

    def build(frames: int, stamp: bool):
        @mb.program(input_specs=[mb.TensorSpec((1, 2, L)), mb.TensorSpec((1, C2, Fq, frames))],
                    opset_version=ct.target.macOS15)
        def prog(mix, spec):
            s = mb.tile(x=mb.expand_dims(x=spec, axes=[1]), reps=[1, S, 1, 1, 1], name="spec_out")
            w = mb.tile(x=mb.expand_dims(x=mix, axes=[1]), reps=[1, S, 1, 1], name="wave_out")
            return s, w
        m = ct.convert(prog, convert_to="mlprogram", minimum_deployment_target=ct.target.macOS15,
                       skip_model_load=True)
        spec = m.get_spec()
        if stamp:
            for k, v in contract.metadata().items():
                spec.description.metadata.userDefined[k] = v
        return _SpecHolder(spec)

    return build(h.SPEC_FRAMES, True), build(h.SPEC_FRAMES - 1, True), build(h.SPEC_FRAMES, False)


class _SpecHolder:
    def __init__(self, spec):
        self._spec = spec

    def get_spec(self):
        return self._spec


def _spec(package: Path):
    import coremltools as ct
    return ct.utils.load_spec(str(package))


def _read_json(path: Path) -> dict:
    return json.loads(path.read_text()) if path.exists() else {}


def _json_default(o):
    if isinstance(o, float) and math.isinf(o):
        return "inf"
    if isinstance(o, (np.floating, np.integer)):
        return o.item()
    raise TypeError(type(o))


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--models", type=Path, help="folder with htdemucs-<variant>.mlpackage + contract.json")
    ap.add_argument("--out", type=Path, help="results folder (outside any git repo)")
    ap.add_argument("--variants", default="v1,v2,v3,v3b,v4")
    ap.add_argument("--units", default="cpu,gpu")
    ap.add_argument("--perturb", choices=PERTURBATIONS, default="none",
                    help="deliberately corrupt the pipeline to prove the gates fail")
    ap.add_argument("--skip-nan", action="store_true")
    ap.add_argument("--skip-timing", action="store_true")
    ap.add_argument("--self-test", action="store_true")
    ap.add_argument("--check-contract", type=Path, metavar="PACKAGE")
    ap.add_argument("--contract", type=Path, help="contract.json to compare against (default: built-in)")
    args = ap.parse_args(argv)
    torch.set_num_threads(max(1, torch.get_num_threads()))
    if args.self_test:
        return self_test(args)
    if args.check_contract:
        return check_contract_mode(args)
    if not args.models or not args.out:
        ap.error("--models and --out are required for a parity run")
    args.variants = args.variants.split(",")
    args.units = args.units.split(",")
    return full_run(args)


if __name__ == "__main__":
    sys.exit(main())
