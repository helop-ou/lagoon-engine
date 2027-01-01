import AVFoundation
import Foundation
import Testing
@testable import LagoonEngine

/// An audio renderer can fail outright, or stop taking audio while its
/// status stays `rendering`. Either way the engine gives the track a fresh
/// renderer, and decodes the track itself if that one goes the same way.
// Serialized: five of these play at once otherwise, and the load made
// timing tests in other suites miss their budget.
@Suite("Audio renderer jam", .serialized)
struct AudioRendererJamTests {
    private typealias Observation = AudioRendererJamDetector.Observation
    private let start = ContinuousClock.now

    // MARK: - Noticing one

    @Test func aRendererIsJammedWhenItRefusesAudioWithNoneAhead() {
        #expect(AudioRendererJamDetector.looksJammed(Observation(rendererTakesAudio: false, queuedPackets: 270, deliveryLeadSeconds: -3)))
        // Nothing taken since the flush, and still refusing.
        #expect(AudioRendererJamDetector.looksJammed(Observation(rendererTakesAudio: false, queuedPackets: 12, deliveryLeadSeconds: nil)))
        // Full: it refuses because it holds audio ahead of the clock.
        #expect(!AudioRendererJamDetector.looksJammed(Observation(rendererTakesAudio: false, queuedPackets: 270, deliveryLeadSeconds: 1.6)))
        // Starved: it would take audio, and there is none to give.
        #expect(!AudioRendererJamDetector.looksJammed(Observation(rendererTakesAudio: true, queuedPackets: 0, deliveryLeadSeconds: -3)))
        #expect(!AudioRendererJamDetector.looksJammed(Observation(rendererTakesAudio: false, queuedPackets: 0, deliveryLeadSeconds: -3)))
        #expect(!AudioRendererJamDetector.looksJammed(Observation(rendererTakesAudio: true, queuedPackets: 40, deliveryLeadSeconds: -3)))
        // The clock is level with the last packet: slack, not a jam.
        #expect(!AudioRendererJamDetector.looksJammed(Observation(rendererTakesAudio: false, queuedPackets: 40, deliveryLeadSeconds: -0.1)))
    }

    @Test func aJamIsConfirmedOnlyAfterItHasLastedWithoutABreak() {
        let jammed = Observation(rendererTakesAudio: false, queuedPackets: 270, deliveryLeadSeconds: -1)
        let healthy = Observation(rendererTakesAudio: true, queuedPackets: 20, deliveryLeadSeconds: 1.5)
        var detector = AudioRendererJamDetector()
        let answers = [
            detector.observe(jammed, at: start),
            detector.observe(jammed, at: start + .seconds(1.9)),
            // One healthy look starts the wait again.
            detector.observe(healthy, at: start + .seconds(1.95)),
            detector.observe(jammed, at: start + .seconds(2)),
            detector.observe(jammed, at: start + .seconds(3.9)),
            detector.observe(jammed, at: start + .seconds(4)),
            // Confirmed once, then the wait begins again.
            detector.observe(jammed, at: start + .seconds(4.1)),
            detector.observe(jammed, at: start + .seconds(6.1)),
        ]
        #expect(answers == [false, false, false, false, false, true, false, true])
    }

    @Test func aFlushForgetsWhatWasSeen() {
        let jammed = Observation(rendererTakesAudio: false, queuedPackets: 270, deliveryLeadSeconds: -1)
        var detector = AudioRendererJamDetector()
        let before = detector.observe(jammed, at: start)
        detector.reset()
        let after = [
            detector.observe(jammed, at: start + .seconds(3)),
            detector.observe(jammed, at: start + .seconds(5)),
        ]
        #expect(!before)
        #expect(after == [false, true])
    }

    // MARK: - Ending one

    @Test func theStepsAreAFreshRendererThenPCMThenTheHost() {
        #expect(AudioRendererRecoveryStep.step(faultsInARow: 0, passesThrough: true) == .replaceRenderer)
        #expect(AudioRendererRecoveryStep.step(faultsInARow: 1, passesThrough: true) == .decodeLocally)
        #expect(AudioRendererRecoveryStep.step(faultsInARow: 2, passesThrough: true) == .giveUp)
        // Already PCM: there is nothing between a fresh renderer and the host.
        #expect(AudioRendererRecoveryStep.step(faultsInARow: 0, passesThrough: false) == .replaceRenderer)
        #expect(AudioRendererRecoveryStep.step(faultsInARow: 1, passesThrough: false) == .giveUp)
        // What a report says of each.
        #expect(AudioRendererRecoveryStep.replaceRenderer.rawValue == "replaced")
        #expect(AudioRendererRecoveryStep.decodeLocally.rawValue == "decodedLocally")
        #expect(AudioRendererRecoveryStep.giveUp.rawValue == "exhausted")
    }

    @Test func aJamThatComesBackSoonGetsTheNextStep() {
        var streak = AudioRendererFaultStreak()
        let steps = [
            streak.next(passesThrough: true, at: start),
            streak.next(passesThrough: true, at: start + .seconds(4)),
            streak.next(passesThrough: false, at: start + .seconds(8)),
        ]
        #expect(steps == [.replaceRenderer, .decodeLocally, .giveUp])
    }

    @Test func aJamLongAfterTheLastIsANewOne() {
        var streak = AudioRendererFaultStreak()
        let later = start + AudioRendererRecoveryStep.streakWindow + .seconds(1)
        var steps = [
            streak.next(passesThrough: true, at: start),
            streak.next(passesThrough: true, at: later),
            streak.next(passesThrough: true, at: later + .seconds(5)),
        ]
        streak.reset()
        steps.append(streak.next(passesThrough: true, at: later + .seconds(6)))
        #expect(steps == [.replaceRenderer, .replaceRenderer, .decodeLocally, .replaceRenderer])
    }

    @Test func refillsAreAllowedUntilTheyComeTooFast() {
        var limit = AudioRendererRefillLimit()
        let burst = (0 ..< 8).map { limit.allowsRefill(at: start + .milliseconds(300 * $0)) }
        // The seventh ends it, and the fresh renderer starts from none.
        #expect(burst == [true, true, true, true, true, true, false, true])

        // Route changes some time apart never add up.
        var spaced = AudioRendererRefillLimit()
        let changes = (0 ..< 20).map { spaced.allowsRefill(at: start + .seconds(4 * $0)) }
        #expect(!changes.contains(false))
    }

    // MARK: - A renderer that really fails

    /// Nothing injected into the renderer here. HE-AAC described by its bare
    /// config fails the simulator's own renderer on the first packet
    /// (AVFoundation's -11800), and a fresh renderer fails the same way.
    @MainActor
    @Test func aTrackTheRendererFailsOnTwiceIsDecodedHere() async throws {
        let url = try #require(Bundle.module.url(forResource: "he-aac", withExtension: "mkv", subdirectory: "AAC"))
        SampleBufferPlayerEngine.mutesAudioForTesting = true
        let engine = SampleBufferPlayerEngine()
        var failure: PlaybackEngineFailure?
        engine.onError = { failure = $0 }
        engine.simulateBareAACConfigForRegression()
        engine.prepare(url: url, startSeconds: 0, initialAudioOrdinal: nil)
        engine.attach(displayLayer: AVSampleBufferDisplayLayer())

        try await waitUntil { failure != nil || engine.audioOutputPathDiagnostic == "LPCM" && !engine.isBuffering }
        // Sound: the clock runs with PCM ahead of it.
        let decodedAt = engine.timePosition
        try await waitUntil {
            failure != nil || engine.timePosition > decodedAt + 0.5 && engine.audioDeliveryLeadSeconds > 0.2
        }
        #expect(failure == nil)
        #expect(engine.timePosition > decodedAt + 0.5)
        #expect(engine.audioOutputPathDiagnostic == "LPCM")
        // One fresh renderer for the track as it was, one for the PCM. On a
        // loaded runner the renderer can refuse long enough to be taken for
        // jammed before it fails, and both count towards the same steps.
        #expect(engine.audioRendererRecoveryCount == 2)
        await engine.shutdownAndRetire()
    }

    // MARK: - Through the engine

    /// `minute.mp4`: a minute of a tone in AAC beside a grey picture, passed
    /// through. Long, because each step takes seconds of it and a busy
    /// runner takes more. The jam is injected: the renderer takes a second
    /// and a half after each flush and then no more, as the real one did
    /// with 5.1 AAC described by a bare config. The simulator's own renderer
    /// does not jam on anything known.
    @MainActor
    private static func engine(
        jammed jam: PlaybackDiagnosticFaultGate.AudioRendererJam,
        decoderUnavailable: Bool = false
    ) throws -> SampleBufferPlayerEngine {
        let url = try #require(Bundle.module.url(forResource: "minute", withExtension: "mp4", subdirectory: "AAC"))
        SampleBufferPlayerEngine.mutesAudioForTesting = true
        let engine = SampleBufferPlayerEngine()
        engine.audioJamDetector.confirmation = .milliseconds(300)
        engine.simulateAudioRendererJamForRegression(jam)
        if decoderUnavailable {
            engine.simulateLocalAudioDecoderUnavailableForRegression()
        }
        engine.prepare(url: url, startSeconds: 0, initialAudioOrdinal: nil)
        engine.attach(displayLayer: AVSampleBufferDisplayLayer())
        return engine
    }

    /// Unwatched, a jam leaves the viewer with no sound and the engine's queue
    /// full behind the renderer.
    @MainActor
    @Test func aFreshRendererEndsAJamOfTheOneItReplaces() async throws {
        let engine = try Self.engine(jammed: .thisRenderer)
        var failure: PlaybackEngineFailure?
        engine.onError = { failure = $0 }

        try await waitUntil { failure != nil || engine.audioRendererRecoveryCount > 0 }
        #expect(engine.audioRendererJamCount == 1)
        #expect(engine.audioRendererRecoveryCount == 1)
        // Sound again: the new renderer holds audio ahead of a running clock.
        let replacedAt = engine.timePosition
        try await waitUntil {
            failure != nil || engine.timePosition > replacedAt + 1.5 && engine.audioDeliveryLeadSeconds > 0.2
        }
        #expect(failure == nil)
        #expect(engine.audioRendererJamCount == 1)
        #expect(engine.audioOutputPathDiagnostic == "compressed")
        await engine.shutdownAndRetire()
    }

    @MainActor
    @Test func aTrackThatJamsTheFreshRendererTooIsDecodedHere() async throws {
        let engine = try Self.engine(jammed: .whilePassedThrough)
        var failure: PlaybackEngineFailure?
        engine.onError = { failure = $0 }

        try await waitUntil { failure != nil || engine.audioRendererJamCount >= 2 }
        try await waitUntil { failure != nil || engine.audioOutputPathDiagnostic == "LPCM" }
        #expect(engine.audioOutputPathDiagnostic == "LPCM")
        let decodedAt = engine.timePosition
        try await waitUntil {
            failure != nil || engine.timePosition > decodedAt + 1.5 && engine.audioDeliveryLeadSeconds > 0.2
        }
        #expect(failure == nil)
        #expect(engine.audioRendererJamCount == 2)
        #expect(engine.audioRendererRecoveryCount == 2)
        await engine.shutdownAndRetire()
    }

    /// A track the engine cannot decode stays compressed. Kept in the set
    /// after another jam, every packet of it drops at the pump unreported.
    @MainActor
    @Test func aTrackThatCannotBeDecodedHereIsTheHostsToAnswer() async throws {
        let engine = try Self.engine(jammed: .whilePassedThrough, decoderUnavailable: true)
        var failures: [PlaybackEngineFailure] = []
        engine.onError = { failures.append($0) }

        try await waitUntil { !failures.isEmpty }
        #expect(failures.first?.cause == .delivery)
        #expect(failures.first?.detail?.stage == .audioRenderer)
        #expect(engine.audioRendererJamCount == 3)
        #expect(engine.audioOutputPathDiagnostic == "compressed")
        await engine.shutdownAndRetire()
    }

    @MainActor
    @Test func aRendererThatJamsOnPCMTooIsTheHostsToAnswer() async throws {
        let engine = try Self.engine(jammed: .always)
        var failures: [PlaybackEngineFailure] = []
        engine.onError = { failures.append($0) }

        try await waitUntil { !failures.isEmpty }
        #expect(engine.audioRendererJamCount == 3)
        // Two renderers were tried: one compressed, one fed PCM.
        #expect(engine.audioRendererRecoveryCount == 2)
        #expect(failures.first?.cause == .delivery)
        #expect(failures.first?.detail?.stage == .audioRenderer)
        // Said once, not at every look.
        try await Task.sleep(for: .seconds(1))
        #expect(failures.count == 1)
        #expect(engine.audioRendererJamCount == 3)
        await engine.shutdownAndRetire()
    }

    // MARK: - An output that keeps asking for a refill

    /// The output changes each time playback starts, so every refill asks
    /// for the next one.
    @MainActor
    private static func engine(
        outputLoop loop: PlaybackDiagnosticFaultGate.AudioRendererJam
    ) throws -> SampleBufferPlayerEngine {
        let url = try #require(Bundle.module.url(forResource: "minute", withExtension: "mp4", subdirectory: "AAC"))
        SampleBufferPlayerEngine.mutesAudioForTesting = true
        let engine = SampleBufferPlayerEngine()
        engine.simulateAudioOutputLoopForRegression(loop)
        engine.prepare(url: url, startSeconds: 0, initialAudioOrdinal: nil)
        engine.attach(displayLayer: AVSampleBufferDisplayLayer())
        return engine
    }

    @MainActor
    @Test func aFreshRendererEndsALoopOfRefills() async throws {
        let engine = try Self.engine(outputLoop: .thisRenderer)
        var failure: PlaybackEngineFailure?
        engine.onError = { failure = $0 }

        try await waitUntil { failure != nil || engine.timePosition > 2 && engine.audioDeliveryLeadSeconds > 0.2 }
        #expect(failure == nil)
        #expect(engine.timePosition > 2)
        #expect(engine.audioOutputPathDiagnostic == "compressed")
        await engine.shutdownAndRetire()
    }

    @MainActor
    @Test func aTrackWhoseRefillsLoopOnTheFreshRendererTooIsDecodedHere() async throws {
        let engine = try Self.engine(outputLoop: .whilePassedThrough)
        var failure: PlaybackEngineFailure?
        engine.onError = { failure = $0 }

        try await waitUntil { failure != nil || engine.timePosition > 2 && engine.audioDeliveryLeadSeconds > 0.2 }
        #expect(failure == nil)
        #expect(engine.timePosition > 2)
        #expect(engine.audioOutputPathDiagnostic == "LPCM")
        await engine.shutdownAndRetire()
    }

    @MainActor
    @Test func refillsThatNeverStopAreTheHostsToAnswer() async throws {
        let engine = try Self.engine(outputLoop: .always)
        var failures: [PlaybackEngineFailure] = []
        engine.onError = { failures.append($0) }

        try await waitUntil { !failures.isEmpty }
        #expect(failures.first?.cause == .delivery)
        #expect(failures.first?.detail?.stage == .audioRenderer)
        // Said once, and the seeking ends with it.
        let recoveries = engine.audioRendererRecoveryCount
        try await Task.sleep(for: .seconds(1))
        #expect(failures.count == 1)
        #expect(engine.audioRendererRecoveryCount == recoveries)
        await engine.shutdownAndRetire()
    }
}
