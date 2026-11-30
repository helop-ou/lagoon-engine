import CoreGraphics
import CoreVideo
import Foundation
import Libavcodec
import Libavutil
import Testing
@testable import LagoonEngine

/// A UHD disc codes the subtitles of an HDR title like its picture, in
/// BT.2020 through the PQ curve. libavcodec hands every palette back as
/// BT.709 RGB, so drawn as they came, white subtitles were grey.
@Suite("Bitmap subtitle palette")
struct BitmapSubtitlePaletteTests {
    // MARK: - Which palette

    @Test func onlyPGSBesideAPQPictureIsReadAsPQ() {
        #expect(BitmapSubtitlePalette.of(codec: AV_CODEC_ID_HDMV_PGS_SUBTITLE, pictureTransfer: AVCOL_TRC_SMPTE2084) == .pq)
        #expect(BitmapSubtitlePalette.of(codec: AV_CODEC_ID_HDMV_PGS_SUBTITLE, pictureTransfer: AVCOL_TRC_BT709) == .display)
        #expect(BitmapSubtitlePalette.of(codec: AV_CODEC_ID_HDMV_PGS_SUBTITLE, pictureTransfer: AVCOL_TRC_ARIB_STD_B67) == .display)
        #expect(BitmapSubtitlePalette.of(codec: AV_CODEC_ID_HDMV_PGS_SUBTITLE, pictureTransfer: nil) == .display)
        #expect(BitmapSubtitlePalette.of(codec: AV_CODEC_ID_DVD_SUBTITLE, pictureTransfer: AVCOL_TRC_SMPTE2084) == .display)
        #expect(BitmapSubtitlePalette.of(codec: AV_CODEC_ID_DVB_SUBTITLE, pictureTransfer: AVCOL_TRC_SMPTE2084) == .display)
    }

    // MARK: - One entry

    @Test func aDisplayPaletteIsDrawnAsItComes() {
        for entry: UInt32 in [0xFFFF_FFFF, 0xFFA6_A6A6, 0x8012_3456, 0] {
            #expect(BitmapSubtitlePalette.display.displayColor(entry) == entry)
        }
    }

    /// PQ puts 203 nits at 58% of the range: 148 of 255 once libavcodec has
    /// stretched it to full range.
    @Test func graphicsWhiteInPQIsDrawnWhite() {
        let white = Self.channels(BitmapSubtitlePalette.pq.displayColor(0xFF94_9494))
        #expect(white.red >= 253 && white.red == white.green && white.green == white.blue)
        // Measured on two UHD discs: 148 and 159 of 235 on the disc, which
        // libavcodec hands back as 154 and 166.
        #expect(Self.channels(BitmapSubtitlePalette.pq.displayColor(0xFF9A_9A9A)).red == 255)
        #expect(Self.channels(BitmapSubtitlePalette.pq.displayColor(0xFFA6_A6A6)).red == 255)
        #expect(BitmapSubtitlePalette.pq.displayColor(0xFFFF_FFFF) == 0xFFFF_FFFF)
    }

    @Test func lightBelowWhiteKeepsItsShareOfIt() {
        // 100 nits is 51% in PQ and half of graphics white, which sRGB
        // writes as 188.
        let half = Self.channels(BitmapSubtitlePalette.pq.displayColor(0xFF82_8282))
        #expect(abs(Int(half.red) - 188) <= 3, "\(half.red)")
        #expect(half.red == half.green && half.green == half.blue)
        #expect(BitmapSubtitlePalette.pq.displayColor(0xFF00_0000) == 0xFF00_0000)
        // Brighter in, brighter out.
        var last = -1
        for code in stride(from: 0, through: 255, by: 5) {
            let grey = UInt32(code)
            let drawn = Int(Self.channels(BitmapSubtitlePalette.pq.displayColor(0xFF00_0000 | grey << 16 | grey << 8 | grey)).red)
            #expect(drawn >= last)
            last = drawn
        }
    }

    @Test func theAlphaOfAnEntryIsKept() {
        #expect(BitmapSubtitlePalette.pq.displayColor(0x6094_9494) >> 24 == 0x60)
        #expect(BitmapSubtitlePalette.pq.displayColor(0x0094_9494) >> 24 == 0)
    }

    /// A colour is read with BT.2020's matrix and primaries, and one brighter
    /// than white keeps its hue.
    @Test func aColourIsReadInTheDiscsOwnPrimaries() {
        // Yellow at 400 nits: both channels are over white. BT.2020's yellow
        // is a little redder than BT.709's, so green comes out just under.
        let yellow = Self.channels(BitmapSubtitlePalette.pq.displayColor(Self.asLibavcodecReturns(red: 0.65, green: 0.65, blue: 0)))
        #expect(yellow.red == 255 && yellow.green >= 244 && yellow.green < 255 && yellow.blue <= 12, "\(yellow)")
        // Orange: red over white, green half of it. Clipped channel by
        // channel the green would rise towards the red.
        let orange = Self.channels(BitmapSubtitlePalette.pq.displayColor(Self.asLibavcodecReturns(red: 0.65, green: 0.58, blue: 0)))
        #expect(orange.red == 255)
        #expect(orange.green > 150 && orange.green < 215, "\(orange)")
        // BT.2020's red is outside BT.709: it draws as the reddest there is.
        let red = Self.channels(BitmapSubtitlePalette.pq.displayColor(Self.asLibavcodecReturns(red: 0.58, green: 0, blue: 0)))
        #expect(red.red >= 253 && red.green <= 8 && red.blue <= 8, "\(red)")
    }

    // MARK: - Through the demuxer

    /// The fixture is the `LatePGS` subtitles with their palette rewritten
    /// the way a UHD disc codes it, white at 159, beside a picture tagged PQ.
    @Test func pgsBesideAPQPictureIsDrawnWithWhiteAtWhite() throws {
        let levels = try Self.opaqueGreys(fixture: "pq-pgs", directory: "HDRSubtitles")
        // 166 as libavcodec returns it.
        #expect(levels.max() == 255, "\(levels.sorted())")
    }

    @Test func pgsBesideAnSDRPictureIsLeftAsItIs() throws {
        let levels = try Self.opaqueGreys(fixture: "late-pgs", directory: "LatePGS")
        #expect(levels.max() == 255)
        // The palette's mid grey, 126 on the disc. Read as PQ it would be 181.
        #expect(levels.contains(128), "\(levels.sorted())")
    }

    // MARK: - Helpers

    private static func channels(_ argb: UInt32) -> (red: UInt8, green: UInt8, blue: UInt8) {
        (UInt8((argb >> 16) & 0xFF), UInt8((argb >> 8) & 0xFF), UInt8(argb & 0xFF))
    }

    /// A BT.2020 colour in PQ code values, as libavcodec's PGS decoder
    /// returns it: through BT.2020's matrix on the disc and BT.709's back.
    private static func asLibavcodecReturns(red: Double, green: Double, blue: Double) -> UInt32 {
        let luma = 0.2627 * red + 0.6780 * green + 0.0593 * blue
        let cb = (blue - luma) / 1.8814
        let cr = (red - luma) / 1.4746
        func byte(_ value: Double) -> UInt32 { UInt32((min(max(value, 0), 1) * 255).rounded()) }
        return 0xFF00_0000
            | byte(luma + 1.5748 * cr) << 16
            | byte(luma - 0.1873 * cb - 0.4681 * cr) << 8
            | byte(luma + 1.8556 * cb)
    }

    /// Every grey level among the opaque pixels of a fixture's subtitles.
    private static func opaqueGreys(fixture: String, directory: String) throws -> Set<UInt8> {
        let url = try #require(Bundle.module.url(forResource: fixture, withExtension: "mkv", subdirectory: directory))
        let demuxer = FFmpegDemuxer()
        defer { demuxer.close() }
        try demuxer.open(url: url.path(percentEncoded: false), recommendedPixelBufferAttributes: CVPixelBufferAttributes())
        let pgs = try #require(demuxer.subtitleStreams.first)
        demuxer.selectSubtitle(streamIndex: pgs.streamIndex)

        var levels: Set<UInt8> = []
        reading: for _ in 0..<5_000 {
            switch demuxer.readNext() {
            case .subtitle(let events, _):
                for case .cue(let cue) in events {
                    for image in cue.images {
                        let data = try #require(image.image.dataProvider?.data as Data?)
                        for offset in stride(from: 0, to: data.count, by: 4) where data[offset + 3] == 255 {
                            #expect(data[offset] == data[offset + 1] && data[offset + 1] == data[offset + 2])
                            levels.insert(data[offset])
                        }
                    }
                }
            case .endOfFile, .failed:
                break reading
            default:
                continue
            }
        }
        #expect(!levels.isEmpty)
        return levels
    }
}
