import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import LagoonEngine

/// G(13250,34500) B(7500,3000) R(34000,16000) WP(15635,16450) L(10000000,1)
/// and MaxCLL 1000, MaxFALL 400: what the fixtures were encoded with.
private let masteringDisplay = Data([
    0x33, 0xC2, 0x86, 0xC4, 0x1D, 0x4C, 0x0B, 0xB8, 0x84, 0xD0, 0x3E, 0x80,
    0x3D, 0x13, 0x40, 0x42, 0x00, 0x98, 0x96, 0x80, 0x00, 0x00, 0x00, 0x01,
])
private let contentLight = Data([0x03, 0xE8, 0x01, 0x90])

/// `HDRStaticMetadata` reads the mastering display and content light level
/// messages out of HEVC prefix SEI, in either framing and from an `hvcC`.
struct HDRStaticMetadataTests {
    /// A prefix SEI unit holding `messages`, with emulation prevention and
    /// the trailing bits, as an encoder writes it.
    private func sei(_ messages: [(type: Int, payload: Data)]) -> Data {
        var rbsp = Data()
        for message in messages {
            rbsp.append(UInt8(message.type))
            rbsp.append(UInt8(message.payload.count))
            rbsp.append(message.payload)
        }
        rbsp.append(0x80)
        var unit = Data([39 << 1, 0x01])
        var zeros = 0
        for byte in rbsp {
            if zeros >= 2, byte <= 3 {
                unit.append(0x03)
                zeros = 0
            }
            unit.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return unit
    }

    private func lengthPrefixed(_ units: [Data], lengthSize: Int = 4) -> Data {
        var data = Data()
        for unit in units {
            for shift in stride(from: (lengthSize - 1) * 8, through: 0, by: -8) {
                data.append(UInt8((unit.count >> shift) & 0xFF))
            }
            data.append(unit)
        }
        return data
    }

    private func startCoded(_ units: [Data]) -> Data {
        units.reduce(into: Data()) { $0.append(Data([0, 0, 0, 1]) + $1) }
    }

    private let slice = Data([19 << 1, 0x01, 0xAF, 0x12, 0x34])

    private func read(_ payload: Data, nalLengthSize: Int?) -> HDRStaticMetadata {
        payload.withUnsafeBytes { HDRStaticMetadata.read(hevcAccessUnit: $0, nalLengthSize: nalLengthSize) }
    }

    @Test func readsBothMessagesFromALengthPrefixedAccessUnit() {
        let unit = lengthPrefixed([sei([(137, masteringDisplay)]), sei([(144, contentLight)]), slice])
        let metadata = read(unit, nalLengthSize: 4)
        #expect(metadata.masteringDisplay == masteringDisplay)
        #expect(metadata.contentLight == contentLight)
        #expect(metadata.isComplete)
    }

    @Test func readsBothMessagesFromOneUnitWithStartCodes() {
        let metadata = read(startCoded([sei([(137, masteringDisplay), (144, contentLight)]), slice]), nalLengthSize: nil)
        #expect(metadata == HDRStaticMetadata(masteringDisplay: masteringDisplay, contentLight: contentLight))
    }

    /// The payload ends 00 00 00 01, which an encoder has to escape.
    @Test func theHelperEscapesAsAnEncoderDoes() {
        #expect(sei([(137, masteringDisplay)]).suffix(7) == Data([0x80, 0x00, 0x00, 0x03, 0x00, 0x01, 0x80]))
    }

    @Test func readsTheUnitsAnHvcCCarries() {
        var hvcC = Data(repeating: 0, count: 22)
        hvcC[0] = 1
        hvcC[21] = 0xFF
        let parameterSet = Data([33 << 1, 0x01, 0x42])
        let message = sei([(137, masteringDisplay), (144, contentLight)])
        hvcC.append(2)
        for (type, unit) in [(UInt8(33), parameterSet), (UInt8(39), message)] {
            hvcC.append(contentsOf: [type, 0, 1, UInt8(unit.count >> 8), UInt8(unit.count & 0xFF)])
            hvcC.append(unit)
        }
        #expect(HDRStaticMetadata.read(hvcC: hvcC)
            == HDRStaticMetadata(masteringDisplay: masteringDisplay, contentLight: contentLight))
        #expect(HDRStaticMetadata.read(hvcC: hvcC.prefix(40)) == HDRStaticMetadata())
    }

    /// Type 128 is coded as the byte the trailing bits are.
    @Test func aMessageOfType128IsNotTakenForTheEnd() {
        let unit = lengthPrefixed([sei([(128, Data([0x01, 0x02])), (144, contentLight)])])
        #expect(read(unit, nalLengthSize: 4).contentLight == contentLight)
    }

    @Test func aMessageOfAnotherSizeIsPassedOver() {
        let unit = lengthPrefixed([sei([(137, masteringDisplay.prefix(20)), (144, contentLight + Data([0]))])])
        #expect(read(unit, nalLengthSize: 4) == HDRStaticMetadata())
    }

    @Test func keepsTheFirstOfEachMessage() {
        let later = Data(repeating: 0x11, count: 4)
        let unit = lengthPrefixed([sei([(144, contentLight)]), sei([(144, later)])])
        #expect(read(unit, nalLengthSize: 4).contentLight == contentLight)
    }

    @Test func aMessageCutShortEndsTheWalkWithoutAValue() {
        var cut = sei([(137, masteringDisplay)])
        cut.removeLast(12)
        #expect(read(lengthPrefixed([cut]), nalLengthSize: 4) == HDRStaticMetadata())
        #expect(read(Data([0, 0, 0, 9, 39 << 1]), nalLengthSize: 4) == HDRStaticMetadata())
    }

    @Test func theContainersValuesComeFirst() {
        let declared = HDRStaticMetadata(masteringDisplay: masteringDisplay, contentLight: nil)
        let other = HDRStaticMetadata(masteringDisplay: Data(repeating: 9, count: 24), contentLight: contentLight)
        #expect(declared.filled(from: other)
            == HDRStaticMetadata(masteringDisplay: masteringDisplay, contentLight: contentLight))
    }
}

/// `sei-only.mkv` and `sei-only.ts`: twelve 64x64 frames of 10-bit BT.2020 PQ
/// HEVC and half a second of AAC. The mastering display and content light
/// level are in the key frame's SEI and nowhere else, as on a disc remux:
/// the `hvcC` holds only parameter sets and the container declares nothing.
/// x265 (`hdr10=1:repeat-headers=1:keyint=12:bframes=0:info=0`, the BT.2020 PQ
/// colorimetry, `master-display` and `max-cll`) to Annex B, then
/// `ffmpeg -framerate 24 -fflags +genpts -c copy
/// -bsf:v "setts=pts=N*1000/24/1000/TB:dts=N*1000/24/1000/TB"`.
@Suite("HDR10 static metadata from the bitstream")
struct HDRStaticMetadataDemuxTests {
    private struct Read: Equatable {
        let isVideo: Bool
        let milliseconds: Int64
    }

    private func open(_ name: String, _ ext: String) throws -> FFmpegDemuxer {
        let url = try #require(Bundle.module.url(
            forResource: name, withExtension: ext, subdirectory: "StaticHDRMetadata"
        ))
        let demuxer = FFmpegDemuxer(capabilities: PlaybackCapabilities(hardwareHEVC: false))
        try demuxer.open(url: url.path(percentEncoded: false), recommendedPixelBufferAttributes: CVPixelBufferAttributes())
        return demuxer
    }

    private func readAll(_ demuxer: FFmpegDemuxer) -> [Read] {
        var reads: [Read] = []
        for _ in 0..<200 {
            switch demuxer.readNext() {
            case .video(let buffer):
                reads.append(Read(isVideo: true, milliseconds: milliseconds(buffer)))
            case .audio(let buffers, _):
                reads.append(contentsOf: buffers.map { Read(isVideo: false, milliseconds: milliseconds($0)) })
            case .endOfFile, .failed:
                return reads
            default:
                continue
            }
        }
        return reads
    }

    private func milliseconds(_ buffer: CMSampleBuffer) -> Int64 {
        Int64((CMSampleBufferGetPresentationTimeStamp(buffer).seconds * 1000).rounded())
    }

    private func staticMetadata(_ demuxer: FFmpegDemuxer) throws -> HDRStaticMetadata {
        let description = try #require(demuxer.videoStream?.formatDescription)
        return HDRStaticMetadata(
            masteringDisplay: CMFormatDescriptionGetExtension(
                description, extensionKey: kCMFormatDescriptionExtension_MasteringDisplayColorVolume
            ) as? Data,
            contentLight: CMFormatDescriptionGetExtension(
                description, extensionKey: kCMFormatDescriptionExtension_ContentLightLevelInfo
            ) as? Data
        )
    }

    @Test func aRemuxOpensWithTheValuesItsKeyFrameCarries() throws {
        let demuxer = try open("sei-only", "mkv")
        defer { demuxer.close() }
        #expect(try staticMetadata(demuxer)
            == HDRStaticMetadata(masteringDisplay: masteringDisplay, contentLight: contentLight))
    }

    @Test func aTransportStreamOpensWithThemToo() throws {
        let demuxer = try open("sei-only", "ts")
        defer { demuxer.close() }
        #expect(try staticMetadata(demuxer)
            == HDRStaticMetadata(masteringDisplay: masteringDisplay, contentLight: contentLight))
    }

    /// The look inside the first access unit rewinds nothing, so what it read
    /// has to come back: every packet in the file, once and in order.
    @Test func thePacketsReadAheadReachTheDemuxLoopOnceAndInOrder() throws {
        let demuxer = try open("sei-only", "mkv")
        defer { demuxer.close() }
        let reads = readAll(demuxer)
        let video = reads.filter(\.isVideo).map(\.milliseconds)
        let audio = reads.filter { !$0.isVideo }.map(\.milliseconds)

        #expect(video == [0, 42, 83, 125, 167, 208, 250, 292, 333, 375, 417, 458])
        #expect(audio.count == 25)
        #expect(audio == audio.sorted())
        #expect(Set(audio).count == 25)
        // The file opens with the AAC priming frame, ahead of the key frame.
        #expect(reads.first == Read(isVideo: false, milliseconds: -21))
    }

    @Test func aSeekBeforeTheFirstReadDropsThePacketsReadAhead() throws {
        let demuxer = try open("sei-only", "mkv")
        defer { demuxer.close() }
        try demuxer.seek(toSeconds: 0)
        let video = readAll(demuxer).filter(\.isVideo).map(\.milliseconds)
        #expect(video.count == 12)
        #expect(video == video.sorted())
        #expect(Set(video).count == 12)
    }
}
