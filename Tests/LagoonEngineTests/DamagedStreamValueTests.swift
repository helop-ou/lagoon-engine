import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Libavcodec
import Libavutil
import Testing
@testable import LagoonEngine

/// A damaged or hostile file can declare any size and any timestamp. Each
/// place that turns one into an allocation or an integer drops the value
/// instead. Without its guard, each of these tests traps.
@Suite("Damaged stream values")
struct DamagedStreamValueTests {
    // MARK: - Sizes

    @Test func aBitmapSubtitleLargerThanAnySubtitlePlaneIsDropped() throws {
        let decoder = try #require(Self.subtitleDecoder(AV_CODEC_ID_HDMV_PGS_SUBTITLE))
        #expect(Self.bitmap(width: 4_096, height: 1, from: decoder) != nil)
        #expect(Self.bitmap(width: 1, height: 4_096, from: decoder) != nil)
        #expect(Self.bitmap(width: 4_097, height: 1, from: decoder) == nil)
        #expect(Self.bitmap(width: 1, height: 4_097, from: decoder) == nil)
    }

    @Test func softwareDecodeRefusesAPictureLargerThan8K() throws {
        #expect(SoftwareVideoDecoder.isOutputSize(width: 8_192, height: 4_320))
        #expect(!SoftwareVideoDecoder.isOutputSize(width: 8_194, height: 4_320))
        #expect(!SoftwareVideoDecoder.isOutputSize(width: 1_920, height: 8_194))

        // The same stream at a size it can have opens.
        _ = try Self.mpeg2Decoder(width: 1_920, height: 1_080)
        #expect(throws: SoftwareVideoDecoder.DecoderError.self) {
            try Self.mpeg2Decoder(width: 8_194, height: 8_194)
        }
    }

    // MARK: - Timestamps

    @Test func aStampThatWouldOverflowWhenRebasedIsDropped() {
        #expect(FFmpegDemuxer.rebased(9_000, by: 1_000) == 8_000)
        #expect(FFmpegDemuxer.rebased(.min, by: 1_000) == .min, "no timestamp stays none")
        #expect(FFmpegDemuxer.rebased(.min + 10, by: 1_000) == nil)
        #expect(FFmpegDemuxer.rebased(.min + 1_000, by: 1_000) == nil, "would read as no timestamp")
    }

    @Test func aStartTimeBeyondTheStreamsTimeBaseIsNotTakenOff() {
        #expect(ContainerTimeline.startOffset(startTime: .max, timeBase: AVRational(num: 1, den: .max)) == 0)
    }

    @Test func aStyledLineStampedBeyondMillisecondsIsDropped() throws {
        let microseconds = AVRational(num: 1, den: 1_000_000)
        let milliseconds = AVRational(num: 1, den: 1_000)
        let kept = try #require(Self.styledChunk(pts: 2_500_000, duration: 1_000_000, timeBase: microseconds))
        #expect(kept.startMilliseconds == 2_500)
        #expect(kept.durationMilliseconds == 1_000)

        let beyond = Int64(1) << 62
        #expect(Self.styledChunk(pts: beyond, duration: 0, timeBase: AVRational(num: 1_000, den: 1)) == nil)
        #expect(Self.styledChunk(pts: 0, duration: beyond, timeBase: AVRational(num: 1_000, den: 1)) == nil)
        #expect(Self.styledChunk(pts: beyond, duration: beyond, timeBase: milliseconds) == nil, "ends past the last millisecond")
    }

    @Test func aStyledLineEndingPastTheLastMillisecondStillAges() {
        var backlog = SubtitleBacklog()
        backlog.record([.styledChunk(StyledSubtitleChunk(
            data: Data("0,0,Default,,0,0,0,,x".utf8),
            startMilliseconds: .max,
            durationMilliseconds: .max
        ))], streamIndex: 2)
        #expect(backlog.count(for: 2) == 1)
    }

    @Test func passthroughAudioStampedBeyondASampleCountIsNotAnAnchor() throws {
        var timeline = PassthroughAudioTimeline(sampleRate: 48_000, framesPerPacket: 1_024)
        let unanchored = timeline.timing(containerSeconds: 1e300)
        #expect(unanchored == nil, "nothing to anchor on")

        let anchor = timeline.timing(containerSeconds: 10)
        let first = try #require(anchor)
        let gap = timeline.timing(containerSeconds: 1e300)
        let next = try #require(gap)
        #expect(next.presentationTimeStamp.value == first.presentationTimeStamp.value + 1_024, "the chain carries on")

        // The largest Double below 2^63: representable, but the next packet is not.
        var atTheEnd = PassthroughAudioTimeline(sampleRate: 1, framesPerPacket: 1_024)
        let last = atTheEnd.timing(containerSeconds: 9_223_372_036_854_774_784)
        #expect(last == nil)
    }

    @Test func aFrameDurationThatOverflowsIsLeftOut() {
        let ntsc = AVRational(num: 1_001, den: 30_000)
        #expect(SoftwareVideoDecoder.frameDuration(1, timeBase: ntsc) == CMTime(value: 1_001, timescale: 30_000))
        #expect(!SoftwareVideoDecoder.frameDuration(.max / 2, timeBase: ntsc).isValid)
        #expect(!SoftwareVideoDecoder.frameDuration(0, timeBase: ntsc).isValid)
    }

    @Test func aVP9StreamWithANonsenseRateHasNoLevel() {
        #expect(VP9ConfigurationRecord.level(width: 65_535, height: 65_535, frameRate: 1e300) == 0)
    }

    @Test func aRefusedSampleStampedBeyondMillisecondsHasNoTime() {
        func refusal(at time: CMTime) -> NSError {
            NSError(domain: AVFoundationErrorDomain, code: -11800, userInfo: [
                AVErrorPresentationTimeStampKey: NSValue(time: time),
            ])
        }
        #expect(SampleBufferPlayerEngine.refusedSampleMilliseconds(refusal(at: CMTime(value: 1_500, timescale: 1_000))) == 1_500)
        #expect(SampleBufferPlayerEngine.refusedSampleMilliseconds(refusal(at: CMTime(value: .max, timescale: 1))) == nil)
    }

    // MARK: - Helpers

    private static func subtitleDecoder(_ codec: AVCodecID) -> SubtitleDecoder? {
        guard let parameters = avcodec_parameters_alloc() else { return nil }
        defer {
            var pointer: UnsafeMutablePointer<AVCodecParameters>? = parameters
            avcodec_parameters_free(&pointer)
        }
        parameters.pointee.codec_type = AVMEDIA_TYPE_SUBTITLE
        parameters.pointee.codec_id = codec
        return SubtitleDecoder(codecpar: parameters, timeBase: AVRational(num: 1, den: 90_000))
    }

    /// One opaque palette entry and a plane of zeros, large enough for the
    /// whole rect, so only the size decides.
    private static func bitmap(width: Int, height: Int, from decoder: SubtitleDecoder) -> SubtitleImage? {
        var indices = [UInt8](repeating: 0, count: width * height)
        var palette: [UInt32] = [0xFFFF_FFFF]
        return indices.withUnsafeMutableBufferPointer { indexBytes in
            palette.withUnsafeMutableBytes { paletteBytes in
                var rect = AVSubtitleRect()
                rect.w = Int32(width)
                rect.h = Int32(height)
                rect.nb_colors = 1
                rect.linesize.0 = Int32(width)
                rect.data.0 = indexBytes.baseAddress
                rect.data.1 = paletteBytes.baseAddress?.assumingMemoryBound(to: UInt8.self)
                return withUnsafeMutablePointer(to: &rect) { decoder.bitmap(from: $0) }
            }
        }
    }

    private static func mpeg2Decoder(width: Int32, height: Int32) throws -> SoftwareVideoDecoder {
        let parameters = try #require(avcodec_parameters_alloc())
        defer {
            var pointer: UnsafeMutablePointer<AVCodecParameters>? = parameters
            avcodec_parameters_free(&pointer)
        }
        parameters.pointee.codec_type = AVMEDIA_TYPE_VIDEO
        parameters.pointee.codec_id = AV_CODEC_ID_MPEG2VIDEO
        parameters.pointee.width = width
        parameters.pointee.height = height
        parameters.pointee.format = AV_PIX_FMT_YUV420P.rawValue
        return try SoftwareVideoDecoder(
            codecpar: parameters,
            timeBase: AVRational(num: 1, den: 90_000),
            frameRate: AVRational(num: 25, den: 1),
            recommendedPixelBufferAttributes: CVPixelBufferAttributes()
        )
    }

    private static func styledChunk(pts: Int64, duration: Int64, timeBase: AVRational) -> StyledSubtitleChunk? {
        guard let packet = av_packet_alloc() else { return nil }
        defer {
            var pointer: UnsafeMutablePointer<AVPacket>? = packet
            av_packet_free(&pointer)
        }
        guard av_new_packet(packet, 8) >= 0 else { return nil }
        packet.pointee.pts = pts
        packet.pointee.duration = duration
        return FFmpegDemuxer.styledChunk(packet, timeBase: timeBase)
    }
}
