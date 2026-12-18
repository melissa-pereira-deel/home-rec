#!/usr/bin/env python
"""Render the BL-189a1 result tables (Markdown) from convert.py and parity.py JSON.

    python report.py --models <models dir> --results <results dir> > tables.md
"""

from __future__ import annotations

import argparse
import json
import math
from pathlib import Path

SOURCES = ("drums", "bass", "other", "vocals")


def fmt_db(v) -> str:
    if v is None:
        return "n/a"
    if v == "inf" or (isinstance(v, float) and math.isinf(v)):
        return "inf"
    return f"{v:.1f}"


def mb(v) -> str:
    return "n/a" if v is None else f"{v / 1e6:.1f}"


def load(path: Path) -> dict:
    return json.loads(path.read_text()) if path.exists() else {}


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--models", type=Path, required=True)
    ap.add_argument("--results", type=Path, required=True)
    args = ap.parse_args()
    parity = load(args.results / "parity.json")
    variants = parity.get("variants", {})
    lines = []
    m = parity.get("machine", {})
    lines.append(f"Machine: {m.get('chip')} · {m.get('memoryGB')} GB · macOS {m.get('macOS')} · "
                 f"Python {m.get('python')} · torch {m.get('torch')} · coremltools {m.get('coremltools')} · "
                 f"numpy {m.get('numpy')} · demucs {m.get('demucs')}\n")

    lines.append("### Variants: size, op placement, gates\n")
    lines.append("| Variant | Package MB | .aar MB | Ops on GPU / CPU / ANE (cpuAndGPU plan) | Cost on CPU | "
                 "Gate | cpuOnly worst dB | cpuAndGPU worst dB | G3 cpu / gpu | G9 | GPU vs CPU worst dB |")
    lines.append("|---|---|---|---|---|---|---|---|---|---|---|")
    for v in ("v1", "v2", "v3", "v3b", "v4"):
        conv = load(args.models / f"htdemucs-{v}.convert.json")
        plan = conv.get("computePlan", {}).get("cpuAndGPU", {})
        pref = plan.get("preferred", {})
        cost = plan.get("costWeightByDevice", {}).get("cpu", 0.0)
        r = variants.get(v, {})
        u = r.get("units", {})

        def unit_cell(unit):
            x = u.get(unit, {})
            if "loadError" in x:
                return "load error"
            if not x:
                return "n/a"
            return f"{fmt_db(x.get('worstDb'))} {'PASS' if x.get('pass') else 'FAIL'}"

        def g3(unit):
            x = u.get(unit, {}).get("G3")
            return "n/a" if x is None else ("PASS" if x["pass"] else "FAIL")

        gate = next((x.get("gate") for x in u.values() if x.get("gate")), "G1" if v == "v1" else "G2")
        lines.append(
            f"| {v} | {mb(conv.get('packageBytes'))} | {mb(conv.get('aarBytes'))} | "
            f"{pref.get('gpu', 0)} / {pref.get('cpu', 0)} / {pref.get('ane', 0)} | {cost:.0%} | {gate} | "
            f"{unit_cell('cpu')} | {unit_cell('gpu')} | {g3('cpu')} / {g3('gpu')} | "
            f"{'PASS' if r.get('G9', {}).get('pass') else 'FAIL'} | {fmt_db(r.get('gpuVsCpuWorstDb'))} |")

    lines.append("\n### Information only: the same gate on the 7 music-like tracks, and error vs mixture\n")
    lines.append("| Variant | Unit | Music-like worst dB | Music-like gate | Worst stem error vs mix energy dB |")
    lines.append("|---|---|---|---|---|")
    for v, r in variants.items():
        for unit, x in r.get("units", {}).items():
            mus = x.get("musicLikeSubset_info")
            if not mus:
                continue
            lines.append(f"| {v} | {unit} | {fmt_db(mus['worstDb'])} | {mus['gate']} "
                         f"{'PASS' if mus['pass'] else 'FAIL'} | {fmt_db(x.get('errorVsMixWorstDb_info'))} |")
    lines.append("\n### Per-stem SNR vs PyTorch (dB): mean / worst over the 10 tracks\n")
    lines.append("| Variant | Unit | " + " | ".join(SOURCES) + " |")
    lines.append("|---|---|" + "---|" * len(SOURCES))
    for v, r in variants.items():
        for unit, x in r.get("units", {}).items():
            if "byStem" not in x:
                continue
            cells = [f"{fmt_db(x['byStem'][s]['mean'])} / {fmt_db(x['byStem'][s]['worst'])}" for s in SOURCES]
            lines.append(f"| {v} | {unit} | " + " | ".join(cells) + " |")

    lines.append("\n### Per-track worst stem SNR (dB)\n")
    tracks = parity.get("tracks", [])
    cols = [(v, unit) for v, r in variants.items() for unit in r.get("units", {})]
    lines.append("| Track | " + " | ".join(f"{v} {u}" for v, u in cols) + " |")
    lines.append("|---|" + "---|" * len(cols))
    for t in tracks:
        cells = []
        for v, unit in cols:
            per = variants[v]["units"][unit].get("perTrackDb", {}).get(t)
            if not per:
                cells.append("n/a")
                continue
            vals = [x for x in per.values() if x is not None]
            vals = [math.inf if x == "inf" else x for x in vals]
            cells.append(fmt_db(min(vals)) if vals else "n/a")
        lines.append(f"| {t} | " + " | ".join(cells) + " |")

    lines.append("\n### First timing on this machine (NON-BINDING; the speed gates are BL-189a2 on an 8 GB M1)\n")
    lines.append("| Variant | Unit | Load + compile s | First prediction s | Median s | p90 s | Max s | "
                 "Median RTF (per 5.85 s stride) | Run-to-run worst dB |")
    lines.append("|---|---|---|---|---|---|---|---|---|")
    for v, r in variants.items():
        for unit, x in r.get("units", {}).items():
            t = x.get("timing_nonBinding")
            if not t:
                continue
            lines.append(f"| {v} | {unit} | {x.get('loadSeconds')} | {t['firstPredictionS']} | {t['medianS']} | "
                         f"{t['p90S']} | {t['maxS']} | {t['rtfMedian']} | {fmt_db(x.get('runToRunWorstDb'))} |")

    lines.append("\n### G3 adversarial inputs (non-finite predictions / final output finite)\n")
    adv_names = parity.get("adversarial", [])
    lines.append("| Variant | Unit | Random segments non-finite | " + " | ".join(adv_names) + " |")
    lines.append("|---|---|---|" + "---|" * len(adv_names))
    for v, r in variants.items():
        for unit, x in r.get("units", {}).items():
            g = x.get("G3")
            if not g:
                continue
            cells = [f"{g['adversarial'][a]['nonFinitePredictions']} / {g['adversarial'][a]['finalFinite']}"
                     for a in adv_names]
            lines.append(f"| {v} | {unit} | {len(g['nonFiniteSegments'])} of {g['segments']} | "
                         + " | ".join(cells) + " |")

    perturbs = sorted(args.results.glob("parity-perturb-*.json"))
    if perturbs:
        lines.append("\n### Mutation runs (v1, cpuOnly): each must FAIL G1\n")
        lines.append("| Perturbation | Worst dB | Mean dB per stem (drums/bass/other/vocals) | G1 |")
        lines.append("|---|---|---|---|")
        for p in perturbs:
            d = load(p)
            x = d["variants"]["v1"]["units"]["cpu"]
            means = " / ".join(fmt_db(x["byStem"][s]["mean"]) for s in SOURCES)
            lines.append(f"| {d['perturb']} | {fmt_db(x['worstDb'])} | {means} | "
                         f"{'PASS' if x['pass'] else 'FAIL'} |")
    print("\n".join(lines))


if __name__ == "__main__":
    main()
