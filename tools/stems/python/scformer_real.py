#!/usr/bin/env python
"""BL-189a7: the real SC-Former Small weights in Core ML, and HTDemucs's parity gate applied to them.

    python scformer_real.py convert --source <src> --weights <ckpt> --out <dir> [--name v1] [options]
    python scformer_real.py parity  --source <src> --weights <ckpt> --package <pkg> --out <results dir>
    python scformer_real.py swift-parity --source <src> --weights <ckpt> --package <pkg> --out <results dir> \
                            --tool <stems-spike> --work <dir>
    python scformer_real.py app-references --source <src> --weights <ckpt> --out <dir outside git>
    python scformer_real.py parity  ... --units cpu --skip-nan --perturb swap-stems    # must FAIL

`<src>` is the folder with upstream's `sc_former.py`. Nothing is downloaded.

The gate is a1's (parity.py): both sides go through `demucs.apply.apply_model(shifts=0, split=True)`
over whole 20 s tracks, so chunking, padding and overlap-add are identical, and each stem is scored
against PyTorch FP32 on the CPU. Here the reference chunk is the untouched upstream
`SCFormer.forward`, STFT to iSTFT; the Core ML chunk replaces its network only. There is no
whole-track normalisation: the upstream model takes the audio as it is.

    G1  FP32 packages: per-stem waveform SNR >= 60 dB on every track, CPU and GPU
    G2  anything cheaper: per-stem mean >= 30 dB and worst >= 25 dB
    G3  no NaN or Inf over 200 random segments and the six adversarial inputs
    G9  nothing planned on the Neural Engine

A package with a segment other than 8 s is scored against PyTorch at the same segment (is the
conversion right?) and, with `--against-8s`, against the 8 s reference (what does it change?).
"""

from __future__ import annotations

import argparse
import json
import shutil
import sys
import tempfile
import time
from fractions import Fraction
from pathlib import Path

import coremltools as ct
import numpy as np
import torch
from torch import nn

import convert as c
import parity as p
import scformer_core as s
import synthetic_audio

CONTRACT_ID = "cac-stft-scformer-v1"
SAMPLE_RATE = 44100
# Not upstream's: the network takes audio as it is and fails on quiet recordings. compare_quality.py's
# level sweep is flat from -18 to -14 dBFS RMS, about where finished music sits, and falls apart below -20.
TARGET_RMS_DBFS = -16
PERTURBATIONS = ("none", "noise40", "swap-stems", "cac-order", "periodic-hann", "track-norm")


# --- Conversion -----------------------------------------------------------------------------

def metadata(frames: int, overlap: float) -> dict[str, str]:
    return {"homerec.io": CONTRACT_ID, "homerec.sampleRate": str(SAMPLE_RATE),
            "homerec.segmentFrames": str(frames), "homerec.nfft": str(s.NFFT), "homerec.hop": str(s.HOP),
            "homerec.overlap": str(overlap), "homerec.sources": ",".join(s.SOURCES),
            "homerec.framing": "scformer", "homerec.targetRMSDBFS": str(TARGET_RMS_DBFS)}


NORM_OPS = {"reduce_mean", "square", "sqrt", "rsqrt", "real_div", "layer_norm", "softmax"}


def compute_precision(name: str):
    """What computes in FP16. Weights and activations follow the op that uses them.

    mixed-norm  everything but the normalisations and softmax, where FP16 squares lose the most
    mixed-sep   only the transformer, which is what fills the memory; encoder, decoders and masking in FP32
    mixed-core  both: the transformer in FP16, except its normalisations
    """
    def in_separator(op) -> bool:
        return any("separation_net" in str(name) for data in op.scopes.values() for name in data)

    selectors = {
        "fp16": lambda op: True,
        "mixed-norm": lambda op: op.op_type not in NORM_OPS,
        "mixed-sep": in_separator,
        "mixed-core": lambda op: in_separator(op) and op.op_type not in NORM_OPS,
    }
    if name == "fp32":
        return ct.precision.FLOAT32
    return ct.transform.FP16ComputePrecision(op_selector=selectors[name])


def convert_graph(module: nn.Module, inputs: dict, outputs: list[str], precision: str):
    with torch.no_grad():
        traced = c._trace(module.eval(), tuple(inputs.values()))
    return ct.convert(traced, inputs=[ct.TensorType(name=name, shape=tuple(value.shape), dtype=np.float32)
                                      for name, value in inputs.items()],
                      outputs=[ct.TensorType(name=name, dtype=np.float32) for name in outputs],
                      convert_to="mlprogram", minimum_deployment_target=ct.target.macOS15,
                      compute_units=ct.ComputeUnit.CPU_AND_GPU, compute_precision=compute_precision(precision),
                      skip_model_load=True)


def convert_stages(core, spec, cuts: list[int], precision: str):
    """Encoder, one stage per run of transformer blocks between `cuts`, decoders: one package."""
    skips = ["skip0", "skip1", "skip2"]
    with torch.no_grad():
        values = s.EncoderStage(core)(spec)
        lengths = s.band_lengths(core, spec)
    stages = [convert_graph(s.EncoderStage(core), {s.INPUT_SPEC: spec}, ["x0", *skips], precision)]
    x = values[0]
    for k, (first, last) in enumerate(zip([0, *cuts], [*cuts, len(core.m.separation_net.dp_modules)])):
        stage = s.TransformerStage(core, first, last)
        stages.append(convert_graph(stage, {f"x{k}": x}, [f"x{k + 1}"], precision))
        with torch.no_grad():
            x = stage(x)
    inputs = {s.INPUT_SPEC: spec, f"x{len(cuts) + 1}": x, **dict(zip(skips, values[1:]))}
    stages.append(convert_graph(s.DecoderStage(core, lengths), inputs, [s.OUTPUT_SPEC], precision))
    plans = []
    with tempfile.TemporaryDirectory() as folder:
        for k, stage in enumerate(stages):
            stage.save(f"{folder}/{k}.mlpackage")
            plans.append(c.compute_plan(Path(folder) / f"{k}.mlpackage", ct.ComputeUnit.CPU_AND_GPU)["preferred"])
    pipeline = ct.utils.make_pipeline(*stages, compute_units=ct.ComputeUnit.CPU_AND_GPU)
    total = {unit: sum(plan.get(unit, 0) for plan in plans) for plan in plans for unit in plan}
    return pipeline, {"preferred": total, "perStage": plans}


def cmd_convert(args) -> int:
    out = args.out.resolve()
    if c._inside_git_repo(out):
        raise SystemExit(f"{out} is inside a git work tree; converted models must never be committed")
    out.mkdir(parents=True, exist_ok=True)
    model = s.build(args.source, weights=args.weights)
    core = s.SCFormerCore(model, frames=args.segment_frames, chunks=args.chunks, fused=args.fused_attention).eval()
    mix = torch.from_numpy(synthetic_audio.band_mix(7, 12)[0][:, :args.segment_frames].copy())[None]
    with torch.no_grad():
        spec = s.reference_spec(model, mix)
        # The frame count is fixed, so the body must equal upstream's forward before it is traced.
        direct = s.reference_wave(model, core(spec), args.segment_frames)
        upstream = s.build(args.source, weights=args.weights)(mix)[:, source_order()]
        body_db = p.snr_db(upstream.numpy(), direct.numpy())
        print(f"PyTorch body vs SCFormer.forward: {body_db:.1f} dB")
        if body_db < 90:
            raise SystemExit("the extracted body no longer matches upstream")
    start = time.time()
    if args.stages:
        ml, plan = convert_stages(core, spec, [int(v) for v in args.stages.split(",")], args.precision)
    else:
        ml = convert_graph(core, {s.INPUT_SPEC: spec}, [s.OUTPUT_SPEC], args.precision)
        plan = None
    for key in c.contract.VOLATILE_METADATA_KEYS:
        ml.user_defined_metadata.pop(key, None) if hasattr(ml.user_defined_metadata, "pop") else None
    for key, value in metadata(args.segment_frames, args.overlap).items():
        ml.user_defined_metadata[key] = value
    if args.stages:
        ml.user_defined_metadata["homerec.stages"] = args.stages
    ml.short_description = f"SC-Former Small network body ({args.precision}). Internal comparison only; never commit."
    ml.author = "ZFTurbo (weights, release v1.0.24); conversion by tools/stems/python/scformer_real.py"
    ml.license = "Weights: publisher states MIT; trained on MUSDB18-HQ."
    package = out / f"scformer-small-{args.name}.mlpackage"
    if package.exists():
        shutil.rmtree(package)
    ml.save(str(package))
    c.canonicalise_spec(package)
    aar = package.with_suffix(".aar")
    c.make_aar(package, aar)
    plan = plan or c.compute_plan(package, ct.ComputeUnit.CPU_AND_GPU)
    facts = {"name": args.name, "precision": args.precision, "segmentFrames": args.segment_frames,
             "chunks": args.chunks, "fusedAttention": args.fused_attention, "stages": args.stages, "bodyVsUpstreamDb": round(body_db, 1),
             "packageBytes": c.dir_bytes(package), "aarBytes": aar.stat().st_size,
             "packageSHA256": c.package_sha256(package), "convertSeconds": round(time.time() - start, 1),
             "plan": plan}
    package.with_suffix(".convert.json").write_text(json.dumps(facts, indent=2) + "\n")
    print(f"{package.name}: {facts['packageBytes'] / 1e6:.1f} MB, .aar {facts['aarBytes'] / 1e6:.1f} MB, "
          f"plan {plan['preferred']}, sha256 {facts['packageSHA256'][:16]}")
    return 0


# --- The two chunk models `apply_model` runs --------------------------------------------------

def source_order() -> list[int]:
    return [s.UPSTREAM_SOURCES.index(name) for name in s.SOURCES]


class ChunkModel(nn.Module):
    """What `apply_model` needs around one fixed-length chunk."""

    def __init__(self, frames: int):
        super().__init__()
        self.samplerate, self.audio_channels, self.sources = SAMPLE_RATE, 2, list(s.SOURCES)
        self.frames, self.segment = frames, Fraction(frames, SAMPLE_RATE)

    def valid_length(self, length: int) -> int:
        return self.frames


class Upstream(ChunkModel):
    def __init__(self, model: nn.Module, frames: int):
        super().__init__(frames)
        self.model = model

    def forward(self, mix):
        with torch.no_grad():
            return self.model(mix)[:, source_order()]


class CoreMLChunk(ChunkModel):
    def __init__(self, model: nn.Module, mlmodel, frames: int, perturb: str = "none"):
        super().__init__(frames)
        self.model, self.mlmodel, self.perturb = model, mlmodel, perturb
        self.rng = np.random.default_rng(0)
        self.calls = self.nonfinite = 0

    def forward(self, mix):
        with torch.no_grad():
            if self.perturb == "periodic-hann":
                good = self.model.window
                self.model.window = torch.hann_window(s.NFFT)
                spec = s.reference_spec(self.model, mix).numpy()
                self.model.window = good
            else:
                spec = s.reference_spec(self.model, mix).numpy()
            if self.perturb == "cac-order":
                spec = np.ascontiguousarray(spec[:, [0, 2, 1, 3]])
            out = self.mlmodel.predict({s.INPUT_SPEC: spec.astype(np.float32)})[s.OUTPUT_SPEC]
            self.calls += 1
            self.nonfinite += not np.isfinite(out).all()
            if self.perturb == "swap-stems":
                out = np.ascontiguousarray(out[:, [1, 0, 2, 3]])
            wave = s.reference_wave(self.model, torch.from_numpy(out.astype(np.float32)), mix.shape[-1])
        return p._add_noise_per_stem(wave, -40.0, self.rng) if self.perturb == "noise40" else wave


def separate(chunk_model: ChunkModel, wav: np.ndarray, overlap: float, perturb: str = "none") -> np.ndarray:
    from demucs.apply import apply_model
    x = torch.from_numpy(np.ascontiguousarray(wav, dtype=np.float32))
    mean, std = (x.mean(), x.mean(0).std()) if perturb == "track-norm" else (torch.tensor(0.0), torch.tensor(1.0))
    with torch.no_grad():
        out = apply_model(chunk_model, ((x - mean) / std)[None], shifts=0, split=True, overlap=overlap,
                          transition_power=1.0, progress=False)
    return (out * std + mean)[0].double().numpy()


# --- The gate ---------------------------------------------------------------------------------

def scores(refs: dict, outs: dict) -> dict:
    return {t: {src: p.snr_db(refs[t][k], outs[t][k]) for k, src in enumerate(s.SOURCES)} for t in refs}


def references(model, tracks, frames: int, overlap: float, cache: Path | None) -> dict:
    refs = {}
    for name, wav in tracks:
        path = cache / f"ref-{frames}-{overlap}-{name}.npy" if cache else None
        if path and path.exists():
            refs[name] = np.load(path)
            continue
        refs[name] = separate(Upstream(model, frames), wav, overlap)
        if path:
            path.parent.mkdir(parents=True, exist_ok=True)
            np.save(path, refs[name])
    return refs


def nan_scan(model, mlmodel, frames: int, overlap: float, tracks, seed: int = 1234) -> dict:
    from demucs.apply import TensorChunk
    rng = np.random.default_rng(seed)
    bad = []
    for _ in range(p.NAN_SEGMENTS):
        name, wav = tracks[rng.integers(len(tracks))]
        offset = int(rng.integers(0, wav.shape[-1]))
        chunk = TensorChunk(torch.from_numpy(wav)[None], offset, frames).padded(frames)
        spec = s.reference_spec(model, chunk).numpy()
        if not np.isfinite(mlmodel.predict({s.INPUT_SPEC: spec})[s.OUTPUT_SPEC]).all():
            bad.append(f"{name}@{offset}")
    adversarial = {}
    for name, wav in synthetic_audio.adversarial_set():
        shim = CoreMLChunk(model, mlmodel, frames)
        out = separate(shim, wav, overlap)
        adversarial[name] = {"nonFinitePredictions": shim.nonfinite, "finalFinite": bool(np.isfinite(out).all())}
    clean = not bad and all(not a["nonFinitePredictions"] and a["finalFinite"] for a in adversarial.values())
    return {"segments": p.NAN_SEGMENTS, "nonFiniteSegments": bad, "adversarial": adversarial, "pass": clean}


def cmd_parity(args) -> int:
    torch.use_deterministic_algorithms(True)
    model = s.build(args.source, weights=args.weights)
    user = dict(ct.utils.load_spec(str(args.package)).description.metadata.userDefined)
    frames = int(user["homerec.segmentFrames"])
    facts = json.loads(args.package.with_suffix(".convert.json").read_text())
    exact = facts["precision"] == "fp32"
    tracks = synthetic_audio.eval_set()
    planned = facts["plan"]["preferred"]
    result = {"machine": p.machine(), "package": args.package.name, "perturb": args.perturb, "segmentFrames": frames,
              "G9": {"plan": planned, "pass": planned.get("ane", 0) == 0}, "runs": {}}
    status = 0 if result["G9"]["pass"] else 1
    outputs = {}
    for overlap in [float(v) for v in args.overlaps.split(",")]:
        refs = references(model, tracks, frames, overlap, args.cache)
        long_refs = references(model, tracks, s.SEGMENT_FRAMES, overlap, args.cache) if args.against_8s else None
        for unit in args.units.split(","):
            mlmodel, load_s = p.load_coreml(args.package, unit)
            shim = CoreMLChunk(model, mlmodel, frames, args.perturb)
            outs = {name: separate(shim, wav, overlap, args.perturb) for name, wav in tracks}
            outputs[overlap, unit] = outs
            per_track = scores(refs, outs)
            music = {n: v for n, v in per_track.items() if n.startswith("band_")}
            variant = "v1" if exact else "other"
            run = {"loadSeconds": round(load_s, 2), "perTrackDb": per_track, **p.gate_summary(per_track, variant),
                   "musicLikeSubset_info": p.gate_summary(music, variant),
                   "errorVsMixWorstDb_info": min(p.error_vs_mix_db(wav, refs[n][k], outs[n][k])
                                                 for n, wav in tracks for k in range(4)),
                   "nonFinitePredictions": shim.nonfinite}
            if long_refs:
                run["against8s_info"] = p.gate_summary({n: v for n, v in scores(long_refs, outs).items()
                                                        if n.startswith("band_")}, "other")
            if not args.skip_nan and overlap == 0.25:
                run["G3"] = nan_scan(model, mlmodel, frames, overlap, tracks)
            status |= int(not run["pass"] or not run.get("G3", {"pass": True})["pass"])
            result["runs"][f"{unit}@{overlap}"] = run
            print(f"{args.package.name} {unit} overlap {overlap}: {run['gate']} {'PASS' if run['pass'] else 'FAIL'} "
                  f"worst {run['worstDb']:.1f} dB (music-like {run['musicLikeSubset_info']['worstDb']:.1f}); "
                  f"G3 {run.get('G3', {}).get('pass')}", flush=True)
    for overlap in {o for o, _ in outputs}:
        if (overlap, "cpu") in outputs and (overlap, "gpu") in outputs:
            agree = scores(outputs[overlap, "cpu"], outputs[overlap, "gpu"])
            result[f"gpuVsCpuWorstDb@{overlap}"] = min(v for t in agree.values() for v in t.values() if v is not None)
    args.out.mkdir(parents=True, exist_ok=True)
    tail = "" if args.perturb == "none" else f"-perturb-{args.perturb}"
    path = args.out / f"parity-{args.package.stem}{tail}.json"
    path.write_text(json.dumps(result, indent=2, default=p._json_default) + "\n")
    print(f"{path.name}: overall {'PASS' if status == 0 else 'FAIL'}")
    return status


def level_gain(wav: np.ndarray) -> float:
    """What the whole track is multiplied by before the network, by the app's rule (`MusicLevel.swift`)."""
    import loudness
    return 10 ** (TARGET_RMS_DBFS / 20) / loudness.THE_RULE(*loudness.profile(wav))


def cmd_swift_parity(args) -> int:
    """The whole Swift path (its own STFT, level, overlap-add) against upstream PyTorch, GPU, G1."""
    import subprocess

    import soundfile as sf
    torch.use_deterministic_algorithms(True)
    model = s.build(args.source, weights=args.weights)
    result, worst = {}, float("inf")
    args.work.mkdir(parents=True, exist_ok=True)
    tracks = synthetic_audio.eval_set()
    tracks.append(("band_quiet_-50dB", tracks[3][1] * np.float32(10 ** (-50 / 20))))
    for overlap in args.overlaps.split(","):
        for name, wav in tracks:
            source, folder = args.work / f"{name}.wav", args.work / f"{name}-{overlap}"
            sf.write(source, wav.T, SAMPLE_RATE, subtype="FLOAT")
            subprocess.run([str(args.tool), "separate", "--model", str(args.package), "--in", str(source),
                            "--out", str(folder), "--overlap", overlap], check=True)
            gain = level_gain(wav)
            ref = separate(Upstream(model, s.SEGMENT_FRAMES), (wav * gain).astype(np.float32), float(overlap)) / gain
            got = [sf.read(folder / f"{stem}.wav", dtype="float64")[0].T for stem in s.SOURCES]
            row = {stem: p.snr_db(ref[k], got[k]) for k, stem in enumerate(s.SOURCES)}
            result[f"{name}@{overlap}"] = row
            worst = min(worst, *row.values())
    ok = worst >= p.G1_MIN_DB
    args.out.mkdir(parents=True, exist_ok=True)
    (args.out / f"swift-parity-{args.package.stem}.json").write_text(
        json.dumps({"worstDb": worst, "pass": ok, "tracks": result}, indent=2, default=p._json_default) + "\n")
    print(f"Swift vs PyTorch: worst stem {worst:.1f} dB over {len(result)} runs, G1 {'PASS' if ok else 'FAIL'}")
    return 0 if ok else 1


def cmd_app_references(args) -> int:
    """What the app's engine is compared with (`StemsReferenceModelTests`): each track and upstream's own stems."""
    import loudness
    import soundfile as sf
    torch.use_deterministic_algorithms(True)
    out = args.out.resolve()
    if c._inside_git_repo(out):
        raise SystemExit(f"{out} is inside a git work tree; separated stems come from the weights and stay out of git")
    out.mkdir(parents=True, exist_ok=True)
    model = s.build(args.source, weights=args.weights)
    tracks = synthetic_audio.eval_set()
    tracks.append(("band_quiet", tracks[3][1] * np.float32(10 ** (-50 / 20))))
    # Two where the level isn't the whole track's: silence around a song, and a click before a quieter one.
    song = synthetic_audio.band_mix(501, 15)[0]
    around = loudness.around(song, 0.8)
    clicked = loudness.around(song * np.float32(0.1), 0.5)
    clicked.clicks = ((clicked.start // 2, 220),)
    tracks += [(name, rec.read(0, rec.total)) for name, rec in (("silence_around", around), ("click_before", clicked))]
    # Shorter than one segment.
    tracks.append(("short", tracks[3][1][:, :3 * SAMPLE_RATE]))
    for name, wav in tracks:
        if args.only and name not in args.only.split(","):
            continue
        gain = level_gain(wav)
        ref = separate(Upstream(model, s.SEGMENT_FRAMES), (wav * gain).astype(np.float32), args.overlap) / gain
        sf.write(out / f"{name}.wav", wav.T, SAMPLE_RATE, subtype="FLOAT")
        for k, stem in enumerate(s.SOURCES):
            sf.write(out / f"{name}-{stem}.wav", ref[k].T, SAMPLE_RATE, subtype="FLOAT")
        print(name, wav.shape[-1], f"x{gain:.3f}", flush=True)
    return 0


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("convert", "parity", "swift-parity", "app-references"):
        q = sub.add_parser(name)
        q.add_argument("--source", type=Path, required=True)
        q.add_argument("--weights", type=Path, required=True)
        q.add_argument("--out", type=Path, required=True)
        if name == "convert":
            q.add_argument("--name", default="v1")
            q.add_argument("--precision", choices=("fp32", "fp16", "mixed-norm", "mixed-sep", "mixed-core"), default="fp32")
            q.add_argument("--chunks", type=int, default=1, help="split each transformer's batch in N parts")
            q.add_argument("--fused-attention", action="store_true", help="keep Core ML's own attention op")
            q.add_argument("--stages", help="cut the transformer before these blocks, e.g. 2,4, and ship a pipeline")
            q.add_argument("--segment-frames", type=int, default=s.SEGMENT_FRAMES)
            q.add_argument("--overlap", type=float, default=0.25)
            continue
        if name == "app-references":
            q.add_argument("--only", help="comma-separated track names")
            q.add_argument("--overlap", type=float, default=0.25)
            continue
        q.add_argument("--package", type=Path, required=True)
        q.add_argument("--overlaps", default="0.25,0.5")
        if name == "swift-parity":
            q.add_argument("--tool", type=Path, required=True)
            q.add_argument("--work", type=Path, required=True, help="outside any git repository")
        else:
            q.add_argument("--units", default="cpu,gpu")
            q.add_argument("--perturb", choices=PERTURBATIONS, default="none")
            q.add_argument("--against-8s", action="store_true")
            q.add_argument("--skip-nan", action="store_true")
            q.add_argument("--cache", type=Path, help="keeps PyTorch references between runs; never in git")
    args = parser.parse_args(argv)
    return {"convert": cmd_convert, "parity": cmd_parity, "swift-parity": cmd_swift_parity,
            "app-references": cmd_app_references}[args.command](args)


if __name__ == "__main__":
    sys.exit(main())
