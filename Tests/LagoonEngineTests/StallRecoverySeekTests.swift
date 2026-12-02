import AVFoundation
import Foundation
import Testing
@testable import LagoonEngine

@Suite("Stall recovery and seeks", .serialized)
struct StallRecoverySeekTests {
    /// A stall's poll that outlives a seek reads the seek's own queues. It
    /// could end buffering while the seek is still priming, or report a
    /// reprime that never happened.
    @MainActor
    @Test func aSeekEndsTheStallItInterrupts() async throws {
        let url = try #require(Bundle.module.url(forResource: "av", withExtension: "mp4", subdirectory: "SeekLanding"))
        SampleBufferPlayerEngine.mutesAudioForTesting = true
        let engine = SampleBufferPlayerEngine()
        engine.prepare(url: url, startSeconds: 0, initialAudioOrdinal: nil)
        engine.attach(displayLayer: AVSampleBufferDisplayLayer())
        engine.play()
        try await waitUntil { !engine.isBuffering && engine.clockPosition > 0.5 }

        engine.beginStallRecoveryForTesting()
        #expect(engine.isBuffering)
        #expect(engine.isRecoveringFromStallForTesting)

        var ended = 0
        engine.onBufferingChanged = { if !$0 { ended += 1 } }
        engine.seek(to: 4)
        #expect(!engine.isRecoveringFromStallForTesting, "the seek owns the restart")

        try await waitUntil { !engine.isBuffering && engine.clockPosition > 4.2 }
        // Long enough for a poll left behind to have acted.
        try await Task.sleep(for: .milliseconds(400))
        #expect(ended == 1, "buffering ended once, with the seek")
        #expect(engine.clockPosition > 4.2)
        await engine.shutdownAndRetire()
    }

    @MainActor
    @Test func aStallWithFramesQueuedRecoversOnItsOwn() async throws {
        let url = try #require(Bundle.module.url(forResource: "av", withExtension: "mp4", subdirectory: "SeekLanding"))
        SampleBufferPlayerEngine.mutesAudioForTesting = true
        let engine = SampleBufferPlayerEngine()
        engine.prepare(url: url, startSeconds: 0, initialAudioOrdinal: nil)
        engine.attach(displayLayer: AVSampleBufferDisplayLayer())
        engine.play()
        try await waitUntil { !engine.isBuffering && engine.clockPosition > 0.5 }

        engine.beginStallRecoveryForTesting()
        let stalledAt = engine.clockPosition
        try await waitUntil { !engine.isBuffering && engine.clockPosition > stalledAt + 0.3 }
        #expect(!engine.isBuffering)
        #expect(!engine.isRecoveringFromStallForTesting)
        #expect(engine.clockPosition > stalledAt + 0.3)
        await engine.shutdownAndRetire()
    }
}
