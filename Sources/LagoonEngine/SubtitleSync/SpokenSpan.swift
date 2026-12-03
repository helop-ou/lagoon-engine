import Foundation

/// A stretch of a subtitle file where someone speaks, in the file's own
/// seconds.
nonisolated struct SpokenSpan: Equatable, Sendable {
    var start: Double
    var end: Double

    /// The cues that carry speech, in order, with overlapping ones joined.
    /// Sound descriptions and music are dropped: nobody speaks under them.
    static func spans(in cues: [SubtitleCue]) -> [SpokenSpan] {
        let spoken = cues
            .filter { $0.end.isFinite && $0.end > $0.start && isSpoken($0.text ?? "") }
            .sorted { $0.start < $1.start }
        var spans: [SpokenSpan] = []
        for cue in spoken {
            if let last = spans.last, cue.start <= last.end {
                spans[spans.count - 1].end = max(last.end, cue.end)
            } else {
                spans.append(SpokenSpan(start: cue.start, end: cue.end))
            }
        }
        return spans
    }

    /// False for text that is only markup, bracketed descriptions, music
    /// notes and dialogue dashes.
    static func isSpoken(_ text: String) -> Bool {
        var spoken = text
        for pattern in unspoken {
            spoken = pattern.stringByReplacingMatches(
                in: spoken, range: NSRange(spoken.startIndex..., in: spoken), withTemplate: ""
            )
        }
        return !spoken.isEmpty
    }

    /// Compiled once: a long file has thousands of cues.
    private static let unspoken = [
        "<[^>]*>|\\{[^}]*\\}",
        "\\[[^\\]]*\\]|\\([^)]*\\)",
        "[♪♫#\\-\\s]",
    ].map { try! NSRegularExpression(pattern: $0) }
}
