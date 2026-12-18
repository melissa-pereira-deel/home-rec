import SwiftUI
import AVFoundation

nonisolated struct RecordingDetails: Sendable {
    let duration: TimeInterval?
    let bytes: Int64

    /// File inspection is deferred until hover and runs off the main actor.
    @concurrent static func read(_ url: URL, matching drag: RecordingDrag?) async -> RecordingDetails? {
        guard let current = RecordingDrag(url: url), drag == nil || drag == current,
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else { return nil }
        let duration = try? await AVURLAsset(url: url).load(.duration)
        return RecordingDetails(duration: duration?.seconds, bytes: size.int64Value)
    }

    var summary: String {
        var parts = ["Last recording"]
        if let duration, duration.isFinite, duration >= 0,
           let seconds = Int(exactly: duration.rounded(.down)) {
            parts.append(String(format: "%02d:%02d", seconds / 60, seconds % 60))
        }
        parts.append(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
        return parts.joined(separator: "  ·  ")
    }
}

private struct RecordingTooltip: View {
    let filename: String
    let summary: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: filename)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color(white: 0.85))
                .frame(maxWidth: 316, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Text(summary)
                .font(.system(size: 10))
                .foregroundStyle(Color(white: 0.72))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color(white: 0.185), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.white.opacity(0.22), lineWidth: 0.8))
    }
}

/// A child panel can extend past the popover without resizing it or
/// intercepting mouse events intended for the Finder button.
@MainActor
final class RecordingTooltipPresenter {
    private var task: Task<Void, Never>?
    private var panel: NSPanel?

    func schedule(for url: URL, drag: RecordingDrag?, at anchor: NSView) {
        dismiss()
        task = Task { [weak self, weak anchor] in
            do { try await Task.sleep(for: .milliseconds(320)) } catch { return }
            guard let self, let details = await RecordingDetails.read(url, matching: drag),
                  !Task.isCancelled, let anchor, let parent = anchor.window,
                  parent.isVisible, let screen = parent.screen else { return }

            let content = NSHostingView(rootView: RecordingTooltip(
                filename: url.lastPathComponent, summary: details.summary
            ))
            let visible = screen.visibleFrame.insetBy(dx: 6, dy: 6)
            let size = content.fittingSize
            let file = parent.convertToScreen(anchor.convert(anchor.bounds, to: nil))
            let width = min(size.width, visible.width, 340)
            let x = min(max(file.midX - width / 2, visible.minX), visible.maxX - width)
            let above = file.maxY + 8
            let y = above + size.height <= visible.maxY ? above : file.minY - size.height - 8
            let frame = NSRect(x: x.rounded(), y: y, width: width, height: size.height)
            let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = true
            panel.ignoresMouseEvents = true
            panel.animationBehavior = .none
            content.sizingOptions = []
            panel.contentView = content
            self.panel = panel
            parent.addChildWindow(panel, ordered: .above)
        }
    }

    func dismiss() {
        task?.cancel()
        task = nil
        if let panel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            self.panel = nil
        }
    }
}
