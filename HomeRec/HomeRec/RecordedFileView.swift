import SwiftUI
import AppKit

struct RecordedFileView: View {
    let url: URL
    let drag: RecordingDrag?
    let compact: Bool
    let reveal: () -> Void

    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: reveal) {
            Text("Show in Finder")
                .font(.custom("Archivo", size: compact ? 12 : 13))
                .fontWeight(.medium)
                .foregroundStyle(.white.opacity(hovering ? 1 : 0.88))
                .padding(.horizontal, compact ? 13 : 15)
                .frame(height: compact ? 30 : 32)
                .background(.white.opacity(hovering ? 0.16 : 0.08), in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.075), lineWidth: 0.75))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .keyboardShortcut("o", modifiers: .command)
        .overlay {
            RecordedFileDragSource(url: url, drag: drag, showDetails: hovering || focused, reveal: reveal)
                .accessibilityHidden(true)
        }
        .onHover { hovering = $0 }
        .onDisappear { hovering = false }
        .accessibilityLabel("Show in Finder")
        .accessibilityValue(url.lastPathComponent)
        .accessibilityHint(drag == nil ? "Show the last recording" : "Show or drag the last recording")
    }

    /// AppKit derives the legacy filenames representation from a file URL.
    /// NSPasteboardItem accepts UTIs only, so write just the native type.
    static func pasteboardItem(for drag: RecordingDrag) -> NSPasteboardItem? {
        guard drag.canStartDrag() else { return nil }
        let item = NSPasteboardItem()
        guard item.setString(drag.url.absoluteString, forType: .fileURL) else { return nil }
        return item
    }
}

/// SwiftUI owns keyboard and accessibility activation. The AppKit overlay
/// distinguishes a click from a file drag without competing recognizers.
private struct RecordedFileDragSource: NSViewRepresentable {
    let url: URL
    let drag: RecordingDrag?
    let showDetails: Bool
    let reveal: () -> Void

    func makeNSView(context: Context) -> RecordedFileDragView { RecordedFileDragView() }

    func updateNSView(_ view: RecordedFileDragView, context: Context) {
        view.reveal = reveal
        view.drag = drag
        view.detailsURL = showDetails ? url : nil
    }

    static func dismantleNSView(_ view: RecordedFileDragView, coordinator: ()) {
        view.detailsURL = nil
    }
}

final class RecordedFileDragView: NSView, NSDraggingSource {
    var reveal: (() -> Void)?
    private let tooltip = RecordingTooltipPresenter()
    var detailsURL: URL? {
        didSet {
            guard detailsURL != oldValue else { return }
            if let detailsURL {
                tooltip.schedule(for: detailsURL, drag: drag, at: self)
            } else {
                tooltip.dismiss()
            }
        }
    }
    var drag: RecordingDrag? {
        didSet {
            if drag != oldValue {
                mouseDownPoint = nil
                detailsURL = nil
                window?.invalidateCursorRects(for: self)
            }
        }
    }
    private var mouseDownPoint: NSPoint?

    override var mouseDownCanMoveWindow: Bool { false }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            detailsURL = nil
            mouseDownPoint = nil
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: drag == nil ? .pointingHand : .openHand)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        tooltip.dismiss()
        mouseDownPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseUp(with event: NSEvent) {
        guard mouseDownPoint != nil else { return }
        mouseDownPoint = nil
        if bounds.contains(convert(event.locationInWindow, from: nil)) { reveal?() }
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
