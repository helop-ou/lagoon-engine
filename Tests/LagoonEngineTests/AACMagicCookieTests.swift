import AudioToolbox
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import LagoonEngine

/// AAC passes through with its AudioSpecificConfig inside an ES descriptor,
/// the magic cookie CoreAudio expects. Handed the bare config the renderer
/// played stereo, but took a second and a half of 5.1 and never played it.
@Suite("AAC magic cookie")
struct AACMagicCookieTests {
    /// AAC-LC, 48 kHz, 5.1.
    private static let surroundConfig = Data([0x11, 0xB0])

    private static func fixture() throws -> URL {
        try #require(Bundle.module.url(forResource: "surround", withExtension: "mp4", subdirectory: "AAC"))
    }

    @Test func theConfigIsWrappedAsMP4StoresIt() {
        let cookie = SampleBufferFactory.aacMagicCookie(audioSpecificConfig: Self.surroundConfig, bitRate: 224_001)
        #expect([UInt8](cookie) == [
            // ES descriptor: ES_ID 0, no flags.
            0x03, 0x80, 0x80, 0x80, 0x22, 0x00, 0x00, 0x00,
            // Decoder configuration: MPEG-4 audio, an audio stream, no
            // buffer size, the bit rate as maximum and average.
            0x04, 0x80, 0x80, 0x80, 0x14, 0x40, 0x15, 0x00, 0x00, 0x00,
            0x00, 0x03, 0x6B, 0x01, 0x00, 0x03, 0x6B, 0x01,
            // Decoder specific info: the AudioSpecificConfig.
            0x05, 0x80, 0x80, 0x80, 0x02, 0x11, 0xB0,
            // Sync layer configuration: MP4's predefined one.
            0x06, 0x80, 0x80, 0x80, 0x01, 0x02,
        ])
    }

    /// A config with a program config element can pass 127 bytes, where a
    /// size no longer fits its last byte.
    @Test func aLongConfigKeepsItsSize() {
        let config = Data(repeating: 0xAB, count: 200)
        let cookie = [UInt8](SampleBufferFactory.aacMagicCookie(audioSpecificConfig: config, bitRate: 0))
        // 3 + (5 + 13 + (5 + 200)) + 6 bytes follow the outer header.
        #expect(Array(cookie[0..<5]) == [0x03, 0x80, 0x80, 0x81, 0x68])
        let specific = 5 + 3 + 5 + 13
        #expect(Array(cookie[specific..<specific + 5]) == [0x05, 0x80, 0x80, 0x81, 0x48])
        #expect(Array(cookie[(specific + 5)..<(specific + 205)]) == [UInt8](config))
        #expect(cookie.count == 5 + 232)
    }

    @Test func coreAudioReadsTheStreamsShapeFromTheCookie() {
        let cookie = SampleBufferFactory.aacMagicCookie(audioSpecificConfig: Self.surroundConfig, bitRate: 0)
        var description = AudioStreamBasicDescription()
        description.mFormatID = kAudioFormatMPEG4AAC
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = cookie.withUnsafeBytes {
            AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, UInt32($0.count), $0.baseAddress, &size, &description)
        }
        #expect(status == noErr)
        #expect(description.mChannelsPerFrame == 6)
        #expect(description.mSampleRate == 48_000)
        #expect(description.mFramesPerPacket == 1024)
    }

    /// Through the real demuxer: a 5.1 track still passes through, and its
    /// description carries the stream's own config inside the descriptor.
    @Test func aSurroundTrackPassesThroughWithTheWrappedCookie() throws {
        let demuxer = FFmpegDemuxer()
        try demuxer.open(
            url: Self.fixture().path(percentEncoded: false),
            recommendedPixelBufferAttributes: CVPixelBufferAttributes()
        )
        defer { demuxer.close() }
        let audio = try #require(demuxer.audioStreams.first)
        #expect(audio.channels == 6)
        #expect(!demuxer.outputsDecodedAudio(streamIndex: audio.streamIndex))
        let description = try #require(audio.formatDescription)
        #expect(CMFormatDescriptionGetMediaSubType(description) == kAudioFormatMPEG4AAC)
        var size = 0
        let bytes = try #require(CMAudioFormatDescriptionGetMagicCookie(description, sizeOut: &size))
        let cookie = [UInt8](Data(bytes: bytes, count: size))
        #expect(cookie.first == 0x03)
        // Past the three headers and the decoder configuration's fields,
        // and before the sync layer's six bytes. An encoder may add
        // extensions after the two bytes that give the shape.
        let config = cookie.dropFirst(5 + 3 + 5 + 13 + 5).dropLast(6)
        #expect(Array(config.prefix(2)) == [UInt8](Self.surroundConfig))
    }

    /// HE-AAC declares its extension in a longer config. With the bare
    /// config the renderer failed outright on its first packet, with an
    /// unsupported-format error under AVFoundation's -11800.
    @MainActor
    @Test func anHEAACTrackPlaysPassedThrough() async throws {
        let url = try #require(Bundle.module.url(forResource: "he-aac", withExtension: "mkv", subdirectory: "AAC"))
        SampleBufferPlayerEngine.mutesAudioForTesting = true
        let engine = SampleBufferPlayerEngine()
        var failure: String?
        engine.onError = { failure = $0.message }
        engine.prepare(url: url, startSeconds: 0, initialAudioOrdinal: nil)
        engine.attach(displayLayer: AVSampleBufferDisplayLayer())

        try await waitUntil { failure != nil || engine.audioRendererRecoveryCount > 0 || engine.timePosition > 2 }
        #expect(failure == nil)
        #expect(engine.audioOutputPathDiagnostic == "compressed")
        #expect(engine.audioRendererRecoveryCount == 0)
        await engine.shutdownAndRetire()
    }
}
