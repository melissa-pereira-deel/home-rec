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
  in `#FFCF99`. Leave 40 pt from its lower edge to the status headline.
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

`Stems/StemsSettingsSection.swift`, the second section of the Settings popover.
It reads `StemsStatusModel` itself, so a download's percent redraws this section
and not the popover. Every word comes from `StemsCopy`; add none here.

- **Off** and **On** are `GlassChip`s. On is lit from the moment Download is
  pressed, through the download, the setting up and any failure, and not
  before. While the app can't tell which is true, neither is lit and both are
  disabled.
- **Consent** opens in place, 8 pt under the chips and 214 pt wide, which is the
  popover's 250 pt minimum less its insets, so the text wraps and the popover
  never gets wider. The two sentences are `.captionSmall` in `textSecondary`,
  the link is a `GlassNavLink` pulled 8 pt left so its words line up with them,
  and the button is a mini `.primaryNeutral` pill that carries the size.
- **The status row** is 28 pt high with no gap above it. Progress is
  `textTertiary`; a problem is `textSecondary` and always has a "Try again"
  link. Only a download has a ✕. No bar, badge, colour or animation.
- **The popover grows downwards.** Nothing above the row or the consent moves.
  AppKit animates the new height, and `heldToTop(over:)` keeps the content at
  the top, at its full height, until the popover gets there.
- **VoiceOver** gets one group, "Stems", whose value is the state in words.
  Percentages are spoken in steps of ten.
- Closing the popover closes consent, except after "Read the terms": the browser
  closes the popover, and the gear then opens it on consent again. A download
  goes on either way.
- On a Mac that can't split stems, "saving to" is there instead of this section.

`StemsSettingsSectionSnapshots` photographs every state; see the note at its top.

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
