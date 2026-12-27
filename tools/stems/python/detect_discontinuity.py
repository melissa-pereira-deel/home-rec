#!/usr/bin/env python3
"""Decide, with numbers, whether a recording of a known tone has a glitch in it.

Nothing in Home Rec reports a capture gap, and ears miss a lost buffer in a long
take. So the test is a signal whose every sample is known in advance. The fixture
is a marker, a 997 Hz tone at -12 dBFS, and a second marker, with exactly
`rate x seconds` samples between the markers. Recorded without a fault, it comes
back as the same sine, in phase from end to end, with the same number of samples.

    detect_discontinuity.py --make-fixture fixture.wav --minutes 10
    detect_discontinuity.py take.wav
    detect_discontinuity.py --self-test [clean_take.wav]

The first line printed is the verdict, and the exit status repeats it:

    0  CLEAN           nothing lost, repeated, replaced or added; the count is exact
    1  GLITCH          at least one discontinuity
    2  ERROR           bad usage, or a file that can't be read
    3  INVALID         the take can't answer the question; it must be recorded again
    4  NO GLITCH SEEN  an M4A take: lossy, so this is not proof (record WAV for that)

It needs Python 3.9 or later and numpy. WAV is read here; FLAC through soundfile
if it is installed, otherwise through macOS's own afconvert, as M4A always is.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import subprocess
import sys
import tempfile
import traceback
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any, Iterator, Sequence

import numpy as np

VERSION = 1

TONE_HZ = 997  # prime, so cycles never line up with the edges of audio buffers
TONE_DBFS = -12.0
EDGE_SECONDS = 0.5
MARKER_SECONDS = 0.01
MARKER_HZ = (1000.0, 12000.0)
CAPTURE_RATE = 48000  # what Home Rec records WAV and FLAC at
M4A_RATE = 44100  # what Home Rec encodes M4A at

CLEAN, GLITCH, ERROR, INVALID, LIMITED = 0, 1, 2, 3, 4
VERDICT_NAMES = {CLEAN: "CLEAN", GLITCH: "GLITCH", INVALID: "INVALID", LIMITED: "NO GLITCH SEEN"}


class TakeError(Exception):
    """A file that can't be read as a take."""


@dataclass(frozen=True)
class Limits:
    """Every threshold of the detector.

    `block_residual_db` and `phase_step_rad` are the spec's. The per-sample limit
    is added because the block residual averages over 10 ms: one wrong sample near
    a zero crossing of the tone stays under -40 dB there.
    """

    block_residual_db: float = -40.0  # a block's residual, relative to the tone's RMS
    phase_step_rad: float = 0.01  # between neighbouring blocks; one 48 kHz sample is 0.13
    sample_sigma: float = 12.0  # a sample's residual, in multiples of the take's own noise
    sample_floor: float = 0.001  # ... and never below this share of the tone's peak
    amplitude: float = 0.01  # a block's level against the take's median
    count_tolerance: int = 0  # samples between the markers
    marker_match: float = 0.9995  # correlation of a marker with what was played
    level_db: float = 0.5  # recorded level against the fixture's
    noise_floor_db: float = -46.0  # a median residual above this hides glitches
    edge_s: float = 0.0  # tone next to the markers that is not judged
    longest_click_s: float = 0.005
    shortest_sound_s: float = 0.05


# AAC changes every sample, spreads each marker over the tone beside it, and comes
# after a resampling to 44.1 kHz, so the markers can only be placed to within a sample or two.
LOSSY_LIMITS = Limits(count_tolerance=2, marker_match=0.98, sample_sigma=25.0, sample_floor=0.05,
                      amplitude=0.03, edge_s=0.25)

# A marker that was resampled loses its sharp edges and correlates in this range, or
# falls between two samples.
# Untouched audio is above it (0.9999999), and a marker with a gap in it is below.
RESAMPLED_MATCH = (0.9995, 0.99999)


# --- The fixture ----------------------------------------------------------------------


def marker(rate: int, shift: float = 0.0) -> np.ndarray:
    """10 ms at full scale, sweeping up from 1 to 12 kHz; `shift` moves it by part of a sample.

    A sweep, not a plain click: its correlation has a single sharp peak, so it can
    be placed to the sample even in a take that is quieter, or was encoded.
    """
    n = round(rate * MARKER_SECONDS)
    t = (np.arange(n) - shift) / rate
    low, high = MARKER_HZ
    sweep = np.sin(2 * np.pi * (low * t + (high - low) * t * t / (2 * MARKER_SECONDS)))
    return np.where((t >= 0) & (t < MARKER_SECONDS), sweep, 0.0)


def tone_phase(start: int, count: int, rate: int) -> np.ndarray:
    """The tone's phase in radians. Reduced in integers, so hour 2 is as exact as second 1."""
    n = np.arange(start, start + count, dtype=np.int64)
    return ((TONE_HZ * n) % rate) * (2 * np.pi / rate)


def fixture_blocks(rate: int, seconds: int, level_db: float, block: int = 1 << 19) -> Iterator[np.ndarray]:
    """The fixture as mono float blocks, before quantisation."""
    edge = np.zeros(round(rate * EDGE_SECONDS))
    peak = 10 ** (level_db / 20)
    yield edge
    yield marker(rate)
    for start in range(0, rate * seconds, block):
        yield peak * np.sin(tone_phase(start, min(block, rate * seconds - start), rate))
    yield marker(rate)
    yield edge


def quantise(x: np.ndarray, bits: int, rng: np.random.Generator | None) -> np.ndarray:
    """To integers of `bits`, with TPDF dither when a generator is given."""
    full = (1 << (bits - 1)) - 1
    y = x * full
    if rng is not None:
        y = y + rng.random(x.shape) - rng.random(x.shape)
    return np.clip(np.rint(y), -full - 1, full).astype(np.int16 if bits == 16 else np.int32)


def pack(samples: np.ndarray, bits: int) -> bytes:
    """Integers as little-endian WAV data."""
    if bits == 16:
        return samples.astype("<i2").tobytes()
    raw = samples.astype("<i4").reshape(-1, 1).view(np.uint8).reshape(-1, 4)
    return raw[:, :3].tobytes()


def wav_header(rate: int, channels: int, bits: int, frames: int, tag: int = 1) -> bytes:
    align = channels * bits // 8
    size = frames * align
    if size + 36 > 0xFFFFFFFF:
        raise TakeError("too long for a WAV file (4 GB)")
    return b"".join([
        b"RIFF", (36 + size).to_bytes(4, "little"), b"WAVEfmt ", (16).to_bytes(4, "little"),
        tag.to_bytes(2, "little"), channels.to_bytes(2, "little"), rate.to_bytes(4, "little"),
        (rate * align).to_bytes(4, "little"), align.to_bytes(2, "little"), bits.to_bytes(2, "little"),
        b"data", size.to_bytes(4, "little"),
    ])


def fixture_frames(rate: int, seconds: int) -> int:
    return 2 * (round(rate * EDGE_SECONDS) + round(rate * MARKER_SECONDS)) + rate * seconds


def make_fixture(
    out: Path, seconds: int, rate: int = CAPTURE_RATE, bits: int = 16,
    level_db: float = TONE_DBFS, dither_seed: int | None = None,
) -> None:
    """Write the stereo fixture. Generated audio never belongs in the repository."""
    folder = out.resolve().parent
    if any((parent / ".git").exists() for parent in [folder, *folder.parents]):
        raise TakeError("the fixture must be written outside any git repository")
    rng = None if dither_seed is None else np.random.default_rng(dither_seed)
    with open(out, "wb") as f:
        f.write(wav_header(rate, 2, bits, fixture_frames(rate, seconds)))
        for x in fixture_blocks(rate, seconds, level_db):
            q = quantise(x, bits, rng)
            f.write(pack(np.stack([q, q], axis=1), bits))


# --- Reading a take -------------------------------------------------------------------


class Take:
    """Samples in [-1, 1], read a piece at a time so a long take fits in 8 GB."""

    def __init__(self, data: np.ndarray, rate: int, scale: float, lossy: bool = False, packed24: bool = False):
        self._data = data  # (frames, channels), or (frames, channels, 3) bytes when packed24
        self._packed24 = packed24
        self._scale = scale
        self.rate = rate
        self.lossy = lossy
        self.frames = int(data.shape[0])
        self.channels = int(data.shape[1])

    def read(self, start: int, count: int, channel: int) -> np.ndarray:
        piece = self._data[max(start, 0) : max(start + count, 0), channel]
        if self._packed24:
            raw = np.zeros((piece.shape[0], 4), dtype=np.uint8)
            raw[:, 1:] = piece  # in the top three bytes, so the sign is right
            return (raw.view("<i4")[:, 0] >> 8) * self._scale
        return np.asarray(piece, dtype=np.float64) * self._scale

    def same_as_first(self, channel: int) -> bool:
        step = 1 << 22
        return all(
            np.array_equal(self._data[i : i + step, 0], self._data[i : i + step, channel])
            for i in range(0, self.frames, step)
        )


def open_wav(path: Path, lossy: bool = False) -> Take:
    """PCM 16/24/32-bit and float WAV, including one whose header was never finalised."""
    size = path.stat().st_size
    fmt: tuple[int, int, int, int] | None = None
    with open(path, "rb") as f:
        head = f.read(12)
        if head[:4] != b"RIFF" or head[8:12] != b"WAVE":
            raise TakeError("not a WAV file")
        while True:
            chunk = f.read(8)
            if len(chunk) < 8:
                raise TakeError("the WAV file has no audio in it")
            name, length = chunk[:4], int.from_bytes(chunk[4:], "little")
            at = f.tell()
            if name == b"fmt ":
                body = f.read(length)
                tag = int.from_bytes(body[0:2], "little")
                if tag == 0xFFFE and len(body) >= 26:
                    tag = int.from_bytes(body[24:26], "little")
                fmt = (tag, int.from_bytes(body[2:4], "little"), int.from_bytes(body[4:8], "little"),
                       int.from_bytes(body[14:16], "little"))
            if name == b"data":
                break
            f.seek(at + length + (length & 1))
    if fmt is None:
        raise TakeError("the WAV file does not say its format")
    tag, channels, rate, bits = fmt
    available = size - at
    if length == 0 or length > available:
        length = available
    if channels < 1 or rate < 8000:
        raise TakeError(f"unusable WAV format: {channels} channels at {rate} Hz")
    frames = length // (channels * bits // 8) if bits >= 8 else 0
    if frames == 0:
        raise TakeError("the WAV file has no audio in it")
    kinds = {(1, 16): ("<i2", 2.0**-15), (1, 32): ("<i4", 2.0**-31), (3, 32): ("<f4", 1.0), (3, 64): ("<f8", 1.0)}
    if (tag, bits) == (1, 24):
        data = np.memmap(path, np.uint8, "r", at, (frames, channels, 3))
        return Take(data, rate, 2.0**-23, lossy, packed24=True)
    if (tag, bits) not in kinds:
        raise TakeError(f"unsupported WAV format (tag {tag}, {bits} bits)")
    dtype, scale = kinds[(tag, bits)]
    return Take(np.memmap(path, dtype, "r", at, (frames, channels)), rate, scale, lossy)


def convert(path: Path, sample_format: str, scratch: Path) -> Path:
    """Decode with macOS's own tool. It plays nothing and leaves the take alone."""
    out = scratch / "decoded.wav"
    try:
        done = subprocess.run(
            ["/usr/bin/afconvert", "-f", "WAVE", "-d", sample_format, str(path), str(out)],
            capture_output=True, text=True, check=False,
        )
    except FileNotFoundError as error:
        raise TakeError("this file type needs macOS's afconvert") from error
    if done.returncode != 0:
        raise TakeError(f"macOS could not decode the file ({done.stderr.strip() or done.returncode})")
    return out


def open_take(path: Path, scratch: Path) -> Take:
    """`scratch` holds a decoded copy of a FLAC or M4A take while it is analysed."""
    try:
        with open(path, "rb") as f:
            head = f.read(12)
    except OSError as error:
        raise TakeError(error.strerror or "can't open the file") from error
    if head[:4] == b"RIFF":
        return open_wav(path)
    if head[:4] == b"fLaC":
        try:
            import soundfile
        except (ImportError, OSError):
            return open_wav(convert(path, "LEI24", scratch))
        data, rate = soundfile.read(path, dtype="int32", always_2d=True)
        return Take(data, rate, 2.0**-31)
    if head[4:8] == b"ftyp":
        return open_wav(convert(path, "LEF32", scratch), lossy=True)
    raise TakeError("not a WAV, FLAC or M4A file")


# --- What the detector reports --------------------------------------------------------


@dataclass
class Event:
    """One place where the take differs from the tone."""

    kind: str  # lost-or-repeated, silence, replaced, click, crackle | other-sound, level-change
    at_s: float
    length_s: float
    text: str
    phase_step_rad: float | None = None
    samples: int | None = None
    silent_samples: int = 0
    channels: list[int] = field(default_factory=list)

    @property
    def is_glitch(self) -> bool:
        return self.kind not in ("other-sound", "level-change")


@dataclass
class ChannelReport:
    channel: int
    problems: list[str] = field(default_factory=list)
    glitches: list[str] = field(default_factory=list)
    events: list[Event] = field(default_factory=list)
    tone_hz: float | None = None
    level_dbfs: float | None = None
    markers: list[dict[str, float]] = field(default_factory=list)
    marker_to_marker: int | None = None
    expected: int | None = None
    joined_at_s: float | None = None
    blocks: int = 0
    noise_db: float | None = None
    worst_block_db: float | None = None
    worst_phase_step_rad: float | None = None


@dataclass
class Report:
    verdict: int
    headline: str
    lossy: bool
    rate: int
    seconds: float
    reports: list[ChannelReport]
    events: list[Event]

    @property
    def name(self) -> str:
        return VERDICT_NAMES[self.verdict]


def clock(seconds: float) -> str:
    return f"{int(seconds // 60)}:{seconds % 60:06.3f}"


def plural(n: int, word: str, words: str | None = None) -> str:
    return f"{n:,} {word if abs(n) == 1 else (words or word + 's')}"


def decibels(ratio: float) -> float:
    return 20 * math.log10(max(ratio, 1e-12))


def wrap(phase: Any) -> Any:
    return (phase + np.pi) % (2 * np.pi) - np.pi


# --- Measuring ------------------------------------------------------------------------


@dataclass
class ToneProbe:
    loud: int  # windows that hold any signal
    hz: float | None  # the tone's frequency, where a single tone dominates
    buried: bool  # 997 Hz is there, under something else


def probe_tone(take: Take, channel: int) -> ToneProbe:
    """What is playing, from 60 quarter-second looks across the take."""
    size = min(take.rate // 4, take.frames)
    window = np.hanning(size)
    looks = [take.read(int(s), size, channel) for s in np.linspace(0, take.frames - size, 60).astype(int)]
    looks = [x - x.mean() for x in looks]
    levels = np.array([np.sqrt(np.mean(x * x)) for x in looks])
    audible = levels > 3e-5  # above the dither of a silent 16-bit file
    if not audible.any():
        return ToneProbe(0, None, False)
    # The silence around the tone may hold dither, which has no frequency.
    looks = [x for x, level in zip(looks, levels) if level > max(3e-5, 0.1 * float(np.median(levels[audible])))]
    loud, buried, peaks = len(looks), 0, []
    for x in looks:
        power = np.abs(np.fft.rfft(x * window)) ** 2 + 1e-30
        k = int(np.argmax(power[2:-2])) + 2
        if power[k - 2 : k + 3].sum() > 0.5 * power.sum():
            a, b, c = np.log(power[k - 1 : k + 2])
            peaks.append((k + 0.5 * (a - c) / (a - 2 * b + c)) * take.rate / size)
        bin_hz = take.rate / size
        near = power[int(900 / bin_hz) : int(1100 / bin_hz)]
        at_tone = int(TONE_HZ / bin_hz)
        there = power[at_tone - 1 : at_tone + 3].max()
        if near.size and there > 100 * np.median(near) and there > 1e-5 * power.sum():
            buried += 1
    # One window in the middle of a notification must not decide, so: the median.
    hz = float(np.median(peaks)) if peaks and len(peaks) * 2 >= loud else None
    return ToneProbe(loud, hz, buried * 2 >= max(loud, 1))


@dataclass
class Marker:
    start: int
    match: float  # correlation with what was played, 1 when identical
    gain: float
    shift: float = 0.0  # where it lies between two samples, if the audio was resampled


def find_markers(take: Take, channel: int, worst_match: float = 0.5) -> list[Marker]:
    """Every place that resembles a marker, by normalised correlation over the whole take."""
    template = marker(take.rate)
    m = template.size
    energy = float(template @ template)
    size = 1 << 19
    spectrum = np.conj(np.fft.rfft(template, size))
    found: list[Marker] = []
    for start in range(0, max(take.frames - m + 1, 0), size - m + 1):
        x = take.read(start, size, channel)
        usable = x.size - m + 1
        if usable < 1:
            break
        if x.size < size:
            x = np.pad(x, (0, size - x.size))
        dots = np.fft.irfft(np.fft.rfft(x) * spectrum, size)[:usable]
        total = np.concatenate([[0.0], np.cumsum(x * x)])
        local = total[m : m + usable] - total[:usable]
        match = np.where(local > m * 1e-9, dots / np.sqrt(np.maximum(local, 1e-30) * energy), 0.0)
        for i in np.flatnonzero(match > worst_match):
            here = Marker(start + int(i), float(match[i]), float(dots[i]) / energy)
            if found and here.start - found[-1].start < m:
                if here.match > found[-1].match:
                    found[-1] = here
            else:
                found.append(here)
    return [place_between_samples(take, channel, f) for f in found]


def place_between_samples(take: Take, channel: int, found: Marker) -> Marker:
    """At 12 kHz half a sample is an eighth of a cycle and more, enough to make a whole marker look damaged."""
    x = take.read(found.start, round(take.rate * MARKER_SECONDS), channel)
    best = found
    for shift in np.arange(-30, 31) / 50:
        y = marker(take.rate, float(shift))
        dot, energy = float(x @ y), float(y @ y)
        match = dot / math.sqrt(max(float(x @ x), 1e-30) * energy)
        if match > best.match + 1e-9:
            best = Marker(found.start, match, dot / energy, float(shift))
    return best


@dataclass
class Blocks:
    """The least-squares sine in each 10 ms block of the tone."""

    size: int
    starts: np.ndarray
    amplitude: np.ndarray
    phase_error: np.ndarray  # against a tone that began in phase at the first block
    residual_rms: np.ndarray
    residual_peak: np.ndarray


def sine_basis(size: int, rate: int) -> np.ndarray:
    phase = tone_phase(0, size, rate)
    return np.stack([np.cos(phase), np.sin(phase), np.ones(size)])


def fit_blocks(take: Take, channel: int, begin: int, end: int) -> Blocks:
    size = round(take.rate * 0.01)
    whole = max((end - begin) // size, 0)
    starts = begin + size * np.arange(whole, dtype=np.int64)
    if whole and (end - begin) % size:
        # What is left over is read together with the samples before it, not skipped.
        starts = np.append(starts, end - size)
    basis = sine_basis(size, take.rate)
    solve = np.linalg.pinv(basis)
    out = [np.zeros(starts.size) for _ in range(4)]
    per_read = 2000
    for i in range(0, starts.size, per_read):
        part = starts[i : i + per_read]
        x = take.read(int(part[0]), int(part[-1] - part[0]) + size, channel)
        rows = x[(part - part[0])[:, None] + np.arange(size)]
        fit = rows @ solve
        rest = rows - fit @ basis
        here = slice(i, i + part.size)
        out[0][here] = np.hypot(fit[:, 0], fit[:, 1])
        expected = ((TONE_HZ * (part - begin)) % take.rate) * (2 * np.pi / take.rate)
        out[1][here] = wrap(np.arctan2(fit[:, 0], fit[:, 1]) - expected)
        out[2][here] = np.sqrt(np.mean(rest * rest, axis=1))
        out[3][here] = np.abs(rest).max(axis=1)
    return Blocks(size, starts, *out)


def longest_run(mask: np.ndarray) -> int:
    edges = np.flatnonzero(np.diff(np.concatenate([[False], mask, [False]]).astype(np.int8)))
    return int((edges[1::2] - edges[::2]).max()) if edges.size else 0


def samples_for_step(step: float, rate: int) -> int:
    """The fewest samples lost (negative) or added (positive) that explain a phase step."""
    n = np.arange(-rate // 20, rate // 20 + 1)
    miss = np.abs(wrap(-2 * np.pi * TONE_HZ * n / rate - step))
    near = n[miss < 0.02]
    if near.size == 0:
        near = n[[int(np.argmin(miss))]]
    return int(near[np.argmin(np.abs(near))])


# --- Judging --------------------------------------------------------------------------


class ChannelJudge:
    """Judges one channel. The order matters: each step relies on the ones before it."""

    def __init__(self, take: Take, channel: int, seconds: int, rate: int, level_db: float, limits: Limits,
                 joined_late: bool = False):
        self.take, self.channel, self.limits = take, channel, limits
        self.joined_late = joined_late
        self.seconds, self.rate, self.level_db = seconds, rate, level_db
        self.report = ChannelReport(channel + 1)

    def judge(self) -> ChannelReport:
        r, take = self.report, self.take
        if take.rate != self.rate:
            r.problems.append(f"wrong sample rate: the file is {take.rate} Hz, not {self.rate} Hz")
        if not self.recognise_tone():
            return r
        markers = find_markers(take, self.channel)
        r.markers = [{"at_s": m.start / take.rate, "match": round(m.match, 6)} for m in markers]
        region = self.tone_region(markers)
        if region is None:
            return r
        edge = round(self.limits.edge_s * take.rate)
        begin, end = region[0] + edge, region[1] - edge
        blocks = fit_blocks(take, self.channel, begin, end)
        r.blocks = blocks.starts.size
        if r.blocks < 10:
            r.problems.append("too little of the tone was recorded")
            return r
        self.judge_blocks(blocks, markers, begin, end)
        return r

    def recognise_tone(self) -> bool:
        r = self.report
        probe = probe_tone(self.take, self.channel)
        r.tone_hz = probe.hz
        if probe.loud == 0:
            r.problems.append("silent: nothing was recorded")
            return False
        if probe.hz is None or abs(probe.hz / TONE_HZ - 1) > 0.001:
            ratio = (probe.hz or 0) / TONE_HZ
            rates = (44100, 48000, 88200, 96000)
            swaps = [(a, b) for a in rates for b in rates if a != b and abs(ratio / (a / b) - 1) < 0.001]
            if swaps:
                a, b = swaps[0]
                r.problems.append(
                    f"wrong sample rate: the tone is at {probe.hz:.1f} Hz instead of {TONE_HZ} Hz, "
                    f"as when {b} Hz audio is labelled {a} Hz")
            elif probe.buried:
                r.problems.append("another sound runs through the take")
            else:
                r.problems.append("this is not a recording of the fixture")
            return False
        return True

    def tone_region(self, markers: list[Marker]) -> tuple[int, int] | None:
        """Where the tone is. Without both markers, whatever stretch of it was recorded."""
        r, take = self.report, self.take
        m = round(take.rate * MARKER_SECONDS)
        if len(markers) == 2:
            begin, end = markers[0].start + m, markers[1].start
            r.marker_to_marker, r.expected = end - begin, take.rate * self.seconds
            return begin, end
        if len(markers) > 2:
            r.problems.append(f"{len(markers)} markers found: play the fixture once per take, without looping it")
            return None
        around = fit_blocks(take, self.channel, 0, take.frames)
        level = np.median(around.amplitude[around.amplitude > 0.5 * around.amplitude.max()])
        on = np.flatnonzero((around.amplitude > 0.9 * level) & (around.amplitude < 1.1 * level)
                            & (around.residual_rms < 0.1 * level))
        if on.size < 3:
            r.problems.append("both markers are missing")
            return None
        # Inside the outer blocks, which may hold the tone's edge.
        begin, end = int(around.starts[on[0]]) + around.size, int(around.starts[on[-1]])
        if not markers:
            r.problems.append("both markers are missing: the recording started late and stopped early")
        elif markers[0].start < begin:
            r.problems.append("the end marker is missing: the recording stopped before the fixture ended")
            begin = markers[0].start + m
        else:
            end = markers[0].start
            if self.joined_late:
                self.judge_beginning(begin, around.size, float(level))
            else:
                r.problems.append("the start marker is missing: the recording started after the fixture")
        return begin, end

    def judge_beginning(self, begin: int, size: int, level: float) -> None:
        """The tone was playing before the take began, so it must be there, whole, from the start."""
        r = self.report
        r.joined_at_s = begin / self.take.rate
        before = self.take.read(0, max(begin - 2 * size, 0), self.channel)
        if np.any(np.abs(before) > 0.02 * level):
            r.glitches.append(f"the tone is broken in the first {begin / self.take.rate:.2f} s of the take")
        elif r.joined_at_s > 0.5:
            r.problems.append(f"the tone starts only {r.joined_at_s:.1f} s into the take: "
                              "with --joined-late it must be playing before you press Record")

    def judge_blocks(self, b: Blocks, markers: list[Marker], begin: int, end: int) -> None:
        r, limits, rate = self.report, self.limits, self.take.rate
        level = float(np.median(b.amplitude))
        noise = float(np.median(b.residual_rms))
        tone_rms = max(level, 1e-9) / math.sqrt(2)
        r.level_dbfs = decibels(level)
        r.noise_db = decibels(noise / tone_rms)
        r.worst_block_db = decibels(float(b.residual_rms.max()) / tone_rms)

        self.judge_level(level, markers)
        per_sample = max(limits.sample_sigma * noise, limits.sample_floor * level)
        if r.noise_db > limits.noise_floor_db:
            if not r.problems:
                r.problems.append("another sound, or distortion, runs through the whole take")
            return

        steps = wrap(np.diff(b.phase_error))
        drift = float(np.median(steps))  # two clocks a few ppm apart; 0 when they are the same
        steps = wrap(steps - drift)
        r.worst_phase_step_rad = float(np.abs(steps).max())
        r.tone_hz = TONE_HZ + drift * rate / (2 * np.pi * b.size)

        bad = b.residual_rms > tone_rms * 10 ** (limits.block_residual_db / 20)
        bad |= b.residual_peak > per_sample
        bad |= np.abs(b.amplitude / level - 1) > limits.amplitude
        jumps = np.abs(steps) > limits.phase_step_rad
        bad[1:] |= jumps
        bad[:-1] |= jumps

        for first, last in self.groups(bad):
            r.events.append(self.explain(b, bad, first, last, level, per_sample, drift))
        resampled = not self.take.lossy and len(markers) > 0 and all(
            m.match > RESAMPLED_MATCH[0] and (m.match < RESAMPLED_MATCH[1] or m.shift) for m in markers)
        ppm = drift / (2 * np.pi * TONE_HZ * b.size / rate) * 1e6
        other_clock = abs(ppm) > 1 and abs(drift) * b.starts.size > 0.05
        if resampled or other_clock:
            # Marker and tone no longer meet on a sample, and a filter rings there. That is not a gap.
            r.events = [e for e in r.events if min(e.at_s * rate - begin, end - e.at_s * rate) > 0.002 * rate]
        if resampled:
            r.problems.append("the audio was resampled on the way: set the output device to "
                              f"{self.rate} Hz in Audio MIDI Setup")
        if other_clock:
            r.problems.append(f"playback and capture ran on different clocks, {abs(ppm):.1f} ppm apart")
        # A clipped or re-clocked marker has another shape without having a gap.
        if not other_clock and not any(p.startswith("clipped") for p in r.problems):
            self.judge_markers(markers)
        if r.marker_to_marker is not None and r.expected is not None:
            r.expected = round(r.expected / (1 + ppm / 1e6)) if other_clock else r.expected
            self.judge_count(tolerance=2 if resampled or other_clock else limits.count_tolerance)

    def judge_level(self, level: float, markers: list[Marker]) -> None:
        r, limits = self.report, self.limits
        off = decibels(level) - self.level_db
        # The markers are at full scale and the tone is not, so whatever cuts peaks cuts them more.
        if len(markers) == 2 and all(decibels(m.gain) < off - limits.level_db for m in markers):
            r.problems.append(f"clipped: the markers lost {off - decibels(markers[0].gain):.1f} dB more than the tone")
        elif off > limits.level_db:
            r.problems.append(f"clipped: recorded {off:.1f} dB louder than the fixture, whose markers are at full scale")
        elif off < -limits.level_db:
            r.problems.append(f"attenuated: recorded {-off:.1f} dB quieter than the fixture")

    @staticmethod
    def groups(bad: np.ndarray, bridge: int = 5) -> list[tuple[int, int]]:
        """Runs of bad blocks; up to `bridge` good ones inside a run don't split it."""
        out: list[tuple[int, int]] = []
        for i in np.flatnonzero(bad):
            if out and i - out[-1][1] <= bridge:
                out[-1] = (out[-1][0], int(i))
            else:
                out.append((int(i), int(i)))
        return out

    def explain(
        self, b: Blocks, bad: np.ndarray, first: int, last: int, level: float, per_sample: float, drift: float,
    ) -> Event:
        """Name one event by comparing it with the tone as it was just before (or after) it."""
        rate, limits = self.take.rate, self.limits
        good = np.flatnonzero(~bad)
        before, after = good[good < first][-5:], good[good > last][:5]

        def phase_near(index: np.ndarray) -> float:
            flat = wrap(b.phase_error[index] - drift * index)
            return float(flat[0] + np.median(wrap(flat - flat[0])))

        step = float(wrap(phase_near(after) - phase_near(before))) if before.size and after.size else None
        side = before if before.size else after
        phase = phase_near(side) if side.size else 0.0

        start = int(b.starts[first])
        size = int(b.starts[last]) + b.size - start
        x = self.take.read(start, size, self.channel)
        expected = phase + drift * first + tone_phase(start - int(b.starts[0]), size, rate)
        rest = x - level * np.sin(expected)
        wrong = np.abs(rest) > per_sample
        where = np.flatnonzero(wrong)
        lo, hi = (int(where[0]), int(where[-1]) + 1) if where.size else (0, size)
        at, length = (start + lo) / rate, (hi - lo) / rate
        quiet = longest_run(np.abs(x) < 0.02 * level)

        if step is not None and abs(step) > limits.phase_step_rad:
            n = samples_for_step(step, rate)
            return Event("lost-or-repeated", at, 0.0, self.shift_text(n, quiet, "at least "), step, n, quiet)
        # Two sounds cancel for a few samples now and then, so in a long event a gap must be longer.
        if quiet >= (4 if length < limits.shortest_sound_s else rate // 1000):
            return Event("silence", at, quiet / rate, f"{plural(quiet, 'silent sample')}", step, quiet, quiet)
        if length <= limits.longest_click_s:
            return Event("click", at, length, f"a click, {plural(hi - lo, 'wrong sample')}", step, hi - lo)

        # One steady sine from end to end: the tone is there, but moved or at another level.
        inner = x[lo + 2 : hi - 2]
        basis = sine_basis(inner.size, rate)
        fit = np.linalg.lstsq(basis.T, inner, rcond=None)[0]
        left = float(np.sqrt(np.mean((inner - fit @ basis) ** 2)))
        moved = wrap(math.atan2(fit[0], fit[1]) - (float(expected[lo + 2])))
        if left < 0.02 * level:
            if abs(moved) > limits.phase_step_rad:
                return Event("replaced", at, length, f"{plural(hi - lo, 'sample')} replaced by another part of the tone",
                             step, hi - lo)
            change = math.hypot(fit[0], fit[1]) / level
            if abs(change - 1) > limits.amplitude / 2:
                return Event("level-change", at, length,
                             f"the level changed by {decibels(change):+.1f} dB for {length:.2f} s", step)
        dense = float(np.mean(wrong[lo:hi])) if hi > lo else 0.0
        underneath = float(np.mean(x[lo:hi] * np.sin(expected[lo:hi]))) * 2 / level
        if length >= limits.shortest_sound_s and dense > 0.3 and 0.5 < underneath < 1.5:
            return Event("other-sound", at, length, f"another sound for {length:.2f} s", step)
        return Event("crackle", at, length, f"{length * 1000:.0f} ms of crackle", step, hi - lo)

    @staticmethod
    def shift_text(n: int, quiet: int, hedge: str = "") -> str:
        """The phase alone gives a size modulo whole cycles of the tone, hence the hedge."""
        return (f"{hedge}{plural(abs(n), 'sample')} {'lost' if n < 0 else 'too many'}"
                + (f", with {plural(quiet, 'silent sample')}" if quiet >= 4 else ""))

    def judge_markers(self, markers: list[Marker]) -> None:
        for m in markers:
            if m.match < self.limits.marker_match:
                self.report.glitches.append(
                    f"the marker at {clock(m.start / self.take.rate)} is damaged ({m.match:.3f} of 1)")

    def judge_count(self, tolerance: int) -> None:
        r, rate = self.report, self.take.rate
        assert r.marker_to_marker is not None and r.expected is not None
        off = r.marker_to_marker - r.expected
        if abs(off) <= tolerance:
            return
        counted = f"{r.marker_to_marker:,} samples between the markers instead of {r.expected:,}"
        change = f"{plural(abs(off), 'sample')} {'too many' if off > 0 else 'missing'}"
        shifts = [e for e in r.events if e.kind == "lost-or-repeated"]
        if len(shifts) == 1:
            # The count gives the size that the phase leaves open, if the two agree.
            e = shifts[0]
            if abs(wrap(-2 * np.pi * TONE_HZ * off / rate - (e.phase_step_rad or 0))) < 0.02:
                e.samples, e.text = off, self.shift_text(off, e.silent_samples)
        if any(e.is_glitch for e in r.events) or r.glitches:
            r.glitches.append(f"{change}: {counted}")
            return
        if off % rate == 0:
            r.problems.append(
                f"{r.marker_to_marker // rate} s between the markers, not {self.seconds} s: pass --minutes or --seconds if the "
                "fixture was that long; otherwise whole seconds were lost")
        else:
            r.glitches.append(f"{change}: {counted}")


def merge_events(reports: Sequence[ChannelReport]) -> list[Event]:
    """The same event in both channels is one event."""
    out: list[Event] = []
    for r in reports:
        for e in r.events:
            twin = next((o for o in out if o.kind == e.kind and abs(o.at_s - e.at_s) < 0.02), None)
            if twin is None:
                out.append(Event(**{**asdict(e), "channels": [r.channel]}))
            else:
                twin.channels.append(r.channel)
    return sorted(out, key=lambda e: e.at_s)


def judge(
    take: Take, seconds: int, rate: int | None = None, level_db: float = TONE_DBFS, limits: Limits | None = None,
    joined_late: bool = False,
) -> Report:
    """The verdict on a take of a `seconds`-long fixture.

    `joined_late` says the take was started on purpose while the fixture was
    already playing, so its start marker is missing and its count unknown.
    """
    limits = limits or (LOSSY_LIMITS if take.lossy else Limits())
    rate = rate or (M4A_RATE if take.lossy else CAPTURE_RATE)
    reports = [ChannelJudge(take, 0, seconds, rate, level_db, limits, joined_late).judge()]
    for channel in range(1, take.channels):
        if not take.same_as_first(channel):
            reports.append(ChannelJudge(take, channel, seconds, rate, level_db, limits, joined_late).judge())

    events = merge_events(reports)
    glitches = [e for e in events if e.is_glitch]
    sounds = [e for e in events if not e.is_glitch]
    said = list(dict.fromkeys(g for r in reports for g in r.glitches))
    problems: list[str] = []
    for r in reports:
        for p in r.problems:
            text = p if len(reports) == 1 or all(p in o.problems for o in reports) else f"channel {r.channel}: {p}"
            if text not in problems:
                problems.append(text)
    if sounds:
        problems.append(f"{sounds[0].text} at {clock(sounds[0].at_s)}"
                        + (f", and {len(sounds) - 1} more" if len(sounds) > 1 else ""))

    first = reports[0]
    if glitches or said:
        verdict = GLITCH
        parts = []
        if glitches:
            parts.append(f"{plural(len(glitches), 'discontinuity', 'discontinuities')}, the first at "
                         f"{clock(glitches[0].at_s)}: {glitches[0].text}")
        headline = "; ".join(parts + said[:2])
    elif problems:
        verdict = INVALID
        headline = "; ".join(problems[:2]) + ". This take says nothing about glitches"
    elif take.lossy:
        verdict = LIMITED
        headline = "the tone is continuous as far as an M4A can show; only a WAV or FLAC take is proof"
    else:
        verdict = CLEAN
        worst = f"worst block {max(r.worst_block_db or -240 for r in reports):.0f} dB"
        if first.marker_to_marker is None:
            headline = (f"no discontinuity from {clock(first.joined_at_s or 0)} to the end marker, {worst}; "
                        "without the start marker the samples can't be counted")
        else:
            headline = (f"no discontinuity in {seconds} s, {first.marker_to_marker:,} samples between the markers "
                        f"(exact), {worst}")
    return Report(verdict, headline, take.lossy, take.rate, take.frames / take.rate, reports, events)


# --- Command line ---------------------------------------------------------------------


def as_json(report: Report, path: Path, seconds: int, limits: Limits) -> dict[str, Any]:
    """Names the file but not its folder: evidence from another person's Mac travels."""
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for piece in iter(lambda: f.read(1 << 22), b""):
            digest.update(piece)
    return {
        "detector_version": VERSION, "file": path.name, "sha256": digest.hexdigest(),
        "verdict": report.name, "exit_status": report.verdict, "headline": report.headline,
        "lossy": report.lossy, "rate": report.rate, "take_seconds": round(report.seconds, 3),
        "fixture_seconds": seconds, "discontinuities": sum(e.is_glitch for e in report.events),
        "events": [asdict(e) for e in report.events[:1000]],
        "channels": [{k: v for k, v in asdict(r).items() if k != "events"} for r in report.reports],
        "limits": asdict(limits),
    }


def describe(report: Report, name: str) -> str:
    lines = [f"{report.name}  {name}: {report.headline}."]
    for e in report.events[:20]:
        where = "" if len(e.channels) == len(report.reports) else f" (channel {e.channels[0]})"
        lines.append(f"  {clock(e.at_s)}  {e.text}{where}")
    if len(report.events) > 20:
        lines.append(f"  ... and {len(report.events) - 20} more, in the JSON file")
    for r in report.reports:
        if r.noise_db is not None:
            lines.append(f"  channel {r.channel}: tone {r.level_dbfs:.2f} dBFS, noise {r.noise_db:.0f} dB below it, "
                         f"largest phase step {r.worst_phase_step_rad or 0:.5f} rad".replace("noise -", "noise "))
    if report.lossy:
        lines.append("  An M4A take shows a lost, repeated or silent stretch, but not a change of a few samples' value.")
    return "\n".join(lines)


def parse(argv: Sequence[str] | None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Decide whether a recording of the 997 Hz fixture has a glitch in it.",
                                epilog="Exit status: 0 clean, 1 glitch, 2 error, 3 invalid take, 4 M4A without a visible glitch.")
    p.add_argument("take", nargs="?", type=Path, help="the recording (WAV, FLAC or M4A)")
    p.add_argument("--make-fixture", type=Path, metavar="OUT.wav", help="write the test sound instead")
    p.add_argument("--self-test", action="store_true",
                   help="prove the detector sees every kind of fault, and none in clean audio; with a clean take, "
                        "damage copies of that take too")
    p.add_argument("--full", action="store_true", help="with --self-test: more seeds, and the detection limits")
    length = p.add_mutually_exclusive_group()
    length.add_argument("--minutes", type=int, help="the fixture's length [10]")
    length.add_argument("--seconds", type=int, help="the same, in seconds")
    p.add_argument("--rate", type=int, help="sample rate [48000; 44100 for an M4A take]")
    p.add_argument("--bits", type=int, choices=(16, 24), default=16, help="the fixture's bit depth [16]")
    p.add_argument("--dither", type=int, metavar="SEED", help="add dither to the fixture")
    p.add_argument("--level", type=float, default=TONE_DBFS, metavar="DBFS", help="the tone's peak level [-12]")
    p.add_argument("--joined-late", action="store_true",
                   help="the recording was started on purpose while the fixture was already playing")
    p.add_argument("--json", type=Path, metavar="FILE", help="where to write the numbers [beside the take]")
    args = p.parse_args(argv)
    if args.seconds is None:
        args.seconds = 60 * (args.minutes if args.minutes is not None else 10)
    if args.seconds < 1:
        p.error("the fixture must be at least 1 second long")
    if not (args.take or args.make_fixture or args.self_test):
        p.error("give a recording, --make-fixture or --self-test")
    return args


def main(argv: Sequence[str] | None = None) -> int:
    args = parse(argv)
    try:
        if args.make_fixture:
            rate = args.rate or CAPTURE_RATE
            make_fixture(args.make_fixture, args.seconds, rate, args.bits, args.level, args.dither)
            print(f"Fixture: {args.make_fixture} ({args.seconds} s of tone, {rate} Hz, {args.bits}-bit)")
            return 0
        if args.self_test:
            from detect_discontinuity_selftest import run

            return run(args.take, args.seconds, args.full)
        with tempfile.TemporaryDirectory(prefix="continuity-") as scratch:
            take = open_take(args.take, Path(scratch))
            report = judge(take, args.seconds, args.rate, args.level, joined_late=args.joined_late)
            print(describe(report, args.take.name))
            out = args.json or args.take.with_name(args.take.name + ".continuity.json")
            numbers = as_json(report, args.take, args.seconds, LOSSY_LIMITS if take.lossy else Limits())
            try:
                out.write_text(json.dumps(numbers, indent=2, default=float) + "\n")
                print(f"  numbers: {out}")
            except OSError as error:
                # The verdict stands; losing its paperwork must not change the exit status.
                print(f"  the JSON file could not be written ({error.strerror})", file=sys.stderr)
            return report.verdict
    except TakeError as error:
        print(f"ERROR  {error}", file=sys.stderr)
        return ERROR


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:  # Python would exit with 1, which here means GLITCH
        traceback.print_exc()
        sys.exit(ERROR)
