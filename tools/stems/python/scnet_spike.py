#!/usr/bin/env python
"""BL-189a6: do SCNet and SC-Former convert, match PyTorch, and run fast enough?

    python scnet_spike.py convert --source <upstream source folder> --config base --out <dir>
    python scnet_spike.py parity  --source <upstream source folder> --config base --out <dir>
    python scnet_spike.py time    --package <any .mlpackage> --units gpu --runs 20

Random weights only (see scnet_core.py and scformer_core.py). `time` accepts any package, HTDemucs included, so both
models can be timed by the same code in the same session; run each in its own process, under
`/usr/bin/time -l` for the peak footprint.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
from functools import partial
from pathlib import Path

import coremltools as ct
import numpy as np
import torch

import convert as c
import scformer_core
import scnet_core
import synthetic_audio

UNITS = {"cpu": ct.ComputeUnit.CPU_ONLY, "gpu": ct.ComputeUnit.CPU_AND_GPU}
FAMILIES = {name: (scnet_core, scnet_core.SCNetCore) for name in scnet_core.CONFIGS}
FAMILIES["sc-former-small"] = (scformer_core, scformer_core.SCFormerCore)
# The same network with its attention batches split, to trade speed for peak memory.
FAMILIES["sc-former-small-chunk4"] = (scformer_core, partial(scformer_core.SCFormerCore, chunks=4))
INPUT_SPEC, OUTPUT_SPEC = scnet_core.INPUT_SPEC, scnet_core.OUTPUT_SPEC


def load(package: Path, units: str):
    return ct.models.MLModel(str(package), compute_units=UNITS[units],
                             optimization_hints={"allowLowPrecisionAccumulationOnGPU": False})


def package_path(out: Path, config: str) -> Path:
    return out / f"{config if config.startswith('sc') else 'scnet-' + config}-random.mlpackage"


def snr_db(reference: np.ndarray, got: np.ndarray) -> float:
    error = float(np.sum((reference.astype(np.float64) - got) ** 2))
    return float("inf") if error == 0 else 10 * np.log10(float(np.sum(reference.astype(np.float64) ** 2)) / error)


def cmd_convert(args) -> dict:
    s, core_type = FAMILIES[args.config]
    core = core_type(s.build(args.source, args.config)).eval()
    spec = s.reference_spec(core.m, torch.randn(1, 2, s.SEGMENT_FRAMES, generator=torch.Generator().manual_seed(0)) * 0.3)
    with torch.no_grad():
        traced = c._trace(core, (spec,))
    start = time.time()
    model = ct.convert(traced, inputs=[ct.TensorType(name=INPUT_SPEC, shape=tuple(spec.shape), dtype=np.float32)],
                       outputs=[ct.TensorType(name=OUTPUT_SPEC, dtype=np.float32)],
                       convert_to="mlprogram", minimum_deployment_target=ct.target.macOS15,
                       compute_units=ct.ComputeUnit.CPU_AND_GPU, compute_precision=ct.precision.FLOAT32,
                       skip_model_load=True)
    model.short_description = f"{args.config} architecture with RANDOM weights. Conversion test only."
    package = package_path(args.out, args.config)
    model.save(str(package))
    return {"config": args.config, "convertSeconds": round(time.time() - start, 1),
            "packageMB": round(c.dir_bytes(package) / 1e6, 1),
            "parametersM": round(sum(p.numel() for p in core.m.parameters()) / 1e6, 2),
            "plan": c.compute_plan(package, ct.ComputeUnit.CPU_AND_GPU)}


def segments(n: int):
    """Two music-like synthetic mixes and the pure-tone track that was a1's worst case."""
    for name, audio in (("band_101", synthetic_audio.band_mix(101, 12)[0]),
                        ("band_102", synthetic_audio.band_mix(102, 12)[0]),
                        ("sines", synthetic_audio.sines(12))):
        audio = np.asarray(audio, dtype=np.float32)
        audio = audio if audio.shape[0] == 2 else audio.T
        mix = torch.from_numpy(audio[:, :n].copy())
        yield name, ((mix - mix.mean(0).mean()) / (mix.mean(0).std() + 1e-8))[None]
    yield "silence", torch.zeros(1, 2, n)


def cmd_parity(args) -> dict:
    s, _ = FAMILIES[args.config]
    model = s.build(args.source, args.config)
    order = [model.sources.index(name) for name in s.SOURCES]
    rows = []
    loaded = {u: load(package_path(args.out, args.config), u) for u in ("cpu", "gpu")}
    references = []
    for name, mix in segments(s.SEGMENT_FRAMES):
        with torch.no_grad():
            references.append((name, mix, model(mix).numpy()[0][order]))
    for name, mix, reference in references:
        spec = s.reference_spec(model, mix).numpy()
        for unit, mlmodel in loaded.items():
            out = mlmodel.predict({INPUT_SPEC: spec})[OUTPUT_SPEC]
            wave = s.reference_wave(model, torch.from_numpy(out), mix.shape[-1]).numpy()[0]
            rows.append({"segment": name, "unit": unit, "finite": bool(np.isfinite(out).all()),
                         "worstStemSNRdB": round(min(snr_db(reference[i], wave[i]) for i in range(4)), 1)
                         if float(np.abs(reference).max()) > 1e-6 else None})
    return {"config": args.config, "rows": rows}


def cmd_time(args) -> dict:
    load1 = os.getloadavg()[0]
    start = time.perf_counter()
    model = load(args.package, args.units)
    loaded = time.perf_counter() - start
    rng = np.random.default_rng(0)
    inputs = {f.name: rng.standard_normal(tuple(f.type.multiArrayType.shape)).astype(np.float32) * 0.1
              for f in model.get_spec().description.input}
    runs = []
    for _ in range(args.runs + 1):
        start = time.perf_counter()
        model.predict(inputs)
        runs.append(time.perf_counter() - start)
    warm = np.array(runs[1:])
    return {"package": args.package.name, "units": args.units, "load1Before": round(load1, 1),
            "load1After": round(os.getloadavg()[0], 1), "loadSeconds": round(loaded, 2),
            "firstMs": round(runs[0] * 1e3, 1), "minMs": round(warm.min() * 1e3, 1),
            "medianMs": round(float(np.median(warm)) * 1e3, 1), "maxMs": round(warm.max() * 1e3, 1), "runs": args.runs}


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("convert", "parity"):
        p = sub.add_parser(name)
        p.add_argument("--source", type=Path, required=True)
        p.add_argument("--config", choices=list(FAMILIES), required=True)
        p.add_argument("--out", type=Path, required=True)
    p = sub.add_parser("time")
    p.add_argument("--package", type=Path, required=True)
    p.add_argument("--units", choices=list(UNITS), required=True)
    p.add_argument("--runs", type=int, default=20)
    args = parser.parse_args(argv)
    result = {"convert": cmd_convert, "parity": cmd_parity, "time": cmd_time}[args.command](args)
    print(json.dumps(result, default=str))
    return 0


if __name__ == "__main__":
    sys.exit(main())
