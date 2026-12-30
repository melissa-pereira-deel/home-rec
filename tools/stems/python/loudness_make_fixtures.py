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


# As short as the rule allows: the tests go through every frame in a Debug build, under Thread Sanitizer too.
# Nine blocks are the fewest for which the third loudest sets the level. A block of silence is only dropped, and
# makes the whole track's level lower: hours of it differ from a few blocks in that number alone.
SONG = [9 * BLOCK, 0.25, "noise"]
WAIT = 4 * BLOCK
# name -> (runs, clicks)
CASES = {
    # The recordings the rule is for.
    "song": ([SONG], []),
    "fades": ([[BLOCK // 2, 0.25 / 2 ** k, "noise"] for k in (4, 3, 2, 1)] + [SONG]
              + [[BLOCK // 2, 0.25 / 2 ** k, "noise"] for k in (1, 2, 3, 4)], []),
    "silence around": ([[WAIT + 1237, 0, "constant"], SONG, [WAIT, 0, "constant"]], []),
    "noise around": ([[WAIT + 1237, 2 ** -11, "noise"], SONG, [WAIT, 2 ** -11, "noise"]], []),
    "a loud moment in silence": ([[6 * BLOCK + 99, 0, "constant"], [2 * RATE, 1, "noise"], [9 * BLOCK, 0, "constant"]], []),
    "a click in a quiet recording": ([[9 * BLOCK + 5_000, 0.0025, "noise"]], [[200_001, 220]]),
    "a click across two blocks": ([[9 * BLOCK + 5_000, 0.0025, "noise"]], [[5 * BLOCK - 100, 200]]),
    "a click before a song": ([[WAIT, 0, "constant"], [9 * BLOCK, 0.0125, "noise"]], [[WAIT // 2, 220]]),
    # Known misses: only finite and bounded.
    "one sample in silence": ([[5 * BLOCK, 0, "constant"]], [[100_001, 1]]),
    "noise close below": (levels(*[-34] * 9, *[-20] * 3), []),
    "half a second in noise": ([[WAIT, 3e-4, "noise"], [RATE // 2, 1, "noise"], [WAIT, 3e-4, "noise"]], []),
    # Lengths.
    "one frame": ([[1, 0.5, "constant"]], []),
    "shorter than a block": ([[5_000, 0.5, "noise"]], []),
    "one block": ([[BLOCK, 0.5, "noise"]], []),
    "a last block of one frame": ([[6 * BLOCK, 0.01, "noise"], [1, 1, "constant"]], []),
    "silence, then a last block of one frame": ([[3 * BLOCK, 0, "constant"], [1, 0.5, "constant"]], []),
    # Which block sets the level: the third, or a third of the way down.
    **{f"{n} blocks, each 4 dB quieter": (levels(*(-6.2 - 4 * i for i in range(n))), []) for n in (2, 5, 6, 8, 9, 12)},
    # The ends of the window, in half-decibel bins below and above the level.
    "15 dB below counts": (levels(*[-10.2] * 3, *[-25.2] * 6), []),
    "15.5 dB below doesn't": (levels(*[-10.2] * 3, *[-25.7] * 6), []),
    "10 dB above counts": (levels(-20.2, -20.2, *[-30.2] * 7), []),
    "10.5 dB above doesn't": (levels(-19.7, -19.7, *[-30.2] * 7), []),
    # The floor, and both ends of the bins.
    "above the floor": (levels(*[-99.9], *[-120] * 2), []),
    "below the floor doesn't count": (levels(-99.9, -100.1), []),
    "all below the floor": (levels(-100.1, -100.1), []),
    "far beyond full scale": (levels(40, 40, -8), []),
    # Within a decibel, today's level stays.
    "a fifth silent": (levels(*[-10.2] * 4) + [[BLOCK, 0, "constant"]], []),
    "a little more silent": (levels(*[-10.2] * 4) + [[BLOCK + 2_000, 0, "constant"]], []),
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
