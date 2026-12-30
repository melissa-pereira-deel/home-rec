# Manual acceptance checklist

The automated suite is **blind to TCC, AppKit lifecycle, and window
choreography** by construction. It has passed while a shipped feature was broken
more than once. These checks are the part no test can do — run them before
tagging a release and record the result in the PR.

> **The boxes below stay empty.** This file is the template for *every* release,
> not a record of any one of them. A ticked box here would make the next release
> start out looking half-done, which is the same "it passed once, so it passes"
> failure this file exists to prevent. Results go in the **Run log** at the
> bottom, dated and tied to a version.

## Every release

```bash
scripts/check-docs.sh          # run after recording the acceptance evidence
```

```bash
xcodebuild -project HomeRec/HomeRec.xcodeproj -scheme HomeRec \
  -configuration Debug CODE_SIGNING_ALLOWED=NO build
```

Strict concurrency is **not** optional polish: the app target sets
`SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, so an unannotated type is
main-actor isolated whether or not its work happens there, and that entire class
of bug is invisible to an ordinary warning-free build.

`SWIFT_STRICT_CONCURRENCY = complete` is set in all six build configurations, so
the ordinary build above *is* the check.

**This replaced counting Swift 6 errors, which could not work.** The old gate
built with `SWIFT_VERSION=6` and compared an error count against the previous
release. A Swift 6 build stops at the first failing batch, so later files were
never type-checked: the count was a floor, the same tree reported 1 on four
builds and 2 on a fifth with nothing touching either file, and "has not grown"
was unevaluable from a single build — as the run log below records three
separate times. Measured as warnings, nothing stops the build, so one run
enumerates the whole set, and "has not grown" becomes a real comparison.

### ⚠️ The number is toolchain-specific. Read it from CI, never from a local build.

This is not a caveat, it is the thing that will mislead you. A newer Xcode
reports *far fewer* warnings on identical source, because concurrency inference
changed between releases — a global-actor-isolated closure became `Sendable`,
immutable statics stopped needing annotation, and so on.

Measured on the same commit: **Xcode 26.x / Swift 6.3 reported 0 warnings while
Xcode 16.4 / Swift 6.1.2 reported 31.** A clean local build therefore means
nothing on its own, and `isolated deinit` (SE-0371) compiles on 6.2+ and is a
**hard error** on 6.1.2, where it still needs
`-enable-experimental-feature IsolatedDeinit`. That mistake failed both CI jobs
once already.

**So the toolchain is now pinned rather than inherited.**
`.github/workflows/ci.yml` sets `DEVELOPER_DIR` at the workflow level to
**Xcode 26.4.1 on the `macos-26` runner**, the same version development uses —
and both jobs read
that one setting. Before this, the workflow ran `xcode-select -s
/Applications/Xcode.app`, which takes the *image default*: 16.4, never chosen by
anyone, and liable to move whenever GitHub rolls the image. Two consecutive CI
failures came out of that gap, the second of them a **`swift-frontend` crash in
6.1.2's SIL diagnostics pass** on code written to satisfy 6.1.2 — a compiler bug
that cannot be reproduced on a machine carrying only one Xcode.

⚠️ **Pinning the Xcode is not enough on its own — the image has to match it.**
Keeping `macos-15` and selecting its newest Xcode (26.3) compiled fine and then
failed every test in 0.000 s: Xcode 26.3's CoreMedia/MediaToolbox roots override
macOS 15's system frameworks and AVFCore cannot resolve against them, so the
test host dies at load (`dyld: symbol '_OBJC_CLASS_$_FigBaseCALayer' missing
from root that overrides .../MediaToolbox`). The Release job passed through all
of it, because a compile-only gate cannot see a runtime link failure. Hence
`macos-26`.

**The pin now has a floor, and it is load-bearing.** Four teardowns use
`isolated deinit` — `Clock`, `PermissionGrantWatcher`, `RecorderViewModel`,
`RecordingController` — so lowering `DEVELOPER_DIR` below **Xcode 26.0 / Swift
6.2** is not a configuration tweak, it is four compile errors. `Clock.swift`
carries the explanation and the other three point at it. `Clock`'s is also the
one whose revert reintroduces a bug rather than a warning, since
`Timer.invalidate()` is valid only on the thread that scheduled the timer. So
the pin has a window: at or above 26.0 for the language, and matched to the
image for the frameworks.

Read the number off CI anyway. The pin means the number is comparable between
runs; it does not mean your local Xcode matches it. **Where the pin and your
local Xcode disagree, the pin is the gate**, and the `Toolchain` step prints
both the selected version and the installed list at the top of every run.

### Most of the count is vendored and not ours to fix

Counted on 16.4, roughly 18 of the 31 are `static let` declarations in
`DesignSystem/Vendor`
(`GlassSurface`, `GlassTheme`, `GlassColors`, `GlassMetrics`, `GlassTypography`,
`GlassWaveform`, `GlassElevation`) — "not concurrency-safe because non-Sendable
type … may have shared mutable state". They cannot be fixed here:
`scripts/design-system/check-vendor-drift.sh` requires vendored files to stay
byte-identical, so a fix belongs upstream or in a recorded patch under
`scripts/design-system/patches/`.

So count the two separately, and gate on the one the project controls.

**Baseline on the pinned toolchain, read off CI: app-owned 0, vendored 0**
(Xcode 26.4.1 / Swift 6.3.1, first green pinned run of `claude/concurrency-debt`).
The 31/18 split above is a 16.4 measurement and does not carry forward — the
vendored statics produce nothing on 26.x. So the gate on this pin is a flat
**zero**, and any non-zero count is new.

### ⚠️ Zero warnings does not clear the Swift 6 language-mode flip

The language mode is still `SWIFT_VERSION = 5.0`, and the count reaching zero is
**not** what cleared changing it. **TD-009 was** — the cross-queue state in
`ScreenCaptureAudioManager.swift` — and it is now fixed under a test (below).

`SCStreamOutput` and `SCStreamDelegate` are unannotated Objective-C protocols,
so the compiler assumes their methods are main-actor isolated, while
`addStreamOutput(_:type:sampleHandlerQueue:)` hands ScreenCaptureKit a
*background* queue to call them on. The SDK's annotations contradict its own API
contract, and the compiler believes the annotations. On Xcode 16.4 that file
still drew a warning; on the pinned 26.x it draws none. **So this check reports
the riskiest file in the app clean, and flipping the mode would make it look
verified.** The race is now fixed under a Thread Sanitizer test that exercises
the real capture manager (`ScreenCaptureAudioManagerTests`): the state is
confined to `audioQueue`. That confinement is invisible to the compiler — the
properties are `nonisolated(unsafe)` — so **that test, not a clean build, is
what checks it**, in Swift 5 or 6 mode alike.

And a local probe saying `SWIFT_VERSION=6` builds proves nothing about the CI
toolchain — see above.

- [ ] After committing the run log, `scripts/check-docs.sh --candidate "$VERSION" /path/to/HomeRec.dmg`
      exits 0 for the preserved DMG
- [ ] **One launch-and-record on macOS 15**, the deployment floor. CI runs on
      `macos-26` because the pinned Xcode cannot run this suite on an older
      image (see above), so nothing automated executes the app on the oldest
      system it claims to support
- [ ] Strict-concurrency warnings **read from CI**, split app-owned vs vendored,
      noted with the Xcode version CI reported them on; the app-owned number has
      not grown
- [ ] Full suite green; note the count in the PR
- [ ] **Thread Sanitizer, read from the release commit's CI job summary**
      ("Thread Sanitizer" table): *marked crashed* is **0** and *tests ran* is
      within a few of the functional step's count. The TSan steps are advisory,
      so a green check says nothing here — for months the job ran a fraction of
      the suite and showed green. Any race listed is either fixed or filed
      before the tag. Locally: `scripts/tsan-report.sh <bundle>.xcresult`
- [ ] The installed candidate's `CFBundleShortVersionString` and
      `CFBundleVersion` match `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION`
      in the Xcode project
- [ ] `CHANGELOG.md` describes what the *user* experiences
- [ ] **README describes the app that is shipping** — this has silently failed
      before (M4A shipped in June and never reached the README or the site)
- [ ] **Site parity** — does homerec.app describe this build? Separate repo;
      it will not update incidentally

## Permissions and first run

- [ ] With production installed, run `scripts/build-preview.sh`. Open Preview
      and verify the exact name on onboarding, in the main window and in the
      menu bar. Launch alone should never prompt.
- [ ] On a clean test profile, choose **Allow access**. Leave the native
      prompt up for at least five seconds. Home Rec must not launch Settings
      independently or keep asking. Dismiss it and switch apps twice. Check
      there are no new requests. Use the explicit **Open System Settings**
      fallback and verify the upper list, **Need help?**, manual + route and
      **Show this app in Finder**. Grant only the named build.
- [ ] Repeat via the native alert’s Settings button. Return to the window or
      reopen the menu bar popover. Check for Start recording. A single visit
      permits one check and at most two retries after completed denials.
      Check again should work independently, with no automatic Settings launch.
- [ ] Test with access already denied and a slow system response. Confirm
      a delayed response cannot undo a newer grant. Verify Debug and Preview
      identify themselves in the window and menu bar. Leave other grants intact.
- [ ] With access off, use Quit and reopen. Only Preview should restart.
      With access granted, make and stop a recording. Quit Preview, build a
      changed revision with the same identity and record again. Confirm the
      same row and grant survive. Verify a running Preview blocks replacement.

- [ ] `tccutil reset ScreenCapture com.mdebritto.HomeRec`, then launch:
      **no dialog** on opening the menu, and **none on hovering `App ▶`**
      *(run `tccutil` yourself — it modifies a privacy setting)*
- [ ] First mic recording **prompts at all** — and the app is **not killed** (a
      missing usage string is a TCC *termination*, not a denial). No prompt at
      all is the BL-161 signature: under the hardened runtime, a missing
      `com.apple.security.device.audio-input` makes TCC refuse *without asking*
- [ ] Declining the mic prompt shows **an error at all** — then check it offers
      "Open settings" and never "Try again".
      ⚠️ Order matters. Worded the other way round this item is unfalsifiable
      against the failure that shipped: a tester who saw *nothing* could tick
      "never Try again" truthfully, and did
- [ ] **Dismiss that error and press record again — it comes back.** The second
      press is a different code path from the first, and the shipped bug's
      nearest alternative fix would have gone silent again here
- [ ] **Mic already denied in System Settings before launch** → pressing record
      reports it. No prompt appears in this case, by design
- [ ] Onboarding copy still describes what the app actually does

The packaged app's microphone entitlement is checked under **Signed product**,
below. A Debug build cannot answer it.

## Recording, per source

- [ ] **All System Audio** — record, play back
- [ ] **Per-app** — play audio in the selected app *and* another app
      simultaneously; the file contains **only** the selected one
- [ ] **Microphone** — record; correct pitch and speed
- [ ] **Microphone at 44.1 kHz** — the *sample-rate* path. BL-150 fixed the
      channel path and explicitly did not cover this one, and 44.1 kHz is the
      likely majority configuration for the hardware this app targets.

      Every encoder guards the rate (`WAVWriter:118`, `M4AEncoder:116`, FLAC's
      full-format equality), so a 44.1 kHz buffer *reaching* an encoder fails
      loudly and is not the risk. The risk is the inverse: 44.1 kHz audio
      **labelled** 48 kHz passes all three guards — they compare the label, not
      the content — and lands ~8.8% fast, with real audio, plausible duration
      and no error. Ears do not reliably settle 1.5 semitones. A tone does.

      1. Audio MIDI Setup → the interface → Format → **44 100 Hz**
      2. Confirm it took. At 48 kHz this check proves nothing:
         `system_profiler SPAudioDataType | grep -A8 <device> | grep "Current SampleRate"`
      3. `scripts/verify-mic-rate.sh --tone /tmp/ref.wav && afplay /tmp/ref.wav`
      4. Record ~60 s from the mic, stop, then
         `scripts/verify-mic-rate.sh <take> 60`

      **Pass conditions — all four. "It sounded fine" is not one of them:**
      - [ ] dominant frequency **1000 Hz ±1%**; **~1088 Hz is 48000/44100** — the bug
      - [ ] peak above **−60 dBFS** — guards the BL-150 silent-file class
      - [ ] duration within **2%** of wall clock — catches resampler frame drift,
            which moves duration without moving pitch
      - [ ] **no** `Dropping buffers` line in
            `log stream --predicate 'subsystem == "com.mdebritto.homerec"' --level debug`

      A single input lands hard left under the `[0, 1]` channel map. That is
      correct, not a fault. The script is validated against four fixtures
      (clean, 8.8%-fast, silent, tone-under-louder-noise) so it cannot pass
      everything — run them if you doubt it.
- [ ] Selected app quits mid-recording → partial file plays, banner shown
- [ ] Mic unplugged mid-recording → partial file plays, banner shown
- [ ] **A real USB microphone, unplugged while idle (BL-152)** — choose it, unplug
      it, open the menu: its submenu shows its own name and "(not connected)",
      checked and disabled. Quit, reopen with it still unplugged and check
      again. Record must refuse and say the microphone isn't connected. Plug it
      back in: the next menu lists it as connected and Record uses it. None of
      this may show a microphone prompt before Record is pressed
- [ ] **The last recording survives a relaunch (BL-143)** — record, stop, ⌘Q,
      reopen. In the window and popover, **Show in Finder** selects that
      file. Hover for the open hand and drag from each surface into a different
      folder. Verify both copies match the original. Quit, replace the original
      with another file at the same path and reopen. The row should be gone.
      Repeat the replacement while the app is open. Clicking Show in Finder
      must clear the row without selecting the replacement.
- [ ] **Rename a WAV during capture** — in a disposable folder, rename the
      active WAV and put a copy of a different file at the original path.
      Stop recording. The renamed take should play to the end, the copy must
      remain byte-for-byte unchanged, and neither view should offer the copy.
- [ ] **Installation notice** — launch a release build with recording permission
      from both `/Applications` and `~/Applications`. Neither should show a
      location notice. Launch from a writable folder such as Downloads and
      check the compact amber banner above the headline, a 40 pt gap and a
      centered message. Dismiss it and verify Record stays put. Check that
      the read-only message wraps and the disk-image block still provides recovery.
- [ ] **Recording control layout** — compare both sizes with the
      [action and icon guide](action-buttons.md). Check a long folder name,
      exactly one folder and chevron, a centered filename above a text-only
      **Show in Finder** action with no fill or border, and a stable
      Record position before and after saving. With keyboard navigation on,
      focus each control. Check the menu opens and Escape cancels. Verify the
      tooltip on filename focus, full name and drag hint in VoiceOver, and
      reveal-only behavior for a path saved by an older build. Test a name over 36 characters and
      a wide name. Each must fit one line and preserve the time and extension.
- [ ] **Choose the next destination** — open and change the save folder from
      each view. Both views and Settings reflect the choice. Show in Finder
      still selects the previous file. Record again, confirm the new folder
      holds the new take, then reset to Desktop.
- [ ] **Unavailable folder** — choose an empty temporary folder, rename it in
      Finder and return to Home Rec. Both views and Settings should show Desktop.
      The Save to menu should identify the missing folder. Open Folder should
      open Desktop. Restore the folder name and return to Home Rec. Verify that
      the next recording goes to the original folder without choosing it again.
- [ ] **An exFAT drive (BL-192)** — on a real USB drive formatted as exFAT,
      record a WAV, a FLAC and an M4A. Each must start, keep its filename after
      Stop, drag into Finder and open with **Show in Finder**. Eject the drive
      with Home Rec still open: it must not be reported in use. Reconnect it
      and drag the last filename again. Then start and stop an M4A at once and
      eject again. The suite does this on disk images,
      never on a physical drive.
- [ ] **A drive that comes back (BL-186a)** — with the last recording on a USB
      drive and the window and popover open in turn, unplug the drive: the
      filename goes without a click or a message. Plug it in: it comes back
      and drags. Repeat, quitting and reopening Home Rec while the drive is
      away, and once with Screen Recording access off.
- [ ] **Drag the filename, click Show in Finder** — record and stop. In both
      views, check that the centered filename sits above the Finder action
      without a caption. Check the filename is slightly smaller and darker
      than the Finder action at rest. Hover for a slight lift and an open hand, then press
      for a closed hand. Check that Reduce Motion suppresses the lift.
      Cancel a drag or click the filename. Finder should stay closed.
      Check the 4 pt tooltip gap and duration and size on hover or focus, even near
      screen edges and with a truncated name. The tooltip should close on exit, mouse down or drag. Click Show
      in Finder or use ⌘O to select the recording. Drag the filename to a
      different Finder folder. A second drag should still work. Check that
      the button stays in place. Try a DAW and
      a chat draft. The copy should play and the original should stay in place.
      The file controls should disappear during a take. Move the completed
      file away and check a replacement at its old path cannot be dragged.

## Keyboard, VoiceOver and a second display (BL-142a)

The suite checks where the button *asks* for its menu and what the input level
element says. It never opens a real menu, which would take over the screen, and
it can't hear VoiceOver.

- [ ] **The ••• menu opens under its button** — in the menu bar popover, park the
      pointer in a far corner. Turn on Keyboard navigation in System Settings,
      Tab to •••, press Space. The menu opens just below the button with left
      edges aligned, not at the pointer. ↓ reaches the first row. Click ••• with
      the mouse: same place
- [ ] **Esc returns to •••** — after Esc the popover is still open and the focus
      ring is back on •••; Space opens the menu again. After a mouse click and
      Esc, no focus ring appears
- [ ] **VoiceOver** — VO-Space on "More options" opens the menu in the same
      place, and Esc returns the VoiceOver cursor to it. There is no second,
      unlabelled stop behind the button
- [ ] **Second display** — with the popover on one display and the pointer on the
      other, the menu opens on the popover's display. Near the bottom of a
      screen macOS may move it; every row must still be reachable
- [ ] **Input level** — record with VoiceOver on, in the window and the popover.
      Moving to the waveform reads "Input level" and "Receiving sound"; pause the
      audio and it reads "No sound" a second or so later. With the VoiceOver
      cursor anywhere else, nothing is announced as the sound comes and goes.
      Before and after a take the element isn't there

## Crash durability — one force-quit per format

⚠️ **The highest-value check on this page.** `CHANGELOG.md` promises interrupted
recordings are repaired so they play, and **FLAC is the one format that needs
repair to be playable at all.** A durability claim nobody has tested against a
real force-quit is a claim, not a fact.

- [ ] **WAV** — force-quit mid-recording, file plays as found
- [ ] **M4A** — force-quit, file plays as found
- [ ] **FLAC** — force-quit, file does *not* play as found, **Recover
      Recordings repairs it**, repaired file opens
- [ ] Recovery never lists the recording currently in progress
- [ ] Recovery never touches a file that finished normally

## Quit durability — one ⌘Q per format (BL-174)

**The inverse of the block above, and the distinction is the whole point.** A
force-quit *should* leave a file that needs recovery. **Pressing Quit should
not.** Until BL-174 there was no `applicationShouldTerminate`, so an ordinary
⌘Q severed the take exactly like a crash — and recovery, which exists for
power cuts, was catching a deliberate user action.

So the pass condition here is the opposite of the crash block's: the file must
open **without** repair, and Recovery must not offer it afterwards.

- [ ] **WAV** — record, ⌘Q mid-take, file opens and reports its true length
- [ ] **M4A** — record, ⌘Q mid-take, file opens (a severed M4A has no `moov`
      atom and would not)
- [ ] **FLAC** — record, ⌘Q mid-take, file opens **without** Recover Recordings.
      This is the sharpest of the three: FLAC is the one format that cannot be
      played at all when severed, so if quit is still cutting the file, this is
      where it shows
- [ ] Recovery lists **nothing** on the next launch after any of the above
- [ ] The same for the **app menu's** Quit, the **overflow menu's** Quit row,
      and the **Dock icon's** Quit — they are four different code paths into one
      delegate method, and only the last was ever named in the backlog
- [ ] Quitting while **idle** is still instant — no added delay on the common case
- [ ] **A take that failed, then ⌘Q at once** (BL-171c) — record from a
      microphone, unplug it mid-take, and press ⌘Q the moment the alert appears.
      The file opens and reports its true length, and Recovery lists nothing on
      the next launch. Since 1.2.0 the error waits until the file has closed,
      so quit as soon as the capture stops: this is the one quit that lands
      while the app looks idle and is not. The suite holds that teardown open with a fake; only this
      exercises a real encoder

⚠️ **Not mechanically testable, and not a formality.** The unit suite drives a
fake drain; it cannot exercise AppKit's termination reply or a real encoder's
finalize. The 5-second bound also cannot rescue a finalize that blocks the main
thread (TD-014) — if ⌘Q ever appears to hang, that is the cause, and it is a
known deferral rather than a regression in this work.

## A full or vanished volume — one per format (BL-191)

**A unit test cannot fill a disk.** The suite proves that a refused write is
reported once (BL-173) and that a failed WAV header write throws instead of
killing the app (BL-191), using file handles that refuse writes. Only a real
volume shows what happens when the space runs out or the disk goes away
mid-take, and FLAC and M4A write through Apple's encoders, which those tests
cannot reach.

Use a disposable disk image, never a real disk:

```bash
hdiutil create -size 256m -fs APFS -volname HRFull /tmp/hrfull.dmg
hdiutil attach /tmp/hrfull.dmg          # mounts at /Volumes/HRFull
```

Confirm the image mounted at `/Volumes/HRFull` with over 100 MiB free so
the recording passes the free-space check. Set that as the save folder and
start recording. About 10 s in, run the following on the disposable volume.
The write is capped at 256 MiB. Delete the test file between takes.

```bash
cd /Volumes/HRFull && dd if=/dev/zero of=fill bs=1m count=256
```

- [ ] **WAV** — filled mid-take: **one** visible error, no crash, the take
      stops, and the partial file plays, after Recover Recordings if it is
      offered
- [ ] **FLAC** — the same
- [ ] **M4A** — the same
- [ ] **Unmount mid-take**, any format: `hdiutil detach -force /Volumes/HRFull`
      while recording. One visible error, no crash, and the next take records
      normally to Desktop while the volume is offline
- [ ] **No Home Rec crash report** in Console → Crash Reports after the four
      runs above. A crash here is the failure this block exists to catch

## Signed product — the notarized DMG only

Run this section on the **preserved, notarized and stapled release candidate**
from [the release workflow](distribution/releasing.md). Use the same DMG for
the staging update rehearsal and record its digest in the run log.

**The artifact**

- [ ] App and DMG notarization both **Accepted**.
      In the preserved candidate directory, `xcrun stapler validate HomeRec.dmg`
      passes and `shasum -a 256 -c HomeRec.dmg.sha256` reports `OK`
- [ ] `spctl --assess --verbose "/Applications/Home Rec.app"` reports
      `accepted` and `source=Notarized Developer ID`
- [ ] The packaged app carries the microphone entitlement:
      `codesign -d --entitlements :- "/Applications/Home Rec.app"` lists
      `com.apple.security.device.audio-input`.
      ⚠️ A Debug build has no hardened runtime and works regardless — checking
      one proves nothing about the release

**Opened from inside the disk image, translocated.** This is what a user gets
by double-clicking Home Rec in the mounted DMG instead of dragging it out.
Gatekeeper runs it from a random read-only path, so no permission grant
survives the next launch.

- [ ] The DMG carries `com.apple.quarantine`, as it does when downloaded in a
      browser. For a local build, add it before mounting:
      `xattr -w com.apple.quarantine "0081;$(printf %x "$(date +%s)");Safari;" dist/HomeRec.dmg`.
      ⚠️ **Without quarantine this block is worthless.** Gatekeeper never
      translocates an unquarantined DMG, so the app runs at its real path on the
      volume and the tester records a pass for the wrong state
- [ ] Mount it and double-click Home Rec **inside it**. Then prove the launch
      was translocated: `ps -axo comm= | grep -F "Home Rec.app"` prints a path
      containing `/AppTranslocation/`. If it does not, record this block as not
      run
- [ ] The window shows **Move to Applications**, and recording is blocked
- [ ] **Check for Updates…** is greyed, and hovering shows exactly "Home Rec
      can't update from this location. Quit, drag it to your Applications
      folder, and open it from there."

**Opened from inside the disk image, not translocated.** Quit, eject, remove
the attribute (`xattr -d com.apple.quarantine dist/HomeRec.dmg`), mount it again
and open Home Rec from inside it. The volume is read-only.

- [ ] Recording **works**, and **Check for Updates…** is greyed with "Home Rec
      can record from this read-only volume, but it can't update. Quit, drag it
      to your Applications folder, and open it from there."
- [ ] Start a recording: the tooltip **stays** that sentence. The location
      outranks the recording reason, because stopping the take would not clear
      it (BL-148a)

**Installed in `/Applications`: the menu**

- [ ] Drag Home Rec to `/Applications`, eject the DMG and open it from there:
      **Check for Updates…** is enabled, with no tooltip
- [ ] It reaches the live feed and gives the right answer for this build: it
      offers the newer version, or says this one is the newest
- [ ] **Repeated check.** Click it several times in a row, including while its
      window is still open. Each click either starts a check or brings the
      existing window forward: never a second window, and never a click that
      does nothing
- [ ] **The recording interlock, on this install.** Start recording: the row
      greys, and hovering shows exactly "Installing an update restarts Home Rec,
      which would end the recording." Then run the three interlock checks under
      Auto-update on this copy, not on a development build

## Auto-update (BL-034) — first shipped in 1.1.0

⚠️ **Nothing in the suite can reach this.** Building an `SPUUpdater` touches the
network, so the tests assert only the recording interlock rule. Whether an
update actually *installs* has to be watched.

> ⚠️ **"N-1 → N" was impossible for 1.1.0, and the checklist claimed otherwise.**
> Sparkle landed *in* 1.1.0 (`bcb2554`). v1.0.2 has zero Sparkle references — no
> **Check for Updates…**, no updater to run — so "install the previous version
> and update to this one" could never be performed for that release. It read as
> a pending check rather than an inapplicable one, which is worse: a box nobody
> could ever tick looks the same as a box nobody got to.
>
> Two consequences that outlive this release. Everyone on 1.0/1.0.1/1.0.2 is
> **permanently stranded** — no shipped build of theirs can be told a new one
> exists. And the appcast entry for 1.1.0 changes nothing for them; it exists so
> that people who install 1.1.0 are offered 1.1.1.
>
> **The first hop that can actually be tested is N → N+1**, from the first
> version that has an updater. Rehearse it against a staging feed before it is
> real — see below.

- [ ] `https://homerec.app/appcast.xml` responds 200, as XML, on a machine that
      has never loaded it (a stale CDN entry hides a broken deploy)
- [ ] The published appcast entry's `enclosure url` resolves 302 → 200 and its
      `length` matches the asset's real byte count
      *(a signature is verified against bytes; a wrong length fails late and
      confusingly)*
- [ ] The entry's `edSignature` verifies against the **published** asset, not a
      local copy of it. Re-sign the downloaded file: Ed25519 is deterministic,
      so the same bytes and key reproduce the same signature exactly, and
      anything else means the entry describes a different build. Cheap, and the
      failure it catches is a rebuilt DMG at an unchanged version.

**N → N+1, rehearsed against a staging feed.** Everything here runs locally,
offers nothing to any user, and is the only way to see the update path work
before it matters:

- [ ] Serve the preserved release candidate DMG as **N+1**
- [ ] Serve a staging appcast on `127.0.0.1` containing only the candidate's
      entry. In the staging copy, point the enclosure URL at the locally
      served DMG and keep the signature, length, and versions from the build
- [ ] Build a scratch **N** whose `SUFeedURL` points at the staging feed, with an
      ATS exception for localhost, and install it to `/Applications`
- [ ] **Check for Updates…** finds N+1, verifies, downloads and installs it
- [ ] It relaunches as N+1, **at the same path**, still named `Home Rec.app` —
      a second differently-named copy in `/Applications` is the failure this
      catches
- [ ] Screen Recording and Microphone permissions **survived** the update
      (TCC keys on the designated requirement, so a signing change silently
      revokes the grant)
- [ ] Tamper check: change one character of the staging entry's `edSignature`
      — Sparkle must **refuse** it. A signature check nobody has seen reject
      anything is not known to work.

> ⚠️ **Installing the scratch N anywhere but `/Applications` silently voids two
> of those checks.** Putting it in `~/Desktop` protects the real install, which
> is tempting and was done once — but same-path relaunch is then unobservable,
> and TCC keys on signature **and path**, so a bundle elsewhere holds its own
> grant no matter what happens to the one in `/Applications`. The update will
> install and the run will look complete. Either accept that the real install
> gets updated, or record those two as not run.

> ⚠️ **The tamper check only means something if the signature is the *sole*
> defect.** Serve a genuine, correctly signed payload with a correct `length`
> and a `sparkle:version` that really is newer, then change one character
> *within* the base64 alphabet so it still decodes to 64 bytes. A garbled
> string is the easier test and the weaker one: it can fail at the parser and
> never reach the verifier. Confirm from the feed's access log that the **whole
> payload downloaded** before the refusal, and that the error names the
> signature rather than the network or the disk image — otherwise something
> else stopped it and the verifier is still unobserved.

**The interlock, which is the part that can lose someone's take:**

- [ ] While recording, **Check for Updates…** is greyed, and hovering explains why
- [ ] It is enabled again the moment recording stops
- [ ] Start a check, then start recording before it finishes — the update must
      **wait**, not relaunch, and must install after you stop

## Accessibility (~30 min, on the surface that changed)

- [ ] VoiceOver: cursor the Capture Source section — checkmark announced,
      submenu opens, "(not connected)" announces as dimmed
- [ ] Activate the popover's "•••" from the **keyboard** — the menu appears
      under the button, not wherever the pointer happens to be
      *(known open defect: the menu pops at the pointer location rather than
      under the button)*

## The reskin (v1.1.0) — every state, seen once

No UI test asserts anything visual, so a reskin regression cannot fail CI — and
the states below are exactly the ones the run log shows never get exercised.
The error states matter most: unreadable text does its worst damage to someone
whose recording just failed. First release with the new look only; trim
afterwards.

**Most of the state coverage is one command.** The snapshot harness renders
every state to PNG — no permissions to reset, no takes to kill, no window ever
opens:

```bash
TEST_RUNNER_HR_SNAPSHOT=/tmp/reskin xcodebuild test \
  -project HomeRec/HomeRec.xcodeproj -scheme HomeRec \
  -destination 'platform=macOS' -only-testing:HomeRecTests/ReskinSnapshots
```

25 images: the main window across ready / recording (quiet, loud, silent) /
permission-denied / undetermined / install-blocked / install-notice / error,
each in both palettes, plus the popover and sheets. Flip through them, attach
them to the PR. It asserts nothing and cannot fail — its whole job is to make
looking cheap.

Two things it deliberately does **not** prove, which stay below: that the glass
is legible over a real desktop (an offscreen window has nothing to blur), and
that `homeRecTheme()` actually fires (the harness injects the
palette, because `colorSchemeContrast` is read-only and `NSAppearance` does not
drive it — measured).

- [ ] macOS set to **Light**, then **Dark** — every window and the popover stay
      dark and legible in both; the menu-bar icon still reads against both
      menu bars
- [ ] The main window's glass over a **white desktop, a black desktop, a busy
      photo, and a full-screen app** — controls legible on all four
      *(the window samples the desktop now; a light wallpaper is the stress
      case, and the popover gets the same four-background pass)*
- [ ] Idle · recording (loud material, near-silence, stopped) — the waveform
      visibly tracks level, silence stays a flat dotted line
- [ ] **Disabled record button** — reads as unavailable, not as an error
- [ ] Permission not granted · mic denied · install-from-DMG block (window
      **and** popover) · first-run onboarding · recording error (quit the
      captured app mid-take) · long-recording alert · recovery window with
      results **and** empty — text legible in every one
- [ ] **Increase Contrast** on — the high-contrast palette actually engages
      (the record pill's fill visibly darkens, and the "Recording" label
      turns to the lighter text red)
- [ ] **While recording**, the menu-bar icon's red reads against both a light
      and a dark menu bar *(it is the app's accent now, a fixed colour, where
      it used to be the system's adaptive red)*
- [ ] **Reduce Motion** on — hover/press scaling stops; nothing else breaks
- [ ] Open and close the settings popover ~20× while hovering its controls —
      the pointer returns to an arrow every time
      *(guards an NSCursor push/pop imbalance in the vendored hover tracker,
      which would leak a pointing-hand cursor system-wide)*
- [ ] Drag the window by its body — it moves (there is no title bar to grab)
- [ ] Sparkle **N-1 → N**, screenshot before and after — the only place the
      reskin is seen arriving the way users will

## Stems (switched off in released builds)

For a build that has Stems. A released build has none of it, and needs only the
check that nothing of it shows: no "Split into Stems" in the ••• menu, and
"saving to" in Settings.

### For the owner

You need a Mac on its charger, and something that plays sound. You try Stems with
an **example model**: a pretend download of 40 seconds that uses no internet. The
four files it makes are there to be counted, not listened to: they are not really
separated.

The app to use is **Home Rec Debug**. The three commands below build it and start
it. Paste one into Terminal, in the folder of the Home Rec project, and press
Return. The first one takes a few minutes. Before each, finish your recording and
quit Home Rec Debug; if you forget, the command says so and does nothing. Quit
your normal Home Rec too, so that there is only one icon to look for.

The **icon** below is the app's icon in the menu bar at the top of the screen.
macOS may ask for Screen Recording access before the first recording: allow it.
If Split into Stems is gone from the menu after that, quit Home Rec Debug and use
the same command again.

**Start A, the normal one.** It always begins from the beginning: it removes the
example model of an earlier try, and never your recordings.

```bash
scripts/stems/try-example.sh slow
```

1. [ ] **Find it.** Click the icon, then **•••**. Close that, and right-click the
       icon. Both menus have **Split into Stems**, in the same place: after the
       capture sources, above Show Window.
2. [ ] **Open the small window.** In one of the menus choose Split into Stems →
       **New Recordings…**. A small window opens right **under the icon**, not in
       the middle of the screen. Close it and do the same from the other menu.
       Then click the underlined license: your browser opens an example page. Come
       back to Home Rec: the window is still there, and still asks.
3. [ ] **Say no.** Press **Not now**. The window closes. In the menu, under
       Split into Stems, the tick is still at **Off**.
4. [ ] **Say yes.** Open the window again and press **Agree and Download 48 MB**.
       A switch appears, and it is on. The line under "Split new recordings into
       stems" changes to "Downloading" with a number that goes up, and doesn't
       jump to another place. **Now turn the switch off**, before the number is
       at the end. The download stops, and **Set up…** is back.
5. [ ] **Say yes while recording.** Play some sound, choose All System Audio in the
       menu, and start a recording. While it runs, right-click the icon, choose New
       Recordings… and press Agree and Download 48 MB. The window says
       **Downloads after this recording**. Record for at least 10 seconds more,
       and stop. Now it says "Downloading".
6. [ ] **Look at the result.** Wait until the small window no longer says
       "Downloading" or "Setting up…". Then click the icon. If there is a small
       line about stems under **Show in Finder**, wait until it is gone. Press Show
       in Finder. Beside your recording is a folder with the same name and the word
       "stems", with four files in it: vocals, drums, bass and other. Play the
       recording itself: it sounds as your recordings always do, from start to end.
7. [ ] **Turn it off with recordings waiting.** Unplug the charger (on a Mac
       without a battery, turn on Low Power Mode in System Settings). Make two
       recordings of more than 10 seconds each. After the first, the line under
       Show in Finder says **Stems paused on battery** (or "in Low Power Mode", if
       that is on). After the second it says **Stems waiting**, because the first
       one's turn comes before it. Choose Split into Stems → **Off…**. The window
       says **2 recordings aren't split yet**, and that they can't be split later.
       Press **Keep on**: the switch is still on. Choose Off… again and press
       **Turn off**: it is off. Plug the charger in again. Both recordings are
       still there, and get no stems folder.

**Start B, a download that fails:**

```bash
scripts/stems/try-example.sh fail
```

8. [ ] **Read the words.** Choose New Recordings… and agree. After about 10
       seconds the window says **Download failed**, with **Try again**. Look at
       the menu too: it says so as well. Would you know what happened, and what
       to do?

**Start C, a file that is gone:**

```bash
scripts/stems/try-example.sh missing
```

9. [ ] **Read the words.** Do the same. The window says at once **Download not
       available**. There is no Try again. The line under it says what to do:
       **Check for an update to Home Rec.** Look at the menu too. Would you know
       what to do?

### For the builder

Not repeated here: what the owner's list covers. How to run an example or a real
model is in [`stems-dev.md`](stems-dev.md).

1. [ ] **Keyboard navigation on** (System Settings → Keyboard), in Settings and in
       the small window. Tab reaches every control, in order, with a ring you can
       see, and Space presses it. The terms open with the ring on the license, the
       Off question with it on **Keep on**, so that a second Space or a Return
       agrees to nothing and loses nothing. After a press with Space the ring
       moves on: Agree and Download → the switch · Not now in Settings → Set up… ·
       Try again → the switch · Keep on and Turn off → the switch · the ✕ of the
       line under a recording → Show in Finder. A click never moves it. Escape
       closes either place
2. [ ] **VoiceOver, every state.** The panel is one group, "Stems": the switch by
       its label, every line, the buttons, and progress in steps of ten. In the
       menu: the tick and the grey rows. Record whether VoiceOver reads the tip
       of New Recordings, "Adds 4 files…": once at most, and not on the Stems row.
       The line under a recording, with its ✕ as an action
3. [ ] **VoiceOver, what it says by itself.** Turn VoiceOver on. Each sentence is
       heard **once**, unless the step says otherwise. **The three steps marked
       MUST PASS have to pass before Stems ships**: no test can hear VoiceOver.

       Start with `scripts/stems/try-example.sh slow`:

       - [ ] **MUST PASS. Terms, with the browser in front.** Main window, Settings,
             Set up…, then the license link. Settings closes. Hear "The stems terms
             are waiting in Settings, in the Home Rec window.", before or among the
             browser's own speech. Open Settings again: the terms are there, and
             nothing is announced
       - [ ] **Terms, closed by you.** Now close Settings with Escape, without
             following the link. Hear nothing about waiting terms
       - [ ] **MUST PASS. Finished.** Set up… again, press Agree and Download, close
             every window and go to another app. After about 40 seconds hear "Stems
             setup is finished.", and no percentages before it
       - [ ] **Launch, with the model installed.** Quit, and start it again with the
             `open` command that `scripts/stems/try-example.sh --dry-run slow` prints
             last (without `--dry-run` the script would remove the model). Hear
             nothing about Stems
       - [ ] **Off question, from the menu.** On battery, make two recordings of more
             than 10 seconds and close every window. Choose Split into Stems →
             Off…. Hear, in this order: "2 recordings aren't split yet. If you turn
             this off, they can't be split later.", the window "Stems", "Keep on,
             button". Choose Off… again with the window open: the question is said
             again, once
       - [ ] **Off question, in Settings.** Press Keep on, then the switch in
             Settings: the question, then "Keep on, button". Press Turn off: that
             Stems is off isn't announced

       Quit, and start `scripts/stems/try-example.sh fail`:

       - [ ] **MUST PASS. Failed.** Agree and download, close every window and go to
             another app. After about 10 seconds hear "Stems download failed."
             Choose Try Again in the menu: the same, once more
       - [ ] **Failed, with Settings open** and the VoiceOver cursor on the status
             words. Try again. If VoiceOver also reads the changed words by itself,
             record it
       - [ ] **Failed during a recording.** Try again, and start recording All System
             Audio at once, for 20 seconds or more. Hear nothing about Stems until
             you stop, then "Stems download failed." Play the file: **that sentence
             is not in it**

       Quit, and start `scripts/stems/try-example.sh missing`:

       - [ ] **Not available.** Agree and download. Hear "Stems download not
             available. Check for an update to Home Rec."

       No example gives "No internet connection." or "Not enough disk space." after
       "Stems download failed."; tests cover those words. *Known limit:* a sentence
       that VoiceOver is already speaking when you press Record can be heard at the
       start of that recording. The Off question and the waiting terms are said
       during a recording too, because you have just asked for them
4. [ ] **Where the window opens:** under the icon on a second display · with the
       icon hidden by a full menu bar, in the middle of the display with the
       pointer · with a menu bar that hides itself · over a full-screen app ·
       all of it once on macOS 15
5. [ ] **The window as it changes:** its top edge stays still and nothing flickers
       as the terms come and go. Dragged to the bottom of the display and opened
       on the terms from the menu, it moves up until Agree and Download is in
       sight. The close button, ⌘W, Escape and Not now all end the question, and
       the window never goes blank before it is gone. With only this window open,
       click the Dock icon, and record what happens to the main window
6. [ ] **In front, with the keyboard:** choose New Recordings… from the ••• menu
       with the menu bar popover open, and from the right-click menu with another
       app in front. The popover closes, and the window is in front and takes
       Tab at once
7. [ ] **The menu's looks:** the Stems row lines up with the rows around it, its
       tick is in the tick column, and grey rows look grey. Resting the pointer on
       the Stems row shows no tip over its submenu; resting it on New Recordings
       shows "Adds 4 files: vocals, drums, bass, other." and leaves Off in sight.
       After a failed download (`scripts/stems/try-example.sh fail`), the tip of
       New Recordings also leaves **Try Again** readable
8. [ ] **The switch in a window that isn't in front:** can you still tell On from
       Off?
9. [ ] **Tests that open a real popover**, which CI skips. Run them and record the
       result. They check that every way of closing Settings ends its question,
       that Settings grows without its panel moving, and that the menu bar popover
       holds still as the line under a recording comes and goes:
       `TEST_RUNNER_HR_STEMS_SETTINGS_POPOVER=1 xcodebuild test -project HomeRec/HomeRec.xcodeproj -scheme HomeRec -destination 'platform=macOS' -only-testing:HomeRecTests/StemsSettingsSectionPopoverTests`
10. [ ] **Sleep and a lost connection during a download.** Close the lid for a few
        minutes, and separately turn Wi-Fi off. Each ends in a finished download or
        in words that say what happened, with a Try again that works. *(The
        example makes no request, so this needs a hosted model. Until there is
        one, record it as not run.)*
11. [ ] **Two copies** with the same data folder, Stems on in both. In the second,
        the menu's rows are grey over "Checking whether a model is on this Mac.",
        and Settings has no switch. It still records. Quit
        the first: the second gets its controls by itself. With both running,
        choose Off in one, and record what the other does: neither tells the other.
        Then an example copy beside a
        normal one, both saving to one folder: each finishes its own stems, and
        neither removes the other's work
12. [ ] **Withdraw a model.** Install one, let it split a recording, and leave
        Stems on. Then start a build whose catalog no longer has the entry **and
        lists its id in `revokedModelIDs`**: the model's files are gone, Stems is
        off, and the finished stems and the recordings are still there. Leaving the
        entry out is not enough: an installed model stays in use
13. [ ] **A USB stick.** Record at least a minute to it. While its stems are being
        made, eject it in the Finder: it ejects, without a message that it is in
        use. Plug it in again: the stems are made, and no hidden
        `.homerec-stems-…` folder is left beside them. Do it again and **pull the
        stick out** instead (nothing else on it): no failure is shown, and the
        stems are made when it returns. Disk images cover the eject in the suite,
        but not a real stick being pulled

## Stems on real hardware, before it ships

For **v1.4.0**, the first release with Stems, and for any later release that
changes Stems, its model, the capture path, quitting, or the updater. CI runs a
stand-in model on a virtual Mac. It never sees the real model, the GPU, a memory
warning, a real quit or a real update.

A release that only **withdraws** a model, with no replacement, needs none of this. It
needs the checks in "Turning Stems back" in
[`distribution/releasing.md`](distribution/releasing.md) and the usual manual pass. A
release that offers a replacement needs the full list.

**Every row ends as a number, a pass or fail, or `NOT RUN` and why.** An empty row
is not a pass, and neither is `unknown`. What the section above already covers isn't
repeated here.

### Before you start

| Machine | Rows |
|---|---|
| **8 GB M1**, a fanless one if there is a choice | All of A to F, without F's two Sparkle rows |
| **Apple silicon, 16 GB or more** | All of A to F |
| **A Mac with macOS 15** | G |
| **An Intel Mac**, if there is one | The Intel row of A |

- **The build** is the preserved, notarized candidate, except where a row says
  otherwise. The run log says which build each row used.
- **The model** is the exact file that will ship, by its SHA-256: the
  one in `ModelCatalog.shipped`. Numbers measured with another model don't count
  here. *(Until a released build offers a model, use the Debug app with
  a local file, as in [`stems-dev.md`](stems-dev.md), and write that down.)*
- **The Debug app** has Stems only when it is started with the command in `stems-dev.md`.
  Opened from the Dock it has none, so use the command each time a row says "open the app".
- **A borrowed Mac** has no repository. On your own Mac, make a folder to carry, and add
  the 2-minute sound for D:

  ```bash
  tools/stems/StemsSpike/make-kit.sh <model.mlpackage> <folder>
  scripts/stems/verify-continuity.sh --make-fixture <folder>/glitch/short.wav --minutes 2
  ```

  Take the notarized DMG with you, or the Debug app and the model. There, work in that
  folder, and use `./soak-sample.sh` in B and `glitch/verify-continuity.sh` in D. If it
  says there is no Python with numpy, bring D's recordings back, and judge them and run
  the self-test on your own Mac.
- **Only on your own Mac:** the two Sparkle rows of F, and the tests at the end.
- The kit's speed test can't replace B and C: **only the app reacts to memory warnings**.
- Plug in the charger, turn Low Power Mode off, and close other apps. Splitting
  waits on battery, and a row that waited proves nothing.
- **A long split** below means one that takes at least a minute. B gives you the `rtf`:
  60 divided by it is how many seconds to record. At 0.02 that is 50 minutes, at 0.1 it
  is 10. Nobody has measured an M1 yet.
- **Two long recordings are enough**, because an interrupted split starts again from the
  beginning. Make the first for D and for quitting and the crash in F. Make the second just
  before C, and record nothing after it: a failure is shown only for the newest recording.
  The second Sparkle row of F needs one more.
- **Order on the borrowed Mac:** "No request before Download" first, while there is no
  model. Then the rest of A → B → D → F → C → E. One day covers B and D, the two that
  decide about 8 GB Macs. All of A to F may take two. Write `NOT RUN` for what is left.
  The last row of E really is the last.
- **On your own Mac** the order is the same, with F's two Sparkle rows around it: 1.3.x →
  1.4.0 before anything else, while Stems was never on, and the other one before E.

Keep the evidence outside the repository:

```bash
EVID=~/HomeRec-acceptance/stems/$(sysctl -n hw.model); mkdir -p "$EVID"
{ sw_vers; sysctl -n machdep.cpu.brand_string hw.memsize; } > "$EVID/machine.txt"
```

Quit every other Home Rec, and say in the same Terminal window which app you are testing.
For the candidate:

```bash
APP_ID=com.mdebritto.HomeRec; DATA=~/Library/Application\ Support/Home\ Rec
```

For the Debug app, this line instead:

```bash
APP_ID=com.mdebritto.HomeRec.debug; DATA=~/Library/Application\ Support/Home\ Rec\ Debug
```

A new Terminal window has forgotten `EVID`, `APP_ID` and `DATA`: paste them again.

At the end of each day, save what the app logged. No line names a file. Run no tests on
that Mac before: their lines look the same.

```bash
/usr/bin/log show --style compact --last 12h --predicate \
  'subsystem == "com.mdebritto.homerec" AND category == "stems"' > "$EVID/stems-$(date +%F).log"
```

### The exact file, before anything else

On your own Mac, once per model file. First get the file from the address in the catalog,
not from the folder it was made in, and check it with `scripts/stems/verify-model.sh`. The
first two rows need no notarized app: every build checks the file's SHA-256 before it uses
it, so what is measured here is what people get.

- [ ] **The same result as the original model:** the parity check in
      `tools/stems/python` gives at least 60 dB for the worst stem, on the GPU and through
      the app's own Swift code. Its README has the command for each model. Record the number
- [ ] **No broken numbers:** the same run finds no NaN and no infinity
- [ ] **By ear, in the notarized build:** the owner makes stems of three real songs, one
      with drums in front, one with a quiet verse and one that is dense and loud, and
      accepts all three. Record the date, not the titles
- [ ] **The notice beside the file:** open the page the model is downloaded from. The
      licence, the copyright line and the permission say the same as `NOTICE` and About

### A. Only where it can run, and nothing before Download

- [ ] **No request before Download.** Do this first: it needs a Mac that has never had
      the model. Open the app and wait for a minute, so that the update check is over.
      Start the line below, open the terms, press **Not now**, and open them again. It
      prints nothing. Now press Agree and Download: it prints a connection, which shows
      that it can. *(Needs a hosted model. The examples make no request.)*

      ```bash
      while sleep 0.2; do /usr/sbin/lsof -nP -i -a -p "$(pgrep -x HomeRec)"; done
      ```

- [ ] **The log agrees:** the first `model.download start` is later than the press,
      and `model.verify ok` and `model.compile secs=…` follow it. Record the seconds
- [ ] **The model isn't backed up:** `tmutil isexcluded "$DATA/Models"`
      prints `[Excluded]`
- [ ] **Under Rosetta.** With Stems on, quit. In Finder: Get Info → **Open using
      Rosetta**, then open the app. Activity Monitor's Kind column says Intel. There
      is no "Split into Stems" in the ••• menu and nothing of Stems in Settings, and
      a 15-second recording gets no stems folder. Untick Rosetta afterwards. *(Needs the
      candidate. A Debug build is made for this Mac's chip only.)*
- [ ] **On an Intel Mac:** the same, without the Rosetta steps

### B. A 1-hour recording finishes

**On the 8 GB M1 this row decides whether 8 GB Macs get Stems at all.**

**This row must let the Mac go to sleep.** The app itself keeps a plugged-in Mac awake
while it splits, and sleep makes a split start again from the beginning. So don't use
`caffeinate`, close every other app that plays or shares something, and in System Settings
let the Mac sleep when the display is off, and turn the display off after 1 minute. Write
down what was set before, and put it back afterwards.

**Record loud music**, as loud as finished songs are: a loud recording can be split twice,
and that is the slowest case. The model must be the package that will ship, with its own
overlap: a package with less overlap is faster and proves nothing here.

Open the app, wait a minute, and record an hour of it in WAV. Just before you press
Stop, start this in Terminal. It asks for no password:

```bash
scripts/stems/soak-sample.sh --save "$EVID/hour.txt"
```

Press Stop, and stop the music too. A minute later, and once more after the split, ask in
another window what keeps the Mac awake:

```bash
pmset -g assertions | grep -F "Splitting stems"
```

In between, don't touch the Mac. Press Control-C when the line
under Show in Finder has gone. Copy the summary.

- [ ] **It finishes:** the stems folder has four files, each as long as the recording,
      and the log has `stems.done`. Record its `secs`, `rtf` and `runs`: with `runs=1`
      the recording wasn't loud enough for the slowest case, and `secs` could double
- [ ] **The Mac stayed awake for it:** the display went off, the `pmset` line showed
      `PreventUserIdleSystemSleep` during the split and nothing after it, and there is no
      `stems.pause … reason=sleep` line
- [ ] **It didn't start over:** count the `stems.pause … reason=memory` lines. Record
      the number, even if it is 0
- [ ] **Highest memory** is under 1536 MB
- [ ] **Memory over the middle 80 %** is at most 200 MB apart: it doesn't grow
- [ ] **Swap growth** and **highest swap** are under 500 MB, and the highest memory
      pressure isn't 4
- [ ] **Five 3-minute recordings**, one after another, with the sampler running again and
      another file name: split in the order you made them. Memory after the fifth is within
      50 MB of memory after the first
- [ ] **Heat:** record each `stems.pause … reason=thermal`. It can't be forced. If
      there was none, write "heat pause not seen on hardware"

### C. Low memory can't make a split repeat for ever

A split that is stopped by low memory uses up one of its three attempts. So
does a crash. Every other interruption gives the attempt back. `memory_pressure`
pretends, and needs an administrator's password. On an 8 GB Mac use `warn`. With 16 GB
or more, use `critical`: such a Mac ignores a warning.

```bash
sudo memory_pressure -S -l warn -s 20
```

Use a long split of the newest recording, and record nothing meanwhile.

- [ ] **The first time.** Run it while the split runs. The line says **Stems paused**, and
      the log has `stems.pause … reason=memory`. About a minute after it ends, the split
      starts again by itself
- [ ] **The third time.** Do it in the second and the third attempt too. The line says
      **Stems failed**, and no fourth attempt starts. The recording still plays
- [ ] **Try again** on that line starts it afresh, and it finishes

### D. A recording made during a split is perfect

The steps, the sound to play and the meaning of each verdict are in "Is a take
perfect while stems are separated?" in
[`tools/stems/python/README.md`](../tools/stems/python/README.md). The output in use
must be at **48,000 Hz**. Use the 10-minute sound for the control, and the 2-minute one
for the three recordings during a split.

- [ ] **The detector can fail, today, on this Mac:**
      `scripts/stems/verify-continuity.sh --self-test` ends with SELF-TEST PASSED
- [ ] **The control recording**, with no split running, is CLEAN. If it isn't, stop:
      the rest of D would prove nothing
- [ ] **Three recordings during one long split**, early, in the middle and late. First do
      F's five quits with no split running. Then make the long recording. Run
      `shasum -a 256` on it right after Stop, and keep the result for F. The split starts
      again from the beginning after each of the three, so wait until it is where you want
      it. Each is CLEAN, and each has its own `stems.pause … reason=take` line

      *F needs this split unfinished.* Whenever you need time, and after the third
      recording, unplug the charger or turn on Low Power Mode: the split waits. Undo that
      when you go on
- [ ] **The pause:** the largest `latency_ms` of those lines is at most 1000. If it is
      more and the recordings are CLEAN, the owner decides whether to accept it

### E. The recording is never touched

- [ ] **The same bytes.** For one recording each in WAV, FLAC and M4A, run
      `shasum -a 256` on it right after Stop, and again after `stems.done`. Both are
      equal
- [ ] **The four files:** WAV gives WAV, FLAC gives FLAC, and M4A gives **WAV**.
      `afinfo` shows 48,000 Hz for WAV and FLAC, and 44,100 Hz for the stems of an M4A.
      The length is the recording's for WAV and FLAC. Nothing named `.homerec-stems-…`
      is left beside them (`ls -A`)
- [ ] **Not split, and nothing said about it:** a microphone recording, one under 10
      seconds, a silent one and a recovered one
- [ ] **Little space.** Make a disk image, and choose it as the save folder:

      ```bash
      hdiutil create -size 4g -fs APFS -volname HRStems /tmp/hrstems.dmg && hdiutil attach /tmp/hrstems.dmg
      ```

      Record 20 minutes in WAV. When the split has started, fill the image, all but
      500 MB:

      ```bash
      free=$(df -m /Volumes/HRStems | awk 'NR==2 {print $4}')
      dd if=/dev/zero of=/Volumes/HRStems/fill bs=1m count=$((free - 500))
      ```

      The line says **No space for stems**, no part of a stem is left (`ls -A`), and a
      new 1-minute recording there still works. If the split finished first, the row wasn't
      tested: do it again with a longer recording and a larger image. Afterwards choose
      your own save folder again, eject the image, and delete `/tmp/hrstems.dmg`
- [ ] **During the first setup.** Do this last, when nothing is waiting to be split:
      deleting the model drops every waiting recording. Quit, move `Models` in `$DATA` to
      the Trash, open the app and set up Stems again. (The Debug app does that by itself.)
      While the window says "Setting up…", record the 2-minute sound, as in D. It is CLEAN

### F. Quitting and updating during a split

- [ ] **Quitting stays quick.** Time it five times with no split running (do these
      before you make D's long recording), and five times during the long split of D: it
      starts again each time you open the app. The slowest during a split is at most
      **1 second** longer than the slowest without one, and the log has `stems.cancel … reason=quit`.
      macOS asks once whether Terminal may control Home Rec: don't count that try.

      ```bash
      time (osascript -e "quit app id \"$APP_ID\""; while pgrep -xq HomeRec; do sleep 0.05; done)
      ```

- [ ] **A quit doesn't count against the recording.** After the last quit during a split,
      and before you open the app again:

      ```bash
      grep -o '"attempts" *: *[0-9]*' "$DATA/Stems/queue.json"
      ```

      The recording that was being split has `0`. The tests can't show this: they don't
      end the real app

- [ ] **A crash.** During a split, use Force Quit. The recording is in its folder, and `ls`
      shows no stems folder for it. Open the app: nothing is offered for recovery, and the
      split runs again
- [ ] **It still finishes.** After D's three recordings, the five quits and the crash, let
      that split run. It ends in `stems.done`, because only the crash used up an attempt.
      The recording is unchanged: compare `shasum -a 256` with the one you kept in D
- [ ] **1.3.x → 1.4.0 through Sparkle**, as in "N → N+1" above. Stems is off, and
      Split into Stems is in the menu
- [ ] **1.4.0 → a newer build through Sparkle, with Stems on and a split running.**
      Both are scratch builds of this source with different build numbers. In the older one,
      set up Stems, unplug the charger, and make a long recording. When the update is ready
      to install, plug the charger in, wait for the split to start, and install. Check:
      - [ ] the update doesn't wait for the split, and the log has
            `stems.cancel … reason=quit` at the time of the relaunch (the app doesn't tell
            an update from a quit)
      - [ ] after the relaunch Stems is still on, and nothing is downloaded again
      - [ ] the split runs again and finishes, and the recording is unchanged

### G. macOS 15

- [ ] **One recording and one split** on a Mac with macOS 15: four files, and the
      recording plays from start to end. Record the exact version and the chip

### What a failure means

| What happened | What to do |
|---|---|
| D is CLEAN and the pause is at most 1 second | 8 GB Macs get Stems |
| D is CLEAN and the pause is longer | The owner accepts the measured pause, or 8 GB Macs don't get Stems |
| The 1-hour recording doesn't finish on the 8 GB M1 | 8 GB Macs don't get Stems |
| D has a GLITCH on the 8 GB M1 | 8 GB Macs don't get Stems. Run D on an M1 with 16 GB |
| No 8 GB M1 was found in time | 8 GB Macs don't get Stems |
| G failed or wasn't run | Stems needs macOS 26 |
| Anything in E or F failed, or D on a Mac with 16 GB | Stems doesn't ship until it is fixed |

Both limits are values in `CapabilityProbe.swift`. The README, the release note and the
support answers name them, so they change in the same commit.

### The eleven tests CI can't run

Nine are skipped unless asked for. The last two pass without doing anything. The first
three open real popovers, so don't use the Mac while they run. Put the variable first,
exactly as written: `xcodebuild` passes it on only with `TEST_RUNNER_` in front. Run them
**after** you have saved the log: tests write the same kind of lines into it.

- [ ] **1 to 3. Settings and the menu bar popover, really open.** The command is item 9
      in the builder's list above
- [ ] **4 to 7. Pictures of the Stems panel** in every state. Look at them afterwards:

      ```bash
      TEST_RUNNER_HR_STEMS_SETTINGS_SNAPSHOT=/tmp/stems-settings xcodebuild test \
        -project HomeRec/HomeRec.xcodeproj -scheme HomeRec -destination 'platform=macOS' \
        -only-testing:HomeRecTests/StemsSettingsSectionSnapshots
      ```

- [ ] **8. A minute of music through the real model**, as the app would do it:

      ```bash
      TEST_RUNNER_HR_STEMS_MODEL_ARCHIVE=/path/to/model.aar xcodebuild test \
        -project HomeRec/HomeRec.xcodeproj -scheme HomeRec -destination 'platform=macOS' \
        -only-testing:HomeRecTests/StemsRealModelTests
      ```

- [ ] **9. The microphone entitlement.** It needs a signed build, so leave
      `CODE_SIGNING_ALLOWED=NO` out:

      ```bash
      xcodebuild test -project HomeRec/HomeRec.xcodeproj -scheme HomeRec \
        -destination 'platform=macOS' -only-testing:HomeRecTests/InfoPlistTests
      ```

- [ ] **10 and 11. Pictures of the line under a recording**, in every state. Without the
      variable they pass and write nothing, so check that the folder has pictures:

      ```bash
      TEST_RUNNER_HR_STEMS_LINE_SHOTS=/tmp/stems-line xcodebuild test \
        -project HomeRec/HomeRec.xcodeproj -scheme HomeRec -destination 'platform=macOS' \
        -only-testing:HomeRecTests/StemsStatusLineSnapshots
      ```

A run in which the first nine were **skipped** also ends in "TEST SUCCEEDED". Look for the
test's name with "passed" beside it.

### For the run log

A release with Stems has these lines under its heading, and the table:

```markdown
- Stems: full, 8 GB M1 (MODEL, macOS VERSION) and 16 GB (MODEL, macOS VERSION)
- Stems model: ID@VERSION, SHA-256 `DIGEST`

| | 8 GB M1 | 16 GB or more |
|---|---|---|
| The exact file: worst stem in dB, broken numbers, three songs, notice | | — |
| 1-hour recording: seconds, runs, memory pauses, stayed awake | | |
| Highest memory, middle 80 %, swap growth, highest swap | | |
| Control recording, recordings during a split | | |
| Longest pause (ms) | | |
| Slowest quit, without and with a split (s) | | |
| Low memory three times | | |
| Sparkle, with a split running | | |
| macOS 15 | | |
| The eleven tests | | |
```

When a release changes none of what the first paragraph names, one Mac is enough, with
the WAV part of E's first row, the control and one recording of D, and the quit row of
F. The first line then begins `- Stems: short,`.

While Stems ships, `scripts/check-docs.sh` fails without that first line, or while it
still has the capitals in it. A release that only withdraws a model needs no such line.

## Recording anything new?

Add a check here in the same commit. A check that lives only in someone's head
is the failure mode this file exists to prevent.

---

# Run log

Newest first. Record what was checked, what was *not*, and by what means — a run
that doesn't say what it skipped is indistinguishable from a complete one.

Starting with v1.2.0, begin the entry with `## vVERSION — Summary, YYYY-MM-DD`
and put the following two lines under that heading. Substitute the full
40-character source commit from the clean build checkout and the 64-character
SHA-256 of the preserved DMG used for acceptance. Use lowercase hexadecimal.

```markdown
- Tested source commit: `FULL_SOURCE_COMMIT`
- Tested DMG SHA-256: `PRESERVED_DMG_DIGEST`
```

## v1.3.0 — signed install, update and recording, 2026-12-20

- Tested source commit: `5efa73254373a0ca54be82de79dc35d38c10edae`
- Tested DMG SHA-256: `e73fa3eb13b1aedecffe4aa344415ac1fed00fbc9353b0a019360e8bd5d7f8de`

On Apple silicon with macOS 26.6.2, using the same preserved 2,939,572-byte
DMG for the direct install and Sparkle rehearsal.

- The signed unit suite passed 468/468, including the microphone entitlement.
  All three UI launch tests passed. Thread Sanitizer ran 468/468 with no
  reports or host crashes.
- Apple accepted both notarizations. Both stapled tickets, the canonical
  checksum, image integrity and Applications link passed. The installed
  universal app passed strict deep signature validation and Gatekeeper
  (Notarized Developer ID). Hardened runtime and audio input were enabled.
- Verified build 10300, minimum macOS 15.0, the pinned enclosure and length.
  CryptoKit verified the DMG signature with the installed 1.2.0 public key.
- In an isolated Applications subfolder, a signed 1.2.0 build pointed to a
  loopback feed downloaded the entire image and updated in place. After quit
  and reopening, 1.3.0 used the production HTTPS feed. All 71 files and links
  matched the direct installation. The original 1.2.0 installation stayed intact.
- With an existing grant, the upgraded app was ready to record. Selected a
  temporary folder, recorded and stopped. The stereo 48 kHz, 16-bit WAV
  contained the generated 523 Hz tone in both channels for a 5.68 s take.
  The direct install restored the folder, filename, drag affordance and
  Show in Finder action. Reset to Desktop kept the previous take available.

**Coverage limits.** Finder automation timed out, so selection and a physical
cross-app drop were not confirmed. No fresh privacy reset, Intel hardware,
external inputs, physical disk removal, forced crashes, full format matrix,
VoiceOver, invalid staging signature or mid-recording update race in this pass.
The staging check used an Applications subfolder and an existing grant.

## v1.2.0 — signed-product pass and first update rehearsal, 2026-11-16

- Tested source commit: `7a91565e48cc7436789a413d21e80802e82a614a`
- Tested DMG SHA-256: `c58f0392cdd016583529b7cb0582e9e3ff8debc81785b781b4a8527a2c912b80`

**Run on the preserved, notarized candidate** (2,765,639 bytes), built from a clean
detached checkout of the commit above, on arm64 macOS 26.6.2. A person was at the
machine for every item under "by a person"; the mechanical items were read from
the artifact, the process list, the staging feed's access log and `tccd`'s log.

Two faults on the test Mac interrupted the run. Neither is in this build, and
both are recorded under "What went wrong on the test Mac" because the next
tester will meet them.

### Passed — mechanically

- App and DMG notarization **Accepted**; `stapler validate` passed; the SHA-256
  sidecar matched.
- The app inside the DMG: `accepted`, `source=Notarized Developer ID`; strict
  deep signature verification; team `S3J47F2UXA`; `x86_64 arm64`; carries
  `com.apple.security.device.audio-input`.
- Bundle reports **1.2.0 / 10200**, minimum macOS 15.0, matching the project and
  the appcast item. The item's enclosure is version-pinned and its `length`
  equals the DMG's byte count.
- The update dialog's text is the 1.2.0 CHANGELOG section.
- After the update: one bundle at `/Applications/Home Rec.app`, 1.2.0 / 10200,
  feed back on `https://homerec.app/appcast.xml`, signature and Gatekeeper as
  above.
- ⌘Q mid-take left files that open with a real duration and no repair:
  M4A 16.3 s, WAV 14.4 s, FLAC 10.2 s (`afinfo`).
- A force-quit FLAC reported 15.0 s after Recover.

### Passed — by a person at the machine

**Opened from inside the disk image**

- Translocated: the DMG was given `com.apple.quarantine` first, and the running
  path contained `/AppTranslocation/`. ⚠️ The window's "Move to Applications"
  and the tooltip wording were **not reported** for this launch; see Not run.
- Not translocated (attribute removed, image ejected and mounted again; the
  running path was `/Volumes/Home Rec/Home Rec.app`): recording works; the update
  row is greyed with the read-only-volume sentence, idle and while recording.

**N → N+1, for the first time.** N was the `v1.1.3` tag built with Developer ID
signing, its feed pointed at `127.0.0.1:8765`, installed in `/Applications`.
N+1 was the preserved candidate, served by `scripts/staging-feed.sh` at 80 KB/s.

- A grant made to N at another path carried to the `/Applications` copy with no
  prompt. Same signature, different path: **the signature decides, not the path.**
- **Tamper check.** One character of `edSignature` changed within the base64
  alphabet (still 64 bytes). The access log shows the whole payload served
  (2,765,639 bytes in 35.2 s) before Sparkle refused with "The update is
  improperly signed and could not be validated." N stayed at 1.1.3.
- **Interlock.** Record was pressed during the throttled download. Sparkle
  reached "Ready to Install" 35 s into the take; **Install and Relaunch** did not
  restart the app; the update row was greyed while recording. On Stop the app
  relaunched by itself as 1.2.0. The take, just under two minutes, plays to the end.
- Same path, same name, one copy. Screen Recording and Microphone grants
  **survived**: 1.2.0 recorded with no prompt, and `tccd` logged no code
  requirement mismatch after the update.
- Against the live feed, 1.2.0 reports "1.1.3 is currently the newest version
  available", which is the right answer before publication.

**The installed 1.2.0**

- **Report a Problem** offers Open Email Draft, Copy Diagnostic Report and
  Report on GitHub. **Open Email Draft produced a Mail draft to
  `support@homerec.app`** with the versions and log lines, on a Mac where Mail
  has an account. This path had never been seen working. The copied report held
  the versions and three log lines, with no home path.
- The last recording survives ⌘Q and a relaunch: no welcome screen, the row is
  shown, Reveal selects the file (BL-143).
- Force-quit mid-take: FLAC does not play as found, is listed, Recover repairs
  it and it plays. M4A is listed, recovers, plays, and **is not offered again**
  after a relaunch (BL-140a).
- ⌘Q mid-take in WAV, M4A and FLAC: each file plays without Recover, and
  Recovery lists nothing afterwards. Quitting idle is instant.
- **Per-app capture** records the selected app and the take plays back.
  Reported by the tester after the entry was first written; whether a second
  app playing at the same time stayed out of the file was not reported.
- The window stays readable over a light desktop.
- Check for Updates clicked repeatedly, including with its window open: never a
  second window, never a click that does nothing.
- **Thread Sanitizer with real ScreenCaptureKit.** The candidate source built
  with `-enableThreadSanitizer YES` and Developer ID signing, so it used the
  existing grant. One 27.6 s All System Audio take in FLAC: **0 reports**.

### Not run — and why

- **macOS 15 launch-and-record.** No macOS 15 machine or VM was available. The
  deployment floor is still unexercised by anything.
- **The translocated window and tooltip wording.** The launch was confirmed
  translocated; what the window and the update row said was not reported.
- **BL-143's second half**: moving the file, pressing Reveal, and the row staying
  gone after a relaunch. Not confirmed.
- **A take that failed, then ⌘Q at once (BL-171c)**, and the mic-unplugged
  items. No unpluggable microphone at the machine.
- **Per-app capture and microphone under Thread Sanitizer.** One All System
  Audio take only.
- **Microphone at 44.1 kHz**, per-app isolation against a second app, the
  permissions block from a reset, accessibility, and the reskin state sweep. Not repeated in this run.
- **Arrival of the emailed report** in the support inbox. The draft was sent;
  delivery was not confirmed in this run.
- **The CI-read items** (strict-concurrency warning split, the Thread Sanitizer
  table, the suite count). To be read from the release commit's CI run; `main`
  at `bff1d83` was green on Docs check, Unit tests and Release build.

### Observed, not failures

- Clicking **Install and Relaunch** while recording gives no feedback that the
  update is waiting for the take. This was 1.1.3's gate doing the updating.

### What went wrong on the test Mac

- **A stale Screen Recording grant.** A Debug build shares the shipped app's
  bundle ID under a different signature. The TCC entry was re-created while one
  was running, and from then every Developer ID copy was refused: `tccd` logged
  "Failed to match existing code requirement" 477 times, and the Settings
  toggle changed nothing. Cleared with `tccutil reset ScreenCapture` and
  `tccutil reset Microphone`, then granted from a Developer ID copy. **Do not
  run a Debug build during a pass.**
- **Settings that would not persist.** From earlier the same afternoon,
  `cfprefsd` rejected every preferences read and write for the app's domain
  ("Path not accessible"), in the released 1.1.3 as well, so the welcome screen
  returned on every launch and no last recording was kept. The preferences file
  carried a quarantine attribute stamped by `cfprefsd`. Removing the attribute
  and restarting `cfprefsd` cleared it; the trigger was not identified. BL-143
  and BL-140a were checked after the fix.

### Filed from this run

- The app cannot tell "never granted" from "listed but refused", and a
  permission failure at Record blames missing audio. Planned for 1.2.1.
- The release guide's build block fails in zsh (`status` is read-only there).

## v1.1.3 — signed-product pass, 2026-09-17 · `18bdd6a`

**Run against the notarized DMG**, which is what makes this entry different from
every previous one. v1.1.2's entry closed with "every signed-product check — not
run"; this is that pass. The artifact tested was built from `5eea369` and
reported **1.1.2 / 10102**, because the version bump to 1.1.3 came after. The
code is identical to what ships — `18bdd6a` is `5eea369` merged — so the only
difference between the tested artifact and the release artifact is the version
string and the CHANGELOG. **The release DMG itself has not been re-tested.**

⚠️ **v1.1.2 was never released.** No tag, no GitHub release, no notarization
submission. The live appcast still advertised 1.1.1 during this run, confirmed by
fetching it. Every user was on 1.1.1, so 1.1.3 folds 1.1.2's CHANGELOG section
into its own — otherwise the update dialog would have described two fixes while
silently delivering six, including a crash.

### Passed — on the notarized artifact

- App and DMG notarization both **Accepted** (`a1cab638…`, `7768a36a…`).
  `stapler validate` passed; SHA-256 matched the sidecar.
- Gatekeeper: `accepted`, `source=Notarized Developer ID`.
- Packaged bundle carried `com.apple.security.device.audio-input`, hardened
  runtime `flags=0x10000(runtime)`, team `S3J47F2UXA`.
- **Translocated launch, for real.** The DMG was given a `com.apple.quarantine`
  attribute first. ⚠️ **Without that the check is worthless** — a locally built
  DMG carries no quarantine, Gatekeeper never translocates it, and the app runs
  at its real path while the tester records a pass. Confirmed genuine by reading
  the running process path: `/AppTranslocation/…/d/Home Rec.app`.
- Translocated state showed "Move to Applications", blocked recording, and the
  update row greyed with "Home Rec can't update from this location. Quit, drag it
  to your Applications folder, and open it from there."
- `/Applications` install: update row **enabled**; the check reached the live
  feed (HTTP 200) and correctly reported no update (1.1.2 installed vs 1.1.1
  advertised).
- Mid-recording: update row greyed with "Installing an update restarts Home Rec,
  which would end the recording." Capture Source section correctly hidden.
- Both tooltips matched their source strings exactly, exercising BL-148a's
  precedence in both directions.

### Not run — and why

- **The repeated-check sub-case** — clicking an enabled Check for Updates several
  times in succession. Not reached before the release was cut.
- **The N-1 → N update rehearsal.** Still the largest untested surface: no
  scratch N+1 was built, so nothing here proves an update installs, relaunches at
  the same path, keeps its name, or preserves TCC grants. This has now been
  deferred across four releases.
- **The functional matrix** — permissions, the recording matrix per source,
  crash/quit durability, the reskin state sweep. Covered by the automated suite
  and v1.1.2's manual pass on the same code; not repeated here.
- **The release artifact itself.** See above: tested at 1.1.2, shipping as 1.1.3.

### Filed from this run

- **BL-180** — the checklist has no translocated-launch item at all, and only one
  packaged-app item. The checks reported "incomplete" on PR #35 were never on it.
- **BL-181** — notarytool credentials have no refresh procedure, and a stale one
  fails after archive and signing rather than as a pre-flight. The failure here
  was an Apple ID **lock**, not an expired password — the 401 text says so, and
  the docs do not mention that cause.

## v1.1.2 — partial, 2026-09-07 · `abe306e`

**Run against a locally built, Developer ID signed app — not the notarized DMG.**
1.1.2 / build 10102, team S3J47F2UXA, hardened runtime, with
`com.apple.security.device.audio-input` present. Bundle identifier is the real
one, so TCC behaviour is genuine. **Nothing here covers notarization, stapling,
Gatekeeper, or install-location behaviour**, all of which need the DMG.

### Passed — by a person at the machine

**The full crash/quit durability matrix, six for six.** This is the first time
either half has been run end to end, and the two halves are deliberate
opposites: a force-quit *should* leave a file needing repair; pressing Quit
should not.

| | ⌘Q, plays as found | Force-quit |
|---|---|---|
| **FLAC** | ✅ | ✅ unplayable as found, Recover repairs it, plays |
| **WAV** | ✅ | ✅ plays as found |
| **M4A** | ✅ (twice) | ✅ plays as found |

Evidence, at byte level rather than by impression:

- **FLAC force-quit → Recover → plays.** `recording_2026-09-07_18-41-15.flac`
  went from a fully zeroed STREAMINFO and no decodable duration, to blocklen
  `0x22` / blocksize `0x1200` / 48 kHz, `afinfo` reporting 41.376 s. A second
  file, `_18-48-32.flac`, repaired independently to 59.100 s. **The payload was
  intact throughout; only the 38 header bytes were missing**, exactly as
  `AudioFileRecovery` documents.
- **FLAC ⌘Q.** `_18-52-54.flac`, 826,886 bytes: real STREAMINFO *and* a
  non-zero MD5 signature, which only `finalize()` writes. 4.360 s.
- **WAV ⌘Q.** `_18-54-38.wav`: header claims 2,496,000 data bytes and the file
  holds exactly 2,496,000. 13.000 s.
- **WAV force-quit.** `_19-57-40.wav`: header claims 2,949,120 while the file
  holds 3,025,920 — **76,800 bytes behind, precisely 0.400 s** at 192,000 B/s.
  Plays as found, 15.360 s. That lag is the header rewrite every 32 buffers
  (~0.68 s) behaving as designed: a hard kill loses only the audio since the
  last rewrite. This is why a severed WAV plays where a severed FLAC does not.
- **M4A ⌘Q, twice.** `_19-16-22.m4a` (6.360 s) and `_19-17-32.m4a` (6.640 s),
  both flat `ftyp mdat moov` with **no `moof`** — the structure only a completed
  `finishWriting` produces.
- **M4A force-quit.** `_19-18-35.m4a`, 549,282 bytes: `ftyp mdat moov` plus
  **15 `moof` fragments**, playing as found at 15.974 s. Fifteen fragments for
  ~16 s matches `movieFragmentInterval` = 1 s exactly. Before BL-016 there were
  no fragments and no `moov` until the end, so a force-quit lost the whole take.

### Passed — mechanically

- Full unit suite: **332 tests, 331 passed, 0 failed, 1 skipped** (the skip is
  `microphoneEntitlementIsInTheProduct`, expected on an unsigned test host).
- Release build passes.
- Swift 6 error count has not grown: **1** (`PermissionGrantWatcher`), a name
  already in the baseline set. Per TD-008 this count is a floor, not a total, so
  it is read as "not grown" and never as "improved".
- `MARKETING_VERSION` verified against the **built product's**
  `CFBundleShortVersionString`: 1.1.2, `CFBundleVersion` 10102.
- `CHANGELOG.md` describes what the user experiences: four entries.
- README describes the app that is shipping: badge and footer at 1.1.2.
- Site parity: the appcast advertises 1.1.1 and `releases/latest` resolves to
  v1.1.1. Correct pre-release state. **Recheck after publishing.**

### ⚠️ Open question, not resolved

**Recover Recordings listed three files when only one qualified.** At the time,
the only file meeting `isUnfinalized` was `_19-18-35.m4a`; the two FLACs had
already been repaired earlier in the session and had populated STREAMINFO, so
`FLACEncoder.isUnfinalized` (`head[4..<42].allSatisfy { $0 == 0 }`) returns
false for both and the scanner should skip them.

Two candidate explanations, not distinguished:

1. The Recovery window is a shared singleton and refreshes on `.onAppear`, so
   reopening it may show rows from an earlier scan. A display-refresh bug.
2. The scanner is genuinely offering already-repaired files, which would break
   the "Recovery never touches a file that finished normally" invariant on this
   very page.

The cheap test is to reopen the window and count the rows: one is correct, three
is not. **This was not run.** Related in family to BL-140a, already filed: the
handled-set is session-scoped, so a recovered file reappears after relaunch.

### Not run

- **Permissions and first run** — `tccutil reset`, the prompt, and the denial
  paths.
- **Recording per source** — system audio, per-app, microphone.
- **Accessibility**, on any surface.
- **The reskin over a light desktop** — the highest-value visual check, and the
  one the snapshot harness structurally cannot perform: it renders on a
  deterministic flat backing while `GlassWindowGround` samples the real desktop.
- **Every signed-product check** — notarization, stapling, Gatekeeper, install
  location, and the update rehearsal. These need the notarized DMG.

## v1.1.1 — ⚠️ RECONSTRUCTED, not a contemporaneous pass, 2026-08-22 · `c877b37`

**This entry was written on 2026-09-07, sixteen days after the release, because
there was no entry at all.** v1.1.1 shipped — the release that fixed microphone
recording — and the run log stopped at v1.1.0. It is reconstructed from the
release session's own records and from artifacts that can still be checked
today. **It is evidence of what was done, not evidence that the checklist was
followed.** Treat it as a gap that has been documented, not closed.

That gap is why `scripts/check-docs.sh` now fails when the newest run-log entry
does not match `MARKETING_VERSION` (BL-179). An unenforced checklist gets
skipped exactly when the release feels urgent, which is exactly when this
project's history says it is needed: **the automated suite has passed while a
shipped feature was broken three separate times.**

### Re-verified on 2026-09-07, independently

| Check | Result |
|---|---|
| Appcast entry matches the published asset | ✅ `length="2667020"` equals the real `HomeRec.dmg` byte size from the GitHub releases API |
| Live feed reachable | ✅ `https://homerec.app/appcast.xml` returns 200 |
| Release notes render as our own copy | ✅ the 1.1.1 item carries inline `<description><![CDATA[…]]></description>`, not `releaseNotesLink` |
| Tag resolves to the released source | ✅ `v1.1.1` → `c877b37` |

### Recorded at release time — from the session, not re-checked here

- Notarized artifact reported 1.1.1 / 10101, with
  `com.apple.security.device.audio-input` present, stapled, and Gatekeeper
  reporting "Notarized Developer ID". Checked on the **notarized** artifact
  rather than a Debug build, which is the only form of this check that means
  anything.
- Checksum verified end to end from build to published asset.
- Microphone capture verified on hardware 2026-08-21: with the interface
  confirmed at 44.1 kHz *before* the take, the recording landed at exactly
  1000.0 Hz — 1.0000×, no resampling error.
- BL-168 confirmed by observation: v1.1.0 reinstalled, the update re-run, Home
  Rec's own notes rendered in the dialog, installed to 1.1.1 with the
  entitlement present.

### ⚠️ Not run — and still not run

Nothing below has been performed against the v1.1.1 build. This is the honest
list, not a formality:

- **The "Every release" block at the top of this file.** `check-docs.sh`, the
  Swift 6 error count, and the site-parity check have no record for this release.
- **The 25-state reskin sweep**, and in particular **glass over a light
  desktop** — the highest-value single check, and one the snapshot harness
  structurally cannot perform: it renders on a deterministic flat backing while
  `GlassWindowGround` samples the real desktop.
- **Recording, per source** — the full matrix. Microphone was exercised; system
  audio and per-app capture were not re-checked on this build.
- **Crash durability — one force-quit per format.** FLAC is the sharpest gap:
  it is the one format that *needs* repair to open at all, and the end-to-end
  force-quit → Recover → plays path has never been exercised.
- **Source removed mid-recording.**
- **Accessibility**, on any surface.

### The lesson, recorded so it is not relearned

The release with the most consequential user-facing fix in the product's history
was the one that skipped the gate. Not through carelessness — the fix was
verified thoroughly on hardware, and the release chain was checked end to end.
**What was skipped was everything the fix did not touch**, on the assumption
that a narrow change has narrow consequences. That assumption is what BL-156
disproved: a CHANGELOG-only commit turned CI red and the cause was a real
shipped defect.

## v1.1.0 — update interlock, 2026-08-11 · `ff28b6b`

**All three interlock checks pass, and the one that matters had never actually
run before.** Gate 2 — the postponed relaunch — executed for the first time in
the project's history during this session. It has no unit test (BL-154), so
until now nothing had ever exercised it.

### Passed — by a person at the machine

| Check | Evidence |
|---|---|
| Greyed while recording | Confirmed three times: magnified screenshots of the row dimmed while its neighbours, including "Quit Home Rec" directly below, stayed bright; and independently by hand — "cannot check for update while recording, option appear as disabled" |
| Live again once stopped | A check was started from the menu while idle after several takes |
| **Postponed relaunch** | Both log lines, below |

```
19:59:44.288  Update ready but a recording is open; postponing relaunch
20:00:41.631  Recording stopped
20:00:41.631  Recording ended; releasing the postponed update relaunch
```

Clicking **Install and Relaunch** mid-take did nothing visible — which is the
correct behaviour and worth writing down, because it reads as a broken button.
There is no UI for a postponement. The app stayed alive on its original pid,
kept recording, and the bundle was still 1.0.9. On stopping, the release fired
in the **same millisecond** as the stop, and it relaunched as 1.1.0 build 10100.

**The take survived**: 58,878,764 bytes, 306.66s of valid stereo PCM, playable,
matching the 307s it was open. That is the guarantee the gate exists for.

**Same-path relaunch, incidentally verified.** The update replaced the bundle in
place — same path, same name, exactly one `Home Rec.app` and no second copy
alongside. Previously recorded as not run. ⚠️ This was at `~/Desktop`, so the
`/Applications` half of that check is still open.

### The first attempt passed by accident, and that is the lesson

The run before this one looked like a pass — download finished mid-take, no
relaunch, installed after stopping — but **neither gate-2 line was logged**.
Sparkle had stopped at "Ready to Install" waiting for a click, and the click
came after the recording ended. The app was protected by Sparkle's consent
prompt, not by the interlock. The delegate was consulted once, said "safe", and
did nothing.

**So the pass condition for this check is the two log lines, not the visible
behaviour.** Nothing on screen distinguishes a working interlock from Sparkle
politely waiting. Anyone re-running this must click **Install and Relaunch while
still recording**, and must check the log.

Note also that the obvious route is blocked: "Check for Updates…" is greyed
during a take (gate 1, working as designed), so the check must be *started while
idle* and the download must still be in flight when recording begins. This is
what the throttled feed is for — unthrottled, the payload arrives in 4ms and the
overlap cannot be created by hand.

### TCC survived the update

Recorded from the **updated** bundle immediately after the relaunch: no prompt,
no denial, `Capture started` 192ms after the take began, and a valid 15.84s
stereo PCM file. ScreenCaptureKit cannot start without the grant, so a started
capture *is* the proof — no need to interpret the absence of a prompt.

This is the check that would have been quietly expensive to get wrong. TCC
validates against the code requirement, and a shipped update replaces the whole
bundle; if the grant did not carry across, every user updating would silently
lose Screen Recording and discover it the next time they tried to record. It
carries because the replacement is signed by the same Developer ID team
(`S3J47F2UXA`) — which also means **a signing-identity change is the thing that
would break it**, not a version bump. Re-run this check on any release where the
signing identity changes.

⚠️ Verified at `~/Desktop`. The `/Applications` case is not separately tested,
though nothing in TCC's model makes the location the deciding factor here.

## v1.1.0 — auto-update path, 2026-08-10 · `cd56bf0`

**The update path is now proven in both directions: it installs a correctly
signed update, and it refuses a mismatched one.** The appcast, empty since it
was created, now announces v1.1.0. What remains of this block is the two checks
the rehearsal's one deliberate substitution put out of reach, plus the interlock.

### Passed — by a person at the machine

| Check | Notes |
|---|---|
| **N → N+1 install** | 1.1.0 → 1.1.1 against a `127.0.0.1` feed. Offered, release notes rendered, downloaded, installed |
| **Tamper check — Sparkle refused** | *"The update is improperly signed and could not be validated."* |

### Passed — mechanically

| Check | Evidence |
|---|---|
| Appcast reachable, as XML | `HTTP 200`, `application/xml; charset=utf-8`, `must-revalidate`; live file byte-identical to the commit |
| Enclosure resolves, length agrees | `200`, `content-length: 2666422` = entry `length` = asset size |
| Published signature matches published bytes | sha256 `2932b2dd…` matches the release sidecar, **and** re-signing the downloaded asset reproduced `8UQC1+hL…` exactly |

### Why the tamper result is worth trusting

A refusal only means something if the signature was the **sole** defect —
otherwise Sparkle may have stopped for an unrelated reason and the verifier is
still unobserved. So everything else was made genuine:

- The payload served was the **real published v1.1.0 DMG**, sha256-verified
  against the release sidecar. Correctly signed, notarized, stapled.
- `length` was correct, and `sparkle:version` (10100) exceeded the running
  app's (10009), so version comparison offered it normally.
- The flipped character stayed **inside the base64 alphabet** and still decoded
  to 64 bytes. A garbled string would have been the easier test and the weaker
  one: it could fail at the parser and never reach the verifier.

And the failure landed in the right place. The access log shows the app fetched
the feed, then downloaded the **full 2,666,422-byte payload**, and only then
refused — the verifier ran on real bytes rather than bailing out early. The
bundle on disk was still 1.0.9 / build 10009 afterwards, and the error names the
cause rather than blaming the network or the disk image.

### What this run did *not* establish

- **Both proofs used a local feed with a local enclosure.** The live appcast
  points at GitHub. Signature and URL are each verified independently, so the
  residual risk is narrow — the GitHub download path specifically — but no
  client has yet consumed the real feed with a real entry in it. The first user
  update closes this; nothing cheaper does.
- **The two `/Applications` checks above.** The rehearsal ran from `~/Desktop`
  to protect the shipping install, which is also precisely why it cannot speak
  to same-path relaunch or TCC survival.
- **The interlock is untouched** and remains the highest-risk item here, because
  it is the one that can cost someone a take.

### A local preference was changed and not changed back

`SUAutomaticallyUpdate` is now `0` for `com.mdebritto.HomeRec`, set so the
refusal would surface as a dialog instead of failing silently in a background
install. It was unset beforehand, so this is a choice rather than a
restoration, and preferences key on bundle ID — it applies to the real install
too. `defaults delete com.mdebritto.HomeRec SUAutomaticallyUpdate` reverts it.

## v1.1.0 — partial, 2026-08-07 · `53bb672`

**Both blocks the previous run called highest-risk are now verified against real
hardware, and doing so found a release blocker.** Crash durability is complete;
per-app isolation was done properly, with two apps playing. What remains is
permissions, accessibility, and the auto-update path.

### Passed — by a person at the machine

| Check | Notes |
|---|---|
| **WAV** force-quit mid-recording | plays as found |
| **M4A** force-quit | plays as found |
| **FLAC** force-quit → Recover Recordings → repaired file opens | the check the changelog's durability promise rests on, and the one never previously run |
| Recovery never lists the in-progress recording | |
| Recovery never touches a file that finished normally | |
| **Per-app** isolation | two apps playing simultaneously; the file contains only the selected one. With one app playing, a working filter and a broken one produce identical files, so this is the only form that counts |
| **All System Audio** | recorded and played back; a 294s take measured −8.4 dBFS peak, 99.2% non-zero |
| **Microphone**, Focusrite Scarlett 2i2 4th Gen | 10s take, left −14.1 dBFS, right silent, which is correct for one input under the `[0, 1]` channel map |

### Passed — mechanically

| Check | Evidence |
|---|---|
| `scripts/check-docs.sh` | exit 0 |
| Full suite green | 275 passed, 0 failed, 0 skipped |
| `MARKETING_VERSION` vs built product | both `1.1.0` |
| Build number derived, not stale | `CFBundleVersion = 10100` |
| `LSMinimumSystemVersion` | `15.0` |
| Appcast reachable | `HTTP 200`, `application/xml`, cache-busted |
| README describes the shipping app | FLAC ×7, M4A ×5, microphone ×10 |
| Site parity | features and the privacy page current; see the gap below |

### ⚠️ This run found a release blocker

Microphone capture reached the file as **digital silence** — full length,
correct duration, every sample zero. `AVAudioConverter` defaults `channelMap`
to `[-1, -1]` for a discrete channel layout and emits zeros while reporting
success. Fixed in `53bb672`.

**It was found by hand and could not have been found otherwise.** The previous
round's tests stopped at `makePCMBuffer`, one stage before the silence
happened, and every guard on the path returned success. Same lesson BL-150
taught the first time: a duration-based check calls a silent file a good take.

### Two corrections to the previous entry

**The Swift 6 count is understated.** The last entry records `1 —
DiskSpace.swift:21`. Across five builds of the same tree, four reported only
that; one also surfaced `PermissionGrantWatcher.swift:81` — *"cannot access
property 'activity' with a non-Sendable type from nonisolated deinit"*. So **at
least two** exist. This is the TD-008 nondeterminism, and it means "the count
has not grown" cannot be evaluated from a single build.

**Site parity is partial, and the important half is fine.** homerec.app
describes the features (flac ×4, m4a ×4, microphone ×7) and the privacy page
correctly documents the appcast request. The homepage never mentions automatic
updates, a headline feature of this release. A marketing gap, not a correctness
or privacy one.

### Not run — and why

| Block | Checks | Blocked on |
|---|---|---|
| Permissions and first run | 4 | `tccutil reset` modifies a privacy setting, and no TCC prompt can be answered without a person |
| Recording, per source | 3 of 6 | Source removed *mid-recording* (app quits, mic unplugged), and mic unplugged while idle |
| Auto-update | 7 of 8 | 3 interlock checks are runnable now; the rest need the release published |
| Accessibility | 2 | VoiceOver |

### Still unverified, in order of risk

1. **Microphone at 44.1 kHz.** The fix above proves the *channel* path. The
   sample-rate path is untouched by it, and a broken normalizer plays ~8.8%
   fast: wrong, but not obviously wrong on a voice take.
2. **The update interlock** — greyed while recording, re-enabled on stop, and
   an in-flight check that must wait rather than relaunch. This is the part
   that can cost someone a take, and it does not need the release published.
3. **N-1 → N update**, including that TCC grants survive and no second
   `Home Rec.app` appears in `/Applications`.
4. **Tamper check.** A signature verifier nobody has watched *reject*
   something is only known to accept.
5. **Permissions on a clean machine**, and VoiceOver.

## v1.1.0 — partial, 2026-08-02 · `f467048`

**7 of 32 checks verified. 25 outstanding, all requiring a human at the machine.**
Everything below was run mechanically; nothing in this run involved a person
looking at the app.

### Passed

| Check | Evidence |
|---|---|
| `scripts/check-docs.sh` | exit 0 |
| Swift 6 error count has not grown | **1** — `DiskSpace.swift:21`, `minimumBytesToRecord` referenced from a nonisolated context |
| Full suite green | **282 passed, 0 failed, 0 build warnings** |
| `MARKETING_VERSION` vs built product | product reports `CFBundleShortVersionString = 1.1.0`; file agrees |
| Build number derived, not stale | product reports `CFBundleVersion = 10100` |
| README describes the shipping app | FLAC ×7, M4A ×5, microphone ×10, automatic updates present |
| Site parity — landing | flac/m4a/microphone ×9 on homerec.app |
| Appcast reachable | `HTTP 200`, `application/xml; charset=utf-8` |
| `CHANGELOG.md` written as user experience | 11 entries, all phrased as what the user meets |

⚠️ **The Swift 6 count is a floor, not a total.** The build stops at the first
failing batch, so later files are never type-checked. The same tree reported one
error before an unrelated change and two after, with nothing touching either
file — see TD-008. Do not read a short list as "nearly clean".

### Not run — and why

| Block | Checks | Blocked on |
|---|---|---|
| Permissions and first run | 4 | `tccutil reset` modifies a privacy setting, and no TCC prompt can be answered without a person |
| Recording, per source | 6 | Real audio in real apps. The per-app check needs audio playing in **two** apps at once to prove the file contains only one |
| Crash durability | 5 | A real force-quit mid-recording |
| Auto-update | 7 of 8 | v1.1.0 must be published first — the N-1 → N test cannot precede the release it tests |
| Accessibility | 2 | VoiceOver |

### The ordering trap in the auto-update block

Five of those checks can only run **after** the release they validate is public.
Cut the release, verify immediately, and be prepared to pull it — there is no
arrangement in which the update path is proven before shipping.

### Highest risk still unverified, in order

1. **FLAC force-quit → Recover Recordings → plays.** Never exercised, and
   `CHANGELOG.md` makes the promise. FLAC is the one format that *needs* repair
   to open at all.
2. **Per-app isolation with two apps playing.** The headline feature, and its
   failure is silent — you get a file, it simply has the wrong audio in it.
3. **Mic at 44.1 kHz into a 48 kHz-declared file.** A broken normalizer plays
   ~8.8% fast: wrong, but not obviously wrong.
4. **N-1 → N update**, including that TCC grants survive and no second
   `Home Rec.app` appears in `/Applications`.
5. **Tamper check.** A signature verifier nobody has watched *reject* something
   is only known to accept.
