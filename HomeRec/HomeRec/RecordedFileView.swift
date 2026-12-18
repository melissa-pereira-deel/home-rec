import SwiftUI
import AppKit

struct RecordedFileView: View {
    let fileName: String
    let drag: RecordingDrag?
    @State private var hovering = false

    var body: some View {
        HStack {
            Image(systemName: "doc.fill")
            Text(fileName)
                .font(.custom("Archivo", size: 12, relativeTo: .caption))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
        }
        .foregroundStyle(hovering ? .primary : .secondary)
        .background {
            if hovering {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(.primary.opacity(0.10))
                    .padding(.horizontal, -5)
                    .padding(.vertical, -3)
            }
        }
        .contentShape(Rectangle())
        .overlay {
            if let drag {
                RecordedFileDragSource(drag: drag)
                    .onHover { hovering = $0 }
                    .onDisappear { hovering = false }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Last recording: \(fileName)")
        .accessibilityHint(drag == nil ? "" : Self.dragHint)
    }

    static let dragHint = "Drag recording to another app"

    /// AppKit derives the legacy filenames representation from a file URL.
    /// NSPasteboardItem accepts UTIs only, so write just the native type.
    static func pasteboardItem(for drag: RecordingDrag) -> NSPasteboardItem? {
        guard drag.canStartDrag() else { return nil }
        let item = NSPasteboardItem()
        guard item.setString(drag.url.absoluteString, forType: .fileURL) else { return nil }
        return item
    }
}

private struct RecordedFileDragSource: NSViewRepresentable {
    let drag: RecordingDrag

    func makeNSView(context: Context) -> RecordedFileDragView {
        let view = RecordedFileDragView()
        view.toolTip = RecordedFileView.dragHint
        return view
    }

    func updateNSView(_ view: RecordedFileDragView, context: Context) {
        view.drag = drag
    }
}

private final class RecordedFileDragView: NSView, NSDraggingSource {
    var drag: RecordingDrag? {
        didSet {
            if drag != oldValue { mouseDownPoint = nil }
        }
    }
    private var mouseDownPoint: NSPoint?

    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .openHand)
    }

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
              hypot(point.x - mouseDownPoint.x, point.y - mouseDownPoint.y) >= 3 else {
            return
        }
        // Validate once per gesture, even on a missing or disconnected volume.
        self.mouseDownPoint = nil
        guard let drag, let payload = RecordedFileView.pasteboardItem(for: drag) else { return }

        let item = NSDraggingItem(pasteboardWriter: payload)
        item.setDraggingFrame(
            NSRect(x: point.x - 16, y: point.y - 16, width: 32, height: 32),
            contents: NSWorkspace.shared.icon(forFile: drag.url.path)
        )
        beginDraggingSession(with: [item], event: event, source: self)
            .animatesToStartingPositionsOnCancelOrFail = true
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}
