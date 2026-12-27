import SwiftUI
import AppKit

struct RecordedFileView: View {
    let url: URL
    let drag: RecordingDrag?
    let compact: Bool
    /// Lets the owner give Show in Finder the keyboard. Nil when it never does.
    var showInFinderFocus: FocusState<Bool>.Binding? = nil
    let reveal: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hoveringFile = false
    @State private var hoveringButton = false
    @FocusState private var fileFocused: Bool

    var body: some View {
        VStack(spacing: GlassSpacing.xs) {
            filename
            if let showInFinderFocus {
                finderButton.focused(showInFinderFocus)
            } else {
                finderButton
            }
        }
    }

    private var filename: some View {
        let label = RecordingFilename(compact: compact)
        let highlighted = hoveringFile && drag != nil
        return Text(verbatim: label.displayName(url.lastPathComponent))
            .font(Font(label.font))
            .foregroundStyle(.white.opacity(highlighted ? 1 : (contrast == .increased ? 0.78 : 0.62)))
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, compact ? 6 : 12)
            .frame(height: compact ? 24 : 26)
            .background(.white.opacity(highlighted ? 0.16 : 0.06), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.06), lineWidth: 0.75))
            .shadow(color: .black.opacity(highlighted ? 0.20 : 0), radius: 3, y: 2)
            // Lift the artwork only. Keep the cursor rect and tooltip anchor fixed.
            .offset(y: highlighted && !reduceMotion ? -1 : 0)
            .glassAnimation(.hover, value: highlighted)
            .frame(height: 28)
            .contentShape(Rectangle())
            .focusable()
            .focused($fileFocused)
            .overlay {
                RecordedFileDragSource(url: url, drag: drag, showDetails: hoveringFile || fileFocused) {
                    // AppKit can finish a drag without a SwiftUI hover exit.
                    hoveringFile = false
                }
                .accessibilityHidden(true)
            }
            .onHover { hoveringFile = $0 }
            .onDisappear { hoveringFile = false }
            .accessibilityIdentifier("lastRecordingFilename")
            .accessibilityLabel(Text(verbatim: url.lastPathComponent))
            .accessibilityHint(drag == nil ? "" : "Drag to copy the last recording")
    }

    private var finderButton: some View {
        Button(action: reveal) {
            Text("Show in Finder")
                .font(.custom("Archivo", size: compact ? 11 : 12))
                .fontWeight(.medium)
                .foregroundStyle(.white.opacity(hoveringButton ? 1 : (contrast == .increased ? 0.90 : 0.72)))
                .padding(.horizontal, 8)
                .frame(height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("o", modifiers: .command)
        .glassHover($hoveringButton)
        .accessibilityValue(Text(verbatim: url.lastPathComponent))
        .accessibilityHint("Show the last recording")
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

/// Only the filename owns a drag source. The Finder button stays a native button.
private struct RecordedFileDragSource: NSViewRepresentable {
    let url: URL
    let drag: RecordingDrag?
    let showDetails: Bool
    let didEndDrag: () -> Void

    func makeNSView(context: Context) -> RecordedFileDragView { RecordedFileDragView() }

    func updateNSView(_ view: RecordedFileDragView, context: Context) {
        view.didEndDrag = didEndDrag
        view.drag = drag
        view.detailsURL = showDetails ? url : nil
    }

    static func dismantleNSView(_ view: RecordedFileDragView, coordinator: ()) {
        view.detailsURL = nil
    }
}

final class RecordedFileDragView: NSView, NSDraggingSource {
    var didEndDrag: (() -> Void)?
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
    private var mouseDownPoint: NSPoint? {
        didSet {
            if (mouseDownPoint == nil) != (oldValue == nil) {
                window?.invalidateCursorRects(for: self)
            }
        }
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            detailsURL = nil
            mouseDownPoint = nil
        }
    }

    var dragCursor: NSCursor? {
        guard drag != nil else { return nil }
        return mouseDownPoint == nil ? .openHand : .closedHand
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if let dragCursor { addCursorRect(bounds, cursor: dragCursor) }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        tooltip.dismiss()
        guard drag != nil else { return }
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

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        didEndDrag?()
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}
