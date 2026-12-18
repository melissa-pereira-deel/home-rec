# Action buttons and recording controls

Choose by what activation does. **Save to** changes where the next recording goes.
**Show in Finder** selects the last file. A user can record in Desktop, switch
to Music, then drag the Desktop take into an editor. Keep the destination, filename and Finder action independent.

## Choose a control and its icons

| Intent | Component | Icon rule | What the caller controls |
|---|---|---|---|
| Start or stop a take | `GlassPillButton` with `.primary` | Use one leading `record.circle` or `stop.circle.fill` to identify the transport state. Keep the verb. | Title, symbol, size, full width, loading, action |
| Correct a problem, offer an alternative, or dismiss | `GlassPillButton` with `.primaryNeutral`, `.secondary`, or `.tertiary` respectively | Default to text. Omit icons for Open System Settings, installation recovery, and Dismiss. | Same pill props, with emphasis chosen by rank |
| Choose a destination for future takes | `RecordingControls` destination menu | Fixed leading `folder` and trailing `chevron.down`. Each conveys a different fact. Hide the duplicate system indicator. | Surface and current folder from the model |
| Copy the last recording | `RecordedFileView` filename capsule | Text only. The system file icon appears during a drag. Omit handles and folder symbols. | Surface, file URL, optional drag identity |
| Select the last file in Finder | `RecordedFileView` text button | Text only. No symbol, chevron, ellipsis, background or border. | Same surface and URL, reveal action |
| A familiar utility in a tight header | `GlassIconButton` | One required SF Symbol and a required accessible name. Use for Settings or Close. | `systemImage`, `accessibilityLabel`, hint, symbol size, color role, action. Default 12 pt symbol in a 28 pt square. |
| Quiet text action in Settings | `GlassNavLink` | Text only. | Title, accessibility hint, action. 24 pt plate in a 28 pt target. |
| Select one recording format | `GlassChip` | Text only. Selection carries the state. | Title, `isSelected`, help, action |

All six [pill emphases](../HomeRec/HomeRec/DesignSystem/Vendor/Primitives/GlassPillButton.swift)
accept one optional leading `systemImage` at every size. Use it only if the symbol
helps distinguish an action or state before reading the title. Keep the label
meaningful by itself. A loading spinner replaces the symbol. The generic
`.glassPill` style takes its content from the caller's label. Follow the same rule.
Reserve `.primaryTinted` for a distinct consequential action and `.blocked` for
unavailable transport. Set actual availability with `.disabled`. Pill heights in
points are large 44, medium 36, small 32, compact 30, mini 26 with a 28 pt target.

The filename represents a file and owns the drag. Its capsule groups the text
as one movable object. **Show in Finder** underneath is a quiet text action.
Keep its target separate so clicking the filename cannot open Finder. The brighter
Glass `.secondary` is for an alternative in a decision. **Reveal in Finder** in
the install warning is a separate neutral primary action that locates the app.

## Use the shared controls

Both surfaces use the same [composition](../HomeRec/HomeRec/RecordingControls.swift)
and `RecorderViewModel` environment object. The caller chooses only the surface.

```swift
// RecorderView
if viewModel.showsRecordingControls {
    RecordingControls(compact: false)
}

// MenuBarPopoverView
if viewModel.showsRecordingControls {
    RecordingControls(compact: true)
}
```

| Prop or model input | Contract |
|---|---|
| `compact: Bool` | Required on both views. Pass the same value through to the file action. Use true only for the menu bar popover. |
| `saveLocationName`, `hasCustomSaveLocation` | Supply the folder name and whether to offer Reset to Desktop. Keep “Save to” fixed. Truncate only the folder name in the middle on one line. |
| `url: URL` | Pass `lastRecordingURL` when present. It supplies the filename for accessibility and details. |
| `drag: RecordingDrag?` | Pass `model.recordingDrag` unchanged. A nil value leaves reveal available. Never synthesize eligibility from a remembered path. |
| `reveal: () -> Void` | Call `model.revealInFinder()` once for the same file. A drag must never invoke it. |

Keep labels, icons, font, padding, color, shape, gaps and tooltip timing inside
these components. Avoid per-screen overrides, separate gesture handlers, extra
menus, permanent metadata and an always-visible drop zone. For a different job,
start with a Glass primitive. Keep changes out of the [vendored files](design-system-vendoring.md).

## Layout variants

All values are points. Center each control at its intrinsic width. Measure gaps
between control frames, independent of the visible height of the text.

| Metric | Main window | Menu bar popover |
|---|---:|---:|
| Gap from transport to controls | 12 | 12 |
| Destination height / horizontal inset per side | 28 / 10 | 28 / 10 |
| Destination Archivo / medium folder symbol | 13 / 13 | 12 / 12 |
| Semibold chevron / gap between label elements | 9 / 6 | 9 / 6 |
| Gap from destination to filename group | 48 | 24 |
| Filename capsule height / horizontal inset per side | 26 / 12 | 24 / 6 |
| Filename Archivo size / maximum text width | 13 / 260 | 12 / 236 |
| Gap below capsule / system hint size | 4 / 11 | 4 / 10.5 |
| Filename group height including hint space | 44 | 42 |
| Gap from filename group to Finder target | 6 | 4 |
| Finder label, Archivo medium | 12 | 11 |
| Finder hit height / horizontal inset per side | 28 / 8 | 28 / 8 |
| Minimum controls stack height | 154, top aligned | Content height |

Center the filename, “Drag to copy” hint and Show in Finder vertically in that
order on one axis. Give the folder name medium weight. Use secondary ink for
“Save to” and its chevron. Reserve the main-window space before a file exists
so Record stays still. Keep the filename group height when the hint retires
so the Finder target stays still. Its hit area remains larger than its text.

### Filename length

[RecordingFilename](../HomeRec/HomeRec/RecordingFilename.swift) fits **one line,
up to 36 user-perceived characters** including the extension and any ellipsis.
Measure in the rendering font. Truncate earlier for wide characters. Shorten
the middle, keeping the time, any duplicate number and the extension. For
example, `Studio rehearsal mix_2026-12-18_15-09-54.wav` becomes
`Studio rehearsal mix…15-09-54.wav`. Never shorten the underlying URL, the
accessible name or the filename in the tooltip.

## Visibility and interaction states

[RecorderViewModel](../HomeRec/HomeRec/RecorderViewModel.swift) owns visibility.
Hide the group during start, capture, stop, recovery, failed-take teardown, and
an install block. In idle or settled error, show the destination if `canRecord`
and the file action if a last URL exists. Either can appear alone. Hide absent
actions instead of leaving disabled placeholders. Neither has a loading variant.

| State | Save to | Filename and hint | Show in Finder |
|---|---|---|---|
| Rest | Plain native menu, one target. | White text at 88%, fill at 8%, 0.75 pt white edge at 7.5%. Hint at 70%. | White text at 72%. Keep the surface clear. |
| Hover | Native menu feedback. | Eligible file gets an open hand, white text and 16% fill. Request details even for a restored file. | Pointing hand and white text. No plate or outline. |
| Keyboard focus | Native menu navigation and dismissal. | Request the same details as hover. | Native keyboard activation and ⌘O. Preserve keyboard focus indication. |
| Press and click | Choose Folder…, Open Folder, or Reset to Desktop for a custom location. Cancel preserves the choice. | Dismiss details on mouse down. Clicking the file alone does nothing. | Native press and release select the last file in Finder. |
| Drag | None. | At 3 pt movement, revalidate the file once. Offer the native file URL, copy only, with a 32 pt moving file preview. | Never export a file from this button. |
| Relaunch | Retain the selected folder. | A remembered path has no drag identity, open hand or hint. | Reveal the remembered file. A missing file clears the filename and Finder action on click. |

Show **Drag to copy** only for an eligible file until the first successful
copy. Persist `hasCopiedRecordingByDragging` across launches and both surfaces.
A click, canceled gesture, rejected drop or failed identity check must leave
the preference unchanged. Hiding the hint leaves drag enabled for eligible
takes. Never export a replacement at the same path.

Expose the full filename and its drag hint when eligible as one accessible
element. Keep the [AppKit overlay](../HomeRec/HomeRec/RecordedFileView.swift)
hidden from accessibility. The separate Finder button has the filename as its
value and a reveal-only hint. The menu's accessible name includes the destination.

### File details

The [tooltip](../HomeRec/HomeRec/RecordingTooltip.swift) waits 320 ms after filename hover
or focus, then reads metadata asynchronously. Wrap the full filename in 11 pt medium
at 85% white, then “Last recording · 02:34 · 29.6 MB” in 10 pt at 72% white.
Omit unknown duration and suppress unavailable details. Use 4 pt between lines,
12 × 9 pt insets, 9 pt corners, an opaque 18.5% white background and a 0.8 pt
white border at 22%. Keep it arrowless and noninteractive. Center it 8 pt above
the filename group, flip below if needed, cap width at 340 pt and leave 6 pt at screen
edges. Dismiss on loss of both hover and focus, mouse down or removal.

## Review changes

Check both surfaces against the [manual checklist](manual-acceptance.md) and
[recording file tests](../HomeRec/HomeRecTests/RecordedFileViewTests.swift).
Update this page with any change to the public inputs, appearance, eligibility
or gesture rules. Keep sample files and demo commands out of release builds.
