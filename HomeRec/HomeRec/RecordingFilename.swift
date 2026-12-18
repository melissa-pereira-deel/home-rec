import AppKit

/// Presentation only. The file URL, tooltip and accessible name always use the full name.
struct RecordingFilename {
    static let characterLimit = 36
    let font: NSFont
    let maxWidth: CGFloat

    init(compact: Bool) {
        let size: CGFloat = compact ? 12 : 13
        font = NSFont(name: "Archivo", size: size) ?? .systemFont(ofSize: size, weight: .medium)
        maxWidth = compact ? 236 : 260
    }

    func displayName(_ name: String) -> String {
        if name.count <= Self.characterLimit && fits(name) { return name }

        // Drop the date before sacrificing the time or a collision suffix such as (2).
        let timestamp = name.firstMatch(of: /(?:_\d{4}-\d{2}-\d{2}_)?(\d{2}-\d{2}-\d{2}(?: \(\d+\))?\.\w{1,5})$/)
        let head = timestamp.map { name[..<$0.range.lowerBound] } ?? name[...]
        let tail = timestamp?.1 ?? name.suffix(min(14, name.count / 2))
        let budget = Self.characterLimit - 1 // one visible ellipsis
        var prefix = head.prefix(max(0, min(name.count - 1, budget) - tail.count))
        while !prefix.isEmpty {
            let candidate = "\(prefix)…\(tail)"
            if fits(candidate) { return candidate }
            prefix = prefix.dropLast()
        }
        var suffix = tail.suffix(budget)
        while !suffix.isEmpty && !fits("…\(suffix)") {
            suffix = suffix.dropFirst()
        }
        return "…\(suffix)"
    }

    private func fits(_ text: String) -> Bool {
        (text as NSString).size(withAttributes: [.font: font]).width <= maxWidth
    }
}
