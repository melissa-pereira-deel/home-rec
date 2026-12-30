#!/usr/bin/env python
"""BL-189n2: at what level should SC-Former be fed, so that silence around the music doesn't change the stems?

    python loudness.py levels                                    # the arithmetic only, no model
    python loudness.py check --tool <stems-spike> --model <package or .mlmodelc> --work <dir>
    python loudness.py run --tool <stems-spike> --model <package or .mlmodelc> --work <dir> --out <json> [--seeds 501,502]

SC-Former has no normalisation. The pipeline brings the whole track to -16 dBFS RMS, and long silence drags
that RMS down, so the music is fed too loud. Each case here is a `synthetic_audio.band_mix` song inside a
long recording; a rule sees the energy of every 4096-frame block of the whole recording, in order, and
returns the RMS to use instead of the whole track's.

The whole recording is never separated: a segment's output depends only on its own samples and the level.
So the song is cut out with two strides of its surroundings on each side, on the recording's own segment
grid, and fed at the level the rule gives for the whole recording. `check` proves the two are equal.
"""

from __future__ import annotations

import argparse
import json
from dataclasses import dataclass
from pathlib import Path

import numpy as np
import soundfile as sf

import synthetic_audio as a
from compare_quality import STEMS, sdr, separate

BLOCK = 4096
SEGMENT, STRIDE = 352_800, 264_600  # the package's segment at its own 25 % overlap
TARGET = -16.0
NOISE_PIECE = 1 << 18


def lin(db: float) -> float:
    return 10 ** (db / 10)


def dbp(power: float) -> float:
    return float(10 * np.log10(max(power, 1e-30)))


# --- A recording: a song somewhere in a long stretch of silence or noise ------------------------------

@dataclass
class Recording:
    """`song` [2, n] at frame `start` of `total` frames; noise everywhere; single-sample clicks."""
    song: np.ndarray
    start: int
    total: int
    noise_dbfs: float | None = None
    clicks: tuple[tuple[int, int], ...] = ()  # (frame, length in samples), full scale
    noise_seed: int = 9

    def read(self, first: int, count: int) -> np.ndarray:
        out = np.zeros((2, count), np.float32)
        if self.noise_dbfs is not None:
            for piece in range(first // NOISE_PIECE, (first + count - 1) // NOISE_PIECE + 1):
                rng = np.random.default_rng((self.noise_seed, piece))
                x = rng.standard_normal((2, NOISE_PIECE), dtype=np.float32) * np.float32(10 ** (self.noise_dbfs / 20))
                lo, hi = max(first, piece * NOISE_PIECE), min(first + count, (piece + 1) * NOISE_PIECE)
                out[:, lo - first:hi - first] = x[:, lo - piece * NOISE_PIECE:hi - piece * NOISE_PIECE]
        lo, hi = max(first, self.start), min(first + count, self.start + self.song.shape[1])
        if hi > lo:
            out[:, lo - first:hi - first] += self.song[:, lo - self.start:hi - self.start]
        for frame, length in self.clicks:
            lo, hi = max(first, frame), min(first + count, frame + length)
            if hi > lo:
                out[:, lo - first:hi - first] = 1.0
        return out

    def blocks(self) -> tuple[np.ndarray, np.ndarray, float]:
        """(sum of squares over both channels, frames) of every block in order, and the peak."""
        energies, peak, step = [], 0.0, BLOCK * 256
        for first in range(0, self.total, step):
            x = self.read(first, min(step, self.total - first)).astype(np.float64)
            peak = max(peak, float(np.abs(x).max()))
            energies.append(np.add.reduceat((x * x).sum(0), np.arange(0, x.shape[1], BLOCK)))
        e = np.concatenate(energies)
        frames = np.full(len(e), BLOCK, np.int64)
        frames[-1] = self.total - BLOCK * (len(e) - 1)
        return e, frames, peak

    def crop(self) -> tuple[np.ndarray, int]:
        """The song with its surroundings, starting on the recording's segment grid, and where the song starts."""
        first = max(0, (self.start // STRIDE - 2) * STRIDE)
        last = min(self.total, self.start + self.song.shape[1] + 2 * SEGMENT)
        return self.read(first, last - first), self.start - first


def profile(wav: np.ndarray) -> tuple[np.ndarray, np.ndarray, float]:
    """What a rule is given, for any recording [2, n]."""
    return Recording(wav, 0, wav.shape[1]).blocks()


# --- Rules: (block energies, block frames, peak) -> the RMS that is brought to the target --------------

def whole_track(e, n, peak):
    """Today's rule."""
    return float(np.sqrt(e.sum() / (2 * n.sum())))


def gain_cap(limit_db):
    return lambda e, n, peak: max(whole_track(e, n, peak), 10 ** ((TARGET - limit_db) / 20))


def peak_cap(limit_dbfs):
    """The scaled peak may not pass `limit_dbfs`."""
    return lambda e, n, peak: max(whole_track(e, n, peak), peak * 10 ** ((TARGET - limit_dbfs) / 20))


def fixed_gate(threshold_dbfs):
    """RMS of the blocks above a fixed level; the whole track if there are none."""
    def rule(e, n, peak):
        keep = e / (2 * n) > lin(threshold_dbfs)
        return whole_track(e[keep], n[keep], peak) if keep.any() else whole_track(e, n, peak)
    return rule


def bs1770_gate(e, n, peak):
    """The gate of ITU-R BS.1770 without its weighting: above -70, then within 10 dB of what is left."""
    keep = e / (2 * n) > lin(-70)
    if not keep.any():
        return whole_track(e, n, peak)
    keep &= e / (2 * n) > lin(-10) * whole_track(e[keep], n[keep], peak) ** 2
    return whole_track(e[keep], n[keep], peak)


FLOOR_DBFS, BIN_DB, BINS = -100, 0.5, 220


def top_gate(rank, below, above, merge=1):
    """R = the level of the `rank`-th loudest block (or one a third of the way down, if few blocks hold sound);
    then the RMS of the blocks between R - below and R + above.

    Written as the app would: one pass, a fixed histogram, no block kept. `merge` blocks count as one.
    """
    def rule(e, n, peak):
        energy, frames, count = np.zeros(BINS), np.zeros(BINS, np.int64), np.zeros(BINS, np.int64)
        starts = np.arange(0, len(e), merge)
        for block_e, block_n in zip(np.add.reduceat(e, starts).tolist(), np.add.reduceat(n, starts).tolist()):
            power = block_e / (2 * block_n)
            if power < 10 ** (FLOOR_DBFS / 10):
                continue
            i = min(BINS - 1, int((10 * np.log10(power) - FLOOR_DBFS) / BIN_DB))
            energy[i] += block_e; frames[i] += block_n; count[i] += 1
        total = int(count.sum())
        if total == 0:
            return whole_track(e, n, peak)
        left, r = max(1, min(rank, total // 3)), BINS
        while left > 0:
            r -= 1
            left -= count[r]
        lo, hi = max(0, r - round(below / BIN_DB)), min(BINS, r + round(above / BIN_DB) + 1)
        return float(np.sqrt(energy[lo:hi].sum() / (2 * frames[lo:hi].sum())))
    return rule


def unless_close(gate, within_db):
    """The whole track's RMS when it is within `within_db` of the gated one, so an ordinary song keeps
    exactly the level it has today, quiet verse and fade-out included."""
    def rule(e, n, peak):
        whole, gated = whole_track(e, n, peak), gate(e, n, peak)
        return whole if whole > 0 and abs(20 * np.log10(whole / gated)) <= within_db else gated
    return rule


GATE = dict(rank=3, above=10, merge=8)
THE_GATE = top_gate(below=15, **GATE)
# The rule this script settled on, and the app's (`MusicLevel.swift`).
THE_RULE = unless_close(THE_GATE, 1.0)
RULES = {
    "today": whole_track,
    "gain cap 30 dB": gain_cap(30),
    "peak cap +6 dBFS": peak_cap(6),
    "BS.1770 gate": bs1770_gate,
    "top 3 -20": top_gate(below=20, **GATE),
    "top 3 -15": THE_GATE,
    "top 3 -15, 1 dB": THE_RULE,
    "top 3 -12": top_gate(below=12, **GATE),
    "top 3 -10": top_gate(below=10, **GATE),
    "top 3 -8": top_gate(below=8, **GATE),
}


# --- Cases --------------------------------------------------------------------------------------------

SONG_SECONDS = 30


def around(song: np.ndarray, silence: float, **kw) -> Recording:
    """`silence` = its share of the recording, 60 % of it before the song. The odd offset keeps the song
    off the segment grid, as in a real recording."""
    n = song.shape[1]
    extra = int(n * silence / (1 - silence))
    start = int(extra * 0.6) + (1237 if silence else 0)
    return Recording(song, start, extra + n + (1237 if silence else 0), **kw)


def cases(seed: int) -> dict:
    """name -> (recording, the same music without the silence, true stems)."""
    song, true = a.band_mix(seed, SONG_SECONDS)
    out = {}

    def add(name, piece, stems, silence, gain_db=0.0, **kw):
        g = np.float32(10 ** (gain_db / 20))
        noise = kw.get("noise_dbfs")
        plain = Recording(piece * g, 0, piece.shape[1], noise_dbfs=noise)
        out[name] = (around(piece * g, silence, **kw), plain, {k: v * g for k, v in stems.items()})

    for share in (0, 0.1, 0.2, 0.5, 0.8, 0.95, 0.99):
        add(f"silence {share:.0%}", song, true, share)
    for noise in (-70, -50):
        for share in (0.5, 0.8, 0.95, 0.99):
            add(f"noise {noise}, {share:.0%}", song, true, share, noise_dbfs=noise)
    for gain in (-20, -40):
        for share in (0, 0.95, 0.99):
            add(f"song {gain} dB, silence {share:.0%}", song, true, share, gain)
        add(f"song {gain} dB, noise -70, 95%", song, true, 0.95, gain, noise_dbfs=-70)
    add("song -30 dB, noise -70, 95%", song, true, 0.95, -30, noise_dbfs=-70)
    add("song -30 dB, noise -70, 99%", song, true, 0.99, -30, noise_dbfs=-70)
    add("song -20 dB, noise -50, 95%", song, true, 0.95, -20, noise_dbfs=-50)
    add("song -20 dB, noise -50, 99%", song, true, 0.99, -20, noise_dbfs=-50)
    # One loud moment in ten silent minutes.
    for seconds in (0.2, 0.5, 1, 3, 8):
        m = int(seconds * a.SR)
        at = int(8.0 * a.SR)
        piece, stems = song[:, at:at + m], {k: v[:, at:at + m] for k, v in true.items()}
        share = 1 - seconds / 600
        add(f"{seconds} s in 10 min, silence", piece, stems, share)
        add(f"{seconds} s in 10 min, noise -70", piece, stems, share, noise_dbfs=-70)
    # Ordinary songs that aren't equally full throughout.
    env = np.ones(song.shape[1], np.float32)
    env[:song.shape[1] // 2] = 0.1
    fade = np.minimum(1, np.arange(song.shape[1]) / (8 * a.SR))
    fade = np.minimum(fade, fade[::-1]).astype(np.float32)
    sparse = {"vocals only": a.band_mix(seed, SONG_SECONDS, parts=("vocals",)),
              "drums only": a.band_mix(seed, SONG_SECONDS, parts=("drums",)),
              "no drums": a.band_mix(seed, SONG_SECONDS, parts=("bass", "other", "vocals")),
              "first half -20 dB": (song * env, {k: v * env for k, v in true.items()}),
              "first half -10 dB": (song * env ** 0.5, {k: v * env ** 0.5 for k, v in true.items()}),
              "first half -6 dB": (song * env ** 0.3, {k: v * env ** 0.3 for k, v in true.items()}),
              "8 s fades": (song * fade, {k: v * fade for k, v in true.items()})}
    for label, (piece, stems) in sparse.items():
        for share in (0, 0.95):
            add(f"{label}, silence {share:.0%}", piece, stems, share)
    # A full-scale click, one sample or 5 ms, in the song and before it.
    mid = int(15.3 * a.SR)
    for gain in (-20, -40):
        for length, label in ((1, "1 sample"), (220, "5 ms")):
            add(f"song {gain} dB, click {label}", song, true, 0, gain, clicks=((mid, length),))
        start = around(song, 0.8).start
        add(f"song {gain} dB, 80%, click before", song, true, 0.8, gain, clicks=((start // 2, 220),))
    return out


def levels(args) -> None:
    """How far each rule's level is from the level of the same music alone, in dB. No model."""
    rows = {}
    for seed in args.seeds:
        for name, (rec, plain, _) in cases(seed).items():
            profile, want = rec.blocks(), whole_track(*plain.blocks())
            for rule, f in RULES.items():
                rows.setdefault(name, {}).setdefault(rule, []).append(20 * np.log10(f(*profile) / want))
    print("dB from the song's own level (worst of the seeds); + means the network is fed too quietly")
    print(" " * 34 + "".join(f"{r[:15]:>17}" for r in RULES))
    for name, row in rows.items():
        print(f"{name:34}" + "".join(f"{max(v, key=abs):17.2f}" for v in row.values()), flush=True)


def score(rec: Recording, start: int, est: dict, true: dict) -> dict:
    """SDR over the music only, without the quarter second on each side of a click (no true stem holds it)."""
    n = rec.song.shape[1]
    keep = np.ones(n, bool)
    for frame, length in rec.clicks:
        at = frame - rec.start
        keep[max(0, at - a.SR // 4):max(0, at + length + a.SR // 4)] = False
    return {s: sdr(true[s][:, keep], est[s][:, start:start + n][:, keep]) for s in STEMS if s in true}


def separate_at(args, x: np.ndarray, level: float) -> dict:
    """Separates `x` as if the recording's RMS were `level`: the tool divides by the RMS of what it reads."""
    source = args.work / "in.wav"
    sf.write(source, x.T, a.SR, subtype="FLOAT")
    target = TARGET + 20 * np.log10(whole_track(np.sum(x.astype(np.float64) ** 2, keepdims=True),
                                                np.array([x.shape[1]]), 0) / level)
    return separate(args.tool, args.model, source, args.work / "out", "--target-rms", repr(float(target)))


def run(args) -> None:
    rules = {k: RULES[k] for k in (args.rules.split(";") if args.rules else RULES)}
    result = json.loads(args.out.read_text()) if args.out.exists() else {}
    for seed in args.seeds:
        for name, (rec, plain, true) in cases(seed).items():
            if args.only and not any(o in name for o in args.only.split(";")):
                continue
            done = result.setdefault(name, {}).setdefault(str(seed), {})
            wanted = {}
            if any(r not in done for r in ("alone", "song's own level", *rules)):
                profile, own = rec.blocks(), whole_track(*plain.blocks())
                wanted = {"song's own level": own, **{r: f(*profile) for r, f in rules.items()}}
                x, start = rec.crop()
            if wanted and "alone" not in done:
                est = separate_at(args, plain.read(0, plain.total), own)
                done["alone"] = {"offDB": 0.0, "sdr": score(rec, 0, est, true),
                                 "finite": all(bool(np.isfinite(e).all()) for e in est.values())}
            for rule, level in wanted.items():
                if rule in done:
                    continue
                off = 20 * float(np.log10(level / own))
                same = next((v for k, v in done.items() if k != "alone" and abs(v["offDB"] - off) < 0.002), None)
                if same is None:
                    est = separate_at(args, x, level)
                    same = {"offDB": off, "sdr": score(rec, start, est, true),
                            "finite": all(bool(np.isfinite(e).all()) for e in est.values())}
                done[rule] = same
            args.out.write_text(json.dumps(result, indent=1) + "\n")
        print("seed", seed, "done", flush=True)
    table(result)


def check(args) -> None:
    """The two things this script takes for granted."""
    rec, _, _ = cases(501)["noise -50, 80%"]
    level = RULES["top 3 -12"](*rec.blocks())
    x, start = rec.crop()
    n = rec.song.shape[1]
    part = {k: v[:, start:start + n] for k, v in separate_at(args, x, level).items()}
    whole = {k: v[:, rec.start:rec.start + n] for k, v in separate_at(args, rec.read(0, rec.total), level).items()}
    print("crop against the whole recording, SDR per stem:",
          {k: round(sdr(whole[k], part[k]), 1) for k in STEMS})
    # Any read size gives the same blocks, because a block is a fixed place in the recording.
    e, frames, _ = rec.blocks()
    rng, x, at, group, mine = np.random.default_rng(1), rec.read(0, rec.total), 0, np.zeros(0), []
    power = (x.astype(np.float64) ** 2).sum(0)
    while at < rec.total:
        group = np.concatenate([group, power[at:at + int(rng.integers(1, 40_000))]])
        at = len(mine) * BLOCK + len(group)
        while len(group) >= BLOCK or (at >= rec.total and len(group)):
            mine.append(np.add.reduceat(group[:BLOCK], [0])[0])
            group = group[BLOCK:]
    print("blocks from random read sizes equal the whole read's:", bool(np.array_equal(mine, e)))


def table(result: dict) -> None:
    """Per case and rule, over the songs: the worst change of any stem's SDR against the same music alone,
    then against the same recording fed at the song's own level. The second leaves out what only the song's
    position on the segment grid does, which no level can repair."""
    own = "song's own level"
    names = list(dict.fromkeys(r for c in result.values() for s in c.values() for r in s if r != "alone"))
    print(f"{'worst stem, dB: against alone, own level':40}" + "".join(f"{n[:16]:>18}" for n in names))
    for case, seeds in result.items():
        cells = []
        for rule in names:
            rows = [s for s in seeds.values() if rule in s]
            worst = [min((s[rule]["sdr"][k] - s[base]["sdr"][k] for s in rows for k in s["alone"]["sdr"]), default=None)
                     for base in ("alone", own)]
            bad = not all(s[rule]["finite"] for s in rows)
            cells.append("-" if worst[0] is None else f"{worst[0]:.2f} {worst[1]:.2f}{' NAN' if bad else ''}")
        print(f"{case:40}" + "".join(f"{c:>18}" for c in cells))


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("command", choices=("levels", "run", "table", "check"))
    ap.add_argument("--seeds", type=lambda s: [int(x) for x in s.split(",")], default=[501, 502, 503])
    ap.add_argument("--tool", type=Path)
    ap.add_argument("--model", help="a compiled .mlmodelc saves compiling for every run")
    ap.add_argument("--work", type=Path, help="outside any git repository")
    ap.add_argument("--out", type=Path, help="JSON; a second run adds what is missing")
    ap.add_argument("--only", help="semicolon-separated parts of case names")
    ap.add_argument("--rules", help="semicolon-separated rule names")
    args = ap.parse_args()
    if args.command == "levels":
        levels(args)
    elif args.command == "table":
        table(json.loads(args.out.read_text()))
    else:
        args.work.mkdir(parents=True, exist_ok=True)
        (check if args.command == "check" else run)(args)


if __name__ == "__main__":
    main()
