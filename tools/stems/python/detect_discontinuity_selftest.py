"""Proof that detect_discontinuity.py can fail, and that it doesn't when it shouldn't.

A detector that has only ever said "clean" proves nothing, so every run damages
copies of clean audio in each way a capture can go wrong and demands that each is
seen, named and placed. It then judges hundreds of undamaged takes and demands
silence. Last, it switches the detector's checks off one at a time: a check whose
absence no fault notices would be decoration, so each must let one through.

    detect_discontinuity.py --self-test                about 20 s
    detect_discontinuity.py --self-test clean_take.wav also damages that take
    detect_discontinuity.py --self-test --full         more seeds and detection limits, 13 min

Nothing is played or recorded, and every file goes to a temporary folder.
"""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
from dataclasses import dataclass, replace
from pathlib import Path
from typing import Callable

import numpy as np

import detect_discontinuity as d

RATES = (44100, 48000, 96000)
TOOL = Path(__file__).with_name("detect_discontinuity.py")


@dataclass
class Clean:
    """An undamaged take, as integers, and where its tone is."""

    x: np.ndarray  # (frames, 2)
    rate: int
    bits: int
    seconds: int
    level_db: float
    begin: int  # first sample of the tone
    end: int  # one past its last

    @property
    def peak(self) -> int:
        return round(10 ** (self.level_db / 20) * ((1 << (self.bits - 1)) - 1))


def clean_take(seed: int, seconds: int = 3, rate: int = 48000, bits: int = 16,
               level_db: float = d.TONE_DBFS, dither: bool = True) -> Clean:
    """What a perfect capture gives: the fixture, with extra silence of any length around it."""
    rng = np.random.default_rng(seed)
    lead, tail = (int(n) for n in rng.integers(0, rate, 2))
    mono = np.concatenate([np.zeros(lead), *d.fixture_blocks(rate, seconds, level_db), np.zeros(tail)])
    q = d.quantise(mono, bits, rng if dither else None)
    begin = lead + round(rate * d.EDGE_SECONDS) + round(rate * d.MARKER_SECONDS)
    return Clean(np.stack([q, q], axis=1), rate, bits, seconds, level_db, begin, begin + rate * seconds)


def judge(c: Clean, x: np.ndarray, limits: d.Limits | None = None, joined_late: bool = False) -> d.Report:
    take = d.Take(x, c.rate, 2.0 ** (1 - c.bits))
    return d.judge(take, c.seconds, c.rate, c.level_db, limits, joined_late)


# --- Damage ---------------------------------------------------------------------------

Damage = Callable[[Clean, np.random.Generator], "tuple[np.ndarray, int]"]


def somewhere(c: Clean, rng: np.random.Generator, room: int = 0) -> int:
    """A position inside the tone, away from its ends."""
    margin = 3 * c.rate // 10  # an M4A take is not judged within 0.25 s of a marker
    return int(rng.integers(c.begin + margin, c.end - margin - room))


def on_block_edge(c: Clean, at: int) -> int:
    size = round(c.rate * 0.01)
    return c.begin + (at - c.begin) // size * size


def lose(n: int, aligned: bool = False) -> Damage:
    def f(c: Clean, rng: np.random.Generator) -> tuple[np.ndarray, int]:
        at = somewhere(c, rng, n)
        at = on_block_edge(c, at) if aligned else at
        return np.delete(c.x, slice(at, at + n), axis=0), at
    return f


def insert_silence(ms: int) -> Damage:
    def f(c: Clean, rng: np.random.Generator) -> tuple[np.ndarray, int]:
        at = somewhere(c, rng)
        return np.insert(c.x, at, np.zeros((c.rate * ms // 1000, 2), c.x.dtype), axis=0), at
    return f


def repeat(n: int | None = None, ms: int = 0) -> Damage:
    def f(c: Clean, rng: np.random.Generator) -> tuple[np.ndarray, int]:
        size = n or c.rate * ms // 1000
        at = somewhere(c, rng, size)
        return np.insert(c.x, at + size, c.x[at : at + size], axis=0), at + size
    return f


def overwrite(change: Callable[[Clean, np.ndarray, int, np.random.Generator], np.ndarray], n: int,
              channels: slice = slice(None)) -> Damage:
    """Damage that keeps the length: `change` gets the n samples and returns the new ones."""
    def f(c: Clean, rng: np.random.Generator) -> tuple[np.ndarray, int]:
        at = somewhere(c, rng, n)
        # A wrong sample can equal the right one: silence at a zero crossing, a held sample at a peak.
        while True:
            new = change(c, c.x, at, rng)
            if n > 4 or np.abs(new.astype(np.int64) - c.x[at : at + n]).max() > 0.01 * c.peak:
                break
            at += 1
        out = c.x.copy()
        out[at : at + n, channels] = new[:, channels]
        return out, at
    return f


def spike(c: Clean, x: np.ndarray, at: int, rng: np.random.Generator) -> np.ndarray:
    return x[at : at + 1] + np.array(round(0.1 * c.peak), x.dtype)


def lose_and_pad(c: Clean, rng: np.random.Generator) -> tuple[np.ndarray, int]:
    """512 samples lost and 512 repeated later, so the count is right and only the phase tells."""
    first = on_block_edge(c, c.begin + c.rate)
    x = np.delete(c.x, slice(first, first + 512), axis=0)
    later = on_block_edge(c, first + c.rate // 2)
    return np.insert(x, later, x[later - 512 : later], axis=0), first


def lose_last_sample(c: Clean, rng: np.random.Generator) -> tuple[np.ndarray, int]:
    """Right before the end marker: no later tone is left to show a phase step."""
    return np.delete(c.x, c.end - 1, axis=0), c.end - 1


def gap_in_marker(c: Clean, rng: np.random.Generator) -> tuple[np.ndarray, int]:
    at = c.end + int(rng.integers(100, 300))
    out = c.x.copy()
    out[at : at + 48] = 0
    return out, at


def gain(db: float) -> Damage:
    def f(c: Clean, rng: np.random.Generator) -> tuple[np.ndarray, int]:
        full = (1 << (c.bits - 1)) - 1
        return np.clip(np.rint(c.x * 10 ** (db / 20)), -full - 1, full).astype(c.x.dtype), 0
    return f


def limiter(c: Clean, rng: np.random.Generator) -> tuple[np.ndarray, int]:
    ceiling = round(c.peak * 0.9)
    return np.clip(c.x, -ceiling, ceiling), 0


def markers_squashed(c: Clean, rng: np.random.Generator) -> tuple[np.ndarray, int]:
    ceiling = round(c.peak * 2)
    return np.clip(c.x, -ceiling, ceiling), 0


def slow_duck(c: Clean, rng: np.random.Generator) -> tuple[np.ndarray, int]:
    """Another app lowers the level by 0.6 dB and gives it back, without an edge."""
    at = c.begin + c.rate // 2
    n = 2 * c.rate
    dip = 1 - 0.067 * np.sin(np.pi * np.arange(n) / n) ** 2
    out = c.x.copy()
    out[at : at + n] = np.rint(c.x[at : at + n] * dip[:, None])
    return out, at


def notification(kind: str, db: float = -20.0) -> Damage:
    """A sound another app plays over the tone."""
    def f(c: Clean, rng: np.random.Generator) -> tuple[np.ndarray, int]:
        n = int(c.rate * rng.uniform(0.3, 1.0))
        t = np.arange(n) / c.rate
        if kind == "chime":
            sound = sum(np.sin(2 * np.pi * hz * t) for hz in (880, 1108.7, 1318.5)) / 3 * np.exp(-4 * t)
        elif kind == "swoosh":
            sound = rng.standard_normal(n) / 3 * np.sin(np.pi * np.arange(n) / n)
        else:
            sound = np.sin(2 * np.pi * 140 * t + 3 * np.sin(2 * np.pi * 5 * t)) * np.abs(np.sin(2 * np.pi * 3 * t))
        at = somewhere(c, rng, n)
        full = (1 << (c.bits - 1)) - 1
        out = c.x.astype(np.float64)
        out[at : at + n] += (10 ** (db / 20) * full * sound)[:, None]
        return np.clip(np.rint(out), -full - 1, full).astype(c.x.dtype), at
    return f


def music_underneath(c: Clean, rng: np.random.Generator) -> tuple[np.ndarray, int]:
    t = np.arange(len(c.x)) / c.rate
    full = (1 << (c.bits - 1)) - 1
    music = 0.06 * full * (np.sin(2 * np.pi * 220 * t) + np.sin(2 * np.pi * 523.3 * t))
    return np.clip(c.x + np.rint(music)[:, None], -full - 1, full).astype(c.x.dtype), 0


def relabelled(played_at: int) -> Damage:
    """Audio made for another rate, passed off as this one: 8.8 % fast or slow."""
    def f(c: Clean, rng: np.random.Generator) -> tuple[np.ndarray, int]:
        return clean_take(int(rng.integers(1 << 30)), c.seconds, played_at, c.bits, c.level_db).x, 0
    return f


def cut(before: bool, after: bool) -> Damage:
    def f(c: Clean, rng: np.random.Generator) -> tuple[np.ndarray, int]:
        return c.x[c.begin + c.rate // 3 if before else 0 : c.end - c.rate // 3 if after else None], 0
    return f


def looped(c: Clean, rng: np.random.Generator) -> tuple[np.ndarray, int]:
    return np.concatenate([c.x, c.x]), 0


def silent(c: Clean, rng: np.random.Generator) -> tuple[np.ndarray, int]:
    return np.zeros_like(c.x), 0


def something_else(c: Clean, rng: np.random.Generator) -> tuple[np.ndarray, int]:
    t = np.arange(len(c.x)) / c.rate
    return np.repeat((c.peak * np.sin(2 * np.pi * 440 * t)).astype(c.x.dtype)[:, None], 2, axis=1), 0


def one_channel(c: Clean, rng: np.random.Generator) -> tuple[np.ndarray, int]:
    out = c.x.copy()
    out[:, 1] = 0
    return out, 0


def other_clock(c: Clean, rng: np.random.Generator) -> tuple[np.ndarray, int]:
    """Captured by a clock 50 ppm slower than the one that played it."""
    n = np.arange(int((len(c.x) - 1) / 1.00005)) * 1.00005
    y = np.zeros(n.size)
    inside = (n >= c.begin) & (n < c.end)
    y[inside] = c.peak * np.sin(2 * np.pi * d.TONE_HZ * (n[inside] - c.begin) / c.rate)
    low, high = d.MARKER_HZ
    for start in (c.begin - d.marker(c.rate).size, c.end):
        t = (n - start) / c.rate
        here = (t >= 0) & (t < d.MARKER_SECONDS)
        sweep = 2 * np.pi * (low * t[here] + (high - low) * t[here] ** 2 / (2 * d.MARKER_SECONDS))
        y[here] = ((1 << (c.bits - 1)) - 1) * np.sin(sweep)
    return np.repeat(np.rint(y).astype(c.x.dtype)[:, None], 2, axis=1), 0


@dataclass
class Fault:
    name: str
    damage: Damage
    verdict: int = d.GLITCH
    says: str = ""  # must appear in the headline
    placed: bool = False  # the first event must be within 1 ms of the damage


# 00-review.md ruling #29: the union of the two chapters' lists.
SPEC_FAULTS = [
    Fault("1 sample lost", lose(1), says="1 sample missing", placed=True),
    Fault("512 samples lost at a block edge", lose(512, aligned=True), says="512 samples missing", placed=True),
    Fault("10 ms of zeros inserted", insert_silence(10), says="silent samples", placed=True),
    Fault("1024 samples repeated", repeat(1024), says="1,024 samples too many", placed=True),
    Fault("a 10 ms block repeated", repeat(ms=10), says="too many", placed=True),
    Fault("a click", overwrite(spike, 1), says="a click, 1 wrong sample", placed=True),
]

MORE_FAULTS = [
    Fault("1 sample silenced", overwrite(lambda c, x, at, _: np.zeros_like(x[at : at + 1]), 1), says="a click", placed=True),
    Fault("1 sample held", overwrite(lambda c, x, at, _: x[at - 1 : at], 1), says="a click", placed=True),
    Fault("10 ms silenced, same length", overwrite(lambda c, x, at, _: np.zeros_like(x[at : at + 480]), 480),
          says="silent samples", placed=True),
    Fault("512 samples replaced by the previous 512", overwrite(lambda c, x, at, _: x[at - 512 : at], 512),
          says="replaced", placed=True),
    Fault("a click in the right channel only", overwrite(spike, 1, slice(1, 2)), says="a click", placed=True),
    Fault("512 lost and 512 repeated later", lose_and_pad, says="2 discontinuities", placed=True),
    Fault("337 samples lost (whole cycles)", lose(337), says="337 samples missing"),
    Fault("the tone's last sample lost", lose_last_sample, says="1 sample missing"),
    Fault("a gap inside the end marker", gap_in_marker, says="is damaged"),
    Fault("20 ms of noise instead of the tone", overwrite(
        lambda c, x, at, rng: (rng.uniform(-1, 1, (960, 1)) * c.peak).astype(x.dtype).repeat(2, 1), 960), says="crackle", placed=True),
]

UNUSABLE = [
    Fault("44.1 kHz audio labelled 48 kHz", relabelled(44100), d.INVALID, "wrong sample rate"),
    Fault("96 kHz audio labelled 48 kHz", relabelled(96000), d.INVALID, "wrong sample rate"),
    Fault("recorded 6 dB too loud", gain(6), d.INVALID, "clipped"),
    Fault("the tone's peaks cut by 0.9 dB", limiter, d.INVALID, "clipped"),
    Fault("only the markers clipped", markers_squashed, d.INVALID, "clipped"),
    Fault("recorded 1 dB too quiet", gain(-1), d.INVALID, "attenuated: recorded 1.0 dB"),
    Fault("recorded 40 dB too quiet", gain(-40), d.INVALID, "attenuated: recorded 40.0 dB"),
    Fault("a chime over the tone", notification("chime"), d.INVALID, "another sound", placed=True),
    Fault("a quiet chime", notification("chime", -50), d.INVALID, "another sound"),
    Fault("a noisy swoosh", notification("swoosh"), d.INVALID, "another sound"),
    Fault("a low voice-like sound", notification("voice"), d.INVALID, "another sound"),
    Fault("music under the whole take", music_underneath, d.INVALID, "another sound"),
    Fault("the level dips by 0.6 dB for 2 s", slow_duck, d.INVALID, "the level changed"),
    Fault("started late", cut(True, False), d.INVALID, "start marker is missing"),
    Fault("stopped early", cut(False, True), d.INVALID, "end marker is missing"),
    Fault("started late and stopped early", cut(True, True), d.INVALID, "both markers are missing"),
    Fault("the fixture played twice", looped, d.INVALID, "4 markers"),
    Fault("one whole second lost", lose(48000), d.INVALID, "whole seconds were lost"),
    Fault("playback and capture on two clocks", other_clock, d.INVALID, "different clocks"),
    Fault("silence", silent, d.INVALID, "silent"),
    Fault("another tone", something_else, d.INVALID, "not a recording of the fixture"),
    Fault("one channel silent", one_channel, d.INVALID, "channel 2: silent"),
]


def misses(fault: Fault, c: Clean, seed: int, limits: d.Limits | None = None) -> str | None:
    """Why this fault was not reported as it should be, or None."""
    x, at = fault.damage(c, np.random.default_rng(seed))
    report = judge(c, x, limits)
    if report.verdict != fault.verdict or fault.says not in report.headline:
        return f"{report.name}: {report.headline}"
    if fault.placed and not report.events:
        return f"not placed: {report.headline}"
    if fault.placed and abs(report.events[0].at_s - at / c.rate) > 0.001:
        return f"placed at {report.events[0].at_s:.4f} s instead of {at / c.rate:.4f} s"
    return None


# --- The checks -----------------------------------------------------------------------


class Results:
    def __init__(self) -> None:
        self.failed = 0

    def check(self, good: bool, text: str, detail: str = "") -> None:
        print(f"  {'ok  ' if good else 'FAIL'}  {text}" + (f"\n        {detail}" if detail and not good else ""))
        self.failed += not good


def check_faults(results: Results, seeds: int) -> None:
    print("\nFaults a capture can have: each must be a GLITCH, named and placed to the millisecond")
    for fault in SPEC_FAULTS + MORE_FAULTS:
        # The sizes in the messages are the same at every rate; the durations are not.
        why = [w for s in range(seeds) for w in [misses(fault, clean_take(s, rate=RATES[s % 3], bits=(16, 24)[s % 2]), s)] if w]
        results.check(not why, f"{fault.name} ({seeds - len(why)} of {seeds})", why[0] if why else "")
    print("\nTakes that can't answer: each must be INVALID, with the reason")
    for fault in UNUSABLE:
        why = [w for s in range(seeds) for w in [misses(fault, clean_take(s, seconds=4, bits=(16, 24)[s % 2]), s)] if w]
        results.check(not why, f"{fault.name} ({seeds - len(why)} of {seeds})", why[0] if why else "")

    c = clean_take(1, seconds=4)
    x, _ = lose(512)(c, np.random.default_rng(1))
    report = judge(c, x[: len(x) - c.rate * 2])
    results.check(report.verdict == d.GLITCH, "a glitch in a take that also stopped early is still a GLITCH", report.headline)


def check_joined_late(results: Results, seeds: int) -> None:
    print("\nTakes started while the tone was already playing (--joined-late)")

    def verdicts(damage: Callable[[Clean, np.ndarray, np.random.Generator], np.ndarray]) -> set[int]:
        found = set()
        for s in range(seeds):
            c, rng = clean_take(s, 4), np.random.default_rng(s)
            x = damage(c, c.x, rng)
            found.add(judge(c, x[c.begin + int(rng.integers(100, c.rate)) :], joined_late=True).verdict)
        return found

    results.check(verdicts(lambda c, x, rng: x) == {d.CLEAN}, "undamaged: CLEAN")
    results.check(verdicts(lambda c, x, rng: np.delete(x, c.begin + 2 * c.rate, axis=0)) == {d.GLITCH}, "1 sample lost: GLITCH")
    c = clean_take(2, 4)
    x = c.x[c.begin + 1234 :].copy()
    results.check(judge(c, x).verdict == d.INVALID, "the same take without the flag: INVALID")
    late = np.concatenate([np.zeros((c.rate, 2), x.dtype), x])
    results.check(judge(c, late, joined_late=True).verdict == d.INVALID, "the tone started 1 s into the take: INVALID")
    seen = 0
    for at in range(700, 9100, 700):
        y = x.copy()
        y[at : at + 240] = 0
        seen += judge(c, y, joined_late=True).verdict == d.GLITCH
    results.check(seen == 12, f"5 ms silenced 15 to 170 ms into the take: GLITCH ({seen} of 12)")
    for at in range(0, len(x[:4800]), 480):
        x[at : at + 100] = 0
    results.check(judge(c, x, joined_late=True).verdict == d.GLITCH, "the first 100 ms in pieces: GLITCH")


def check_clean(results: Results, seeds: int) -> int:
    """False alarms, over what may differ between two perfect takes."""
    print("\nUndamaged takes: none may be flagged")
    count, alarms = 0, []
    for rate in RATES:
        for bits in (16, 24):
            for level in (-3.0, -12.0, -20.0, -30.0, -40.0):
                for dither in (True, False):
                    for s in range(seeds):
                        c = clean_take(1000 + s, 2 + s % 3, rate, bits, level, dither)
                        report = judge(c, c.x)
                        count += 1
                        if report.verdict != d.CLEAN:
                            alarms.append(f"{rate} Hz, {bits}-bit, {level} dBFS, dither {dither}, seed {s}: {report.headline}")
    results.check(not alarms, f"{len(alarms)} false alarms in {count} files (44.1, 48 and 96 kHz; 16 and 24-bit; "
                              "with and without dither; -3 to -40 dBFS)", alarms[0] if alarms else "")
    long = 10 if seeds > 5 else 1
    for bits, dither in ((16, True), (24, False)):
        alarms = []
        for s in range(long):
            c = clean_take(7 + s, 600, bits=bits, dither=dither)
            report = judge(c, c.x)
            alarms += [report.headline] * (report.verdict != d.CLEAN)
        count += long
        results.check(not alarms, f"{len(alarms)} false alarms in {d.plural(long, 'take')} of 10 minutes, {bits}-bit",
                      alarms[0] if alarms else "")
    return count


def check_checks(results: Results) -> None:
    """Without each check, some fault must get through."""
    print("\nEach check switched off: at least one fault must get through")
    off = 1e3
    normal = d.Limits()
    weakened = {
        "the sample count": replace(normal, count_tolerance=10**9),
        "the phase step": replace(normal, phase_step_rad=off),
        "the residuals (block and sample)": replace(normal, block_residual_db=off, sample_floor=off),
        "the per-sample residual (the spec's -40 dB alone)": replace(normal, sample_floor=off),
        "the block level": replace(normal, amplitude=off),
        "the marker's shape": replace(normal, marker_match=-1.0),
        "the recorded level": replace(normal, level_db=off),
    }
    faults = SPEC_FAULTS + MORE_FAULTS + UNUSABLE
    c = clean_take(3, seconds=4)
    for name, limits in weakened.items():
        # Only a wrong verdict counts. A right one with a vaguer reason is not a hole.
        through = [f.name for f in faults if judge(c, f.damage(c, np.random.default_rng(3))[0], limits).verdict != f.verdict]
        results.check(bool(through), f"without {name}, misjudged: {', '.join(through[:3])}"
                      + (f" and {len(through) - 3} more" if len(through) > 3 else ""),
                      "nothing depends on this check")


def check_files(results: Results, seeds: int, scratch: Path) -> None:
    """The same verdicts through real files and the command line."""
    print("\nFiles and exit statuses")
    c = clean_take(5)
    bad, _ = lose(1)(c, np.random.default_rng(5))

    def write(name: str, x: np.ndarray, bits: int = 16, tag: int = 1, header_frames: int | None = None) -> Path:
        body = x.astype("<f4").tobytes() if tag == 3 else d.pack(x, bits)
        path = scratch / name
        path.write_bytes(d.wav_header(c.rate, 2, bits, len(x) if header_frames is None else header_frames, tag) + body)
        return path

    def expect(path: Path, status: int, text: str, *extra: str) -> None:
        done = subprocess.run([sys.executable, str(TOOL), str(path), "--seconds", "3", *extra], capture_output=True, text=True)
        results.check(done.returncode == status, f"{text}: exit {status}", f"exit {done.returncode}: {done.stdout}{done.stderr}")

    wav = write("clean.wav", c.x)
    expect(wav, d.CLEAN, "16-bit WAV")
    numbers = scratch / "clean.wav.continuity.json"
    results.check(numbers.exists() and '"verdict": "CLEAN"' in numbers.read_text(), "the JSON file is beside the take")
    broken = write("lost.wav", bad)
    expect(broken, d.GLITCH, "16-bit WAV, 1 sample lost")
    numbers = scratch / "lost.wav.continuity.json"
    found = json.loads(numbers.read_text()) if numbers.exists() else {}
    results.check(found.get("discontinuities") == 1 and found["events"][0]["samples"] == -1, "its JSON says -1 sample", str(found)[:200])
    expect(write("clean24.wav", c.x.astype(np.int32) * 256, 24), d.CLEAN, "24-bit WAV")
    expect(write("float.wav", c.x / 32768, 32, tag=3), d.CLEAN, "32-bit float WAV")
    expect(write("open.wav", c.x, header_frames=0), d.CLEAN, "WAV whose header was never finalised")
    expect(write("quiet.wav", gain(-6)(c, np.random.default_rng(0))[0]), d.INVALID, "6 dB too quiet")
    expect(wav, d.INVALID, "48 kHz where 44.1 was expected", "--rate", "44100")
    junk = scratch / "junk.wav"
    junk.write_bytes(b"not audio")
    expect(junk, d.ERROR, "not an audio file")
    expect(scratch / "missing.wav", d.ERROR, "no such file")

    if not Path("/usr/bin/afconvert").exists():
        print("  --    FLAC, M4A and resampling not checked: this is not a Mac")
        return

    def encode(source: Path, name: str, *how: str) -> Path:
        out = scratch / name
        subprocess.run(["/usr/bin/afconvert", *how, str(source), str(out)], check=True, capture_output=True)
        return out

    flac = ("-f", "flac", "-d", "flac")
    expect(encode(wav, "clean.flac", *flac), d.CLEAN, "FLAC")
    expect(encode(broken, "lost.flac", *flac), d.GLITCH, "FLAC, 1 sample lost")
    folder = scratch / "decoded"
    folder.mkdir()
    decoded = d.open_wav(d.convert(scratch / "clean.flac", "LEI24", folder))
    results.check(np.array_equal(decoded.read(0, decoded.frames, 0) * 32768, c.x[:, 0]),
                  "FLAC through macOS is bit-exact, so soundfile is optional")
    there = encode(wav, "at441.wav", "-f", "WAVE", "-d", "LEI16@44100")
    expect(encode(there, "resampled.wav", "-f", "WAVE", "-d", "LEI16@48000"), d.INVALID, "resampled to 44.1 kHz and back")

    # The settings of the app's M4AEncoder.
    aac = ("-f", "m4af", "-d", "aac@44100", "-b", "256000")
    expect(encode(wav, "clean.m4a", *aac), d.LIMITED, "M4A")

    def judge_m4a(x: np.ndarray, seconds: int) -> int:
        take = d.open_take(encode(write("m.wav", x), "m.m4a", *aac), scratch)
        return d.judge(take, seconds).verdict

    alarms = [n for n in range(seeds) if judge_m4a(clean_take(n, 2 + n % 3).x, 2 + n % 3) != d.LIMITED]
    results.check(not alarms, f"{len(alarms)} false alarms in {seeds} undamaged M4A takes")
    silence = overwrite(lambda c, x, at, _: np.zeros_like(x[at : at + 480]), 480)
    for name, damage in (("1 sample lost", lose(1)), ("512 lost", lose(512)), ("10 ms of zeros inserted", insert_silence(10)),
                         ("1024 repeated", repeat(1024)), ("10 ms silenced", silence)):
        seen = sum(judge_m4a(damage(c, np.random.default_rng(n))[0], 3) == d.GLITCH for n in range(seeds))
        results.check(seen == seeds, f"M4A, {name}: GLITCH ({seen} of {seeds})")


def check_real_take(results: Results, path: Path, seconds: int, scratch: Path) -> None:
    """The spec's control: the faults, put into a take this Mac really recorded."""
    print(f"\nThe take {path.name}")
    take = d.open_take(path, scratch)
    if take.lossy:
        results.check(False, "the take must be WAV or FLAC, not M4A")
        return
    report = d.judge(take, seconds)
    results.check(report.verdict == d.CLEAN, "as recorded: CLEAN", f"{report.name}: {report.headline}")
    if report.verdict != d.CLEAN:
        return
    x = np.stack([take.read(0, take.frames, ch) for ch in range(take.channels)], axis=1)
    if take.channels == 1:
        x = np.repeat(x, 2, axis=1)
    x = np.rint(x[:, :2] * (1 << 23)).astype(np.int32)
    begin = round(report.reports[0].markers[0]["at_s"] * take.rate) + round(take.rate * d.MARKER_SECONDS)
    c = Clean(x, take.rate, 24, seconds, d.TONE_DBFS, begin, begin + take.rate * seconds)
    for i, fault in enumerate(SPEC_FAULTS):
        why = misses(fault, c, i)
        results.check(why is None, f"{fault.name}: GLITCH", why or "")


def show_limits(seeds: int) -> None:
    """How small a gap is always seen, by level. Information, not a check."""
    print(f"\nDetection limits at 48 kHz, 16-bit: share of {seeds} silenced gaps seen at random places")
    sizes = (1, 2, 3, 4, 8, 48, 480)
    print("  tone level   " + "".join(f"{n:>8}" for n in sizes) + "   samples silenced;  1 lost   1 lost")
    print("  " + " " * 13 + " " * 8 * len(sizes) + "                      (WAV)    (at 96 kHz)")
    for level in (-12.0, -20.0, -30.0, -40.0, -50.0):
        c = clean_take(11, 2, level_db=level)
        c96 = clean_take(11, 2, rate=96000, level_db=level)
        row = []
        for n in sizes:
            hits = 0
            for s in range(seeds):
                at = somewhere(c, np.random.default_rng(s), n)
                x = c.x.copy()
                x[at : at + n] = 0
                hits += judge(c, x).verdict == d.GLITCH
            row.append(100 * hits / seeds)
        lost = [100 * np.mean([judge(k, lose(1)(k, np.random.default_rng(s))[0]).verdict == d.GLITCH for s in range(seeds)])
                for k in (c, c96)]
        print(f"  {level:>6.0f} dBFS  " + "".join(f"{v:>7.1f}%" for v in row) + f"{'':22}{lost[0]:>7.1f}%{lost[1]:>8.1f}%")


def run(take: Path | None, seconds: int, full: bool) -> int:
    results = Results()
    with tempfile.TemporaryDirectory(prefix="continuity-") as folder:
        scratch = Path(folder)
        check_faults(results, 60 if full else 6)
        check_joined_late(results, 60 if full else 6)
        files = check_clean(results, 40 if full else 5)
        check_checks(results)
        check_files(results, 40 if full else 5, scratch)
        if take is not None:
            check_real_take(results, take, seconds, scratch)
        if full:
            show_limits(500)
    if results.failed:
        print(f"\nSELF-TEST FAILED: {results.failed} checks. Don't trust this detector's verdicts.")
        return 1
    print(f"\nSELF-TEST PASSED: every fault caught, no false alarm in {files} undamaged takes.")
    return 0
