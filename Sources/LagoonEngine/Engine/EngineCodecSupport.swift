import Foundation
import Libavcodec

/// What this engine can decode, as data. `docs/codec-support.md` is rendered
/// from it.
///
/// The real decision lives in `FFmpegDemuxer.usesCompressedVideoPath` and
/// `SoftwareVideoDecoder.supports`, and tests pin this table against both.
/// Internal because entries carry `AVCodecID`, which stays out of the public API.
nonisolated enum EngineCodecSupport {
    enum VideoPath: String {
        /// Handed to AVFoundation compressed.
        case videoToolbox = "VideoToolbox"
        /// Decoded by libavcodec on the CPU.
        case software = "Software"
        /// VideoToolbox if it can make a session for the stream, else libavcodec.
        case either = "VideoToolbox, software fallback"
    }

    struct Video {
        let id: AVCodecID
        let name: String
        let path: VideoPath
        /// True when the software path takes this codec only interlaced or
        /// 10-bit.
        let softwareOnlyWhenInterlacedOrTenBit: Bool
        let note: String

        init(
            _ id: AVCodecID,
            _ name: String,
            _ path: VideoPath,
            softwareOnlyWhenInterlacedOrTenBit: Bool = false,
            note: String
        ) {
            self.id = id
            self.name = name
            self.path = path
            self.softwareOnlyWhenInterlacedOrTenBit = softwareOnlyWhenInterlacedOrTenBit
            self.note = note
        }
    }

    struct Audio {
        let name: String
        /// The CoreAudio format passed through, or nil when decoded to PCM.
        let native: String?
        let note: String
    }

    static let video: [Video] = [
        Video(AV_CODEC_ID_H264, "H.264", .either, softwareOnlyWhenInterlacedOrTenBit: true, note:
            "Progressive 8-bit H.264 is decoded ahead by VideoToolbox, and goes "
            + "to the renderer compressed only if no session can be made. "
            + "Interlaced H.264 decodes in software, because that is the only "
            + "path with a deinterlacer, and so does H.264 outside the hardware "
            + "profiles, 10-bit (High 10), 4:2:2 and 4:4:4, which no Apple "
            + "hardware decoder accepts."),
        Video(AV_CODEC_ID_HEVC, "HEVC", .videoToolbox, note:
            "Always compressed, interlaced included. There is no software "
            + "fallback, and a device without HEVC hardware fails the title "
            + "rather than decoding it on the CPU."),
        Video(AV_CODEC_ID_AV1, "AV1", .either, note:
            "VideoToolbox when the device can make a session for the stream, "
            + "and libdav1d when it cannot. Which one you get is decided by "
            + "trying, once, at open."),
        Video(AV_CODEC_ID_VP9, "VP9", .either, note:
            "VideoToolbox where the device decodes VP9 in hardware and the "
            + "stream is 4:2:0 (profiles 0 and 2), tried once at open, from "
            + "iOS 26.2 and tvOS 26.2. libavcodec everywhere else, and for "
            + "4:2:2 and 4:4:4."),
        Video(AV_CODEC_ID_VC1, "VC-1", .software, note:
            "Always software: Apple ships no VideoToolbox decoder for it."),
        Video(AV_CODEC_ID_WMV3, "WMV3", .software, note:
            "Always software: Apple ships no VideoToolbox decoder for it."),
        Video(AV_CODEC_ID_MPEG4, "MPEG-4 Part 2", .software, note:
            "Always software. The Xvid and DivX envelope."),
        Video(AV_CODEC_ID_MPEG2VIDEO, "MPEG-2", .software, note:
            "Always software, and deinterlaced when the frames say they are "
            + "interlaced."),
    ]

    static let audio: [Audio] = [
        Audio(name: "AAC", native: "kAudioFormatMPEG4AAC", note:
            "Passed through with the stream's own AudioSpecificConfig."),
        Audio(name: "AC-3", native: "kAudioFormatAC3", note:
            "Passed through, except alongside software-decoded video, where it "
            + "is decoded to PCM instead: the two together interrupted audio."),
        Audio(name: "E-AC-3", native: "kAudioFormatEnhancedAC3", note:
            "Passed through with a synthesized EC3SpecificBox."),
        Audio(name: "E-AC-3 with Atmos", native: "kAudioFormatEnhancedAC3", note:
            "Passed through whole, with the EC3SpecificBox flagging Atmos. A "
            + "device that decodes Atmos renders the objects, and any other "
            + "plays the 5.1 underneath."),
        Audio(name: "MP3", native: "kAudioFormatMPEGLayer3", note: "Passed through."),
        Audio(name: "Anything else", native: nil, note:
            "Decoded to linear PCM by the linked FFmpeg build, which is what "
            + "decides the real list — this engine keeps no allow-list. DTS, "
            + "TrueHD, FLAC, Opus and Vorbis reach the renderer this way. "
            + "TrueHD is never passed through, Atmos or not."),
    ]
}
