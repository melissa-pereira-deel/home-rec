<p align="center">
  <img src="Assets/home-rec.png" alt="Home Rec" width="128">
</p>

<h1 align="center">Home Rec</h1>

<p align="center">Record your Mac, a single app or a microphone.<br>
WAV, FLAC and M4A. Free and open source for macOS 15 and later.</p>

<p align="center">
  <strong><a href="https://homerec.app">homerec.app</a></strong> &nbsp;·&nbsp;
  <a href="https://github.com/melissa-pereira-deel/home-rec/releases/latest/download/HomeRec.dmg">Download Home Rec for Mac</a> &nbsp;·&nbsp;
  <a href="https://homerec.app/privacy">Privacy</a> &nbsp;·&nbsp;
  <a href="https://buymeacoffee.com/melissadebritto">Buy me a coffee</a>
</p>

![macOS](https://img.shields.io/badge/macOS-15.0+-blue.svg)
![Swift](https://img.shields.io/badge/Swift-6.2+-orange.svg)
![Status](https://img.shields.io/badge/Status-Active_Development-success.svg)
![Version](https://img.shields.io/badge/Version-1.3.2-informational.svg)

## Installation

**[Download HomeRec.dmg](https://github.com/melissa-pereira-deel/home-rec/releases/latest/download/HomeRec.dmg)** · [SHA-256 checksum](https://github.com/melissa-pereira-deel/home-rec/releases/latest/download/HomeRec.dmg.sha256) · [Release notes](https://github.com/melissa-pereira-deel/home-rec/releases/latest)

For Apple silicon and Intel Macs running macOS 15 Sequoia or later. The app is signed with Developer ID and notarized by Apple.

1. Open **HomeRec.dmg** and drag **Home Rec** onto **Applications**.
2. Eject the disk image. Open **Home Rec** from Applications.
3. Choose **Allow access** and follow the macOS prompt. In **Privacy & Security → Screen & System Audio Recording**, enable **Home Rec** in the upper list. [Permission help](#granting-screen-recording-permission)
4. Return to Home Rec, play some audio and click **Start recording**. Click **Stop recording** to save your first take.

Already using Home Rec 1.1 or later? Click the waveform in the menu bar, open **•••** and choose **Check for Updates…**. Finish your recording first.

<details>
<summary>Verify the download in Terminal</summary>

Download the DMG and checksum from the same release into Downloads. Keep the original filenames and run

```bash
cd ~/Downloads
shasum -a 256 -c HomeRec.dmg.sha256
```

Expect `HomeRec.dmg: OK`. If the check fails, discard both files and download them again from the [official release](https://github.com/melissa-pereira-deel/home-rec/releases/latest). Keep Gatekeeper enabled.

</details>

## What’s new in 1.3.2

- **Home Rec tells you when something takes too long.** If a recording is slow to save, or macOS doesn’t let it start, the app says so and what you can do.
- **No empty recordings.** If no sound arrives, Home Rec says so and keeps your recording before it in the window.
- **Long recoveries in the background.** You can keep using Home Rec while **Recover Recordings** repairs a long file.

## What’s new in 1.3.1

- **Record to USB drives.** Home Rec now records to drives formatted as exFAT or FAT32.
- **Your last recording comes back with its drive.** Unplug the drive and plug it back in, and the filename returns, even if you reopened Home Rec in between.
- **The display stays on while you record.** Before, a recording ended when the display went to sleep.

## What’s new in 1.3.0

- **Choose a folder from either window.** Use **Save to** to choose or open your recording folder. If an external drive is disconnected, the label shows Desktop until the folder returns.
- **Drag your take into a project.** Drag the filename above **Show in Finder** to copy the latest finished recording. This also works after a restart when the original file can be verified.
- **Fewer permission prompts.** Home Rec checks access when you return from Settings. Use **Check again** if the change takes a moment.
- **Safer saves.** A WAV renamed during recording keeps its own header. A failed start checks file identity before cleanup, and file creation errors offer a folder picker.

See the [changelog](CHANGELOG.md) for earlier releases.

## Features

- Record system audio without installing an audio driver, isolate a running app, or select a microphone or USB input. Home Rec remembers your choice.
- Watch the live waveform in the window or menu bar. Closing the main window leaves the menu bar recorder running.
- Save lossless WAV or FLAC, or choose smaller AAC files in an M4A container. [Format details](#audio-format)
- Use **Recover Recordings…** to check for interrupted takes. Recovery depends on how much audio made it to disk.
- Recordings stay on your Mac in the folder you choose. Home Rec has no analytics. Sparkle checks for signed updates and waits for an open recording to finish before installing. [Privacy policy](https://homerec.app/privacy)

## Usage

1. Click **•••** in the menu bar popover or right-click the waveform icon. In **Capture Source**, choose all system audio, one running app or a microphone.
2. Check **Save to**. Home Rec starts with Desktop and remembers your folder.
3. Click **Start recording**. Play audio or speak into the selected microphone. You can close the window and stop recording from the menu bar.
4. Hover over the filename for duration and size. Drag it to copy the recording, or click **Show in Finder** (⌘O) to select the original. For older recordings without a verified drag handle, drag from Finder.
5. Change **Save to** for the next take, or quit with ⌘Q.

### Granting Screen Recording permission

1. Choose **Allow access**. Follow the macOS prompt. If no prompt appears, choose **Open System Settings** in Home Rec.
2. In **Privacy & Security → Screen & System Audio Recording**, turn on the name shown in the guide. Use the upper list. Home Rec, Home Rec Debug and Home Rec Preview each have their own switch.
3. Return to Home Rec or reopen its menu bar popover. Look for **Start recording**. Choose **Check again** if needed.

> **Why Screen Recording?** macOS requires this permission for system and app audio. Home Rec records audio only. It does not save screen video. [Privacy policy](https://homerec.app/privacy)

## How it works

ScreenCaptureKit provides system and single-app audio. The microphone has a separate input path and requires its own permission. Home Rec converts audio to stereo at 48 kHz before handing it to the selected encoder.

### Component Overview

| Component | Responsibility |
|-----------|---------------|
| **RecorderView** | SwiftUI interface: brand header, status, waveform, controls |
| **MenuBarPopoverView** | Compact menu bar popover with waveform and controls |
| **MenuBarController** | NSStatusItem + NSPopover management, icon state |
| **AppDelegate** | Keeps app alive on window close; pins the dark appearance |
| **DesignSystem/** | Vendored GlassKit tokens and primitives, plus app-owned adapters |
| **GlassWindowGround** | The glass ground every surface shares (behind-window blur + tint) |
| **RecorderWaveformAdapter** | Signed samples → 0…1 bar magnitudes, on a decibel scale |
| **SettingsPopover** | Recording format and save location, from the header |
| **RecorderViewModel** | UI state management, waveform sample publishing |
| **RecordingController** | Orchestrates recording workflow, wires callbacks |
| **ScreenCaptureAudioManager** | Manages ScreenCaptureKit stream lifecycle |
| **AudioRecorder** | Converts CMSampleBuffer to PCM, extracts waveform data |
| **WAVWriter**, **FLACEncoder**, **M4AEncoder** | Encode audio in the selected format |
| **PermissionManager** | Handles Screen Recording permission |

## Technical Details

### Audio Format

Capture is normalised to one canonical format before encoding, so every source — system audio, a single app, or a microphone at its own native rate — reaches the encoder identically:

| Property | Capture (canonical) | WAV output | FLAC output | M4A output |
|----------|--------------------|------------|-------------|------------|
| Sample rate | 48,000 Hz | 48,000 Hz | 48,000 Hz | 44,100 Hz |
| Channels | 2 (stereo) | 2 | 2 | 2 |
| Bit depth | 32-bit float | 16-bit PCM | 24-bit | AAC @ 256 kbps |
| Container | — | RIFF/WAV | FLAC | MP4 |
| Quality | — | Lossless | Lossless | Lossy |

A microphone's buffers arrive in whatever format the device uses, so they are resampled to the canonical format on the way in. The encoders refuse a buffer that does not match what their file header declares, rather than writing audio that would play at the wrong pitch or speed.

## Development

Start with Xcode 26 or later (Swift 6.2 or newer) and an Apple Developer account.

```bash
git clone https://github.com/melissa-pereira-deel/home-rec.git
cd home-rec
open HomeRec/HomeRec.xcodeproj
```

Select your team in **Signing & Capabilities** for the app and test targets. Build with **⌘R** to run **Home Rec Debug**. Keep development builds on their own bundle identifiers so they have separate permission entries from Home Rec.

### Test a pull request locally

From a reviewed checkout, run `scripts/build-preview.sh` and open
`~/Applications/Home Rec Preview.app`. Quit Preview before rebuilding it.
Only use trusted code because future previews can inherit access you already
granted. See [Preview setup](docs/distribution/build.md#local-preview-builds).

### Running tests

From the repository root, run the unit tests with

```bash
xcodebuild test -project HomeRec/HomeRec.xcodeproj -scheme HomeRec -destination 'platform=macOS' -only-testing:HomeRecTests
```

Omit `-only-testing:HomeRecTests` to include UI launch tests. See [manual acceptance](docs/manual-acceptance.md) for hardware, permissions and update checks and [the release guide](docs/distribution/releasing.md) for packaging.

### Design system

The design system is vendored rather than depended on, and the copy is checked
mechanically — see [`docs/design-system-vendoring.md`](docs/design-system-vendoring.md)
for the rules, and [`docs/design-system.md`](docs/design-system.md) for the
visual language itself. Before changing a button, check the
[action and icon guide](docs/action-buttons.md) for control selection, props,
sizes, interaction states and accessibility.

## Known limitations

- Choose one source per recording. Microphone and system audio cannot be mixed in the same take.
- WAV has a size limit of about six hours at these settings. For longer sessions, choose FLAC or M4A. MP3 export is unavailable.
- An interrupted FLAC file may need **Recover Recordings…** before it can play.
- macOS controls the wording of the Screen Recording prompt. Home Rec records audio only.

## Troubleshooting

### The switch is on but access still looks blocked

Check the exact name shown in the app. Choose **Check again** to refresh access
without leaving the app. If necessary, open **Need help? → Quit and
reopen** to restart this copy. A failed access check can also mean the system
capture service is unavailable.

### The app is missing from the list

Choose **Allow access** from the running copy first. If the list was
already open, leave the pane and return. Still missing? Choose **Need help? → Show this app in Finder**, click **+** under the upper list and select
that exact app. Leave the other builds’ entries in place.

### A recording is missing or won’t play

Check **Save to → Open Folder** for new recordings. If the chosen folder was unavailable, check Desktop too. For an interrupted take, try **Recover Recordings…** in the menu bar. Use **Report a Problem** if you still need help.

### Permission resets after rebuilding from source

The project signs with your team's Apple Development certificate when built locally — different signature than the production Developer ID. macOS's TCC keys permission grants by `(bundle ID + designated requirement)`, so changing the signing identity *can* invalidate prior grants. Use the same signing identity for each build channel. If Debug still fails with the switch on, see the [Debug-only recovery steps](docs/distribution/build.md#resetting-the-grant-to-see-the-prompt-again).

## Contributing

Contributions are welcome! Please reach out via [GitHub Issues](https://github.com/melissa-pereira-deel/home-rec/issues) or [Discussions](https://github.com/melissa-pereira-deel/home-rec/discussions).

### First-time setup

After cloning, activate the project's git hooks:

```bash
git config core.hooksPath .githooks
```

This enables a `pre-commit` hook that blocks accidental commits of secrets
(API keys, signing certs, `.env` files) and internal documents. Git config is
not copied on clone, so this is a one-time step per checkout. To bypass it for a
verified false positive: `git commit --no-verify`.

### Guidelines

1. Open an issue before starting major work
2. Follow Swift conventions
3. Include tests for new features
4. Update CHANGELOG.md with your changes

## Disclaimer

Home Rec is a general-purpose system audio recording tool. It captures audio routed through the macOS system audio output using Apple's ScreenCaptureKit API — the same mechanism used by screen recorders and accessibility tools.

**You are solely responsible for how you use this software.** Recording copyrighted material without authorization may violate applicable copyright laws and/or the terms of service of the content provider. This tool is not intended for, and should not be used for, circumventing digital rights management or infringing on the intellectual property rights of others.

By using this software, you agree that the authors bear no liability for any misuse. Please respect the rights of content creators and comply with all applicable laws in your jurisdiction.

## License

Apache License 2.0. See [LICENSE](LICENSE) for details.

Copyright 2026 Melissa de Britto

## Support the project

Home Rec is free, forever — no paid tier, no upsell, no premium hiding behind a paywall. If it earns a spot on your Mac and you'd like to chip in, [buy me a coffee](https://buymeacoffee.com/melissadebritto). Any amount. No ceiling. A gift, not a fee.

## Acknowledgments

- Thanks to [DavidLanglamet](https://github.com/DavidLanglamet) for contributing [drag and drop](https://github.com/melissa-pereira-deel/home-rec/pull/56).
- [Melissa de Britto](https://github.com/melissa-pereira-deel) contributed the [WAV header write fixes](https://github.com/melissa-pereira-deel/home-rec/pull/54).
- Built with Apple's [ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit) framework
- Developed with [Claude Code](https://claude.ai/claude-code) (Anthropic)
- Website hosted on [Vercel](https://vercel.com) at [homerec.app](https://homerec.app)

---

**Version:** 1.3.2 &nbsp;·&nbsp; **Last updated:** 2027-01-15 &nbsp;·&nbsp; **Download:** [homerec.app](https://homerec.app)
