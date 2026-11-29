import AudioToolbox
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Libavcodec
import Libavutil
import Testing
@testable import LagoonEngine

/// Compressed-audio format descriptions, pinned byte for byte. E-AC-3 with
/// Atmos is described as AVFoundation describes it: `ec-3`, the stream's own
/// channel count, and the whole `dec3` box as the magic cookie. The box's
/// extension flag is what engages Atmos. A wrong bit plays as plain DD+ with
/// every counter healthy.
///
/// JOC detection is FFmpeg's: its E-AC-3 parser sets profile 30
/// (`AV_PROFILE_EAC3_DDP_ATMOS`) from the bitstream, never a track name.
@Suite("Audio format descriptions")
struct AudioFormatDescriptionTests {
    private let dec3BoxType = Array("dec3".utf8)

    @Test func eac3WithTheJOCProfileFlagsAtmosInTheBox() throws {
        let par = try codecParameters(codec: AV_CODEC_ID_EAC3, profile: 30, channels: 6, bitRate: 768_000)
        defer { free(par) }
        let (description, framesPerPacket) = try #require(SampleBufferFactory.audioFormatDescription(codecpar: par))
        let asbd = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee)
        #expect(asbd.mFormatID == kAudioFormatEnhancedAC3)
        #expect(asbd.mChannelsPerFrame == 6)
        #expect(asbd.mSampleRate == 48_000)
        #expect(asbd.mFramesPerPacket == 1_536)
        #expect(framesPerPacket == 1_536)
        // dec3 for 5.1 at 768 kbps, 48 kHz, one independent substream, with
        // flag_ec3_extension_type_a and 16 objects. The first five bytes match
        // FFmpeg's mp4 muxer for plain 5.1 768 kbps.
        let payload: [UInt8] = [0x18, 0x00, 0x20, 0x0F, 0x00, 0x01, 0x10]
        #expect(try dec3Atom(of: description) == Data(payload))
        // The cookie is the box itself, the bytes AVFoundation hands over for
        // the same track read from an MP4.
        #expect(try magicCookie(of: description) == Data([0x00, 0x00, 0x00, 0x0F] + dec3BoxType + payload))
    }

    @Test func eac3WithoutTheJOCProfileStaysPlainDDPlus() throws {
        let par = try codecParameters(codec: AV_CODEC_ID_EAC3, profile: 0, channels: 6, bitRate: 768_000)
        defer { free(par) }
        let (description, _) = try #require(SampleBufferFactory.audioFormatDescription(codecpar: par))
        let asbd = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee)
        #expect(asbd.mFormatID == kAudioFormatEnhancedAC3)
        #expect(asbd.mChannelsPerFrame == 6)
        // Same box without the extension: no JOC flag, no object count.
        let payload: [UInt8] = [0x18, 0x00, 0x20, 0x0F, 0x00]
        #expect(try dec3Atom(of: description) == Data(payload))
        #expect(try magicCookie(of: description) == Data([0x00, 0x00, 0x00, 0x0D] + dec3BoxType + payload))
    }

    @Test func sevenPointOneJOCCarriesTheDependentSubstream() throws {
        let par = try codecParameters(codec: AV_CODEC_ID_EAC3, profile: 30, channels: 8, bitRate: 1_536_000)
        defer { free(par) }
        let (description, _) = try #require(SampleBufferFactory.audioFormatDescription(codecpar: par))
        let asbd = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee)
        #expect(asbd.mFormatID == kAudioFormatEnhancedAC3)
        #expect(asbd.mChannelsPerFrame == 8)
        // num_dep_sub = 1 with the Lrs/Rrs location, then the JOC extension.
        #expect(try dec3Atom(of: description) == Data([0x30, 0x00, 0x20, 0x0F, 0x02, 0x02, 0x01, 0x10]))
    }

    /// CoreAudio takes the stream's shape from the cookie, and from the bare
    /// payload it reads nothing: one channel and no packet length, as with
    /// no cookie at all. That is how the Atmos flag used to go unseen.
    @Test func coreAudioReadsTheStreamsShapeFromTheCookie() throws {
        let par = try codecParameters(codec: AV_CODEC_ID_EAC3, profile: 30, channels: 6, bitRate: 768_000)
        defer { free(par) }
        let (description, _) = try #require(SampleBufferFactory.audioFormatDescription(codecpar: par))
        let cookie = try magicCookie(of: description)
        var read = AudioStreamBasicDescription()
        read.mFormatID = kAudioFormatEnhancedAC3
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = cookie.withUnsafeBytes {
            AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, UInt32(cookie.count), $0.baseAddress, &size, &read)
        }
        #expect(status == noErr)
        #expect(read.mChannelsPerFrame == 6)
        #expect(read.mFramesPerPacket == 1_536)
        #expect(read.mSampleRate == 48_000)
    }

    /// Only some devices decode Atmos, and one that cannot must still play
    /// the track. No Mac or simulator has the Atmos decoder, so this is that
    /// device: a description it cannot make a decoder for fails the renderer
    /// on the first packet.
    @Test func aDeviceWithoutTheAtmosDecoderCanDecodeAnAtmosTrack() throws {
        let par = try codecParameters(codec: AV_CODEC_ID_EAC3, profile: 30, channels: 6, bitRate: 768_000)
        defer { free(par) }
        let (description, _) = try #require(SampleBufferFactory.audioFormatDescription(codecpar: par))
        var source = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee)
        var pcm = AudioStreamBasicDescription(
            mSampleRate: source.mSampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4 * source.mChannelsPerFrame, mFramesPerPacket: 1,
            mBytesPerFrame: 4 * source.mChannelsPerFrame, mChannelsPerFrame: source.mChannelsPerFrame,
            mBitsPerChannel: 32, mReserved: 0
        )
        var converter: AudioConverterRef?
        let status = AudioConverterNew(&source, &pcm, &converter)
        if let converter { AudioConverterDispose(converter) }
        #expect(status == noErr)
    }

    /// Through the real demuxer: FFmpeg finds the Atmos flag in the frames
    /// themselves, and the track's cookie carries it.
    @Test func anAtmosTrackIsFlaggedFromItsOwnFrames() throws {
        let demuxer = FFmpegDemuxer()
        try demuxer.open(
            url: Self.atmosFixture().path(percentEncoded: false),
            recommendedPixelBufferAttributes: CVPixelBufferAttributes()
        )
        defer { demuxer.close() }
        let audio = try #require(demuxer.audioStreams.first)
        #expect(!demuxer.outputsDecodedAudio(streamIndex: audio.streamIndex))
        let description = try #require(audio.formatDescription)
        #expect(CMFormatDescriptionGetMediaSubType(description) == kAudioFormatEnhancedAC3)
        // 5.1 at 96 kbps, then the extension.
        #expect(try magicCookie(of: description)
            == Data([0x00, 0x00, 0x00, 0x0F] + dec3BoxType + [0x03, 0x00, 0x20, 0x0F, 0x00, 0x01, 0x10]))
    }

    /// The whole engine on that same device. Described as the Atmos-only
    /// format, the track failed the renderer on its first packet with an
    /// unsupported-format error under AVFoundation's -11800.
    @MainActor
    @Test func anAtmosTrackPlaysWithoutTheAtmosDecoder() async throws {
        SampleBufferPlayerEngine.mutesAudioForTesting = true
        let engine = SampleBufferPlayerEngine()
        var failure: String?
        engine.onError = { failure = $0.message }
        engine.prepare(url: try Self.atmosFixture(), startSeconds: 0, initialAudioOrdinal: nil)
        engine.attach(displayLayer: AVSampleBufferDisplayLayer())

        try await waitUntil { failure != nil || engine.audioRendererRecoveryCount > 0 || engine.timePosition > 2 }
        #expect(failure == nil)
        #expect(engine.audioOutputPathDiagnostic == "compressed")
        #expect(engine.audioRendererRecoveryCount == 0)
        await engine.shutdownAndRetire()
    }

    @Test func stereoEAC3HasNoLFEAndNoSurrounds() throws {
        let par = try codecParameters(codec: AV_CODEC_ID_EAC3, profile: 0, channels: 2, bitRate: 256_000)
        defer { free(par) }
        let (description, _) = try #require(SampleBufferFactory.audioFormatDescription(codecpar: par))
        let asbd = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee)
        #expect(asbd.mFormatID == kAudioFormatEnhancedAC3)
        #expect(asbd.mChannelsPerFrame == 2)
        #expect(try dec3Atom(of: description) == Data([0x08, 0x00, 0x20, 0x04, 0x00]))
    }

    @Test func ac3IsSelfDescribingAndTrueHDIsNotPassedThrough() throws {
        let ac3 = try codecParameters(codec: AV_CODEC_ID_AC3, profile: 0, channels: 6, bitRate: 640_000)
        defer { free(ac3) }
        let (description, _) = try #require(SampleBufferFactory.audioFormatDescription(codecpar: ac3))
        let asbd = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee)
        #expect(asbd.mFormatID == kAudioFormatAC3)
        #expect(asbd.mChannelsPerFrame == 6)
        #expect(CMFormatDescriptionGetExtension(
            description, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms
        ) == nil)

        // TrueHD has no renderer format: it decodes to LPCM, without objects,
        // so a switch to a JOC track changes the format entirely.
        let trueHD = try codecParameters(codec: AV_CODEC_ID_TRUEHD, profile: 30, channels: 8, bitRate: 0)
        defer { free(trueHD) }
        #expect(SampleBufferFactory.audioFormatDescription(codecpar: trueHD) == nil)
    }

    @Test func twoJOCTracksWithTheSameParametersDescribeTheSameFormat() throws {
        // Switching back to an equivalent track must compare equal, or the
        // renderer reconfigures for nothing.
        let first = try codecParameters(codec: AV_CODEC_ID_EAC3, profile: 30, channels: 6, bitRate: 768_000)
        let second = try codecParameters(codec: AV_CODEC_ID_EAC3, profile: 30, channels: 6, bitRate: 768_000)
        defer { free(first); free(second) }
        let a = try #require(SampleBufferFactory.audioFormatDescription(codecpar: first)).0
        let b = try #require(SampleBufferFactory.audioFormatDescription(codecpar: second)).0
        #expect(CMFormatDescriptionEqual(a, otherFormatDescription: b))
    }

    // MARK: - Helpers

    /// Five seconds of 5.1 E-AC-3 whose frames carry the Atmos flag and no
    /// objects. `docs/reference/codecs.md` says how it was made.
    private static func atmosFixture() throws -> URL {
        try #require(Bundle.module.url(forResource: "atmos-flagged", withExtension: "mkv", subdirectory: "EAC3"))
    }

    private func codecParameters(
        codec: AVCodecID, profile: Int32, channels: Int32, bitRate: Int64
    ) throws -> UnsafeMutablePointer<AVCodecParameters> {
        let par = try #require(avcodec_parameters_alloc())
        par.pointee.codec_type = AVMEDIA_TYPE_AUDIO
        par.pointee.codec_id = codec
        par.pointee.profile = profile
        par.pointee.sample_rate = 48_000
        par.pointee.bit_rate = bitRate
        par.pointee.frame_size = codec == AV_CODEC_ID_TRUEHD ? 40 : 1_536
        av_channel_layout_default(&par.pointee.ch_layout, channels)
        return par
    }

    private func free(_ par: UnsafeMutablePointer<AVCodecParameters>) {
        var pointer: UnsafeMutablePointer<AVCodecParameters>? = par
        avcodec_parameters_free(&pointer)
    }

    private func dec3Atom(of description: CMFormatDescription) throws -> Data {
        let atoms = try #require(CMFormatDescriptionGetExtension(
            description, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms
        ) as? [String: Data])
        return try #require(atoms["dec3"])
    }

    private func magicCookie(of description: CMFormatDescription) throws -> Data {
        var size = 0
        let cookie = try #require(CMAudioFormatDescriptionGetMagicCookie(description, sizeOut: &size))
        return Data(bytes: cookie, count: size)
    }
}
