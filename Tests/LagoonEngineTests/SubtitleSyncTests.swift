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

    /// Fifteen minutes into a 25 fps file, neighbouring rate ratios put cues
    /// a second apart: the growing window's to settle, not a jump.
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

        // What a host's diagnostics get: the outcome and numbers.
        let record = run.records.first ?? [:]
        #expect(record["outcome"] == .string("synced"))
        #expect(record["scale"] == .double(1))
        guard case .int(let offset)? = record["offsetMs"], case .double(let zScore)? = record["zScore"],
              case .int(let speech)? = record["speechSeconds"], case .int(let heard)? = record["heardSeconds"] else {
            Issue.record("a sync is recorded with its numbers: \(record)")
            return
        }
        #expect(abs(offset + 3_200) < 30)
        #expect(zScore >= SubtitleSpeechMatch.minimumZScore)
        #expect(speech >= Int(SubtitleSpeechMatch.minimumSpeechSeconds))
        #expect(abs(Double(heard) - (first?.second ?? 0)) <= 1)
        #expect(Set(record.keys) == ["outcome", "offsetMs", "scale", "zScore", "speechSeconds", "heardSeconds"])
    }

    /// Synthetic dialogue never pulls a jump back, so the growing window's
    /// restart at a jump is pinned by `SubtitleSyncCorpusTests`.
    @Test func aJumpAtAnAdBreakIsFollowed() async {
        let run = Run(Dialogue(seed: 8), file: Self.jumping(Dialogue(seed: 8)))
        await run.play(through: 840)
        #expect(run.timings.first.map { abs($0.timing.offset + 1.5) < 0.05 } == true)
        let followed = run.timings.firstIndex { abs($0.timing.offset + 3) < 0.05 }
        #expect(followed.map { run.timings[$0].second > 480 && run.timings[$0].second <= 480 + 300 } == true)
        #expect(followed.map { run.timings[$0...].allSatisfy { abs($0.timing.offset + 3) < 0.15 } } == true)
        #expect(run.records.first?["outcome"] == .string("synced"))
        #expect(run.records.contains { record in
            guard record["outcome"] == .string("jumped"), case .int(let offset)? = record["offsetMs"] else { return false }
            return abs(offset + 3_000) < 50
        })
    }

    @Test func anotherTitlesTrackNeverMoves() async {
        let run = Run(Dialogue(seed: 30), file: Dialogue(seed: 80).spans)
        await run.play(through: 360)
        #expect(run.timings.isEmpty)
    }

    /// Listening costs CPU, and a file that fits syncs well inside this.
    @Test func aTrackThatNeverFitsIsGivenUpOn() async {
        let run = Run(Dialogue(seed: 31), file: Dialogue(seed: 81).spans)
        await run.play(through: SubtitleSyncSession.giveUpSeconds - SubtitleSyncSession.checkSeconds)
        #expect(!run.gaveUp)
        await run.play(through: SubtitleSyncSession.giveUpSeconds)
        #expect(run.gaveUp)
        #expect(run.timings.isEmpty)
        #expect(run.records == [["outcome": .string("gaveUp"), "heardSeconds": .int(Int(SubtitleSyncSession.giveUpSeconds))]])
    }

    @Test func aTrackInStepIsNeverGivenUpOn() async {
        let dialogue = Dialogue(seed: 32)
        let run = Run(dialogue, file: dialogue.spans.map { SpokenSpan(start: $0.start + 2, end: $0.end + 2) })
        await run.play(through: SubtitleSyncSession.giveUpSeconds + 60)
        #expect(!run.timings.isEmpty)
        #expect(!run.gaveUp)
    }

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
        private var gaveUpFlag = false
        private var recorded: [[String: DiagnosticValue]] = []
        private var session: SubtitleSyncSession!
        private var heardThrough = 0.0

        var timings: [(second: Double, timing: SubtitleTiming)] { lock.withLock { log } }
        var gaveUp: Bool { lock.withLock { gaveUpFlag } }
        var records: [[String: DiagnosticValue]] { lock.withLock { recorded } }

        init(_ dialogue: Dialogue, file: [SpokenSpan]) {
            self.dialogue = dialogue
            session = SubtitleSyncSession(
                cues: file.map { SubtitleCue(start: $0.start, end: $0.end, text: "Line", images: []) },
                applied: nil,
                onTiming: { [unowned self] timing in
                    lock.withLock { log.append((heardThrough, timing)) }
                },
                onGiveUp: { [unowned self] in
                    lock.withLock { gaveUpFlag = true }
                },
                record: { [unowned self] fields in
                    lock.withLock { recorded.append(fields) }
                }
            )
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

@Suite("Subtitle sync strain")
struct SubtitleSyncStrainTests {
    @Test func softwareDecodingOrHeatPausesAtOnce() {
        var software = SubtitleSyncStrainWatch()
        let decodingInSoftware = software.note(Self.sample(at: 0, frames: 0, software: true))
        var hot = SubtitleSyncStrainWatch()
        let warm = hot.note(Self.sample(at: 0, frames: 0, thermal: .fair))
        let serious = hot.note(Self.sample(at: 5, frames: 120, thermal: .serious))
        #expect(decodingInSoftware)
        #expect(!warm)
        #expect(serious)
    }

    /// 24 frames a second, sampled every 5 s.
    @Test func onlyDropsWellAboveTheBackgroundRatePause() {
        var background = SubtitleSyncStrainWatch()
        var heavy = SubtitleSyncStrainWatch()
        var backgroundPaused: [Bool] = []
        var heavyPaused: [Bool] = []
        for seconds in stride(from: 0, through: 60, by: 5) {
            let frames = seconds * 24
            backgroundPaused.append(background.note(Self.sample(at: Double(seconds), dropped: frames / 100, frames: frames)))
            heavyPaused.append(heavy.note(Self.sample(at: Double(seconds), dropped: frames / 20, frames: frames)))
        }
        #expect(!backgroundPaused.contains(true))
        // Ten seconds of frames before a share means anything.
        #expect(heavyPaused == [false, false] + Array(repeating: true, count: 11))
    }

    @Test func itListensAgainAfterACalmThatGrowsEachTime() {
        var watch = SubtitleSyncStrainWatch()
        let paused = [
            watch.note(Self.sample(at: 0, frames: 0, software: true)),
            watch.note(Self.sample(at: 5, frames: 0)),
            watch.note(Self.sample(at: 124, frames: 0)),
            watch.note(Self.sample(at: 125, frames: 0)),
            watch.note(Self.sample(at: 130, frames: 0, software: true)),
            watch.note(Self.sample(at: 135, frames: 0)),
            watch.note(Self.sample(at: 255, frames: 0)),
            watch.note(Self.sample(at: 375, frames: 0)),
        ]
        #expect(paused == [true, true, true, false, true, true, true, false])
    }

    private static func sample(
        at seconds: Double,
        dropped: Int = 0,
        frames: Int,
        software: Bool = false,
        thermal: ProcessInfo.ThermalState = .nominal
    ) -> SubtitleSyncStrainWatch.Sample {
        SubtitleSyncStrainWatch.Sample(
            seconds: seconds,
            droppedFrames: dropped,
            totalFrames: frames,
            softwareDecoding: software,
            thermalState: thermal
        )
    }
}

@Suite("Subtitle sync in the engine")
struct SubtitleSyncEngineTests {
    @Test func strainPausesListeningAndKeepsTheTimingFound() async throws {
        let engine = SampleBufferPlayerEngine()
        defer { engine.shutdown() }
        engine.setAutomaticSubtitleSync(true)
        try await Self.addTrack(to: engine, line: "First file")
        let timing = SubtitleTiming(scale: 1, offset: -4)
        engine.takeSubtitleSyncTiming(timing, ordinal: 1, generation: engine.subtitleSyncGeneration)

        engine.noteSubtitleSyncStrain(Self.strain(at: 0, software: true))
        #expect(engine.subtitleSyncPaused)
        #expect(!engine.listensForSpeech)
        #expect(engine.subtitleSync == .synced(timing))
        #expect(engine.currentSubtitleText == "First file")

        engine.noteSubtitleSyncStrain(Self.strain(at: 5))
        engine.noteSubtitleSyncStrain(Self.strain(at: 125))
        #expect(!engine.subtitleSyncPaused)
        #expect(engine.listensForSpeech)
        #expect(engine.subtitleSync == .synced(timing))
    }

    @Test func strainBeforeASyncLeavesTheFileAloneUntilSubtitlesGo() async throws {
        let engine = SampleBufferPlayerEngine()
        defer { engine.shutdown() }
        engine.setAutomaticSubtitleSync(true)
        try await Self.addTrack(to: engine)
        engine.noteSubtitleSyncStrain(Self.strain(at: 0, software: true))
        #expect(engine.subtitleSyncPaused)
        #expect(engine.subtitleSync == .idle)
        #expect(!engine.listensForSpeech)

        engine.selectSubtitleTrack(id: nil)
        #expect(!engine.subtitleSyncPaused)
    }

    /// The time observer calls this ten times a second.
    @Test func strainIsSampledAtOnceThenEveryFiveSeconds() async throws {
        let engine = SampleBufferPlayerEngine()
        defer { engine.shutdown() }
        engine.watchSubtitleSyncStrain()
        engine.setAutomaticSubtitleSync(true)
        try await Self.addTrack(to: engine)
        // Playback's own: an engine showing no video is under no strain.
        engine.watchSubtitleSyncStrain()
        #expect(!engine.subtitleSyncPaused)

        let samples = StrainSamples()
        engine.subtitleSyncStrainSample = { samples.next() }
        for _ in 0..<49 {
            engine.watchSubtitleSyncStrain()
        }
        #expect(samples.count == 0)
        engine.watchSubtitleSyncStrain()
        #expect(samples.count == 1)
        #expect(engine.subtitleSyncPaused)
    }

    private final class StrainSamples {
        private(set) var count = 0

        func next() -> SubtitleSyncStrainWatch.Sample {
            count += 1
            return SubtitleSyncEngineTests.strain(at: Double(count) * 5, software: true)
        }
    }

    private static func strain(at seconds: Double, software: Bool = false) -> SubtitleSyncStrainWatch.Sample {
        SubtitleSyncStrainWatch.Sample(
            seconds: seconds,
            droppedFrames: 0,
            totalFrames: 0,
            softwareDecoding: software,
            thermalState: .nominal
        )
    }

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

    /// Off means every file keeps its own timing.
    @Test func aRestoredTimingWaitsForSyncToBeOn() async throws {
        let engine = SampleBufferPlayerEngine()
        defer { engine.shutdown() }
        let timing = SubtitleTiming(scale: 1, offset: -4)
        engine.restoreSubtitleSync(timing, trackID: 1)
        try await Self.addTrack(to: engine)
        #expect(engine.subtitleSync == .idle)
        #expect(engine.currentSubtitleText == nil)

        engine.setAutomaticSubtitleSync(true)
        #expect(engine.subtitleSync == .synced(timing))
        #expect(engine.currentSubtitleText == "Later line")
    }

    @Test func aTimingFoundComesBackWithItsTrack() async throws {
        let engine = SampleBufferPlayerEngine()
        defer { engine.shutdown() }
        engine.setAutomaticSubtitleSync(true)
        try await Self.addTrack(to: engine, line: "First file")
        let timing = SubtitleTiming(scale: 1, offset: -4)
        engine.takeSubtitleSyncTiming(timing, ordinal: 1, generation: engine.subtitleSyncGeneration)
        #expect(engine.currentSubtitleText == "First file")

        try await Self.addTrack(to: engine, line: "Second file")
        #expect(engine.subtitleSync == .listening)
        #expect(engine.currentSubtitleText == nil)

        try await Self.select(1, on: engine)
        #expect(engine.subtitleSync == .synced(timing))
        #expect(engine.currentSubtitleText == "First file")
    }

    @Test func aLateTimingFromTheTrackLeftIsDropped() async throws {
        let engine = SampleBufferPlayerEngine()
        defer { engine.shutdown() }
        engine.setAutomaticSubtitleSync(true)
        try await Self.addTrack(to: engine, line: "First file")
        let left = engine.subtitleSyncGeneration
        try await Self.addTrack(to: engine, line: "Second file")
        engine.takeSubtitleSyncTiming(SubtitleTiming(offset: -4), ordinal: 1, generation: left)
        #expect(engine.subtitleSync == .listening)

        try await Self.select(1, on: engine)
        #expect(engine.subtitleSync == .listening)
        #expect(engine.currentSubtitleText == nil)
    }

    @Test func anUndoneTrackStaysUndoneAfterASwitch() async throws {
        let engine = SampleBufferPlayerEngine()
        defer { engine.shutdown() }
        engine.setAutomaticSubtitleSync(true)
        try await Self.addTrack(to: engine, line: "First file")
        engine.takeSubtitleSyncTiming(SubtitleTiming(offset: -4), ordinal: 1, generation: engine.subtitleSyncGeneration)
        engine.undoSubtitleSync()
        try await Self.addTrack(to: engine, line: "Second file")
        #expect(engine.listensForSpeech)

        try await Self.select(1, on: engine)
        #expect(engine.subtitleSync == .idle)
        #expect(!engine.listensForSpeech)
        #expect(engine.currentSubtitleText == nil)
    }

    @Test func aTrackGivenUpOnStopsListeningUntilRestored() async throws {
        let engine = SampleBufferPlayerEngine()
        defer { engine.shutdown() }
        engine.setAutomaticSubtitleSync(true)
        try await Self.addTrack(to: engine, line: "First file")
        let stale = engine.subtitleSyncGeneration - 1
        engine.takeSubtitleSyncGiveUp(ordinal: 1, generation: stale)
        #expect(engine.listensForSpeech)
        engine.takeSubtitleSyncGiveUp(ordinal: 1, generation: engine.subtitleSyncGeneration)
        #expect(engine.subtitleSync == .idle)
        #expect(!engine.listensForSpeech)

        try await Self.addTrack(to: engine, line: "Second file")
        #expect(engine.subtitleSync == .listening)
        try await Self.select(1, on: engine)
        #expect(engine.subtitleSync == .idle)

        let timing = SubtitleTiming(scale: 1, offset: -4)
        engine.restoreSubtitleSync(timing, trackID: 1)
        #expect(engine.subtitleSync == .synced(timing))
        #expect(engine.listensForSpeech)
    }

    @Test func aRequestSyncsOneTrackWithAutomaticSyncOff() async throws {
        let engine = SampleBufferPlayerEngine()
        defer { engine.shutdown() }
        try await Self.addTrack(to: engine, line: "First file")
        engine.requestSubtitleSync()
        #expect(engine.subtitleSync == .listening)
        #expect(engine.listensForSpeech)

        try await Self.addTrack(to: engine, line: "Second file")
        #expect(engine.subtitleSync == .idle)
        #expect(!engine.listensForSpeech)

        try await Self.select(1, on: engine)
        #expect(engine.subtitleSync == .listening)
    }

    @Test func aRequestBringsBackAnUndoneTrack() async throws {
        let engine = SampleBufferPlayerEngine()
        defer { engine.shutdown() }
        engine.setAutomaticSubtitleSync(true)
        try await Self.addTrack(to: engine)
        engine.undoSubtitleSync()
        #expect(engine.subtitleSync == .idle)

        engine.requestSubtitleSync()
        #expect(engine.subtitleSync == .listening)
        #expect(engine.listensForSpeech)
    }

    @Test func givingUpIsSaidForItsTrackUntilARequestTriesAgain() async throws {
        let engine = SampleBufferPlayerEngine()
        defer { engine.shutdown() }
        engine.setAutomaticSubtitleSync(true)
        try await Self.addTrack(to: engine, line: "First file")
        #expect(!engine.subtitleSyncGaveUp)
        engine.takeSubtitleSyncGiveUp(ordinal: 1, generation: engine.subtitleSyncGeneration)
        #expect(engine.subtitleSyncGaveUp)

        try await Self.addTrack(to: engine, line: "Second file")
        #expect(!engine.subtitleSyncGaveUp)
        try await Self.select(1, on: engine)
        #expect(engine.subtitleSyncGaveUp)

        engine.requestSubtitleSync()
        #expect(!engine.subtitleSyncGaveUp)
        #expect(engine.subtitleSync == .listening)
    }

    /// The host's record of a request from an earlier engine, with the
    /// timing it found.
    @Test func aRestoredTimingAppliesToATrackRequestedByTheHost() async throws {
        let engine = SampleBufferPlayerEngine()
        defer { engine.shutdown() }
        let timing = SubtitleTiming(scale: 1, offset: -4)
        engine.requestSubtitleSync(trackID: 1)
        engine.restoreSubtitleSync(timing, trackID: 1)
        try await Self.addTrack(to: engine)
        #expect(engine.subtitleSync == .synced(timing))
        #expect(engine.currentSubtitleText == "Later line")
        #expect(engine.listensForSpeech)
    }

    /// The host's record of an undo from an earlier engine.
    @Test func aTrackUndoneByTheHostIsNeverListenedTo() async throws {
        let engine = SampleBufferPlayerEngine()
        defer { engine.shutdown() }
        engine.setAutomaticSubtitleSync(true)
        engine.undoSubtitleSync(trackID: 1)
        try await Self.addTrack(to: engine)
        #expect(engine.subtitleSync == .idle)
        #expect(!engine.listensForSpeech)
    }

    @Test func theViewersOffsetAddsToTheSyncsTiming() async throws {
        let engine = SampleBufferPlayerEngine()
        defer { engine.shutdown() }
        engine.setAutomaticSubtitleSync(true)
        engine.restoreSubtitleSync(SubtitleTiming(scale: 2, offset: 0), trackID: 1)
        try await Self.addTrack(to: engine)
        // 3-5 s in the file plays at 6-10 s.
        #expect(engine.currentSubtitleText == nil)
        engine.setSubtitleOffset(-7)
        #expect(engine.currentSubtitleText == "Later line")
    }

    /// Adds and selects a side-loaded track with one line at 3-5 s. The
    /// engine here has no embedded tracks, so tracks number from 1.
    private static func addTrack(to engine: SampleBufferPlayerEngine, line: String = "Later line") async throws {
        let id = engine.subtitleTracks.count + 1
        engine.addExternalSubtitle(ExternalSubtitleTrack(
            url: URL(string: "https://example.invalid/subtitle-\(id).srt")!,
            preloadedData: Data("1\n00:00:03,000 --> 00:00:05,000\n\(line)\n".utf8),
            title: "English",
            language: "eng",
            select: true,
            isDownloaded: true
        ))
        try await selected(id, on: engine)
    }

    private static func select(_ id: Int, on engine: SampleBufferPlayerEngine) async throws {
        engine.selectSubtitleTrack(id: id)
        try await selected(id, on: engine)
    }

    /// A side-loaded selection lands once its file loads.
    private static func selected(_ id: Int, on engine: SampleBufferPlayerEngine) async throws {
        try await eventuallyTrue(timeout: .seconds(10)) {
            engine.subtitleTracks.first { $0.engineID == id }?.isSelected == true
        }
    }
}
