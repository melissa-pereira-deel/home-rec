# Action buttons and recording controls

Choose by what activation does. **Save to** changes where the next recording goes.
**Show in Finder** selects the last file. A user can record in Desktop, switch
to Music, then drag the Desktop take into an editor. Keep the destination, filename and Finder action independent.

## Choose a control and its icons

| Intent | Component | Icon rule | What the caller controls |
|---|---|---|---|
| Start or stop a take | `GlassPillButton` with `.primary` | Use one leading `record.circle` or `stop.circle.fill` to identify the transport state. Keep the verb. | Title, symbol, size, full width, loading, action |
| Correct a problem, offer an alternative, or dismiss | `GlassPillButton` with `.primaryNeutral`, `.secondary`, or `.tertiary` respectively | Default to text. Omit icons for Allow access, Open System Settings, installation recovery, and Dismiss. | Same pill props, with emphasis chosen by rank |
| Choose a destination for future takes | `RecordingControls` destination menu | Fixed leading `folder` and trailing `chevron.down`. Each conveys a different fact. Hide the duplicate system indicator. | Surface and current folder from the model |
| Copy the last recording | `RecordedFileView` filename capsule | Text only. The system file icon appears during a drag. Omit handles and folder symbols. | Surface, file URL, optional drag identity |
| Select the last file in Finder | `RecordedFileView` text button | Text only. No symbol, chevron, ellipsis, background or border. | Same surface and URL, reveal action |
| See how far the stems of the last recording are, stop them, or try again | `StemsStatusLine` | Text only. A 9 pt `xmark` appears on hover or keyboard focus. | Surface and the stems model |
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
    RecordingControls(compact: false, stems: stems)
}

// MenuBarPopoverView
if viewModel.showsRecordingControls {
    RecordingControls(compact: true, stems: stems)
}
```

| Prop or model input | Contract |
|---|---|
| `compact: Bool` | Required on both views. Pass the same value through to the file action. Use true only for the menu bar popover. |
| `stems: StemsStatusModel?` | Nil while stems are off, and the controls are then as if stems did not exist. Pass it on without reading it: only `StemsStatusLine` may, or every new percent redraws the recording UI. |
| `saveLocationName`, `hasCustomSaveLocation`, `unavailableFolderName` | Show the effective folder. During fallback, identify the unavailable folder inside the menu and in the help text. Keep Reset to Desktop available while a custom choice is saved. Keep “Save to” fixed. Truncate only the folder name in the middle on one line. |
| `url: URL` | Pass `lastRecordingURL` when present. It supplies the filename for accessibility and details. |
| `drag: RecordingDrag?` | Pass `model.recordingDrag` unchanged. A nil value leaves reveal available. Never synthesize eligibility from a remembered path. |
| `reveal: () -> Void` | Call `model.revealInFinder(with:)` once for the same file, with the finished stems folder if there is one. A drag must never invoke it. |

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
| Gap from destination to filename group | 44 | 24 |
| Filename capsule height / horizontal inset per side | 26 / 12 | 24 / 6 |
| Filename Archivo size / maximum text width | 11.5 / 260 | 10.5 / 236 |
| Filename hit height | 28 | 28 |
| Gap from filename group to Finder target | 4 | 4 |
| Finder label, Archivo medium | 12 | 11 |
| Finder hit height / horizontal inset per side | 28 / 8 | 28 / 8 |
| Gap from Finder target to stems line | 4 | 4 |
| Stems line height / room for the ✕ on each side | 28 / 28 | 28 / 28 |
| Stems text, regular Archivo / Try again, medium | 11.5 / 12 | 10.5 / 11 |
| Gap from stems text to Try again | 8 | 8 |
| Minimum controls stack height | 132 when recording is available, otherwise content height | Content height |

Center the filename directly above Show in Finder. Keep the space between
them clear of captions and icons. Use medium weight for the folder name
and secondary ink for “Save to” and its chevron. Reserve the main-window
space before a file exists so Record stays still. When permission is missing,
the destination disappears. Size the remaining file controls to their content
so the permission actions and window header stay visible.

### Soft filename treatment

Use regular Archivo for the filename. At rest it sits 0.5 pt below the Finder
label in type size and uses quieter ink. Keep the full 28 pt hit height even
for short names. Increase Contrast raises the resting filename and Finder
opacities to 78% and 90% respectively. Only a draggable file brightens on
hover. Keep the hover lift independent of tooltip placement.

### Stems line

One line at most, third in the stack, and only while there is something to say:
progress, a pause, or this recording's own failure. A recording that waits, for
its turn, for another recording or for the model, has no line: nothing is wrong
and nothing is asked. While the
[strip](design-system.md#the-strip-for-a-stems-model-that-didnt-download) shows
there is no line either: one message about stems at a time.
Reserve no space for it. The window has room below, and the popover grows by
32 pt and shrinks back, so Record and everything above the line stay where they
are. Every word comes from [StemsCopy](../HomeRec/HomeRec/Stems/StemsCopy.swift).
Letter the text like the filename and **Try again** like Show in Finder, in the
same inks. Use fixed-width digits so a new percent doesn't shift the text. Add
no color, badge or animation.

| State | Line | Buttons |
|---|---|---|
| Being made, paused | “Stems 34%”, “Stems paused on battery” | ✕ |
| Failed, or no space | “Stems failed”, “No space for stems” | Try again, ✕ |
| Waiting, finished, cancelled, or never queued | None | None |

The ✕ drops the stems of this recording only. It appears while the pointer is
over the line or the keyboard is on one of its buttons, in room that is always
kept for it, so the text stays centered and still. Keep it in the view at rest,
only invisible, or the keyboard can't reach it.

Before the split begins there is no ✕: turning Stems off is the way out then.
**Try again** takes the line away until the split begins again. After either
button **Show in Finder** gets the keyboard.

Hide the line without recording permission, so that it can't move the
permission buttons. It goes with the rest of the group during a recording.

When the stems are finished the line goes away, and **Show in Finder** selects
the recording and its stems folder. If the folder has been moved or deleted,
select the recording alone and report nothing. Dragging the filename always
copies the recording alone.

### Filename length

[RecordingFilename](../HomeRec/HomeRec/RecordingFilename.swift) fits **one line,
up to 36 user-perceived characters** including the extension and any ellipsis.
Measure in the rendering font. Truncate earlier for wide characters. Shorten
the middle, keeping the time, any duplicate number and the extension. For
example, `Studio rehearsal mix_2026-12-18_15-09-54.wav` becomes
`Studio rehearsal mix…15-09-54.wav`. Keep the full filename in the underlying URL and
accessible name. Show in Finder selects the original file.

## Visibility and interaction states

[RecorderViewModel](../HomeRec/HomeRec/RecorderViewModel.swift) owns visibility.
Hide the group during start, capture, stop, recovery, failed-take teardown, and
an install block. In idle or settled error, show the destination if `canRecord`
and the file action if a last URL exists. Either can appear alone. Hide absent
actions instead of leaving disabled placeholders. Neither has a loading variant.

| State | Save to | Filename | Show in Finder |
|---|---|---|---|
| Rest | Plain native menu, one target. | White text at 62%, white fill at 6%, 0.75 pt white edge at 6%. | White text at 72%. Keep the surface clear. |
| Hover | Native menu feedback. | An eligible file lifts 1 pt with a soft shadow, open hand, white text and 16% fill. Request details even for a restored file. | Pointing hand and white text. No plate or outline. |
| Keyboard focus | Native menu navigation and dismissal. | Request the same details as hover. | Native keyboard activation and ⌘O. Preserve keyboard focus indication. |
| Press and click | Choose Folder…, Open Folder, or Reset to Desktop for a custom location. Cancel preserves the choice. | Dismiss details on mouse down. Close the hand while pressing a draggable file. Clicking the file alone does nothing. | Native press and release select the last file in Finder. |
| Drag | None. | At 3 pt movement, revalidate the file once. Offer the native file URL, copy only, with a 32 pt moving file preview. | Never export a file from this button. |
| Relaunch | Retain the selected folder. | A verified take keeps the same drag, lift, cursor and VoiceOver hint. Path-only or unverified files stay still and offer no drag. | Reveal the remembered file. A missing file clears the filename and Finder action on click. |

[LastRecordingStore](../HomeRec/HomeRec/LastRecordingStore.swift) saves the
encoder's file identity only for a successfully finished, verified take.
Check it against the saved path and the readable file on launch and again
at drag start. Recheck a known identity before revealing the file. Clear
the row on launch or reveal if the original file has been replaced. Keep
file checks out of view rendering. A path from an older build or a failed
take can still offer Show in Finder for an existing file. Never infer drag
eligibility from its name.

Keep the filename target and tooltip anchor fixed. Animate only the capsule
using the Glass hover token (120 ms). With Reduce Motion enabled, skip the
lift and apply the contrast and shadow changes immediately. Return control
of the cursor to AppKit when the drag begins. A canceled or rejected drop
must leave the file available for another drag. Never export a replacement
at the same path.

Expose the full filename and its drag hint when eligible as one accessible
element. Keep the [AppKit overlay](../HomeRec/HomeRec/RecordedFileView.swift)
hidden from accessibility. The separate Finder button has the filename as its
value and a reveal-only hint. The menu's accessible name includes the destination.

The stems line is one element named “Stems”. Its value is the state, with
progress in steps of 10%, and its hint is the tooltip. It always has a “Cancel
stems for this recording” action, because VoiceOver can't bring out the ✕. Keep
the tooltip on the text: on the whole line it would replace the hint of Try
again. The end of a split, “Stems saved” or the failure, is spoken once, by the
window or the popover, whichever is on screen. If neither is, or if a recording
is starting or running, it is not spoken, then or later: VoiceOver's voice would
be in the recording.

### File details

The [tooltip](../HomeRec/HomeRec/RecordingTooltip.swift) waits 320 ms after filename hover
or focus, then reads metadata asynchronously. Show only duration and file size
on one line, such as “02:34 · 29.6 MB”, in 10 pt at 72% white. Use size alone
when duration is unavailable. Omit the tooltip if the file cannot be read.
Keep the filename on the capsule, even when truncated. Use 10 × 6 pt insets,
9 pt corners, an opaque 18.5% white background and a 0.8 pt
white border at 22%. Keep it arrowless and noninteractive. Center it 4 pt above
the fixed 28 pt filename target, flip below with the same gap if needed, cap width at 340 pt and leave 6 pt at screen
edges. Dismiss on loss of both hover and focus, mouse down or removal.

## Review changes

Check both surfaces against the [manual checklist](manual-acceptance.md) and
[recording file tests](../HomeRec/HomeRecTests/RecordedFileViewTests.swift).
For the stems line, look at every state with its
[snapshots](../HomeRec/HomeRecTests/Stems/StemsStatusLineSnapshots.swift).
Update this page with any change to the public inputs, appearance, eligibility
or gesture rules. Keep sample files and demo commands out of release builds.
