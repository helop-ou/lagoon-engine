import Foundation

/// Decides, check by check, when subtitles move. A window growing from the
/// start of the evidence moves them once two confident checks in a row
/// agree. A short window moves them again only when it stably disagrees,
/// as a broadcast recording does after each ad break. It leads until the
/// growing window, started again from the jump, is sure again: before the
/// jump, that window would average it away.
nonisolated struct SubtitleSyncDecider {
    struct Change: Equatable {
        var timing: SubtitleTiming
        /// The growing window should start again from the short one.
        var isJump: Bool
    }

    static let agreementSeconds = 0.15
    static let agreementScale = 0.0015
    /// The earlier of two agreeing checks may stand this much lower.
    static let earlierZScoreAllowance = 1.0
    static let jumpSeconds = 0.5
    /// Once in step, a smaller change at the same rate is noise: the watch
    /// hears more coarsely than the search did.
    static let refinementSeconds = 0.1
    /// The short window may only move subtitles already in step, and only
    /// by a jump two checks agree on, so a lower bar costs little. At the
    /// growing window's bar it was too rarely sure to follow a jump.
    static let jumpZScore = 5.0
    /// Below this, a fit at the plain rate leaves the file as it is: it is
    /// within the matcher's error and too small to see.
    static let stillSeconds = 0.15

    private(set) var applied: SubtitleTiming?
    private var previousGrowing: SubtitleSpeechMatch?
    private var previousShort: SubtitleSpeechMatch?
    private var followsShortWindow = false

    init(applied: SubtitleTiming? = nil) {
        self.applied = applied
    }

    /// The timing to apply, when it changes.
    mutating func check(growing: SubtitleSpeechMatch?, short: SubtitleSpeechMatch?) -> Change? {
        let before = applied
        let growingHolds = Self.holds(growing, after: previousGrowing, zScore: SubtitleSpeechMatch.minimumZScore)
        let shortHolds = Self.holds(short, after: previousShort, zScore: Self.jumpZScore)
        previousGrowing = growing
        previousShort = short
        if growingHolds, let growing {
            let candidate = Self.timing(for: growing)
            if applied.map({ $0.scale != candidate.scale || abs($0.offset - candidate.offset) > Self.refinementSeconds }) != false {
                applied = candidate
            }
            followsShortWindow = false
        }
        var isJump = false
        if shortHolds, let short {
            let candidate = Self.timing(for: short)
            // At another rate the offsets mean different things, and a rate
            // the growing window got wrong is its own to correct.
            if let current = applied,
               candidate.scale == current.scale,
               abs(candidate.offset - current.offset) > Self.jumpSeconds {
                applied = candidate
                followsShortWindow = true
                isJump = true
                // Its window is about to change.
                previousGrowing = nil
            } else if followsShortWindow {
                applied = candidate
            }
        }
        guard let applied, applied != before else { return nil }
        return Change(timing: applied, isJump: isJump)
    }

    private static func holds(_ match: SubtitleSpeechMatch?, after previous: SubtitleSpeechMatch?, zScore: Double) -> Bool {
        guard let match, let previous, match.isConfident(zScore: zScore) else { return false }
        return previous.zScore >= zScore - earlierZScoreAllowance
            && abs(previous.best.offset - match.best.offset) < agreementSeconds
            && abs(previous.best.scale - match.best.scale) < agreementScale
    }

    private static func timing(for match: SubtitleSpeechMatch) -> SubtitleTiming {
        let timing = SubtitleTiming(scale: match.correctionScale, offset: match.correctionOffset)
        return timing.scale == 1 && abs(timing.offset) < stillSeconds ? .unchanged : timing
    }
}
