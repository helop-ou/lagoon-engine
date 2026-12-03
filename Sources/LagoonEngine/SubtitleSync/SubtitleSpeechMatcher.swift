import Foundation

/// Where a subtitle file's times land on the audio: a cue at file time `t`
/// plays at `t × scale + offset`.
nonisolated struct SubtitleSpeechFit: Equatable, Sendable {
    var scale: Double
    var offset: Double
    var score: Double
}

/// The best fit of a subtitle file to the speech heard over a window, and
/// how far it stands out from every other fit tried.
nonisolated struct SubtitleSpeechMatch: Equatable, Sendable {
    /// Below these, a fit is not trusted. A theme song with a second of
    /// speech, and fits pushed against the edge of the search, both looked
    /// certain to looser gates.
    static let minimumSpeechSeconds = 20.0
    static let minimumCueCount = 10
    static let minimumZScore = 6.5
    static let edgeMarginSeconds = 1.5
    /// The detector hears speech this long before subtitles normally start
    /// it. Left in, it pulls subtitles that were in step early.
    static let detectorLeadSeconds = 0.115

    var best: SubtitleSpeechFit
    /// Standard deviations `best` stands above every coarse fit tried.
    var zScore: Double
    /// Spoken spans `best` puts inside the window.
    var cueCount: Int
    var cueSeconds: Double
    /// Speech heard inside the window.
    var speechSeconds: Double

    /// Clear enough to act on. Agreement between checks is the caller's.
    var isConfident: Bool { isConfident(zScore: Self.minimumZScore) }

    /// With another bar for the peak, for a check whose mistakes cost less.
    func isConfident(zScore minimum: Double) -> Bool {
        speechSeconds >= Self.minimumSpeechSeconds
            && cueCount >= Self.minimumCueCount
            && zScore >= minimum
            && abs(best.offset) < SubtitleSpeechMatcher.maximumOffset - Self.edgeMarginSeconds
    }

    /// Where a cue at file time `t` should play: `t × scale + offset`.
    var correctionScale: Double { best.scale }
    var correctionOffset: Double { best.offset + Self.detectorLeadSeconds }
}

/// Finds the rate ratio and offset that put a subtitle file's spoken spans
/// on the speech heard. A fit scores the speech inside the spans, taken less
/// its mean over the second around it, so steady talk scores near zero and
/// what counts is where talk starts and stops.
nonisolated enum SubtitleSpeechMatcher {
    /// Plain, and every pairing of 23.976, 24 and 25 frames a second: a file
    /// timed for one rate played at another drifts by the ratio.
    static let candidateScales: [Double] = [1, 23.976 / 25, 25 / 23.976, 23.976 / 24, 24 / 23.976, 24 / 25, 25 / 24]
    static let maximumOffset = 30.0
    static let coarseStep = 0.05
    static let fineStep = 0.01
    static let localMeanSeconds = 1.0
    /// Over a short window a stretched fit and the plain one look alike, so
    /// a stretch has to score this much better to win.
    static let stretchAdvantage = 0.03

    /// `speech` holds one value per 10 ms frame from media frame
    /// `startFrame`, 1 where speech was heard. The window is in media
    /// seconds. Nil when no span can reach the window.
    static func match(
        speech: [UInt8],
        startFrame: Int,
        spans: [SpokenSpan],
        from windowStart: Double,
        to windowEnd: Double
    ) -> SubtitleSpeechMatch? {
        let framesPerSecond = 100.0
        let firstFrame = max(startFrame, Int(windowStart * framesPerSecond))
        let endFrame = min(startFrame + speech.count, Int(windowEnd * framesPerSecond))
        guard endFrame > firstFrame else { return nil }
        let levels = localLevel(speech)

        func spansReaching(_ scale: Double) -> Range<Int> {
            let low = spans.firstIndex { $0.end * scale + maximumOffset >= windowStart } ?? spans.count
            let high = (spans.lastIndex { $0.start * scale - maximumOffset <= windowEnd } ?? -1) + 1
            return low..<max(low, high)
        }
        /// Spans already scaled to frames, so each offset tried only adds.
        /// Called millions of times a check.
        func score(
            _ starts: UnsafeBufferPointer<Double>,
            _ ends: UnsafeBufferPointer<Double>,
            _ offset: Double,
            _ level: UnsafeBufferPointer<Double>
        ) -> (score: Double, frames: Int, count: Int) {
            let shift = offset * framesPerSecond
            var inside = 0.0
            var frames = 0
            var count = 0
            for index in 0..<starts.count {
                let start = max(Int((starts[index] + shift).rounded()), firstFrame)
                let end = min(Int((ends[index] + shift).rounded()), endFrame)
                guard end > start else { continue }
                inside += level[end - startFrame] - level[start - startFrame]
                frames += end - start
                count += 1
            }
            return (inside / framesPerSecond, frames, count)
        }
        func inFrames(_ scale: Double) -> (starts: [Double], ends: [Double]) {
            let reach = spans[spansReaching(scale)]
            return (reach.map { $0.start * scale * framesPerSecond }, reach.map { $0.end * scale * framesPerSecond })
        }

        let coarseCount = Int((2 * maximumOffset / coarseStep).rounded())
        let fineReach = Int((coarseStep / fineStep).rounded())
        var everyScore: [Double] = []
        everyScore.reserveCapacity(candidateScales.count * (coarseCount + 1))
        var bestByScale: [Double: SubtitleSpeechFit] = [:]
        levels.withUnsafeBufferPointer { level in
            for scale in candidateScales {
                let (starts, ends) = inFrames(scale)
                guard !starts.isEmpty else { continue }
                starts.withUnsafeBufferPointer { starts in
                    ends.withUnsafeBufferPointer { ends in
                        var top = SubtitleSpeechFit(scale: scale, offset: 0, score: -.infinity)
                        for step in 0...coarseCount {
                            let offset = -maximumOffset + Double(step) * coarseStep
                            let fit = SubtitleSpeechFit(scale: scale, offset: offset, score: score(starts, ends, offset, level).score)
                            everyScore.append(fit.score)
                            if fit.score > top.score { top = fit }
                        }
                        var refined = top
                        for step in -fineReach...fineReach {
                            let offset = top.offset + Double(step) * fineStep
                            let fitScore = score(starts, ends, offset, level).score
                            if fitScore > refined.score {
                                refined = SubtitleSpeechFit(scale: scale, offset: offset, score: fitScore)
                            }
                        }
                        bestByScale[scale] = refined
                    }
                }
            }
        }
        guard !everyScore.isEmpty else { return nil }

        let plain = bestByScale[1] ?? SubtitleSpeechFit(scale: 1, offset: 0, score: -.infinity)
        var best = plain
        if let stretched = bestByScale.values.filter({ $0.scale != 1 }).max(by: { $0.score < $1.score }),
           stretched.score > plain.score * (1 + stretchAdvantage) {
            best = stretched
        }
        let mean = everyScore.reduce(0, +) / Double(everyScore.count)
        let variance = everyScore.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(everyScore.count)
        let deviation = variance.squareRoot()
        let (bestStarts, bestEnds) = inFrames(best.scale)
        let fitted = levels.withUnsafeBufferPointer { level in
            bestStarts.withUnsafeBufferPointer { starts in
                bestEnds.withUnsafeBufferPointer { ends in score(starts, ends, best.offset, level) }
            }
        }
        let heard = speech[(firstFrame - startFrame)..<(endFrame - startFrame)].reduce(0) { $0 + Int($1) }
        return SubtitleSpeechMatch(
            best: best,
            zScore: deviation > 0 ? (best.score - mean) / deviation : 0,
            cueCount: fitted.count,
            cueSeconds: Double(fitted.frames) / framesPerSecond,
            speechSeconds: Double(heard) / framesPerSecond
        )
    }

    /// Running sum of speech less its mean over `localMeanSeconds` either
    /// side, indexed from 0 to `speech.count`.
    static func localLevel(_ speech: [UInt8]) -> [Double] {
        var raw = [Int](repeating: 0, count: speech.count + 1)
        for index in speech.indices {
            raw[index + 1] = raw[index] + Int(speech[index])
        }
        let reach = Int(localMeanSeconds * 100)
        var level = [Double](repeating: 0, count: speech.count + 1)
        for index in speech.indices {
            let low = max(0, index - reach)
            let high = min(speech.count, index + reach + 1)
            let mean = Double(raw[high] - raw[low]) / Double(high - low)
            level[index + 1] = level[index] + Double(speech[index]) - mean
        }
        return level
    }
}
