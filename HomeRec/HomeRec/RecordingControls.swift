import SwiftUI

/// The menu affects the next take. The button always targets the last file,
/// even when the destination has changed since it was recorded.
struct RecordingControls: View {
    @EnvironmentObject private var model: RecorderViewModel
    let compact: Bool

    var body: some View {
        VStack(spacing: compact ? 24 : 48) {
            if model.canRecord {
                destination
            }
            if let url = model.lastRecordingURL {
                RecordedFileView(url: url, drag: model.recordingDrag, compact: compact) {
                    model.revealInFinder()
                }
            }
        }
        // Reserve the filename and Finder button on the fixed-size window so the record
        // button doesn't jump after saving. The popover sizes to its content.
        .frame(maxWidth: .infinity, minHeight: compact ? nil : 154, alignment: .top)
    }

    private var destination: some View {
        Menu {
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
        .accessibilityHint("Choose or open the folder for new recordings")
    }
}
