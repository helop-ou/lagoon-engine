import CoreMedia
import Foundation
import Libavcodec
import Libavformat
import Libavutil
import Testing
@testable import LagoonEngine

/// AC-3 and E-AC-3 decoded here come out at the level the track was mixed
/// at. libavcodec applies the stream's compression words by default, and
/// Apple's decoder, which plays the same track passed through, does not.
@Suite("Audio decoder dynamic range")
struct AudioDecoderDynamicRangeTests {
    /// A tone at -12 dBFS whose every frame asks for a 12 dB cut.
    @Test func compressionWordsInAC3DoNotLowerTheDecodedLevel() throws {
        let url = try #require(Bundle.module.url(forResource: "compression-words", withExtension: "mkv", subdirectory: "AC3"))
        var format: UnsafeMutablePointer<AVFormatContext>?
        #expect(avformat_open_input(&format, url.path(percentEncoded: false), nil, nil) >= 0)
        let context = try #require(format)
        defer { avformat_close_input(&format) }
        #expect(avformat_find_stream_info(context, nil) >= 0)
        let index = av_find_best_stream(context, AVMEDIA_TYPE_AUDIO, -1, -1, nil, 0)
        let stream = try #require(context.pointee.streams[Int(index)])
        #expect(stream.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_AC3)
        let decoder = try #require(AudioDecoder(codecpar: stream.pointee.codecpar, timeBase: stream.pointee.time_base))

        var packet: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
        defer { av_packet_free(&packet) }
        let current = try #require(packet)
        var samples: [Float] = []
        while av_read_frame(context, current) >= 0 {
            for buffer in decoder.decode(packet: current) {
                samples += try Self.samples(of: buffer)
            }
            av_packet_unref(current)
        }
        for buffer in decoder.drain() {
            samples += try Self.samples(of: buffer)
        }

        // About a second in stereo, less the decoder's start.
        #expect(samples.count > 80_000)
        let settled = samples.dropFirst(9_600)
        let level = (settled.reduce(0) { $0 + $1 * $1 } / Float(settled.count)).squareRoot()
        // -12.2 dBFS as mixed. With the words applied it is 0.061.
        #expect(abs(level - 0.246) < 0.01, "level \(level)")
    }

    @Test func onlyTheCodecsThatCarryCompressionWordsAreOpenedWithoutThem() {
        #expect(AudioDecoder.openOptions(for: AV_CODEC_ID_AC3) == ["drc_scale": "0"])
        #expect(AudioDecoder.openOptions(for: AV_CODEC_ID_EAC3) == ["drc_scale": "0"])
        #expect(AudioDecoder.openOptions(for: AV_CODEC_ID_AAC).isEmpty)
        #expect(AudioDecoder.openOptions(for: AV_CODEC_ID_DTS).isEmpty)
        #expect(AudioDecoder.openOptions(for: AV_CODEC_ID_TRUEHD).isEmpty)
    }

    private static func samples(of buffer: CMSampleBuffer) throws -> [Float] {
        let block = try #require(CMSampleBufferGetDataBuffer(buffer))
        let length = CMBlockBufferGetDataLength(block)
        var samples = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
        let status = samples.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
        }
        #expect(status == noErr)
        return samples
    }
}
