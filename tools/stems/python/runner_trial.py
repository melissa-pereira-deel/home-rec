#!/usr/bin/env python
"""Does a converted SC-Former work on the macOS this runs on? Used by `.github/workflows/stems-model-trial.yml`.

    python -I runner_trial.py source     --file <upstream's model file> --out <src folder>
    python -I runner_trial.py real       <any scformer_real.py command and its options>
    python -I runner_trial.py references --source <src> --weights <ckpt> --work <dir> [--songs a,b] [--overlap 0.5]
    python -I runner_trial.py swift      --tool <stems-spike> --package <pkg> --work <dir> --out <json> [--units ...]

`swift` is `scformer_real.py swift-parity` for a small Mac: one processor at a time, and PyTorch has ended before
Core ML starts, so the two never share the memory. The songs are synthetic. Songs, stems and references stay in
`--work`; `--out` holds numbers only. Full songs (`band_101` to `band_105`) are also scored apart: in the others some
stems are nearly empty, and there rounding alone comes close to the gate.

    python -I runner_trial.py devices                                                       # what Core ML offers
    python -I runner_trial.py endure     --tool <stems-spike> --package <pkg> --work <dir> --out <json>

`endure` has no reference: the six inputs meant to break a network must give finite stems, and a recording of three
minutes must stay within the memory gate.
"""

from __future__ import annotations

import argparse
import ast
import json
import math
import platform
import re
import subprocess
import sys
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))  # `-I` leaves the script's own folder out

import numpy as np  # noqa: E402

STEMS = ("drums", "bass", "other", "vocals")
GATE_DB, GATE_MB = 60.0, 1536.0
FULL_SONGS = tuple(f"band_{seed}" for seed in range(101, 106))
LIMIT_SECONDS = 1200

SHIM = '''"""Written by runner_trial.py: the model file of the release tag under the names scformer_core.py expects."""
import importlib.util
import sys
from pathlib import Path

_spec = importlib.util.spec_from_file_location("sc_former_at_tag", Path(__file__).with_name("at_tag.py"))
_module = importlib.util.module_from_spec(_spec)
sys.modules[_spec.name] = _module
_spec.loader.exec_module(_module)
SCFormer = getattr(_module, "{name}")
'''


def sysctl(name: str) -> str:
    return subprocess.run(["sysctl", "-n", name], capture_output=True, text=True).stdout.strip()


def machine() -> dict:
    return {"macOS": platform.mac_ver()[0], "build": sysctl("kern.osversion"), "model": sysctl("hw.model"),
            "chip": sysctl("machdep.cpu.brand_string"), "cores": int(sysctl("hw.ncpu") or 0),
            "memoryGB": round(int(sysctl("hw.memsize") or 0) / 2 ** 30, 1),
            "virtual": sysctl("kern.hv_vmm_present") == "1"}


def cmd_source(args) -> int:
    """The tag has the file under an older name, and its class too. Names are printed, never the code."""
    text = args.file.read_text()
    tree = ast.parse(text)
    classes = [n.name for n in tree.body if isinstance(n, ast.ClassDef)]
    imports = sorted({(a.name if isinstance(n, ast.Import) else n.module).split(".")[0]
                      for n in ast.walk(tree) if isinstance(n, (ast.Import, ast.ImportFrom)) for a in n.names})
    print("imports:", ", ".join(imports))
    print("model class:", classes[-1])
    args.out.mkdir(parents=True, exist_ok=True)
    (args.out / "at_tag.py").write_text(text)
    (args.out / "sc_former.py").write_text(SHIM.format(name=classes[-1]))
    return 0


def cmd_references(args) -> int:
    """Each song, and upstream's own stems of it, at the level the app would use."""
    import soundfile as sf
    import torch

    import scformer_core as s
    import scformer_real as real
    import synthetic_audio
    torch.use_deterministic_algorithms(True)
    model = s.build(args.source, weights=args.weights)
    tracks = synthetic_audio.eval_set()
    tracks.append(("band_quiet_-50dB", tracks[3][1] * np.float32(10 ** (-50 / 20))))
    wanted = args.songs.split(",") if args.songs else [name for name, _ in tracks]
    args.work.mkdir(parents=True, exist_ok=True)
    for name, wav in tracks:
        if name not in wanted:
            continue
        start = time.time()
        gain = real.level_gain(wav)
        ref = real.separate(real.Upstream(model, s.SEGMENT_FRAMES), (wav * gain).astype(np.float32), args.overlap) / gain
        sf.write(args.work / f"{name}.wav", wav.T, real.SAMPLE_RATE, subtype="FLOAT")
        np.save(args.work / f"{name}.ref.npy", ref)
        print(f"reference {name}: {time.time() - start:.0f} s", flush=True)
    (args.work / "songs.json").write_text(json.dumps({"names": wanted, "overlap": args.overlap}))
    return 0


class PressureWatch:
    """The worst memory pressure level macOS reports (1 normal, 2 warning, 4 critical) and the most swap in use."""

    def __enter__(self):
        self.level, self.swap_mb, self.running = 0, 0.0, True
        self.thread = threading.Thread(target=self._watch, daemon=True)
        self.thread.start()
        return self

    def _watch(self):
        while self.running:
            self.level = max(self.level, int(sysctl("kern.memorystatus_vm_pressure_level") or 0))
            used = re.search(r"used = ([\d.]+)M", sysctl("vm.swapusage"))
            self.swap_mb = max(self.swap_mb, float(used.group(1)) if used else 0.0)
            time.sleep(0.25)

    def __exit__(self, *_):
        self.running = False
        self.thread.join()


def snr_db(ref: np.ndarray, got: np.ndarray) -> float:
    error = float(np.sum((got - ref) ** 2))
    return math.inf if error == 0 else 10 * math.log10(max(float(np.sum(ref ** 2)), 1e-300) / error)


def separate(args, name: str, unit: str, overlap: float) -> tuple[dict, Path]:
    """One recording through the Swift tool in a process of its own: what it took, and where its stems are."""
    folder = args.work / f"{name}-{unit}"
    start = time.time()
    with PressureWatch() as watch:
        try:
            run = subprocess.run(["/usr/bin/time", "-l", str(args.tool), "separate", "--model", str(args.package),
                                  "--in", str(args.work / f"{name}.wav"), "--out", str(folder), "--units", unit,
                                  "--overlap", str(overlap)], capture_output=True, text=True, timeout=LIMIT_SECONDS)
            code, text = run.returncode, run.stderr
        except subprocess.TimeoutExpired:
            code, text = -1, f"stopped after {LIMIT_SECONDS} s"
    row = {"exit": code, "wallSeconds": round(time.time() - start, 1),
           "worstPressureLevel": watch.level, "mostSwapMB": watch.swap_mb}
    times = re.search(r"([\d.]+) real\s+([\d.]+) user\s+([\d.]+) sys", text)
    if times:
        row["processorSeconds"] = round(float(times.group(2)) + float(times.group(3)), 1)
    if code != 0:
        row["error"] = text.strip()[:1500]
        return row, folder
    facts = json.loads((folder / "separate.json").read_text())
    row["peakMB"] = round(facts["peakFootprintMB"])
    row["secondsPerAudioSecond"] = round(facts["secondsTaken"] / facts["separatedSeconds"], 2)
    return row, folder


def cmd_devices(args) -> int:
    from coremltools.models.compute_device import MLComputeDevice
    print("Core ML offers:", ", ".join(type(d).__name__ for d in MLComputeDevice.get_all_compute_devices()))
    return 0


def cmd_endure(args) -> int:
    import soundfile as sf

    import synthetic_audio
    recordings = [(name.replace("+", "plus"), wav) for name, wav in synthetic_audio.adversarial_set()]
    recordings.append(("three_minutes", np.concatenate([synthetic_audio.band_mix(s)[0] for s in range(301, 310)], axis=1)))
    rows, status = {}, 0
    for name, wav in recordings:
        sf.write(args.work / f"{name}.wav", wav.T, 44100, subtype="FLOAT")
        row, folder = separate(args, name, args.units, 0.5)
        if row["exit"] == 0:
            row["finite"] = all(bool(np.isfinite(sf.read(folder / f"{stem}.wav")[0]).all()) for stem in STEMS)
        row["pass"] = row["exit"] == 0 and row["finite"] and row["peakMB"] <= GATE_MB
        status |= not row["pass"]
        rows[name] = row
        print(f"{name}: {row}", flush=True)
        args.out.write_text(json.dumps({"machine": machine(), "units": args.units, "recordings": rows}, indent=2) + "\n")
    return int(status)


def cmd_swift(args) -> int:
    import soundfile as sf
    songs = json.loads((args.work / "songs.json").read_text())
    result = {"machine": machine(), "overlap": songs["overlap"], "gateDb": GATE_DB, "gateMB": GATE_MB, "units": {}}
    status = 0

    def stems(name: str, unit: str) -> list[np.ndarray]:
        return [sf.read(args.work / f"{name}-{unit}" / f"{stem}.wav", dtype="float64")[0].T for stem in STEMS]

    for unit in args.units.split(","):
        rows = {}
        for name in songs["names"]:
            row, _ = separate(args, name, unit, songs["overlap"])
            rows[name] = row
            if row["exit"] != 0:
                print(f"{unit} {name}: FAILED, exit {row['exit']}\n{row['error']}", flush=True)
                continue
            ref, got = np.load(args.work / f"{name}.ref.npy"), stems(name, unit)
            row["stemsDb"] = {stem: round(snr_db(ref[k], got[k]), 1) for k, stem in enumerate(STEMS)}
            row["finite"] = all(bool(np.isfinite(x).all()) for x in got)
            print(f"{unit} {name}: {row}", flush=True)
        good = [r for r in rows.values() if r["exit"] == 0]
        worst = min((v for r in good for v in r["stemsDb"].values()), default=-math.inf)
        full = min((v for n, r in rows.items() if n in FULL_SONGS and r["exit"] == 0 for v in r["stemsDb"].values()),
                   default=-math.inf)
        peak = max((r["peakMB"] for r in good), default=0)
        ok = len(good) == len(rows) and worst >= GATE_DB and peak <= GATE_MB and all(r["finite"] for r in good)
        status |= not ok
        result["units"][unit] = {"pass": ok, "songs": len(rows), "worstStemDb": worst,
                                 "worstStemOfFullSongsDb": full, "peakMB": peak,
                                 "worstPressureLevel": max(r["worstPressureLevel"] for r in rows.values()), "perSong": rows}
        print(f"== {machine()['macOS']} {unit}: {'PASS' if ok else 'FAIL'}, {len(good)} of {len(rows)} songs, "
              f"worst stem {worst:.1f} dB, of full songs {full:.1f} dB, peak {peak} MB", flush=True)
        args.out.write_text(json.dumps(result, indent=2) + "\n")
    units = args.units.split(",")
    if len(units) == 2 and all(r["exit"] == 0 for u in units for r in result["units"][u]["perSong"].values()):
        # Bit for bit the same would mean that both ran on the same processor, whatever was asked for.
        between = min(snr_db(a, b) for name in songs["names"] for a, b in zip(stems(name, units[0]), stems(name, units[1])))
        result["betweenUnitsWorstDb"] = "identical" if between == math.inf else round(between, 1)
        print(f"== {units[0]} against {units[1]}: {result['betweenUnitsWorstDb']}")
        args.out.write_text(json.dumps(result, indent=2) + "\n")
    return int(status)


def main() -> int:
    if sys.argv[1:2] == ["real"]:
        import scformer_real
        return scformer_real.main(sys.argv[2:])
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    q = sub.add_parser("source")
    q.add_argument("--file", type=Path, required=True)
    q.add_argument("--out", type=Path, required=True)
    q = sub.add_parser("references")
    for name in ("source", "weights", "work"):
        q.add_argument(f"--{name}", type=Path, required=True)
    q.add_argument("--songs")
    q.add_argument("--overlap", type=float, default=0.5)
    sub.add_parser("devices")
    for command, units in (("swift", "cpuOnly,cpuAndGPU"), ("endure", "cpuAndGPU")):
        q = sub.add_parser(command)
        for name in ("tool", "package", "work", "out"):
            q.add_argument(f"--{name}", type=Path, required=True)
        q.add_argument("--units", default=units)
    args = parser.parse_args()
    return {"source": cmd_source, "references": cmd_references, "swift": cmd_swift,
            "devices": cmd_devices, "endure": cmd_endure}[args.command](args)


if __name__ == "__main__":
    sys.exit(main())
