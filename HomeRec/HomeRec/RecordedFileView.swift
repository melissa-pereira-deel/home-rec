import SwiftUI
import AppKit

/// The file name in the popover's last-recording row. When `dragURL` is set,
/// the saved file itself is the drag payload, so Finder, a DAW or a chat app
/// can take it. The row looks the same either way.
struct RecordedFileView: View {
    let fileName: String
    let dragURL: URL?

    var body: some View {
        HStack {
            Image(systemName: "doc.fill")
            Text(fileName)
                .font(.custom("Archivo", size: 12, relativeTo: .caption))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
        }
        .foregroundColor(.secondary)
        .contentShape(Rectangle())
        .overlay {
            if let dragURL {
                RecordedFileDragSource(url: dragURL)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Last recording: \(fileName)")
    }

    /// Checked when a drag starts, not when the row draws, so a slow volume
    /// can't stall the popover. A take moved or deleted since it was saved
    /// starts no drag.
    static func canStartDrag(of url: URL) -> Bool {
        FileManager.default.isReadableFile(atPath: url.path)
    }

    static func pasteboardItem(for url: URL) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        // DAWs can still use the original macOS filename pasteboard format.
        item.setPropertyList([url.path], forType: NSPasteboard.PasteboardType("NSFilenamesPboardType"))
        return item
    }
}

private struct RecordedFileDragSource: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> RecordedFileDragView {
        let view = RecordedFileDragView()
        view.url = url
        return view
    }

    func updateNSView(_ view: RecordedFileDragView, context: Context) {
        view.url = url
    }
}

private final class RecordedFileDragView: NSView, NSDraggingSource {
    var url: URL?
    private var mouseDownPoint: NSPoint?

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownPoint = nil
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let mouseDownPoint,
              hypot(point.x - mouseDownPoint.x, point.y - mouseDownPoint.y) >= 3,
              let url,
              RecordedFileView.canStartDrag(of: url) else {
            return
        }
        self.mouseDownPoint = nil

        let item = NSDraggingItem(pasteboardWriter: RecordedFileView.pasteboardItem(for: url))
        item.setDraggingFrame(
            NSRect(x: point.x - 16, y: point.y - 16, width: 32, height: 32),
            contents: NSWorkspace.shared.icon(forFile: url.path)
        )
        beginDraggingSession(with: [item], event: event, source: self)
            .animatesToStartingPositionsOnCancelOrFail = true
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}
