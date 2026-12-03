import Foundation
import Testing
@testable import LagoonEngine

@Suite("Subtitle speech matcher")
struct SubtitleSpeechMatcherTests {
    @Test func aShiftedFileComesBackIntoStep() throws {
        let dialogue = Dialogue(seed: 1)
        // Off the 50 ms search grid: only the fine pass lands it.
        let file = dialogue.spans.map { SpokenSpan(start: $0.start + 2.51, end: $0.end + 2.51) }
        let match = try #require(SubtitleSpeechMatcher.match(speech: dialogue.speech, startFrame: 0, spans: file, from: 0, to: 300))
        #expect(match.isConfident)
        #expect(match.correctionScale == 1)
        #expect(Self.worstError(file, truth: dialogue.spans, match) < 0.015)
    }

    @Test func aFileInStepStaysPut() throws {
        let dialogue = Dialogue(seed: 2)
        let match = try #require(SubtitleSpeechMatcher.match(
            speech: dialogue.speech, startFrame: 0, spans: dialogue.spans, from: 0, to: 300
        ))
        #expect(match.isConfident)
        #expect(match.correctionScale == 1)
        #expect(abs(match.correctionOffset) < 0.03)
    }

    /// A file timed for 25 frames a second on a 23.976 picture, also late.
    @Test func aFileForAnotherFrameRateIsStretchedBack() throws {
        let dialogue = Dialogue(seed: 3)
        let file = dialogue.spans.map {
            SpokenSpan(start: $0.start * 23.976 / 25 + 3.2, end: $0.end * 23.976 / 25 + 3.2)
        }
        let match = try #require(SubtitleSpeechMatcher.match(speech: dialogue.speech, startFrame: 0, spans: file, from: 0, to: 600))
        #expect(match.isConfident)
        #expect(abs(match.correctionScale - 25 / 23.976) < 1e-9)
        #expect(Self.worstError(file, truth: dialogue.spans, match) < 0.05)
    }

    /// Speech heard from a seek: only the window counts, and the frames
    /// start where the timeline does.
    @Test func aWindowLaterInTheTimelineMatchesToo() throws {
        let dialogue = Dialogue(seed: 4)
        let skipped = 60_000
        let file = dialogue.spans.map { SpokenSpan(start: $0.start - 7, end: $0.end - 7) }
        let match = try #require(SubtitleSpeechMatcher.match(
            speech: Array(dialogue.speech[skipped...]), startFrame: skipped, spans: file, from: 600, to: 900
        ))
        #expect(match.isConfident)
        #expect(abs(match.correctionOffset - 7) < 0.03)
    }

    @Test func anotherTitlesSubtitlesAreNeverTrusted() {
        for seed: UInt64 in 10..<16 {
            let audio = Dialogue(seed: seed)
            let other = Dialogue(seed: seed + 100)
            for evidence in [60.0, 180.0, 600.0] {
                let match = SubtitleSpeechMatcher.match(
                    speech: audio.speech, startFrame: 0, spans: other.spans, from: 0, to: evidence
                )
                #expect(match?.isConfident != true, "seed \(seed), \(evidence) s")
            }
        }
    }

    @Test func eachGuardAloneWithholdsTrust() {
        let confident = SubtitleSpeechMatch(
            best: SubtitleSpeechFit(scale: 1, offset: 4, score: 30),
            zScore: 9,
            cueCount: 40,
            cueSeconds: 90,
            speechSeconds: 80
        )
        #expect(confident.isConfident)
        var quiet = confident
        quiet.speechSeconds = SubtitleSpeechMatch.minimumSpeechSeconds - 0.5
        #expect(!quiet.isConfident)
        var sparse = confident
        sparse.cueCount = SubtitleSpeechMatch.minimumCueCount - 1
        #expect(!sparse.isConfident)
        var unclear = confident
        unclear.zScore = SubtitleSpeechMatch.minimumZScore - 0.1
        #expect(!unclear.isConfident)
        var atTheEdge = confident
        atTheEdge.best.offset = -(SubtitleSpeechMatcher.maximumOffset - SubtitleSpeechMatch.edgeMarginSeconds)
        #expect(!atTheEdge.isConfident)
    }

    /// Late in a title, over a few minutes, a file in step and one stretched
    /// 0.1 % and moved back fit almost equally well, and the plain fit has to
    /// keep winning.
    @Test func aShortWindowKeepsTheFileUnstretched() {
        for seed: UInt64 in 20..<30 {
            let dialogue = Dialogue(seed: seed, onsetJitter: 0.1)
            for evidence in [60.0, 90.0, 120.0, 180.0] {
                guard let match = SubtitleSpeechMatcher.match(
                    speech: dialogue.speech, startFrame: 0, spans: dialogue.spans, from: 1_000, to: 1_000 + evidence
                ) else { continue }
                #expect(match.correctionScale == 1, "seed \(seed), \(evidence) s")
            }
        }
    }

    @Test func tooLittleSpeechIsNotTrusted() throws {
        let dialogue = Dialogue(seed: 5)
        let match = try #require(SubtitleSpeechMatcher.match(
            speech: dialogue.speech, startFrame: 0, spans: dialogue.spans, from: 0, to: 30
        ))
        #expect(match.speechSeconds < SubtitleSpeechMatch.minimumSpeechSeconds)
        #expect(!match.isConfident)
    }

    @Test func aFitAtTheEdgeOfTheSearchIsNotTrusted() throws {
        let dialogue = Dialogue(seed: 6)
        let file = dialogue.spans.map { SpokenSpan(start: $0.start - 29.7, end: $0.end - 29.7) }
        let match = try #require(SubtitleSpeechMatcher.match(speech: dialogue.speech, startFrame: 0, spans: file, from: 0, to: 300))
        #expect(Self.worstError(file, truth: dialogue.spans, match) < 0.03)
        #expect(match.zScore >= SubtitleSpeechMatch.minimumZScore)
        #expect(!match.isConfident)
    }

    @Test func steadyTalkScoresNothingAndItsEdgesScoreMost() {
        let speech = [UInt8](repeating: 0, count: 300) + [UInt8](repeating: 1, count: 300) + [UInt8](repeating: 0, count: 300)
        let level = SubtitleSpeechMatcher.localLevel(speech)
        #expect(abs(level[500] - level[400]) < 1e-9)
        #expect(level[350] - level[300] > 15)
        #expect(level[300] - level[250] < -15)
        #expect(level[650] - level[600] < -15)
    }

    @Test func onlySpokenCuesCountAndOverlapsJoin() {
        let cues = [
            SubtitleCue(start: 1, end: 2, text: "[door slams]", images: []),
            SubtitleCue(start: 3, end: 5, text: "♪ ♪", images: []),
            SubtitleCue(start: 6, end: 8, text: "- Where were you?\n- (sighs)", images: []),
            SubtitleCue(start: 7.5, end: 9, text: "Out.", images: []),
            SubtitleCue(start: 10, end: 11, text: "(LAUGHS)", images: []),
            SubtitleCue(start: 12, end: .infinity, text: "Open-ended", images: []),
        ]
        #expect(SpokenSpan.spans(in: cues) == [SpokenSpan(start: 6, end: 9)])
    }

    /// Where the corrected file puts each true start, at worst, over the
    /// spans the window covers.
    private static func worstError(_ file: [SpokenSpan], truth: [SpokenSpan], _ match: SubtitleSpeechMatch) -> Double {
        zip(file, truth)
            .filter { $0.1.start < 300 }
            .map { abs($0.0.start * match.correctionScale + match.correctionOffset - $0.1.start) }
            .max() ?? .infinity
    }
}

/// Twenty minutes of made-up dialogue: lines with pauses, the odd long
/// stretch of music, and speech as a detector hears it, starting a little
/// before each line and broken by short pauses, with stray speech-like
/// sounds between lines. `onsetJitter` moves each line's speech by up to
/// that much either way, as a real detector and real timing do.
private struct Dialogue {
    var spans: [SpokenSpan] = []
    var speech = [UInt8](repeating: 0, count: 120_000)

    init(seed: UInt64, onsetJitter: Double = 0) {
        var random = SeededRandom(seed: seed)
        var time = 5.0
        while time < 1_190 {
            let length = random.next(in: 0.8...4)
            spans.append(SpokenSpan(start: time, end: time + length))
            time += length + (random.next(in: 0...1) < 0.08 ? random.next(in: 10...25) : random.next(in: 0.3...5))
        }
        let lead = SubtitleSpeechMatch.detectorLeadSeconds
        for span in spans {
            let jitter = onsetJitter > 0 ? random.next(in: -onsetJitter...onsetJitter) : 0
            var frame = Int(((span.start - lead + jitter) * 100).rounded())
            let end = Int(((span.end - lead + jitter) * 100).rounded())
            while frame < end {
                let run = Int(random.next(in: 20...80))
                for index in frame..<min(frame + run, end) { speech[index] = 1 }
                frame += run + (random.next(in: 0...1) < 0.3 ? Int(random.next(in: 10...25)) : 0)
            }
        }
        for _ in 0..<40 {
            let start = Int(random.next(in: 0...119_000))
            for index in start..<(start + Int(random.next(in: 30...150))) { speech[index] = 1 }
        }
    }
}

private struct SeededRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next(in range: ClosedRange<Double>) -> Double {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        value ^= value >> 31
        return range.lowerBound + Double(value >> 11) / Double(1 << 53) * (range.upperBound - range.lowerBound)
    }
}
