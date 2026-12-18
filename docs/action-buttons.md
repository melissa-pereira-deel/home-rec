# Action buttons and recording controls

Choose by what activation does. **Save to** changes where the next recording goes.
**Show in Finder** selects the last file. A user can record in Desktop, switch
to Music, then drag the Desktop take into an editor. Keep both targets independent.

## Choose a control and its icons

| Intent | Component | Icon rule | What the caller controls |
|---|---|---|---|
| Start or stop a take | `GlassPillButton` with `.primary` | Use one leading `record.circle` or `stop.circle.fill` to identify the transport state. Keep the verb. | Title, symbol, size, full width, loading, action |
| Correct a problem, offer an alternative, or dismiss | `GlassPillButton` with `.primaryNeutral`, `.secondary`, or `.tertiary` respectively | Default to text. Omit icons for Open System Settings, installation recovery, and Dismiss. | Same pill props, with emphasis chosen by rank |
| Choose a destination for future takes | `RecordingControls` destination menu | Fixed leading `folder` and trailing `chevron.down`. Each conveys a different fact. Hide the duplicate system indicator. | Surface and current folder from the model |
| Reveal or export the last recording | `RecordedFileView` inside `RecordingControls` | **Text only.** No file, folder, chevron, ellipsis, or drag handle. The moving file preview appears during a drag only. | Surface, file URL, optional drag identity, reveal action |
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

**Show in Finder** is a quiet file action with a custom drag source. The brighter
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
| Gap between destination and file action | 48 | 24 |
| File capsule height / horizontal inset per side | 32 / 15 | 30 / 13 |
| File label, Archivo medium | 13 | 12 |
| Minimum controls stack height | 108, top aligned | Content height |

The reserved main-window space keeps Record stationary when the file appears.
Use secondary ink for “Save to” and the chevron. Give the folder name medium
weight. The file capsule has a 0.75 pt white edge at 7.5% opacity. This is a
local exception to the Glass resting pill treatment. Keep it out of other buttons.

## Visibility and interaction states

[RecorderViewModel](../HomeRec/HomeRec/RecorderViewModel.swift) owns visibility.
Hide the group during start, capture, stop, recovery, failed-take teardown, and
an install block. In idle or settled error, show the destination if `canRecord`
and the file action if a last URL exists. Either can appear alone. Hide absent
actions instead of leaving disabled placeholders. Neither has a loading variant.

| State | Save to | Show in Finder |
|---|---|---|
| Rest | Plain native menu, whole label is one target. | White text at 88% and white capsule fill at 8%. |
| Hover | Use native menu feedback. | Text rises to 100%, fill to 16%. Open hand for a drag candidate, pointing hand for reveal only. |
| Keyboard focus | Use native menu navigation and dismissal. | Focus requests the same details as hover. Keep native activation and ⌘O. No custom Glass scale or accent ring. |
| Press | Open the native menu. | Mouse down dismisses details and arms the gesture. No custom press animation. |
| Activate | Choose Folder… changes future takes, Open Folder opens the destination, Reset to Desktop appears only for a custom folder. Cancel keeps the current choice. | Release inside without a drag, activate with the keyboard, or press ⌘O to select the file. Release outside cancels. |
| Drag or cancel | No drag behavior. | At 3 pt movement, consume the click and revalidate the file once. Offer a native file URL with copy only and a 32 pt file preview. Escape or a rejected drop leaves the file in place. |
| Relaunch or unavailable file | The selected folder is independent of file history. | Restored paths support reveal only. A missing or replaced file cannot start a drag. A click on a missing file clears the action. |

The [drag source](../HomeRec/HomeRec/RecordedFileView.swift) uses the identity
of a successfully completed take from this launch. Preserve one accessible
button, with filename as value and a hint that mentions dragging only when
available. The overlay stays hidden from accessibility. The menu's accessible
name includes the destination.

### File details

The [tooltip](../HomeRec/HomeRec/RecordingTooltip.swift) waits 320 ms after hover
or focus, then reads metadata asynchronously. Show the filename in 11 pt medium
at 85% white, then “Last recording · 02:34 · 29.6 MB” in 10 pt at 72% white.
Omit unknown duration and suppress unavailable details. Use 4 pt between lines,
12 × 9 pt insets, 9 pt corners, an opaque 18.5% white background and a 0.8 pt
white border at 22%. Keep it arrowless and noninteractive. Center it 8 pt below
the button, flip above if needed, cap width at 340 pt and leave 6 pt at screen
edges. Dismiss on loss of both hover and focus, mouse down or removal.

## Review changes

Check both surfaces against the [manual checklist](manual-acceptance.md) and
[recording file tests](../HomeRec/HomeRecTests/RecordedFileViewTests.swift).
Update this page with any change to the public inputs, appearance, eligibility
or gesture rules. Keep sample files and demo commands out of release builds.
