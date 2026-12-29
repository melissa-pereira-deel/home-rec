# Running Stems in a Debug build

Stem separation is not shipped: `StemsFeature.isShipping` is `false`, and a
Release build contains no way to turn it on. A Debug build can run it from three
launch arguments (a fourth offers an example model, below), and shows its Settings section and the line under a recording.

| Argument | Value |
|---|---|
| `-HomeRecStemsDevEnabled` | `YES` builds the feature for this launch |
| `-HomeRecStemsDevArchivePath` | absolute path of a converted model, an `.aar` from `tools/stems/python/convert.py` |
| `-HomeRecStemsDevArchiveSHA256` | its SHA-256, from `shasum -a 256` |

With all three, the app installs the model if it is not installed yet, turns
Stems on for that launch, and splits every system-audio or app take of 10 s or
more after you stop it. The stems go in a folder beside the take.

With only the first, Stems follows the choice made in Settings. No model is
offered for download yet, so there is no choice to make and no take is split.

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

Only one running copy splits takes. A second one records as usual, but does
nothing with Stems until the first has quit, and logs that it is waiting.

Keep the arguments on the command line. Written with `defaults write`, they
would apply to every later launch, test runs included.

## Try the download without a hosted model

`-HomeRecStemsDevExampleMode` offers a 48 MB example model in Settings (press
On), so the terms, the Download button and each way a download can end can be seen. Nothing
is downloaded and no request is made.

| Value | What the download does |
|---|---|
| `slow` | takes about 40 s, then installs the archive named by the two arguments above |
| `fail` | gets a quarter of the way and fails |
| `missing` | fails at once, as for a file taken off the host |

Pass it with `-HomeRecStemsDevEnabled YES`. `slow` needs the archive and its
SHA-256. With this argument the app does not install the archive by itself and
does not turn Stems on: press Download. The terms link opens `example.com` in your
browser.

```bash
open /tmp/homerec-debug/Build/Products/Debug/HomeRec.app --args \
  -HomeRecStemsDevEnabled YES \
  -HomeRecStemsDevExampleMode slow \
  -HomeRecStemsDevArchivePath "$MODEL" \
  -HomeRecStemsDevArchiveSHA256 "$(shasum -a 256 "$MODEL" | cut -d' ' -f1)"
```

Each mode keeps its model and queue in `Example/<mode>` inside the Debug data
folder, apart from your own. After a `slow` run the model stays installed; to
see the terms again, delete that folder:

```bash
rm -r ~/Library/Application\ Support/Home\ Rec\ Debug/Example
```

The Stems choice itself is the Debug app's one preference. An example session
that finds no model turns it Off.

## Watch it

```bash
log stream --predicate 'subsystem == "com.mdebritto.homerec" AND category == "stems"'
```

Lines starting with `dev session:` say in plain words what the model and each
job are doing. The others (`model.install`, `stems.start`, `stems.done` …) are
the feature's own events; `stems.done` carries the time taken and its ratio to
the take's length, and `reason=` on a `fail` line says what went wrong. No line
names a file.

A job starts 10 s after launch or 5 s after a take at the earliest, and waits
while the Mac is on battery, in Low Power Mode, hot or short of memory.

## Undo it

Launch without the arguments, and Stems is gone. What is left on disk is the
installed model and the queue:

```bash
rm -r ~/Library/Application\ Support/Home\ Rec\ Debug/Models \
      ~/Library/Application\ Support/Home\ Rec\ Debug/Stems
```

A job cut off by quitting can leave a hidden `.homerec-stems-…` folder beside
its take. The next launch with Stems on removes it once it is ten minutes old.
