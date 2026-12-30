# stems-spike (BL-189a2)

A command-line tool that measures the converted HTDemucs model (from BL-189a1) the way the app would
run it: in a Swift process with the app's concurrency settings, through Core ML, at the engine's
quality of service. One command runs every measurement and writes a JSON file and a Markdown report.

It is a SwiftPM package of its own, outside `HomeRec.xcodeproj`, so it never touches the app's targets,
configurations or CI. It copies (does not import) five DSP files from the app (`Sources/StemsSpike/Copied/`),
and it drives the model directly with Core ML over synthetic, music-like audio. Nothing here is audio or
weights; the model is passed in on the command line and never belongs in git.

**The binding run is on an 8 GB M1.** Any other Mac gives information only, and the report says so at the
top and in every gate row.

## What it measures

| Spec item | Measurement |
|---|---|
| G7 | `MLModel.compileModel(at:)`, then the first load and first prediction in a fresh process; 5 loads of fresh copies of the compiled model (new path each time); 10 loads of the same path (warm cache). Use `--after-reboot` on a freshly restarted Mac for the cold-start figure. |
| G6, R-PAUSE | Warm latency of one prediction (200, after 3 discarded); **sustained** latency p50/p95/p99 from 10 minutes of back-to-back predictions run straight after the 60-minute run, so the GPU is already hot; p99 of a warm-cache load plus the first prediction; whether a running async prediction returns when its `Task` is cancelled. |
| G5 | RTF over a 5-minute and a 60-minute synthetic track, per 5-minute window; the gate reads the second half of the 60-minute run. |
| G8 | Peak `phys_footprint` (the kernel's ledger peak, a 100 ms sampler and `/usr/bin/time -l` as a cross-check) of the 5- and 60-minute runs, each in its own process; the slope after the first 2 audio minutes. |
| G4 | 200 segments hashed (SHA-256 of both outputs) in order, again in a shuffled order in the same process, and again in a fresh process; any segment that differs is re-checked by SNR. GPU-vs-CPU stem SNR over 10 segments. |
| #15 | Clip incidence in the separated stems for a normal mix and a loud (tanh-limited) master. |
| — | A `.cpuOnly` row (latency, 5-minute RTF) and a repeat of the warm latency at the other QoS. |

### Definitions

- **RTF_net** = Σ prediction wall time ÷ audio time. **RTF_total** adds what the engine does around each
  prediction: window fill and normalisation, STFT, iSTFT of each source plus the time branch, overlap-add and
  de-normalisation. It excludes synthesising the test audio (the app reads a file instead) and excludes file
  I/O and resampling (BL-189a5).
- **Sustained** latency: predictions after the first whole minute from which every minute's median stays within
  ±3 % of the median of the last three minutes. The run counts as soaked if that stretch lasts ≥ 3 minutes
  and the soak ≥ 5. If it never settles, the second half of the soak is used, and the report says so.
- **Cancellation**: `Task { try await model.prediction(from:options:) }` is cancelled before it starts and at
  10, 50 and 90 % of the warm median (timed from the moment the task called Core ML), 20 trials each, followed
  by one uncancelled prediction. A prediction honours cancellation only if it returns well before it would
  have finished; throwing `CancellationError` is not enough (Core ML can throw it after doing all the work).
  The next prediction's latency shows whether the GPU was still busy.
- **Determinism**: a *gross mismatch* is a run-to-run stem SNR < 40 dB or a per-source energy difference > 1 %.
- **Percentiles** are nearest-rank, so p99 is always an observed value; with fewer than 100 samples it is the
  maximum. Every figure in the report states its sample count.

### Things worth knowing

- **Quality of service matters.** Every measurement runs in a child process at one explicit QoS (`--qos`,
  default `utility`, the engine's QoS per ruling #7). An early version ran some phases at an unspecified QoS
  and measured the CPU path 2× slower there.
- `autoreleasepool` cannot contain an `await`, so it wraps the synchronous part after each prediction (reading
  the result). Outputs go straight into preallocated buffers (`outputBackings`); the report's "Copies" column
  shows how often Core ML ignored them (expected 0). A control run with both switched off shows whether the
  flatness metric can fail.
- The footprint sampler proves itself: it must see a 500 MB allocation as 500 ± 30 MB (`stems-spike selftest`).
  The slope metric proves itself too: a run that deliberately keeps 4 MB per segment must report about
  41 MB per audio minute (± 20 %).
- Core ML checks `Task` cancellation before it starts a prediction, but on the M4 Max a prediction already
  running finishes and only then throws `CancellationError`. The cancel is fired from a strict, zero-leeway
  timer on a user-interactive queue: a `Task.sleep` at utility QoS overshot short offsets by tens of
  milliseconds.
- Results are written after every phase, and a copy always goes to
  `$TMPDIR/stems-spike-results-<run folder>/` first, so a failed write to the results folder loses nothing.

## Build and run on this Mac

```sh
cd tools/stems/StemsSpike
swift build -c release
./.build/release/stems-spike run --model "<repo>/.claude/stems/models/htdemucs-v1.mlpackage"
```

Results go to `<model folder>/../a2-results/<date>-<hw.model>-<variant>/` (for the layout above,
`.claude/stems/a2-results/…`, which is git-ignored), or to `--out <dir>`. The full run takes about 20 minutes
on an M4 Max and about an hour on an 8 GB M1. `--quick` runs every phase briefly (about 2 minutes) to check
the tool. `./.build/release/stems-spike help` lists every option.

## The binding run on a borrowed 8 GB M1

1. **Make the kit** on your Mac (it builds the tool and copies the model next to it, outside the repo):

   ```sh
   tools/stems/StemsSpike/make-kit.sh "<repo>/.claude/stems/models/htdemucs-v1.mlpackage" ~/Desktop/stems-spike-kit
   ```

   The kit is about 280 MB: `stems-spike`, `models/htdemucs-v1.mlpackage`, `models/htdemucs-v1.convert.json`
   (lets the report confirm the package is the one a1 checked), `RUN.txt`, and `glitch/`: the glitch detector
   with its test sound (BL-189a4, `tools/stems/python/README.md`). `make-kit.sh --detector-only [kit folder]`
   makes `glitch/` alone, with no weights. The model weights are
   research-only: the kit is for the measurement machine only, and should be deleted from it afterwards.
2. **Copy the kit** with a USB drive or `scp`. Files received through AirDrop, Messages or a browser are
   quarantined, and macOS will refuse to run the tool; if that happens, clear the flag on the kit folder only
   (`xattr -dr com.apple.quarantine stems-spike-kit`). The M1 needs macOS 15 or later and nothing else
   installed (no Xcode).
3. **Prepare the M1:** power adapter plugged in, Low Power Mode off, every other app quit, lid open. Restart
   it, log in and wait two minutes, so the cold-start figure (G7) really follows a reboot.
4. **Run** in Terminal, in the kit folder:

   ```sh
   caffeinate -i ./stems-spike run --model models/htdemucs-v1.mlpackage --after-reboot | tee run.log
   ```

   `caffeinate -i` stops the Mac idle-sleeping during the hour. Budget 90 minutes and don't use the Mac
   meanwhile. Progress lines are timestamped; a phase that fails is recorded and the run carries on. To repeat
   only some phases later, add `--only soak,cancel` (the keys are listed by `./stems-spike help`).
5. **Send back** the results folder printed at the end (`a2-results/<date>-<hw.model>-htdemucs-v1/`:
   `results.json`, `REPORT.md`, `determinism-pass1.json`) and `run.log`. They hold timings, hashes and machine
   facts only; no audio, no model.

The report decides itself whether the machine is binding (an M1 with 8 GB). On that machine the gate column
reads PASS or FAIL; anywhere else it reads "Would be (non-binding)".

## One recording, or another model

```sh
./.build/release/stems-spike separate --model <mlpackage or mlmodelc> --in <wav, flac or m4a> --out <folder>
```

writes `drums.wav`, `bass.wav`, `other.wav`, `vocals.wav`, `mix.wav` (what the model was given, 44.1 kHz) and
`separate.json`. It takes HTDemucs or SC-Former packages (BL-189a7): the segment, overlap, spectrogram and
level come from the package's metadata, and `--overlap` and `--target-rms` replace them.
`--target-rms` also turns the app's level rule (`MusicLevel`) off: the whole track is brought to that level.

## Files

- `Sources/StemsSpike/main.swift`: commands and options.
- `Run.swift`: the run, phase by phase; `Children.swift`: the child processes; `Report.swift`: REPORT.md.
- `SegmentModel.swift`: the model, its preallocated buffers and one prediction (the shape of the app's
  `CoreMLSegmentRunner`); `Pipeline.swift`: a whole track through the model; `Measurements.swift`: latency,
  soak, cancellation, determinism, GPU-vs-CPU.
- `ModelGeometry.swift`: what differs between models, read from the package; `Separate.swift`: the `separate`
  command.
- `Footprint.swift`, `Machine.swift`, `SyntheticMusic.swift`, `Stats.swift`.
- `Copied/`: `HTDemucsSpectrogram`, `SCFormerSpectrogram`, `SpectrogramConfig`, `SegmentPlan`, `MusicLevel`, verbatim from the app.
- `make-kit.sh`: the kit for another Mac.
