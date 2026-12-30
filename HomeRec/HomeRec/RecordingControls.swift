import SwiftUI

/// The menu affects the next take. The button always targets the last file,
/// even when the destination has changed since it was recorded.
struct RecordingControls: View {
    @EnvironmentObject private var model: RecorderViewModel
    let compact: Bool
    /// Nil while stems are off. Passed on and never read in this body: reading
    /// it would redraw every control here for each percent.
    var stems: StemsStatusModel? = nil
    /// The surface's, whose strip gives the keyboard to Show in Finder too.
    var showInFinderFocus: FocusState<Bool>.Binding? = nil

    var body: some View {
        VStack(spacing: compact ? 24 : 44) {
            if model.canRecord {
                destination
            }
            if let url = model.lastRecordingURL {
                VStack(spacing: GlassSpacing.xs) {
                    RecordedFileView(url: url, drag: model.recordingDrag, compact: compact,
                                     showInFinderFocus: stems == nil ? nil : showInFinderFocus) {
                        model.revealInFinder(with: stems?.savedFolder)
                    }
                    // Not under the permission buttons, which it would move.
                    if let stems, model.canRecord {
                        StemsStatusLine(stems: stems, compact: compact,
                                        isStripCovered: !compact && model.installNotice != nil) {
                            showInFinderFocus?.wrappedValue = true
                        }
                    }
                }
                .background {
                    if let stems {
                        StemsSavedAnnouncer(stems: stems)
                            .frame(width: 0, height: 0)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
        // Keep Record stationary after a save. Permission recovery has no
        // destination row, so let the remaining file controls fit their content.
        .frame(maxWidth: .infinity, minHeight: compact || !model.canRecord ? nil : 132, alignment: .top)
    }

    private var destination: some View {
        Menu {
            if let folder = model.unavailableFolderName {
                Text("“\(folder)” is unavailable")
                Divider()
            }
            Button("Choose Folder…") { model.chooseSaveLocation() }
            Button("Open Folder") { model.openSaveLocation() }
            if model.hasCustomSaveLocation {
                Divider()
                Button("Reset to Desktop") { model.resetSaveLocation() }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .font(.system(size: compact ? 12 : 13, weight: .medium))
                Text("Save to").foregroundStyle(.secondary).fixedSize()
                Text(model.saveLocationName)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .font(.custom("Archivo", size: compact ? 12 : 13))
            .padding(.horizontal, 10)
            .frame(height: 28)
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("Save to \(model.saveLocationName)")
        .help(model.saveLocationHelp)
        .accessibilityHint(model.unavailableFolderName == nil
            ? "Choose or open the folder for new recordings" : model.saveLocationHelp)
        .onAppear { model.refreshSaveLocationDisplay() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in
            model.refreshSaveLocationDisplay()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
            model.refreshSaveLocationDisplay()
        }
    }
}
