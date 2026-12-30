# Running Stems in a Debug build

Stem separation is not shipped: `StemsFeature.isShipping` is `false`, and a
Release build contains no way to turn it on. A Debug build can run it from three
launch arguments; a fourth offers an example model, below. It then shows the
Stems row of the ••• menu with its small window, the Stems panel in Settings, and
the line under a recording.

| Argument | Value |
|---|---|
| `-HomeRecStemsDevEnabled` | `YES` builds the feature for this launch |
| `-HomeRecStemsDevArchivePath` | absolute path of a converted model, an `.aar` from `tools/stems/python/convert.py` |
| `-HomeRecStemsDevArchiveSHA256` | its SHA-256, from `shasum -a 256` |

With all three, the app installs the model if it is not installed yet, turns
Stems on for that launch, and splits every system-audio or app take of 10 s or
more after you stop it. The stems go in a folder beside the take.

With only the first, Stems follows the choice made in Settings or in the •••
menu. No model is offered for download yet, so neither has that choice until a
model is installed, as by an earlier run with all three. Without one nothing of
Stems shows, and no take is split.

## Run it

Quit any Debug copy first. `open` on a running app only brings it forward, and
the arguments are lost.

```bash
xcodebuild build -project HomeRec/HomeRec.xcodeproj -scheme HomeRec \
  -configuration Debug -destination 'platform=macOS' -derivedDataPath /tmp/homerec-debug

MODEL="/absolute/path/to/model.aar"
open /tmp/homerec-debug/Build/Products/Debug/HomeRec.app --args \
  -HomeRecStemsDevEnabled YES \
  -HomeRecStemsDevArchivePath "$MODEL" \
  -HomeRecStemsDevArchiveSHA256 "$(shasum -a 256 "$MODEL" | cut -d' ' -f1)"
```

The Debug app is "Home Rec Debug", with a Screen Recording grant of its own.
macOS may also ask for access to the folder the model or your recordings are in.

Only one running copy at a time works one data folder's takes. A second one
records as usual, but does nothing with Stems until the first has quit, and logs
that it is waiting. Each example mode has a folder and a lock of its own, so an
example copy does not wait for a normal one, nor the other way round.

Keep the arguments on the command line. Written with `defaults write`, they
would apply to every later launch, test runs included.

## Try the download without a hosted model

`-HomeRecStemsDevExampleMode` offers "Example model", 48 MB, so the terms, the
Download button and each way a download can end can be seen. Nothing is
downloaded and no request is made. One command builds the app and starts it,
beginning with Stems off and no model:

```bash
scripts/stems/try-example.sh slow      # or fail, or missing
```

It stops if Home Rec Debug is running, or on an Intel Mac, and `--dry-run` prints what it would do.
To reach the terms, choose Split into Stems → "New Recordings…" in the ••• menu,
or press "Set up…" in Settings, in the main window.

| Value | What the download does |
|---|---|
| `slow` | takes about 40 s, then installs the archive named by the two archive arguments |
| `fail` | gets a quarter of the way and fails |
| `missing` | fails at once, as for a file taken off the host: "Model not available" |

With this argument the app does not install the archive by itself and does not
turn Stems on: press "Agree and Download 48 MB". The terms link opens
`example.com` in your browser.

The long form, for another archive or a build of your own. Build first, from the
repository's folder:

```bash
xcodebuild build -project HomeRec/HomeRec.xcodeproj -scheme HomeRec \
  -configuration Debug -destination 'platform=macOS' -derivedDataPath /tmp/homerec-debug
```

The `slow` mode needs an archive. For trying the steps, use the stand-in in the
repository. It writes four files per recording, but it is not a real
separation. For real stems, set `MODEL` to a converted model from
`tools/stems/python/convert.py` instead.

```bash
MODEL="$PWD/HomeRec/HomeRecTests/Fixtures/Stems/standin-gains.aar"
```

`slow`. Quit the app first:

```bash
open /tmp/homerec-debug/Build/Products/Debug/HomeRec.app --args \
  -HomeRecStemsDevEnabled YES \
  -HomeRecStemsDevExampleMode slow \
  -HomeRecStemsDevArchivePath "$MODEL" \
  -HomeRecStemsDevArchiveSHA256 "$(shasum -a 256 "$MODEL" | cut -d' ' -f1)"
```

`fail`. Quit the app first:

```bash
open /tmp/homerec-debug/Build/Products/Debug/HomeRec.app --args \
  -HomeRecStemsDevEnabled YES \
  -HomeRecStemsDevExampleMode fail
```

`missing`. Quit the app first:

```bash
open /tmp/homerec-debug/Build/Products/Debug/HomeRec.app --args \
  -HomeRecStemsDevEnabled YES \
  -HomeRecStemsDevExampleMode missing
```

For a recording to be split it must be 10 seconds or longer, taken from system
audio or an app (not the microphone), with the Mac on mains power.

A `slow` run that finished leaves its model installed, so the terms are not
asked again, also when you run `slow` with another archive: the old model
stays. To see the terms again, or to change the archive, quit the app and delete
that mode's folder, as the script does. It holds the model and the queue, and no
recordings:

```bash
rm -r ~/Library/Application\ Support/Home\ Rec\ Debug/Example/slow
```

Each mode keeps its Off or On choice, its model and its queue apart from the
others and from your own, under `Example/<mode>` in the Debug data folder. An
example run changes none of yours.

## Watch it

```bash
log stream --predicate 'subsystem == "com.mdebritto.homerec" AND category == "stems"'
```

Lines starting with `dev session:` say in plain words what the model and each
job are doing. The others (`model.install`, `stems.start`, `stems.done` …) are
the feature's own events; `stems.done` carries the time taken, its ratio to
the take's length and `runs=`, which is 2 when the take was too loud and had to
be split again, and `reason=` on a `fail` line says what went wrong. No line
names a file.

A job starts 10 s after launch or 5 s after a take at the earliest, and waits
while the Mac is on battery, in Low Power Mode, hot or short of memory.

## Undo it

Launch without the arguments, and Stems is gone. What is left on disk is the
installed model and the queue, and the `Example` folder if you used it:

```bash
rm -rf ~/Library/Application\ Support/Home\ Rec\ Debug/Models \
      ~/Library/Application\ Support/Home\ Rec\ Debug/Stems \
      ~/Library/Application\ Support/Home\ Rec\ Debug/Example
```

A job cut off by quitting can leave a hidden `.homerec-stems-…` folder beside
its take. The next launch with Stems on removes it once it is ten minutes old.
