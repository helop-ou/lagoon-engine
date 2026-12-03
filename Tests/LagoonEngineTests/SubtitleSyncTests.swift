import Foundation
import Testing
@testable import LagoonEngine

@Suite("Subtitle sync decider")
nonisolated struct SubtitleSyncDeciderTests {
    @Test func subtitlesMoveOnlyOnTwoConfidentChecksThatAgree() {
        var decider = SubtitleSyncDecider()
        #expect(decider.timing(growing: Self.match(offset: -3), short: nil) == nil)
        #expect(decider.timing(growing: Self.match(offset: -3.3), short: nil) == nil)
        let timing = decider.timing(growing: Self.match(offset: -3.25), short: nil)
        #expect(timing == SubtitleTiming(scale: 1, offset: -3.25 + SubtitleSpeechMatch.detectorLeadSeconds))
        #expect(decider.timing(growing: Self.match(offset: -3.25), short: nil) == nil)
    }

    @Test func theEarlierCheckMayStandALittleLower() {
        var close = SubtitleSyncDecider()
        _ = close.timing(growing: Self.match(offset: 2, zScore: SubtitleSpeechMatch.minimumZScore - 0.9), short: nil)
        #expect(close.timing(growing: Self.match(offset: 2), short: nil) != nil)
        var far = SubtitleSyncDecider()
        _ = far.timing(growing: Self.match(offset: 2, zScore: SubtitleSpeechMatch.minimumZScore - 1.1), short: nil)
        #expect(far.timing(growing: Self.match(offset: 2), short: nil) == nil)
    }

    @Test func aFitTooSmallToSeeLeavesTheFileAsItIs() {
        var decider = SubtitleSyncDecider()
        _ = decider.timing(growing: Self.match(offset: -0.2), short: nil)
        #expect(decider.timing(growing: Self.match(offset: -0.2), short: nil) == .unchanged)
    }

    @Test func aShortWindowThatStablyDisagreesTakesOver() {
        var decider = SubtitleSyncDecider()
        _ = decider.timing(growing: Self.match(offset: -1.5), short: Self.match(offset: -1.5))
        #expect(decider.timing(growing: Self.match(offset: -1.5), short: Self.match(offset: -1.5))?.offset == -1.5 + 0.115)
        // An ad break: the short window moves first, and the growing one
        // still says the old fit.
        #expect(decider.timing(growing: Self.match(offset: -1.5), short: Self.match(offset: -3)) == nil)
        let jump = decider.check(growing: Self.match(offset: -1.5), short: Self.match(offset: -3))
        #expect(jump?.timing.offset == -3 + 0.115)
        #expect(jump?.isJump == true)
        #expect(decider.timing(growing: Self.match(offset: -1.5), short: Self.match(offset: -3)) == nil)
    }

    /// Fifteen minutes into a 25 fps file, neighbouring rate ratios put
    /// cues a second apart. That is the growing window's to settle, not a
    /// jump.
    @Test func aShortWindowAtANeighbouringRateIsNoJump() {
        var decider = SubtitleSyncDecider(applied: SubtitleTiming(scale: 25 / 24, offset: 0.5))
        _ = decider.timing(growing: nil, short: Self.match(offset: -0.5, scale: 25 / 23.976))
        #expect(decider.timing(growing: nil, short: Self.match(offset: -0.5, scale: 25 / 23.976)) == nil)
    }

    @Test func onceInStepOnlyAVisibleChangeMovesTheSubtitles() {
        var decider = SubtitleSyncDecider(applied: SubtitleTiming(offset: 2))
        _ = decider.timing(growing: Self.match(offset: 2.05 - 0.115), short: nil)
        #expect(decider.timing(growing: Self.match(offset: 2.05 - 0.115), short: nil) == nil)
        #expect(decider.timing(growing: Self.match(offset: 2.15 - 0.115), short: nil)?.offset == 2.15)
    }

    @Test func aShortWindowCloseToWhatIsAppliedChangesNothing() {
        var decider = SubtitleSyncDecider(applied: SubtitleTiming(offset: 2))
        _ = decider.timing(growing: nil, short: Self.match(offset: 2.3 - 0.115))
        #expect(decider.timing(growing: nil, short: Self.match(offset: 2.3 - 0.115)) == nil)
    }

    /// A jump needs less certainty from the short window than a first sync
    /// needs from the growing one.
    @Test func aJumpNeedsLessCertaintyThanAFirstSync() {
        let between = (SubtitleSyncDecider.jumpZScore + SubtitleSpeechMatch.minimumZScore) / 2
        var unsynced = SubtitleSyncDecider()
        _ = unsynced.timing(growing: Self.match(offset: 1, zScore: between), short: Self.match(offset: 1, zScore: between))
        #expect(unsynced.timing(growing: Self.match(offset: 1, zScore: between), short: Self.match(offset: 1, zScore: between)) == nil)
        var synced = SubtitleSyncDecider(applied: SubtitleTiming(offset: 1))
        _ = synced.timing(growing: nil, short: Self.match(offset: 3, zScore: between))
        #expect(synced.timing(growing: nil, short: Self.match(offset: 3, zScore: between))?.offset == 3 + 0.115)
    }

    static func match(offset: Double, scale: Double = 1, zScore: Double = 9) -> SubtitleSpeechMatch {
        SubtitleSpeechMatch(
            best: SubtitleSpeechFit(scale: scale, offset: offset, score: 30),
            zScore: zScore,
            cueCount: 40,
            cueSeconds: 90,
            speechSeconds: 80
        )
    }
}

/// One at a time, below the test pool's priority: the debug-build matcher is
/// slow, and playback tests running beside it miss their deadlines.
@Suite("Subtitle sync session", .serialized)
nonisolated struct SubtitleSyncSessionTests {
    @Test func aShiftedTrackSyncsAndTheDetectorSlowsDown() async {
        let dialogue = Dialogue(seed: 7)
        let run = Run(dialogue, file: dialogue.spans.map { SpokenSpan(start: $0.start + 3.2, end: $0.end + 3.2) })
        await run.play(through: 300)
        let first = run.timings.first
        #expect(first.map { abs($0.timing.offset + 3.2) < 0.03 && $0.timing.scale == 1 } == true)
        #expect((first?.second ?? 0) >= 60)
        #expect(run.hearing.overlaps == [SpeechDetector.listeningOverlap, SpeechDetector.watchingOverlap])
    }

    /// Followed within minutes, and kept. Real titles show why the growing
    /// window starts again from the jump: see `SubtitleSyncCorpusTests`.
    @Test func aJumpAtAnAdBreakIsFollowed() async {
        let run = Run(Dialogue(seed: 8), file: Self.jumping(Dialogue(seed: 8)))
        await run.play(through: 840)
        #expect(run.timings.first.map { abs($0.timing.offset + 1.5) < 0.05 } == true)
        let followed = run.timings.firstIndex { abs($0.timing.offset + 3) < 0.05 }
        #expect(followed.map { run.timings[$0].second > 480 && run.timings[$0].second <= 480 + 300 } == true)
        #expect(followed.map { run.timings[$0...].allSatisfy { abs($0.timing.offset + 3) < 0.15 } } == true)
    }

    @Test func anotherTitlesTrackNeverMoves() async {
        let run = Run(Dialogue(seed: 30), file: Dialogue(seed: 80).spans)
        await run.play(through: 360)
        #expect(run.timings.isEmpty)
    }

    /// The evidence starts again at a seek, either way: a seek back must
    /// not wait to pass the last check before checking again.
    @Test func aSeekBackChecksAgainAtOnce() async {
        let run = Run(Dialogue(seed: 9), file: Self.jumping(Dialogue(seed: 9)))
        await run.play(through: 780)
        #expect(run.timings.last.map { abs($0.timing.offset + 3) < 0.05 } == true)
        run.seek(to: 100)
        await run.play(through: 340)
        #expect(run.timings.last.map { abs($0.timing.offset + 1.5) < 0.05 && $0.second <= 340 } == true)
    }

    /// 1.5 s late until `seconds`, then 3 s late, as at an ad break.
    private static func jumping(_ dialogue: Dialogue, at seconds: Double = 480) -> [SpokenSpan] {
        dialogue.spans.map { span in
            let shift = span.start < seconds ? 1.5 : 3.0
            return SpokenSpan(start: span.start + shift, end: span.end + shift)
        }
    }

    /// Plays the dialogue's speech to a session 30 s at a time, as the
    /// detector would hear it, and logs each timing handed over.
    private nonisolated final class Run: @unchecked Sendable {
        let dialogue: Dialogue
        let hearing = FakeHearing()
        private let lock = NSLock()
        private var log: [(second: Double, timing: SubtitleTiming)] = []
        private var session: SubtitleSyncSession!
        private var heardThrough = 0.0

        var timings: [(second: Double, timing: SubtitleTiming)] { lock.withLock { log } }

        init(_ dialogue: Dialogue, file: [SpokenSpan]) {
            self.dialogue = dialogue
            session = SubtitleSyncSession(cues: file.map { SubtitleCue(start: $0.start, end: $0.end, text: "Line", images: []) }, applied: nil) { [unowned self] timing in
                lock.withLock { log.append((heardThrough, timing)) }
            }
            session.attach(hearing)
        }

        /// Off the test pool: a debug-build matcher over minutes of speech
        /// would hold a cooperative thread for seconds.
        func play(through seconds: Double) async {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    self.playBlocking(through: seconds)
                    continuation.resume()
                }
            }
        }

        private func playBlocking(through seconds: Double) {
            while heardThrough < seconds {
                heardThrough = min(heardThrough + SubtitleSyncSession.checkSeconds, seconds)
                hearing.hear(dialogue.speech, through: heardThrough)
                session.checkNow()
            }
        }

        func seek(to seconds: Double) {
            hearing.restart(at: seconds)
            heardThrough = seconds
        }
    }
}

nonisolated private extension SubtitleSyncDecider {
    mutating func timing(growing: SubtitleSpeechMatch?, short: SubtitleSpeechMatch?) -> SubtitleTiming? {
        check(growing: growing, short: short)?.timing
    }
}

nonisolated final class FakeHearing: SpeechHearing, @unchecked Sendable {
    private let lock = NSLock()
    private var heard = SpeechTimeline()
    private var heardFrames = 0
    private var log: [Double] = []

    var timeline: SpeechTimeline { lock.withLock { heard } }
    var overlaps: [Double] { lock.withLock { log } }

    func setOverlap(_ overlap: Double) {
        lock.withLock { log.append(overlap) }
    }

    /// Hears `speech`, one value per 10 ms from 0, up to `seconds`.
    func hear(_ speech: [UInt8], through seconds: Double) {
        lock.withLock {
            let end = min(Int(seconds * 100), speech.count)
            while heardFrames < end {
                heard.record(speech: speech[heardFrames] == 1, centredAt: (Double(heardFrames) + 0.5) / 100, hop: 0.001)
                heardFrames += 1
            }
        }
    }

    func restart(at seconds: Double) {
        lock.withLock {
            heard = SpeechTimeline()
            heardFrames = Int(seconds * 100)
        }
    }
}

@Suite("Subtitle sync in the engine")
struct SubtitleSyncEngineTests {
    @Test func aSideLoadedTrackIsListenedToOnlyWhileSyncIsOn() async throws {
        let engine = SampleBufferPlayerEngine()
        defer { engine.shutdown() }
        try await Self.addTrack(to: engine)
        #expect(engine.subtitleSync == .idle)
        #expect(!engine.listensForSpeech)
        engine.setAutomaticSubtitleSync(true)
        #expect(engine.subtitleSync == .listening)
        #expect(engine.listensForSpeech)
        engine.selectSubtitleTrack(id: nil)
        #expect(engine.subtitleSync == .idle)
        #expect(!engine.listensForSpeech)
    }

    @Test func aRestoredTimingMovesTheCuesUntilUndone() async throws {
        let engine = SampleBufferPlayerEngine()
        defer { engine.shutdown() }
        engine.setAutomaticSubtitleSync(true)
        let timing = SubtitleTiming(scale: 1, offset: -4)
        engine.restoreSubtitleSync(timing, trackID: 1)
        try await Self.addTrack(to: engine)
        #expect(engine.subtitleSync == .synced(timing))
        #expect(engine.currentSubtitleText == "Later line")

        engine.undoSubtitleSync()
        #expect(engine.subtitleSync == .idle)
        #expect(engine.currentSubtitleText == nil)
    }

    /// The viewer's nudge lands on top of the sync's timing.
    @Test func theViewersOffsetAddsToTheSyncsTiming() async throws {
        let engine = SampleBufferPlayerEngine()
        defer { engine.shutdown() }
        engine.restoreSubtitleSync(SubtitleTiming(scale: 2, offset: 0), trackID: 1)
        try await Self.addTrack(to: engine)
        // 3-5 s in the file plays at 6-10 s.
        #expect(engine.currentSubtitleText == nil)
        engine.setSubtitleOffset(-7)
        #expect(engine.currentSubtitleText == "Later line")
    }

    private static func addTrack(to engine: SampleBufferPlayerEngine) async throws {
        engine.addExternalSubtitle(ExternalSubtitleTrack(
            url: URL(string: "https://example.invalid/subtitle.srt")!,
            preloadedData: Data("1\n00:00:03,000 --> 00:00:05,000\nLater line\n".utf8),
            title: "English",
            language: "eng",
            select: true,
            isDownloaded: true
        ))
        try await eventuallyTrue(timeout: .seconds(10)) { engine.subtitleTracks.first?.isSelected == true }
    }
}
