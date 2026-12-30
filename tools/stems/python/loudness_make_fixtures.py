#!/usr/bin/env python3
"""BL-189n2: reference numbers for the app's level rule (`MusicLevel.swift`), from the rule in `loudness.py`.

Writes `loudness_reference.json`: how to make each synthetic recording, and the RMS over all of it (`whole`),
over its music (`gated`) and the one the rule picks (`level`). No audio is stored, no model runs.

A recording is a list of runs `[frames, gain, kind]`: gain times f1's noisy signal, repeated ("noise"), or
times one ("constant"); then clicks `[frame, frames]` at full scale. `MusicLevelTests` makes them again.

Usage (from the repo root):
    <venv>/bin/python -I tools/stems/python/loudness_make_fixtures.py [--out HomeRec/HomeRecTests/Stems/Fixtures]
"""

import argparse
import json
import sys
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import loudness  # noqa: E402
from f1_make_dsp_fixtures import signal  # noqa: E402

DEFAULT_OUT = HERE.parents[2] / "HomeRec" / "HomeRecTests" / "Stems" / "Fixtures"
SEED, PERIOD = 0x10D, 30_011
RATE, BLOCK = 44_100, 32_768


def amplitude(dbfs: float) -> float:
    return float(10 ** (dbfs / 20))


def levels(*dbfs: float) -> list:
    """One whole block of a constant at each level."""
    return [[BLOCK, amplitude(d), "constant"] for d in dbfs]


# As short as the rule allows: the tests go through every frame in a Debug build.
SONG = [10 * RATE, 0.25, "noise"]
WAIT, MINUTE = 20 * RATE, 60 * RATE
# name -> (runs, clicks)
CASES = {
    # The recordings the rule is for.
    "song": ([SONG], []),
    "fades": ([[RATE // 3, 0.25 * k / 8, "noise"] for k in range(1, 9)] + [SONG]
              + [[RATE // 3, 0.25 * k / 8, "noise"] for k in range(8, 0, -1)], []),
    "silence around": ([[WAIT + 1237, 0, "constant"], SONG, [WAIT, 0, "constant"]], []),
    "noise around": ([[WAIT + 1237, 2 ** -11, "noise"], SONG, [WAIT, 2 ** -11, "noise"]], []),
    "a loud moment in ten silent minutes": ([[4 * MINUTE + 99, 0, "constant"], [5 * RATE, 1, "noise"],
                                             [6 * MINUTE - 5 * RATE - 99, 0, "constant"]], []),
    "a click in a quiet recording": ([[15 * RATE, 0.0025, "noise"]], [[300_001, 220]]),
    "a click across two blocks": ([[15 * RATE, 0.0025, "noise"]], [[10 * BLOCK - 100, 200]]),
    "a click before a song": ([[WAIT, 0, "constant"], [10 * RATE, 0.0125, "noise"]], [[WAIT // 2, 220]]),
    # Known misses: only finite and bounded.
    "one sample in a silent minute": ([[MINUTE, 0, "constant"]], [[1_234_567, 1]]),
    "half a second in noise": ([[WAIT, 3e-4, "noise"], [RATE // 2, 1, "noise"], [WAIT, 3e-4, "noise"]], []),
    # Lengths.
    "one frame": ([[1, 0.5, "constant"]], []),
    "shorter than a block": ([[5_000, 0.5, "noise"]], []),
    "one block": ([[BLOCK, 0.5, "noise"]], []),
    "a last block of one frame": ([[9 * BLOCK, 0.01, "noise"], [1, 1, "constant"]], []),
    "silence, then a last block of one frame": ([[9 * BLOCK, 0, "constant"], [1, 0.5, "constant"]], []),
    # Which block sets the level: the third, or a third of the way down.
    **{f"{n} blocks, each 4 dB quieter": (levels(*(-6.2 - 4 * i for i in range(n))), []) for n in (2, 5, 6, 8, 9, 12)},
    # The ends of the window, in half-decibel bins below and above the level.
    "15 dB below counts": (levels(*[-10.2] * 9, *[-25.2] * 9), []),
    "15.5 dB below doesn't": (levels(*[-10.2] * 9, *[-25.7] * 9), []),
    "10 dB above counts": (levels(-20.2, -20.2, *[-30.2] * 9), []),
    "10.5 dB above doesn't": (levels(-19.7, -19.7, *[-30.2] * 9), []),
    # The floor, and both ends of the bins.
    "above the floor": (levels(*[-99.9] * 9, *[-120] * 9), []),
    "below the floor doesn't count": (levels(-99.9, *[-100.1] * 9), []),
    "all below the floor": (levels(*[-100.1] * 9), []),
    "far beyond full scale": (levels(*[40] * 6, *[-8] * 9), []),
    # Within a decibel, today's level stays.
    "a fifth silent": (levels(*[-10.2] * 40) + [[10 * BLOCK, 0, "constant"]], []),
    "a little more silent": (levels(*[-10.2] * 34) + [[9 * BLOCK, 0, "constant"]], []),
}


def recording(runs: list, clicks: list) -> np.ndarray:
    noise, at, parts = signal(2, PERIOD, SEED), 0, []
    for frames, gain, kind in runs:
        base = noise[:, np.arange(at, at + frames) % PERIOD] if kind == "noise" else np.ones((2, frames), np.float32)
        parts.append((base * np.float32(gain)).astype(np.float32))
        at += frames
    out = np.concatenate(parts, axis=1)
    for frame, frames in clicks:
        out[:, frame:frame + frames] = 1
    return out


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", type=Path, default=DEFAULT_OUT)
    args = ap.parse_args(argv)
    cases = []
    for name, (runs, clicks) in CASES.items():
        profile = loudness.profile(recording(runs, clicks))
        rms = {"whole": loudness.whole_track(*profile), "gated": loudness.THE_GATE(*profile),
               "level": loudness.THE_RULE(*profile)}
        cases.append({"name": name, "runs": runs, "clicks": clicks, **rms})
        print(f"{name:42}" + "".join(f"{k} {loudness.dbp(v * v):8.2f}  " for k, v in rms.items()))
    (args.out / "loudness_reference.json").write_text(
        json.dumps({"seed": SEED, "period": PERIOD, "cases": cases}, indent=1) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
