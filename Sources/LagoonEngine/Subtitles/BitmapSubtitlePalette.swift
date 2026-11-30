import Foundation
import Libavcodec
import Libavutil

/// How a bitmap subtitle's palette is coded.
nonisolated enum BitmapSubtitlePalette: Equatable {
    /// As it is drawn: SDR discs, DVD and DVB subtitles.
    case display
    /// BT.2020 through the PQ curve, as a UHD disc codes the graphics of an
    /// HDR title.
    case pq

    /// PGS beside a PQ picture is PQ too: a disc's graphics plane is coded
    /// like its video. HLG titles and the other bitmap codecs are left alone.
    static func of(codec: AVCodecID, pictureTransfer: AVColorTransferCharacteristic?) -> BitmapSubtitlePalette {
        codec == AV_CODEC_ID_HDMV_PGS_SUBTITLE && pictureTransfer == AVCOL_TRC_SMPTE2084 ? .pq : .display
    }

    /// The colour to draw for a palette entry, packed ARGB in and out.
    func displayColor(_ argb: UInt32) -> UInt32 {
        switch self {
        case .display: argb
        case .pq: Self.displayColor(pq: argb)
        }
    }

    /// The white a host draws its own text in: BT.2408's reference for
    /// graphics in an HDR programme.
    static let graphicsWhiteNits = 203.0

    /// libavcodec's PGS decoder turns every entry into RGB with the BT.709
    /// matrix, whatever the title. On a PQ title white then sits near 60% and
    /// would draw as grey. This undoes that matrix, reads the entry as
    /// BT.2020 in PQ, and places its light against graphics white.
    private static func displayColor(pq argb: UInt32) -> UInt32 {
        let red = Double((argb >> 16) & 0xFF) / 255
        let green = Double((argb >> 8) & 0xFF) / 255
        let blue = Double(argb & 0xFF) / 255

        // Back to the disc's Y'CbCr, then to its own R'G'B'.
        let luma = 0.2126 * red + 0.7152 * green + 0.0722 * blue
        let cb = (blue - luma) / 1.8556
        let cr = (red - luma) / 1.5748
        let coded = (
            red: luma + 1.4746 * cr,
            green: luma - 0.16455312684366 * cb - 0.57135312684366 * cr,
            blue: luma + 1.8814 * cb
        )

        let wideRed = light(coded.red)
        let wideGreen = light(coded.green)
        let wideBlue = light(coded.blue)

        // BT.2020 primaries to BT.709's. A colour outside them loses what
        // they cannot show.
        var linear = (
            red: max(1.660491 * wideRed - 0.587641 * wideGreen - 0.072850 * wideBlue, 0),
            green: max(-0.124550 * wideRed + 1.132900 * wideGreen - 0.008349 * wideBlue, 0),
            blue: max(-0.018151 * wideRed - 0.100579 * wideGreen + 1.118730 * wideBlue, 0)
        )
        // Brighter than white keeps its hue: scaled as one, not clipped
        // channel by channel.
        let peak = max(linear.red, linear.green, linear.blue)
        if peak > 1 {
            linear = (linear.red / peak, linear.green / peak, linear.blue / peak)
        }

        return (argb & 0xFF00_0000)
            | UInt32(encoded(linear.red)) << 16
            | UInt32(encoded(linear.green)) << 8
            | UInt32(encoded(linear.blue))
    }

    /// A PQ code value as light, where 1 is graphics white (SMPTE ST 2084).
    private static func light(_ code: Double) -> Double {
        let power = pow(min(max(code, 0), 1), 1 / (2523.0 / 4096 * 128))
        let numerator = max(power - 3424.0 / 4096, 0)
        let denominator = 2413.0 / 4096 * 32 - 2392.0 / 4096 * 32 * power
        return 10_000 * pow(numerator / denominator, 1 / (2610.0 / 16384)) / graphicsWhiteNits
    }

    /// Light as an sRGB code value.
    private static func encoded(_ light: Double) -> UInt8 {
        let value = light <= 0.0031308 ? 12.92 * light : 1.055 * pow(light, 1 / 2.4) - 0.055
        return UInt8((min(max(value, 0), 1) * 255).rounded())
    }
}
