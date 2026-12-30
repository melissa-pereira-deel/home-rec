# The Glass design system, as Home Rec ships it

How the app's visual language works after the v1.1.0 reskin: where each value
comes from, and — because they carry the least obvious decisions — exactly how
the **background colour** and the **glass effect** are built.

The full language (every token, contrast table, and rationale) lives upstream in
[ui-explorations](https://github.com/melissa-pereira-deel/ui-explorations)
at `design-system/docs/glass.md`. This document covers *this app's adoption*:
what we took, what we composed ourselves, and the three places we deliberately
deviated. How the code is vendored and kept in sync is
[design-system-vendoring.md](design-system-vendoring.md).

## Buttons and recording controls

Start with the [action and icon guide](action-buttons.md) when adding or
changing a control. It covers which buttons take symbols, what callers can
customize, and how the destination menu, draggable filename and Finder action work in both
the main window and menu bar popover.

## Compact installation notice

Use the [main window banner](../HomeRec/HomeRec/RecorderView.swift) for a
dismissible installation advisory while the recorder is ready. The window
supplies the message from `InstallLocation.explanation` and a dismiss action.
Keep these as the only inputs. Suppress “Home Rec isn't in your Applications
folder.” for both `/Applications` and `~/Applications`, including their
subfolders. Preserve the specific instructions on a read-only
volume and let the text wrap. Permission guidance and blocking installation
errors keep their own recovery controls. Keep the advisory out of the popover
and live recording view.

- Center the banner below the header. Use a 328 pt width, 36 pt minimum
  height, 10 pt corners and a 12% `#FF9F36` fill. Use centered 11 pt Inter
  in `#FFCF99` (`NoticeTint`). Leave 40 pt from its lower edge to the status headline.
- Use a single trailing `GlassIconButton` with a 9 pt xmark, 28 pt target,
  4 pt trailing inset and accessible name “Dismiss installation notice”.
  Reserve 36 pt on **both** sides of the text. Use 80% of the text color
  for the glyph and the standard Glass feedback on hover and activation.
- Dismiss for the current launch. Keep the 36 pt slot when empty so the
  standard notice can disappear without moving Record. Avoid leading icons,
  additional actions and custom colors at call sites.

## The shape of it

```
Tokens      DesignSystem/Vendor/Tokens/       colours, type, metrics, motion, theme
Primitives  DesignSystem/Vendor/Primitives/   surfaces, pills, chips, labels, brand
Components  DesignSystem/Vendor/Components/   the live waveform (+ timecode, unused)
Adapters    DesignSystem/Adapters/            app-owned: everything below
```

Vendored files are byte-identical to upstream and never edited (one recorded
exception, below). Shared theme and surface adaptations live in `Adapters/`.
Recorder-specific compositions such as `RecordingControls` and `RecordedFileView`
live alongside the screens that use them. See the vendoring doc for naming rules.

Theme plumbing: `GlassTheme` rides the SwiftUI environment (`\.glassTheme`,
default `.standard`). Every surface root applies `.homeRecTheme()`
(`Adapters/HomeRecTheme.swift`), which injects the app's theme and swaps to its
increased-contrast variant when macOS **Increase Contrast** is on. That
modifier paints nothing — it is the theme injector, not a material. Do not use
the kit's own `.glassThemeAdaptingToContrast()`: it writes the kit's `.standard`
into the environment and so discards the app's accent.

**Dark-only, deliberately.** The system has no light palette and upstream says
it never will. `NSApp.appearance = .darkAqua` is pinned in `AppDelegate` — one
line that also darkens everything SwiftUI cannot reach: the capture-source
`NSMenu`, the alerts, Sparkle's dialogs. Out of reach and left alone: the
menu-bar icon (follows the menu bar), `NSOpenPanel` and TCC prompts
(out-of-process, follow the system).

## Stems in Settings

`Stems/StemsSettingsSection.swift` is the Stems panel. It is the second section
of the Settings popover, and all there is in the small window that the ••• menu
opens (`StemsWindowController`). It is the same view in both, told by `place`
where it is. It reads `StemsStatusModel` itself, so a download's percent redraws
the panel and not what is around it. Every word comes from `StemsCopy`; add none
here.

- **The label row** is at least 28 pt high: "Split new recordings into stems" in
  `.caption` and `textPrimary`, with no heading above it. Under it is one line in
  `.captionSmall` and `textSecondary` that says what Stems adds, how a download is
  going, or which model is in use. The panel is 244 pt wide, 280 with its insets.
- **The switch** is macOS's own, `.mini`, tinted `textTertiary`: the accent is red,
  and red means recording. It takes clicks over the full 28 pt. It is there only
  while Stems is on, or off with a model on this Mac. It follows the state and
  not the click, so it goes back to On when Off asks something first.
- **Without a model** there is no switch, so nothing can look on that nobody
  agreed to. "Set up…" opens the terms. While the app can't tell what is on this
  Mac, there is no control at all.
- **The terms** open under the label: what Stems adds, whose model it is in
  `textPrimary`, what it learned from, and the license as an underlined link. The
  link has the keyboard first, not the button that agrees.
- **The Off question** takes the line's place when recordings still wait for their
  stems. The switch stays on until it is answered, and "Keep on" has the keyboard.
- **Buttons.** The light fill (`.primaryNeutral`, mini) is for the answer to a
  question that is safe or asked for: "Agree and Download" with the size, and "Keep
  on". "Not now" and "Turn off" are `.tertiary`. "Set up…" and "Try again" stand
  alone under a line of text, so they are tertiary pills on a `surfaceInset` plate,
  10 pt under it.
- **A failure** is the line in `textPrimary`, with "Try again" under it. The
  exception is "Model not available": only an update to the app can help, so it
  has no button, and a second line says so, 2 pt under it, in `textSecondary`.
  "Not enough space" has a second line like it, with the size that is needed,
  and "Try again" under that. The panel has no bar, badge, colour, animation or
  ✕; the switch stops a download, and its tooltip says so. Outside the panel the
  same failure is on the [strip](#the-strip-for-a-stems-model-that-didnt-download).
- **It grows downwards.** The label, the switch's place and the line never move.
  AppKit animates the popover's new height, and `heldToTop(over:)` keeps the
  content at the top until it gets there. The window keeps its top edge, and moves
  up only if its end would leave the display.
- **VoiceOver** gets one group, "Stems". Percentages are spoken in steps of ten,
  and tooltips are read as hints.
- **Closing** the popover or the window ends the question that is open there and
  stores nothing; a download goes on. One close doesn't count: the license link
  brings the browser forward, which closes Settings, and the gear then opens it on
  the terms again. The window stays open behind the browser.
- **Where nothing of Stems may show**, as on a Mac that can't split stems or with
  no model to offer, "saving to" is there instead of the panel, and there is no
  menu row and no window.
- **During a recording** the gear is hidden, as always. The menu row and the window
  still work.

`StemsSettingsSectionSnapshots` photographs every state; see the note at its top.

## The strip for a stems model that didn't download

A stems model that failed to download, or can't be used, concerns every recording
that waits, not the one on show. It has a strip of its own at the bottom of the window and of the
menu bar popover ([StemsModelStripView](../HomeRec/HomeRec/Stems/StemsModelStripView.swift)).
What it says is one value, `StemsStatusModel.strip`, the same for both.

- **When.** Only a failure brings it, while Stems is on. Then it stays through the
  next try, until the model is ready, Stems is off, or nothing of Stems may show.
  A first download has none. It is hidden with the file controls: during a
  recording, and without recording permission or a usable place for the app. In
  the window it also waits for the "Applications folder" notice to go. While it
  shows, the [line under a recording](action-buttons.md#stems-line) is gone: one
  message about stems at a time.
- **Words** come from `StemsCopy`. The reason follows in the window and is on a
  second line in the popover. A model that is here and can't be used "isn't
  working"; one that didn't come, or came damaged, "didn't download"
  (`ModelInstallFailure` tells them apart). "Try again" downloads the model again.
  A model that is gone from the host gets "Check for updates", where the menu's row
  is live; elsewhere "Check for an update to Home Rec." takes the button's place.
  While it downloads or is set up there is no button.
- **At least 0.6 s of "Downloading…"** after Try again, even if it fails at once,
  or the click would look like it did nothing. Only the strip waits for that.
- **Place.** Edge to edge at the very bottom: 36 pt in the window, as an overlay
  with no part in the layout; 40 pt in the popover, below its 16 pt inset. Nothing
  else on either surface may move, and without a strip there is no gap. Never put
  anything in the window's last 36 pt while the file controls are up.
- **Look.** An 11 pt triangle in `NoticeTint.amber`, Inter 11 pt (10.5 in the
  popover) in `NoticeTint.ink`, on 12% amber; a capsule button, 22 pt high in a
  28 pt target, in 16% ink. Increase Contrast raises these fills to 20% and 28%.
  Downloading is neutral: an arrow and white text on 6% white. No border, ✕ or
  progress bar. The installation notice shares `NoticeTint`.
- **Motion.** In the window it slides up from the edge and fades in with `.reveal`,
  and goes back with `.swap`. In the popover it only fades, in its final place:
  AppKit animates the height, and `heldToTop(over:)` keeps the rest still. From
  failure to download the fill cross-fades with `.quick`, but two sentences are
  never seen through each other: the old words and button go first (`.press`), the
  new ones come after them (`.quick`, 0.10 s later). The
  percent is never animated. With Reduce Motion there are only fades. What
  changed while a surface was closed, or behind a recording, is simply there.
- **Keyboard and VoiceOver.** The text and the button are two elements, after
  everything else on the surface. When Try again goes away under the keyboard,
  Show in Finder gets it. The strip announces nothing; `StemsAnnouncement` already has.

**The popover never dips.** It grows at once for the line under a recording and for
the strip, and gives the height back only when nothing has needed it for 0.5 s.
Until then the freed height is plain ground at the bottom
([StemsPopoverRoom](../HomeRec/HomeRec/Stems/StemsPopoverRoom.swift)); the words
themselves change at once. A recording that starts or ends, and opening or closing
the popover, wait for nothing. Whether it is open the views learn from AppKit's
notifications (`StemsStatusModel.follow(_:)`), not from `onDisappear`, which SwiftUI
doesn't promise for a popover's views. Anything else about stems that is given a row in the
popover has to be counted there.

`StemsModelStripSnapshots` photographs every state, and five moments of each way
it comes, changes and goes.

## The background colour

The window, menu bar popover, Settings, onboarding, install notice and
recovery window all use `GlassWindowGround`. An opaque fill over a popover
hid its vibrancy and made the same controls look darker than in the main
window. The small file tooltip uses its own opaque background for legibility
when it extends past the popover.

The upstream mesh backdrop (`GlassBackdrop`, a 3×3 `MeshGradient`) is vendored
but **unused**. Its stated purpose is to give a frosted *panel* tonal variation
to sample; this app's window has no inner panel, so the mesh just read as blue
wallpaper. If the layout ever grows a real glass panel, the mesh earns its
place back — that reasoning is recorded at the call site in `HomeRecApp.swift`.

Related tokens, for reference (in `Vendor/Tokens/GlassColors.swift`, except
the accent, which the app sets in `Adapters/HomeRecTheme.swift`):
`ground #0D1119` · `surfacePanel #1A1C22 @ 55%` · `surfaceCard #1C1C1E` ·
accent `#CE3131` (record/stop and failure, nothing else — "Open System
Settings" and "Reveal in Finder" wear the neutral fills precisely so the
accent stays spent on one control at a time, which `RecordingState` guarantees
by construction).

## The glass effect

`Adapters/GlassWindowGround.swift`. Three layers, and each exists because the
obvious alternative fails:

1. **`NSVisualEffectView`, `.behindWindow` blending, `.hudWindow` material.**
   Not SwiftUI's `.ultraThinMaterial` — SwiftUI materials blend *within* the
   window, and with nothing in-window behind the ground they resolve to flat
   grey no matter how transparent the window is. Behind-window blending is the
   Control Center mechanism: the window server blurs the actual desktop.
   `.hudWindow` because it is the most translucent of the dark materials.
   `state = .active` is pinned — the default tracks key-window status, and the
   glass would flatten to grey whenever the user clicks elsewhere, which for a
   recorder left running in a corner is most of its life.

2. **`surfacePanel` tint (`#1A1C22 @ 55%`) *over* the blur.** ⚠️ This inverts
   upstream's tint-*under*-material rule on purpose. That rule exists for
   within-window materials, which sample whatever sits below them in the
   window; a behind-window effect view samples the desktop and ignores
   in-window layers entirely, so the only place a tint can do its job is on
   top. The tint's opacity is the one dial for "more glass" vs "more brand
   tone".

3. **A non-opaque window** (`isOpaque = false`, clear background), set by a
   zero-sized `NSViewRepresentable` hook. Zero-sized is load-bearing: an
   earlier version used a flexible ZStack sibling and the infinitely-flexible
   ground broke the window's fixed 450pt width. Backgrounds are sized *by*
   content, never the reverse — that invariant is what keeps the window small.

The titlebar is gone (`.windowStyle(.hiddenTitleBar)` — the SwiftUI lever;
AppKit-level titlebar overrides get reasserted from under you on scene
updates), so the glass runs to the top edge, the traffic lights float on it,
and the body drags the window (`isMovableByWindowBackground`). The app's name
lives in the header's brand lockup (`GlassBrandLockup`, the site's favicon +
wordmark, drawn not rasterised), which is why hiding the title text costs
nothing.

**Performance note.** The ground is attached at the window root in
`HomeRecApp.swift`, outside `RecorderView`'s body. `RecorderViewModel` is an
`ObservableObject` republishing waveform samples ~47×/sec during a take; a
ground inside the observing body would be dragged through every one of those
invalidations.

## The other adapters, briefly

- **`HomeRecTheme`** — the app's accent red and the theme injector, described
  above and under the recorded deviations. Also home to the live-status tint:
  the status dot, the "Recording" label and the menu-bar icon all read the
  accent from here, where they once used the system's red.
- **`RecorderWaveformAdapter`** — signed samples → 0…1 bar magnitudes:
  peak-per-bucket (means flatten speech), then a **decibel** mapping with a
  −60 dBFS floor. The dB curve is not taste: the renderer floors bars at 2pt,
  so linear amplitude made everything under −29.6 dBFS — i.e. most real
  program material — indistinguishable from silence. Measured live before the
  fix: file at −8.6 dBFS peak drew a flat line. Fully unit-tested; the audio
  pipeline (`WaveformDownsampler`, `AudioRecorder`) is untouched.
- **`SettingsPopover`** — the header's settings control. Composed from
  primitives (`GlassEyebrow` + `GlassChip` row + `GlassNavLink`) because the
  system deliberately ships no picker component. It shares the window ground. Hidden during a take, exactly as the old shelf was.
  Where this Mac can split stems (they ship switched off), `StemsSettingsSection` takes the
  place of "saving to", which the recorder's own "Save to" menu already covers.
  See [Stems in Settings](#stems-in-settings).
- **`GlassPreviewFixtures`** — `#if DEBUG` sample data so vendored `#Preview`s
  compile without shipping fake data in a release build.

## The recorded deviations

1. **Pill focus ring shows only under Full Keyboard Access** — the one patch to
   a vendored file (`GlassPillButton.swift`; patch in
   `scripts/design-system/patches/`). SwiftUI grants focus on mouse click and
   keeps it past window-resign, so the accent ring became a permanent border on
   the accent-filled record control. Belongs upstream eventually: a ring colour
   that contrasts with the fill it surrounds.
2. **Tint over blur** in `GlassWindowGround` — see above; adapter-side, not a
   patch.
3. **The accent is not the kit's.** Upstream ships `#F23A3A`, on which the
   pill's white label measures ≈3.9:1 — under WCAG AA 1.4.3. The app overrides
   the accent family through an injected theme (`Adapters/HomeRecTheme.swift`,
   not a patch): accent `#CE3131`, where the label measures 5.1:1; pressed
   `#A91C1C` (7.3:1), which is also the fill under Increase Contrast; disabled
   is the accent at 45%. `HomeRecThemeTests` pins the values and the label's
   contrast. The cost runs the other way and is accepted: as a mark on dark
   glass the deeper red measures ≈3.3:1 against the kit red's ≈4.4:1, which
   clears the 3:1 asked of indicators but not the 4.5:1 asked of text — so the
   one accent-coloured *word*, the "Recording" status label, switches to
   `textAccent` under Increase Contrast.

## Verifying any of this

`scripts/design-system/check-vendor-drift.sh` proves the vendored set is
byte-identical (plus the one recorded patch). `BundledFontTests` proves Inter
and Archivo actually resolve — a failed font lookup falls back to SF silently.
The visual states themselves are human-verified: see the reskin block in
[manual-acceptance.md](manual-acceptance.md).
