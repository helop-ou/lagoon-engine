import Foundation

/// Where an audio track holds speech, in 10 ms frames of media time, from
/// the first window heard since the last restart.
nonisolated struct SpeechTimeline: Equatable, Sendable {
    static let framesPerSecond = 100.0
    /// Gaps up to this many frames inside speech are closed.
    static let closedGapFrames = 15
    /// Runs shorter than this many frames are dropped.
    static let shortestRunFrames = 6

    /// Media frame of `votes[0]`.
    private(set) var startFrame = 0
    /// 1 where a window centred there heard speech.
    private(set) var votes: [UInt8] = []

    var isEmpty: Bool { votes.isEmpty }
    var startSeconds: Double { Double(startFrame) / Self.framesPerSecond }
    var endSeconds: Double { Double(startFrame + votes.count) / Self.framesPerSecond }

    /// A classifier window votes for the frames of its central hop: with
    /// overlapping windows, the hop is the stretch no later window centres on.
    mutating func record(speech: Bool, centredAt seconds: Double, hop: Double) {
        let low = Int((seconds - hop / 2) * Self.framesPerSecond)
        let high = Int((seconds + hop / 2) * Self.framesPerSecond) + 1
        guard high > low, high > 0 else { return }
        if votes.isEmpty {
            startFrame = max(low, 0)
        } else if low < startFrame {
            // Media before the first window heard is not evidence.
            guard high > startFrame else { return }
        }
        let first = max(low, startFrame) - startFrame
        let end = high - startFrame
        if end > votes.count {
            votes.append(contentsOf: repeatElement(0, count: end - votes.count))
        }
        guard speech else { return }
        for index in first..<end {
            votes[index] = 1
        }
    }

    /// The votes with short gaps inside speech closed and short blips dropped,
    /// indexed from `startFrame`.
    func speech() -> [UInt8] {
        var frames = votes
        Self.fill(&frames, runsOf: 0, shorterThanOrEqualTo: Self.closedGapFrames, with: 1, interiorOnly: true)
        Self.fill(&frames, runsOf: 1, shorterThanOrEqualTo: Self.shortestRunFrames - 1, with: 0, interiorOnly: false)
        return frames
    }

    private static func fill(
        _ frames: inout [UInt8],
        runsOf value: UInt8,
        shorterThanOrEqualTo limit: Int,
        with replacement: UInt8,
        interiorOnly: Bool
    ) {
        var index = 0
        while index < frames.count {
            guard frames[index] == value else {
                index += 1
                continue
            }
            var end = index
            while end < frames.count, frames[end] == value { end += 1 }
            let interior = index > 0 && end < frames.count
            if end - index <= limit, interior || !interiorOnly {
                for frame in index..<end { frames[frame] = replacement }
            }
            index = end
        }
    }
}
