import AVFoundation
import Foundation
import Testing
@testable import LagoonEngine

/// A title whose picture ends before its sound plays the sound out. A cached
/// stream parks the demux loop on a full audio queue there, and the empty
/// video queue beside it is not starvation.
@Suite("Picture that ends before the sound", .serialized)
struct ShortPictureTests {
    /// `short-picture.mkv`: two seconds of H.264 (testsrc2 160x90 at 12 fps,
    /// -g 12 -bf 0) under sixteen of AAC, a 440 Hz sine.
    @MainActor
    @Test func theSoundPlaysOnWithoutAStall() async throws {
        let url = try #require(
            Bundle.module.url(forResource: "short-picture", withExtension: "mkv", subdirectory: "ShortPicture")
        )
        SampleBufferPlayerEngine.mutesAudioForTesting = true
        let engine = SampleBufferPlayerEngine()
        engine.usesCachedWatermarksForTesting = true
        engine.prepare(url: url, startSeconds: 0, initialAudioOrdinal: nil)
        engine.attach(displayLayer: AVSampleBufferDisplayLayer())
        engine.play()
        try await waitUntil { !engine.isBuffering && engine.clockPosition > 1 }
        var bufferingChanges: [Bool] = []
        engine.onBufferingChanged = { bufferingChanges.append($0) }

        // A stall is confirmed a second after the picture runs dry at 2 s.
        var parkedOnAudio = false
        try await waitUntil(timeout: .seconds(20)) {
            let clock = engine.clockPosition
            if clock > 3, engine.demuxReadAheadLimit == .audio { parkedOnAudio = true }
            return clock > 5
        }

        #expect(parkedOnAudio, "the loop never parked on a full audio queue, so this is not the cached case")
        #expect(engine.stallCount == 0)
        #expect(bufferingChanges.isEmpty, "the clock stopped: \(bufferingChanges)")
        await engine.shutdownAndRetire()
    }
}
