import AVFoundation
import Foundation
import Testing
@testable import LagoonEngine

/// An audio renderer can stop taking audio while its status stays
/// `rendering`. The engine notices one by what it refuses, gives it a fresh
/// renderer, and decodes the track itself if that one jams too.
@Suite("Audio renderer jam")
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
        #expect(AudioRendererJamRecovery.step(jamsInARow: 0, passesThrough: true) == .replaceRenderer)
        #expect(AudioRendererJamRecovery.step(jamsInARow: 1, passesThrough: true) == .decodeLocally)
        #expect(AudioRendererJamRecovery.step(jamsInARow: 2, passesThrough: true) == .giveUp)
        // Already PCM: there is nothing between a fresh renderer and the host.
        #expect(AudioRendererJamRecovery.step(jamsInARow: 0, passesThrough: false) == .replaceRenderer)
        #expect(AudioRendererJamRecovery.step(jamsInARow: 1, passesThrough: false) == .giveUp)
        // What a report says of each.
        #expect(AudioRendererJamRecovery.replaceRenderer.rawValue == "replaced")
        #expect(AudioRendererJamRecovery.decodeLocally.rawValue == "decodedLocally")
        #expect(AudioRendererJamRecovery.giveUp.rawValue == "exhausted")
    }

    @Test func aJamThatComesBackSoonGetsTheNextStep() {
        var streak = AudioRendererJamStreak()
        let steps = [
            streak.next(passesThrough: true, at: start),
            streak.next(passesThrough: true, at: start + .seconds(4)),
            streak.next(passesThrough: false, at: start + .seconds(8)),
        ]
        #expect(steps == [.replaceRenderer, .decodeLocally, .giveUp])
    }

    @Test func aJamLongAfterTheLastIsANewOne() {
        var streak = AudioRendererJamStreak()
        let later = start + AudioRendererJamRecovery.streakWindow + .seconds(1)
        var steps = [
            streak.next(passesThrough: true, at: start),
            streak.next(passesThrough: true, at: later),
            streak.next(passesThrough: true, at: later + .seconds(5)),
        ]
        streak.reset()
        steps.append(streak.next(passesThrough: true, at: later + .seconds(6)))
        #expect(steps == [.replaceRenderer, .replaceRenderer, .decodeLocally, .replaceRenderer])
    }

    // MARK: - Through the engine

    /// `av.mp4`: ten seconds of testsrc2 with AAC, passed through. The jam is
    /// injected: the renderer takes a second and a half after each flush and
    /// then no more, as the real one did with 5.1 AAC described by a bare
    /// config. The simulator's own renderer does not jam on anything known.
    @MainActor
    private static func engine(jammed jam: PlaybackDiagnosticFaultGate.AudioRendererJam) throws -> SampleBufferPlayerEngine {
        let url = try #require(Bundle.module.url(forResource: "SeekLanding/av.mp4", withExtension: nil))
        SampleBufferPlayerEngine.mutesAudioForTesting = true
        let engine = SampleBufferPlayerEngine()
        engine.audioJamDetector.confirmation = .milliseconds(300)
        engine.simulateAudioRendererJamForRegression(jam)
        engine.prepare(url: url, startSeconds: 0, initialAudioOrdinal: nil)
        engine.attach(displayLayer: AVSampleBufferDisplayLayer())
        return engine
    }

    /// Without the watch this is what a viewer got: no sound, the engine's
    /// queue full behind the renderer, and nothing done about it.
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
}
