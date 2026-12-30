#!/usr/bin/env python
"""How often is a loud recording split twice?

The app splits a recording again, a little quieter, when a stem of the first try goes over full scale.
That costs the whole time once more. This counts it on songs from `synthetic_audio.band_mix`.

    python loud_songs.py write --out <folder outside git>
    python loud_songs.py measure --songs <that folder> --tool <stems-spike> --work <folder outside git> \\
        --model <name>=<package> [--model ...] --out <json>

`write` makes 48 kHz, 16-bit files, as the app records, of every song three times:

- `normal`: as the generator leaves it, peaks at -1 dBFS;
- `loud`:   the same through a look-ahead limiter, peaks at 0 dBFS, -12 dBFS RMS;
- `louder`: the same limiter, driven to -9 dBFS RMS, as hot as many modern masters.

`measure` splits them with the Swift tool, which writes 32-bit float and so keeps what goes over full scale,
and applies the app's rule: a peak above `StemWriter.ceiling` means a second run. The way to the model's 44.1 kHz
and back is `afconvert` with the converter and quality the app uses: another good converter moved the drums' peak
by more than 1 dB. `StemsLoudSongTests` (opt-in) runs the app's own engine, render job and writer on the same
files and prints how often it really ran.

The songs prove how the app and a model behave on signals like these. They are not masters: no real drum
transient, no compression across a mix, no clipping from an MP3 or AAC, and neither model was trained on them.
"""

from __future__ import annotations

import argparse
import json
import subprocess
from pathlib import Path

import numpy as np
import soundfile as sf
from scipy import ndimage, signal

import synthetic_audio as a

RATE = 48000
STEMS = ("vocals", "drums", "bass", "other")
CEILING = 1 - 2 / 32767  # StemWriter.ceiling(for: .wav16)
MASTERS = {"normal": None, "loud": -12.0, "louder": -9.0}
# Seeds that no level or quality measurement used.
SHORT = range(601, 617)
LONG = range(621, 625)


def db(x: float) -> float:
    return float(20 * np.log10(max(x, 1e-12)))


def rms(x: np.ndarray) -> float:
    return float(np.sqrt(np.mean(x ** 2)))


def limit(x: np.ndarray, attack: float = 0.0015, release: float = 0.05) -> np.ndarray:
    """A look-ahead peak limiter with its ceiling at 1: one gain for both channels, down before the peak
    (over `attack` seconds) and back over about `release`."""
    need = np.minimum(1.0, 1.0 / np.maximum(np.abs(x).max(axis=0), 1e-12))
    ahead = int(attack * RATE)
    held = ndimage.minimum_filter1d(need, 2 * ahead + 1)
    # Slow recovery: an exponential decay of the reduction that a new peak overrides.
    reduction = 1 - held
    decay = np.exp(-1 / (release * RATE))
    level = 0.0
    for i, r in enumerate(reduction):
        level = max(r, level * decay)
        reduction[i] = level
    window = signal.windows.hann(2 * ahead + 1)
    gain = 1 - ndimage.convolve1d(reduction, window / window.sum(), mode="nearest")
    return x * gain


def master(mix: np.ndarray, target: float) -> np.ndarray:
    """`mix` driven into the limiter until it is `target` dBFS RMS."""
    low, high = 0.0, 40.0
    for _ in range(12):
        drive = (low + high) / 2
        if db(rms(limit(mix * 10 ** (drive / 20)))) < target:
            low = drive
        else:
            high = drive
    out = limit(mix * 10 ** (high / 20))
    return out / np.abs(out).max()


def is_tracked(folder: Path) -> bool:
    folder.mkdir(parents=True, exist_ok=True)
    return subprocess.run(["git", "-C", str(folder), "rev-parse", "--is-inside-work-tree"],
                          capture_output=True).returncode == 0


def write(out: Path) -> None:
    if is_tracked(out):
        raise SystemExit("choose a folder outside git")
    for seed, seconds in [(s, 30) for s in SHORT] + [(s, 180) for s in LONG]:
        mix = signal.resample_poly(a.band_mix(seed, seconds)[0].astype(np.float64), 160, 147, axis=1)
        for name, target in MASTERS.items():
            x = mix if target is None else master(mix, target)
            codes = np.clip(np.round(x * 32767), -32767, 32767).astype(np.int16)
            sf.write(out / f"{seed}_{name}.wav", codes.T, RATE, subtype="PCM_16")
            print(f"{seed}_{name}: peak {db(np.abs(codes).max() / 32767):.2f} dBFS, "
                  f"RMS {db(rms(codes / 32767)):.1f} dBFS", flush=True)


def convert(source: Path, target: Path, rate: int) -> None:
    """As `StreamingResampler` does: the mastering algorithm at the highest quality."""
    subprocess.run(["afconvert", "-f", "WAVE", "-d", f"LEF32@{rate}", "-r", "127", "--src-complexity", "bats",
                    str(source), str(target)], check=True)


def measure(args) -> None:
    songs = sorted(args.songs.glob("*.wav"))
    result = {}
    for item in args.model:
        name, package = item.split("=", 1)
        rows = result[name] = {}
        for song in songs:
            folder = args.work / name / song.stem
            folder.mkdir(parents=True, exist_ok=True)
            mix = folder / "in.wav"
            convert(song, mix, 44100)
            subprocess.run([str(args.tool), "separate", "--model", package, "--in", str(mix), "--out", str(folder)],
                           check=True)
            facts = json.loads((folder / "separate.json").read_text())
            over = {}
            for stem in STEMS:
                back = folder / "back.wav"
                convert(folder / f"{stem}.wav", back, RATE)
                over[stem] = db(np.abs(sf.read(back, dtype="float32")[0]).max() / CEILING)
            for file in folder.glob("*.wav"):
                file.unlink()
            rows[song.stem] = {"overDB": over, "runs": 2 if max(over.values()) > 0 else 1,
                               "audioSeconds": facts["separatedSeconds"], "oneRunSeconds": facts["secondsTaken"]}
        summarise(name, rows)
    args.out.write_text(json.dumps(result, indent=1) + "\n")


def summarise(name: str, rows: dict) -> None:
    print(f"\n{name}\nmaster   songs  twice  over by, dB (median, worst)  nearest miss, dB  which stems")
    for master_name in MASTERS:
        group = [r for song, r in rows.items() if song.endswith("_" + master_name)]
        twice = [max(r["overDB"].values()) for r in group if r["runs"] == 2]
        once = [max(r["overDB"].values()) for r in group if r["runs"] == 1]
        which = {s: sum(r["overDB"][s] > 0 for r in group) for s in STEMS}
        print(f"{master_name:8} {len(group):5} {len(twice):6}  "
              + (f"{np.median(twice):.2f}, {max(twice):.2f}" if twice else "-").ljust(29)
              + (f"{max(once):.2f}" if once else "-").ljust(18) + " ".join(f"{s} {n}" for s, n in which.items()))
    pace = [r["oneRunSeconds"] / r["audioSeconds"] for r in rows.values()]
    print(f"one run takes {np.median(pace):.4f} of the song's length (median); two runs, twice that", flush=True)


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="command", required=True)
    sub.add_parser("write").add_argument("--out", type=Path, required=True)
    measuring = sub.add_parser("measure")
    for name in ("songs", "tool", "work", "out"):
        measuring.add_argument(f"--{name}", type=Path, required=True)
    measuring.add_argument("--model", action="append", required=True)
    args = ap.parse_args()
    write(args.out) if args.command == "write" else measure(args)


if __name__ == "__main__":
    main()
