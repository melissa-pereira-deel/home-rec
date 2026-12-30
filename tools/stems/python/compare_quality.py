#!/usr/bin/env python
"""BL-189a7: HTDemucs and SC-Former on synthetic songs whose true stems are known.

    python compare_quality.py --tool <stems-spike> --model name=<package>[@overlap] ... --out <json> --work <dir>
    python compare_quality.py --tool <stems-spike> --model name=<package> --level-sweep -50,-30,-16 --out ... --work ...

`--level-sweep` feeds the network the same songs at several whole-track levels instead.

Every song comes from `synthetic_audio.band_mix`. Both models go through the same Swift pipeline.
This finds faults (leaks, lost level, bad seams, a mix that no longer adds up). It does NOT say which
model sounds better on music: the drums, bass, pads and "voice" here are simple generated signals
that neither model was trained on.

SDR is 10 log10(sum ref^2 / sum (ref - est)^2) over the whole track and both channels.
"""

from __future__ import annotations

import argparse
import json
import subprocess
from pathlib import Path

import numpy as np
import soundfile as sf

import synthetic_audio as a

STEMS = ("drums", "bass", "other", "vocals")


def db(ratio: float) -> float:
    return float(10 * np.log10(max(ratio, 1e-30)))


def energy(x: np.ndarray) -> float:
    return float(np.sum(x.astype(np.float64) ** 2))


def sdr(ref: np.ndarray, est: np.ndarray) -> float:
    return db(energy(ref) / max(energy(ref - est), 1e-30))


def separate(tool: Path, package: str, source: Path, folder: Path, *extra: str) -> dict:
    subprocess.run([str(tool), "separate", "--model", package, "--in", str(source), "--out", str(folder), *extra],
                   check=True)
    return {s: sf.read(folder / f"{s}.wav", dtype="float32")[0].T for s in STEMS}


def level_sweep(args) -> dict:
    result = {}
    for item in args.model:
        name, package = item.split("=", 1)
        for level in args.level_sweep.split(","):
            scores = []
            for seed in range(301, 301 + args.songs):
                mix, true = a.band_mix(seed, args.seconds)
                source = args.work / f"sweep_{seed}.wav"
                sf.write(source, mix.T, a.SR, subtype="FLOAT")
                est = separate(args.tool, package, source, args.work / name / "sweep", "--target-rms", level)
                scores.append([sdr(true[s], est[s]) for s in STEMS])
            result[f"{name}@{level}dBFS"] = dict(zip(STEMS, np.median(scores, axis=0).tolist()))
            print(name, level, {k: round(v, 1) for k, v in result[f"{name}@{level}dBFS"].items()}, flush=True)
    return result


def songs(count: int, seconds: float) -> dict:
    """Other seeds than the level sweep's, so the level chosen there is not graded on its own songs.
    name -> (mix, true stems). Full songs, songs with parts missing, one song at several levels."""
    cases = {f"full_{seed}": a.band_mix(seed, seconds) for seed in range(501, 501 + count)}
    for seed in range(401, 405):
        cases[f"no_vocals_{seed}"] = a.band_mix(seed, seconds, parts=("drums", "bass", "other"))
        cases[f"only_vocals_{seed}"] = a.band_mix(seed, seconds, parts=("vocals",))
        cases[f"no_drums_{seed}"] = a.band_mix(seed, seconds, parts=("bass", "other", "vocals"))
    mix, stems = a.band_mix(501, seconds)
    for gain in (-20, -40, -60):
        g = np.float32(10 ** (gain / 20))
        cases[f"level_{gain}dB"] = (mix * g, {k: v * g for k, v in stems.items()})
    n = int(seconds * a.SR)
    cases["silence"] = (np.zeros((2, n), np.float32), {})
    return cases


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--tool", type=Path, required=True)
    ap.add_argument("--model", action="append", required=True)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--work", type=Path, required=True, help="outside any git repository")
    ap.add_argument("--level-sweep", help="comma-separated dBFS RMS levels")
    ap.add_argument("--songs", type=int, default=16)
    ap.add_argument("--seconds", type=float, default=30)
    args = ap.parse_args()
    args.work.mkdir(parents=True, exist_ok=True)
    if args.level_sweep:
        args.out.write_text(json.dumps(level_sweep(args), indent=1) + "\n")
        return
    cases = songs(args.songs, args.seconds)
    result = {}
    for item in args.model:
        name, spec = item.split("=", 1)
        package, _, overlap = spec.rpartition("@") if "@" in spec else (spec, "", "")
        rows = {}
        for case, (mix, true) in cases.items():
            source, folder = args.work / f"{case}.wav", args.work / name / case
            sf.write(source, mix.T, a.SR, subtype="FLOAT")
            est = separate(args.tool, package, source, folder, *(["--overlap", overlap] if overlap else []))
            row = {"finite": all(np.isfinite(e).all() for e in est.values())}
            if case == "silence":
                row["peakDBFS"] = {s: db(float(np.abs(est[s]).max()) ** 2) for s in STEMS}
            else:
                row["sdr"] = {s: sdr(true[s], est[s]) for s in STEMS if s in true}
                # A stem that should be empty: its energy against the mix, so lower is better.
                row["leakVsMix"] = {s: db(energy(est[s]) / energy(mix)) for s in STEMS if s not in true}
                row["mixReconstruction"] = sdr(mix, sum(est.values()))
            rows[case] = row
        full = [r for c, r in rows.items() if c.startswith("full_")]
        result[name] = {
            "package": Path(package).name, "overlap": overlap or "metadata",
            "medianSDR": {s: float(np.median([r["sdr"][s] for r in full])) for s in STEMS},
            "worstSDR": {s: float(np.min([r["sdr"][s] for r in full])) for s in STEMS},
            "meanSDR": float(np.mean([r["sdr"][s] for r in full for s in STEMS])),
            "medianMixReconstruction": float(np.median([r["mixReconstruction"] for r in full])),
            "worstLeakVsMix": {s: max((r["leakVsMix"][s] for r in rows.values() if s in r.get("leakVsMix", {})),
                                      default=None) for s in STEMS},
            "levels": {c: r["sdr"] for c, r in rows.items() if c.startswith("level_") or c == "full_501"},
            "silencePeakDBFS": rows["silence"]["peakDBFS"],
            "allFinite": all(r["finite"] for r in rows.values()), "cases": rows}
        print(name, json.dumps({k: v for k, v in result[name].items() if k != "cases"}, indent=1,
                               default=str), flush=True)
    args.out.write_text(json.dumps(result, indent=1) + "\n")


if __name__ == "__main__":
    main()
