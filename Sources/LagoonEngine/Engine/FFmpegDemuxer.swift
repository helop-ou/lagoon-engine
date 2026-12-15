import CoreMedia
import CoreVideo
import Foundation
import Libavcodec
import Libavformat
import Libavutil

/// Where a container's timeline begins.
///
/// MPEG-TS can start anywhere, but everything above the demuxer expects
/// zero, so the origin is subtracted from every packet and added back onto
/// every seek.
nonisolated enum ContainerTimeline {
    /// AV_TIME_BASE, the unit `AVFormatContext.start_time` is expressed in.
    static let microsecondsPerSecond = 1_000_000.0

    /// How much to take off a stream's timestamps, in its own time base.
    /// Zero when a damaged start is beyond what that time base holds.
    static func startOffset(startTime: Int64, timeBase: AVRational) -> Int64 {
        guard startTime != Int64.min, startTime > 0,
              timeBase.den > 0, timeBase.num > 0 else { return 0 }
        let seconds = Double(startTime) / microsecondsPerSecond
        return Int64(exactly: (seconds * Double(timeBase.den) / Double(timeBase.num)).rounded()) ?? 0
    }

    /// Where a playlist opened at a later segment begins: its first packets
    /// are that segment's, so the segment's playlist time comes off.
    static func playlistStartTime(startTime: Int64, openedSegmentStart: Int64) -> Int64 {
        guard startTime != Int64.min, openedSegmentStart > 0 else { return startTime }
        return startTime - openedSegmentStart
    }
}

// FFmpeg's macros do not import, so their values are redefined here.
nonisolated private let avNoPTS = Int64.min // AV_NOPTS_VALUE
nonisolated private let avTimeBase = 1_000_000.0 // AV_TIME_BASE
nonisolated private let seekBackwardFlag: Int32 = 1 // AVSEEK_FLAG_BACKWARD
nonisolated private let keyPacketFlag: Int32 = 1 // AV_PKT_FLAG_KEY
nonisolated private let avErrorEOF: Int32 = -541_478_725 // AVERROR_EOF = -MKTAG('E','O','F',' ')
nonisolated private let customIOFlag: Int32 = 0x0080 // AVFMT_FLAG_CUSTOM_IO
nonisolated private let noFileFormatFlag: Int32 = 0x0001 // AVFMT_NOFILE
nonisolated private let avErrorExit: Int32 = -1_414_092_869 // AVERROR_EXIT
nonisolated private let indexKeyframeFlag: Int32 = 0x0001 // AVINDEX_KEYFRAME

nonisolated enum DemuxError: LocalizedError {
    /// `code` is the AVERROR where libavformat gave one, else 0.
    case openFailed(String, code: Int32 = 0)
    case seekFailed(String, code: Int32 = 0)
    case unsupportedVideo(String)

    var errorDescription: String? {
        switch self {
        case .openFailed(let detail, _): "The stream could not be opened (\(detail))."
        case .seekFailed(let detail, _): "The stream could not seek to that position (\(detail))."
        case .unsupportedVideo(let codec): "The Lagoon engine can't decode \(codec) yet."
        }
    }

    var diagnosticDetail: PlaybackFailureDetail {
        switch self {
        case .openFailed(_, let code):
            PlaybackFailureDetail(stage: .open, domain: "ffmpeg", code: code == 0 ? nil : Int(code))
        case .seekFailed(_, let code):
            PlaybackFailureDetail(stage: .seek, domain: "ffmpeg", code: code == 0 ? nil : Int(code))
        case .unsupportedVideo:
            PlaybackFailureDetail(stage: .decode, domain: "ffmpeg.unsupported")
        }
    }

    /// A remux may fix an open or seek failure.
    var cause: PlaybackEngineFailure.Cause {
        switch self {
        case .openFailed, .seekFailed: .delivery
        case .unsupportedVideo: .undecodable
        }
    }
}

/// Which passthrough-capable audio is decoded to LPCM here instead.
///
/// AC-3 alongside software-decoded video: passed through, it interrupted
/// audio and grew memory on tvOS.
///
/// AAC without a codec configuration (ADTS, as MPEG-TS carries it): CoreAudio
/// never plays it raw, and the clock stalls waiting on it with no error.
/// Decoded here, it also follows broadcast streams' mid-way switches between
/// stereo and 5.1, which a passthrough format fixed at open cannot.
nonisolated enum AudioDecodePolicy {
    static func requiresLocalPCM(codecID: AVCodecID, softwareVideoDecoded: Bool, hasCodecConfiguration: Bool = true) -> Bool {
        if codecID == AV_CODEC_ID_AAC, !hasCodecConfiguration { return true }
        return softwareVideoDecoded && codecID == AV_CODEC_ID_AC3
    }
}

nonisolated struct DemuxedStream {
    let streamIndex: Int32
    let codecName: String
    let language: String?
    let title: String?
    let channels: Int
    /// FFmpeg reported an Atmos profile (E-AC3 JOC or TrueHD Atmos).
    let isAtmos: Bool
    /// nil only for subtitle streams, which render as an overlay.
    let formatDescription: CMFormatDescription?
    /// Seconds, for audio packets that arrive without a duration.
    let fallbackPacketDuration: Double
    /// Video reorder depth from libavformat, zero when there is none.
    let videoReorderDepth: Int
}

// Confined to the demux queue except for interruption and the locked
// transport failure snapshots.
nonisolated final class FFmpegDemuxer {
    enum ReadResult {
        case video(CMSampleBuffer)
        /// A compressed access unit for the software decode stage.
        case videoPacket(SoftwareVideoPacket)
        case audio([CMSampleBuffer], streamIndex: Int32)
        case subtitle([SubtitleEvent], streamIndex: Int32)
        case skipped
        case endOfFile
        case failed(String)
    }

    private var formatContext: UnsafeMutablePointer<AVFormatContext>?
    private let capabilities: PlaybackCapabilities
    private var cachedIO: FFmpegCachedIO?
    private var transport: FFmpegNetworkTransport?
    /// Outlives `close()`, which a failed open calls before the engine asks.
    private let transportFailures = TransportFailureRecorder()

    var retryingTransportFailure: PlaybackTransportFailure? {
        isInterrupted ? nil : transportFailures.retryingFailure
    }

    /// What the network last answered a failed read with, since the last open.
    var lastTransportFailure: PlaybackTransportFailure? {
        transportFailures.lastFailure
    }
    /// How long a timestamp seek may read before a Matroska file without
    /// Cues is seeked from a cluster near the target instead. Internal for
    /// tests.
    var seekReadDeadline: Duration = .seconds(8)
    /// Bytes read per look for a cluster. ffmpeg and mkvmerge start one at
    /// least every 5 s or 5 MiB. Internal for tests.
    var clusterSearchWindow = 1 * 1_024 * 1_024
    /// Set once a seek ran out of time: later seeks start from a cluster.
    private var seeksFromClusters = false
    private var packet: UnsafeMutablePointer<AVPacket>?
    /// Packets `open` read to look inside the first video access unit, in
    /// order. The demux loop takes them before it reads on, so the look costs
    /// no seek back. A seek drops them.
    private var readAhead: [UnsafeMutablePointer<AVPacket>] = []
    private var videoStreamIndex: Int32 = -1
    private var videoTimeBase = AVRational(num: 1, den: 1)
    private var audioTimeBases: [Int32: AVRational] = [:]
    private var selectedAudioStreamIndex: Int32 = -1
    /// `-debug.disableAudio YES` opens with no audio, to isolate video's CPU
    /// cost in a trace. Diagnostic only.
    private static let audioDisabledForDiagnostics: Bool = {
        guard let value = SoftwareDecodeThreadPolicy.commandLineString(forKey: "debug.disableAudio") else {
            return false
        }
        return ["yes", "true", "1"].contains(value.lowercased())
    }()
    private var didDrainAudioAtEOF = false
    // Codecs CoreAudio can't take compressed are decoded to LPCM.
    private var audioDecoders: [Int32: AudioDecoder] = [:]
    private var subtitleDecoders: [Int32: SubtitleDecoder] = [:]
    /// ASS/SSA streams' script headers (styles and play resolution), by
    /// stream index, for libass.
    private(set) var styledSubtitleHeaders: [Int32: String] = [:]
    /// Fonts attached to the container, for styled subtitles that name them.
    private(set) var subtitleFonts: [SubtitleFontAttachment] = []
    /// Decodable text subtitle streams. Demuxed even while unselected, so
    /// the engine's `SubtitleBacklog` has their recent lines.
    private(set) var textSubtitleStreamIndices: Set<Int32> = []
    /// HLS subtitle renditions: listed, never read, even when chosen.
    /// libavformat fetches a rendition's segments inside the audio and video
    /// read, so one the server is slow to produce stalls playback.
    private(set) var unreadSubtitleStreamIndices: Set<Int32> = []
    private var passthroughTimelines: [Int32: PassthroughAudioTimeline] = [:]
    /// Every stream that can pass through, kept while shaping decodes it, so
    /// turning shaping off goes back to passthrough without a reopen.
    private var passthroughFormats: [Int32: CMFormatDescription] = [:]
    /// Applied to every audio decoder. While active, passthrough streams
    /// decode too. Survives `close`, so a reopen keeps it.
    private(set) var audioShaping = AudioShaping.off
    /// By stream index, and kept through `close`: an engine plays one title,
    /// so a reopen is the same programme.
    private var loudnessHistories: [Int32: LoudnessHistory] = [:]
    /// Fault injection for the regression suite: AAC described with its bare
    /// AudioSpecificConfig, which makes a real renderer fail or jam.
    var describesAACWithBareConfig = false
    /// Fault injection for the regression suite: a track asked to decode
    /// here gets no decoder and stays compressed.
    var refusesLocalAudioDecodingForTesting = false
    /// Streams decoded here because a renderer would not take them
    /// compressed.
    private(set) var locallyDecodedAudio: Set<Int32> = []
    /// Nil while not listening, or when the track has no decoder here.
    private(set) var speechDetector: SpeechDetector?
    private var listensForSpeech = false
    /// Internal for tests.
    var makeSpeechClassifier: SpeechClassifierFactory.Make = SpeechClassifierFactory.soundAnalysis
    // Removes Matroska's millisecond quantization from video PTS.
    private var videoTimeline: VideoFrameTimeline?
    // Rebuilds H.264 presentation order a container lost.
    private var presentationOrder: H264PresentationOrder<UnsafeMutablePointer<AVPacket>>?
    private var pictureOrderReader: H264PictureOrderReader?
    /// Video packets whose timestamp is settled, waiting to go out.
    private var settledVideoPackets: [UnsafeMutablePointer<AVPacket>] = []
    // Closed captions carried inside the video stream.
    private var closedCaptionCodec: ClosedCaptionExtractor.Codec?
    private var closedCaptionNALLengthSize: Int?
    private var closedCaptions: ClosedCaptionTrack?
    private var pendingCaptionEvents: [SubtitleEvent] = []
    // Every subtitle packet read this session.
    private var subtitlePackets = SubtitlePacketStore()
    private var selectedSubtitleStreamIndex: Int32 = -1
    /// The last packet a replay decoded, per stream, so the same packets read
    /// again after a seek are not shown twice.
    private var replayedThrough: [Int32: Int64] = [:]
    private var pendingSubtitleReplay: (events: [SubtitleEvent], streamIndex: Int32)?
    /// How far back a replay starts: past the start of a line still on screen.
    static let subtitleReplayLookback = 30.0
    /// Built here from the codec parameters, then taken by the engine, which
    /// runs it on its own queue. The demuxer never decodes video.
    private var softwareVideoDecoder: SoftwareVideoDecoder?
    private var softwareGridDescription: String?

    /// How Dolby Vision profile 7 is handled. Set before `open`.
    var dolbyVisionProfile7Mode: DolbyVisionProfile7Mode = .convert
    /// Where playback starts. Set before `open`: an HLS playlist then opens
    /// at the segment holding it, because a server may start its transcode
    /// at whichever segment is asked for first.
    var startSeconds: Double = 0
    /// What the network transport's session is built from. Set before
    /// `open`. Internal so a test can put a simulated server behind it.
    var transportSessionConfiguration: URLSessionConfiguration = .ephemeral
    /// Told each step of the open as it is reached, on the demux queue. Set
    /// before `open`.
    var onStartupStage: (@Sendable (PlaybackStartupTimeline.Stage) -> Void)?
    /// How far into the stream probing it read, or zero without a byte
    /// stream of its own (HLS).
    private(set) var probedBytes: Int64 = 0
    /// Armed by the open-time gate in `.convert` mode. Demux-queue use only.
    private var profile7Converter: DolbyVisionProfileConverter?
    /// Native profile 5 or 8: frames without an RPU get the previous one.
    private var rpuRepeater: DolbyVisionRPURepeater?
    /// Marks disposable frames droppable, which lets the renderer drop them
    /// visibly. Set before `open`.
    var markDroppableFrames = false
    /// Non-nil when a Dolby Vision rewrite is armed: profile 7, or the RPU
    /// repeat for 5 and 8. Demux queue only.
    private var videoNALLengthSize: Int?
    /// Set when video is start-code delimited (MPEG-TS).
    private var videoUsesStartCodes = false
    /// Lets a post-seek packet be checked as a decoder start point. Both nil
    /// for software-decoded video and unreadable codecs, which skip the check.
    private var videoRandomAccessCodec: VideoRandomAccessPoint.Codec?
    private var videoPayloadNALLengthSize: Int?
    /// Where a seek left the video stream. Demux-queue use only.
    private var postSeekVideoFilter: PostSeekVideoFilter = .idle
    /// Per stream, the container origin to subtract from its timestamps.
    private var streamStartOffsets: [Int32: Int64] = [:]
    // Strip mode's stats: written on the demux queue, read by the HUD.
    // Convert mode reports the converter's own instead.
    private let stripStatsLock = NSLock()
    nonisolated(unsafe) private var stripStats: DolbyVisionRewriteStats?

    /// Native profile 5 or 8 frames given the previous RPU, or nil when the
    /// stream is not one.
    var dolbyVisionRepeatedRPUs: Int? {
        rpuRepeater?.repeatedCount
    }

    /// This playback's profile 7 rewrite, or nil when none is armed.
    var dolbyVisionRewriteStats: DolbyVisionRewriteStats? {
        if let profile7Converter {
            return profile7Converter.stats
        }
        stripStatsLock.lock()
        defer { stripStatsLock.unlock() }
        return stripStats
    }

    /// Audio packets `PassthroughAudioTimeline` rejected as overlapping, the
    /// only place this loss is visible. A worst overlap under one packet is a
    /// boundary repeat. Far above that, a real jump is being muted.
    var audioPacketDropStats: (packets: Int, worstOverlapSeconds: Double, packetSeconds: Double)? {
        audioDropLock.lock()
        defer { audioDropLock.unlock() }
        guard audioDroppedPackets > 0 else { return nil }
        return (audioDroppedPackets, worstAudioOverlapSeconds, droppedAudioPacketSeconds)
    }

    private let audioDropLock = NSLock()
    nonisolated(unsafe) private var audioDroppedPackets = 0
    nonisolated(unsafe) private var worstAudioOverlapSeconds: Double = 0
    nonisolated(unsafe) private var droppedAudioPacketSeconds: Double = 0

    private(set) var videoStream: DemuxedStream?
    private(set) var audioStreams: [DemuxedStream] = []
    private(set) var subtitleStreams: [DemuxedStream] = []
    private(set) var durationSeconds: Double = 0
    /// Best-guess frame rate for display matching, 0 when unknown.
    private(set) var videoFrameRate: Double = 0
    /// Pictures a second as the renderer receives them: the field rate when
    /// the software decoder deinterlaces at field rate.
    private(set) var outputFrameRate: Double = 0
    /// The pts grid in force, for the HUD (demux queue only).
    var videoGridDescription: String? {
        softwareGridDescription ?? videoTimeline?.gridDescription
    }
    /// Whether video goes to libavcodec rather than an Apple decoder. Stored,
    /// because the decoder is handed away.
    private(set) var outputsDecodedVideo = false

    /// For a reopen after VideoToolbox refused AV1. Call before `open`.
    func disableVideoToolboxAV1() {
        routesAV1ToVideoToolbox = false
    }

    private var routesAV1ToVideoToolbox = true

    /// For a reopen after VideoToolbox refused VP9. Call before `open`.
    func disableVideoToolboxVP9() {
        routesVP9ToVideoToolbox = false
    }

    private var routesVP9ToVideoToolbox = true

    /// Hands the software decoder to the caller, once.
    func takeSoftwareVideoDecoder() -> SoftwareVideoDecoder? {
        defer { softwareVideoDecoder = nil }
        return softwareVideoDecoder
    }

    /// Wall time in `av_read_frame` and packets read, since the last seek.
    var ioProfile: (readSeconds: Double, packets: Int, elapsedSeconds: Double) {
        ioLock.withLock {
            (ioReadSeconds, ioPackets, ioStartedAt.map { ioLastReadAt - $0 } ?? 0)
        }
    }

    private let ioLock = NSLock()
    nonisolated(unsafe) private var ioReadSeconds: Double = 0
    nonisolated(unsafe) private var ioPackets = 0
    nonisolated(unsafe) private var ioStartedAt: Double?
    nonisolated(unsafe) private var ioLastReadAt: Double = 0

    public init(capabilities: PlaybackCapabilities = .current) {
        self.capabilities = capabilities
    }

    /// Whether a stream goes to VideoToolbox compressed or is decoded in
    /// software. AV1 is settled per stream at session creation, and so is
    /// VP9 where the device decodes it in hardware.
    ///
    /// Interlaced H.264 goes to software, the only path with a deinterlacer,
    /// since VideoToolbox would comb on motion. So does H.264 outside the
    /// hardware's profiles, 10-bit, 4:2:2 or 4:4:4, which no Apple hardware
    /// decoder accepts, and VP9 outside 4:2:0. HEVC has no software route.
    static func usesCompressedVideoPath(
        codecID: AVCodecID,
        capabilities: PlaybackCapabilities,
        interlaced: Bool = false,
        outsideHardwareProfile: Bool = false
    ) -> Bool {
        switch codecID {
        case AV_CODEC_ID_H264:
            !interlaced && !outsideHardwareProfile
        case AV_CODEC_ID_HEVC:
            true
        case AV_CODEC_ID_AV1:
            capabilities.decodesAV1WithVideoToolbox
        case AV_CODEC_ID_VP9:
            capabilities.hardwareVP9 && !outsideHardwareProfile
        default:
            false
        }
    }

    /// Whether a field order is interlaced. Unknown counts as progressive,
    /// so H.264 is not taken off hardware for nothing.
    static func isInterlaced(fieldOrder: AVFieldOrder) -> Bool {
        switch fieldOrder {
        case AV_FIELD_TT, AV_FIELD_BB, AV_FIELD_TB, AV_FIELD_BT:
            true
        default:
            false
        }
    }

    /// Whether an H.264 stream is 10-bit, read from the probed SPS rather
    /// than a container label, which may say nothing. Unknown counts as 8-bit.
    static func isHighBitDepthH264(
        profile: Int32,
        pixelFormat: AVPixelFormat,
        bitsPerRawSample: Int32
    ) -> Bool {
        if pixelFormat == AV_PIX_FMT_YUV420P10LE { return true }
        if bitsPerRawSample > 8 { return true }
        return profile == h264High10Profile || profile == h264High10IntraProfile
    }

    static func isHighBitDepthH264(_ codecpar: UnsafePointer<AVCodecParameters>) -> Bool {
        codecpar.pointee.codec_id == AV_CODEC_ID_H264 && isHighBitDepthH264(
            profile: codecpar.pointee.profile,
            pixelFormat: AVPixelFormat(rawValue: codecpar.pointee.format),
            bitsPerRawSample: codecpar.pointee.bits_per_raw_sample
        )
    }

    /// Whether an H.264 stream is 4:2:2 or 4:4:4, which VideoToolbox does not
    /// decode on Apple TV or iPhone: the pixel format, else the profile.
    static func isExtendedChromaH264(profile: Int32, pixelFormat: AVPixelFormat) -> Bool {
        if let layout = SoftwareVideoDecoder.gpuSourceLayout(pixelFormat), layout.chromaShiftY == 0 { return true }
        return h264ExtendedChromaProfiles.contains(profile & ~h264IntraFlag)
    }

    static func isExtendedChromaH264(_ codecpar: UnsafePointer<AVCodecParameters>) -> Bool {
        codecpar.pointee.codec_id == AV_CODEC_ID_H264 && isExtendedChromaH264(
            profile: codecpar.pointee.profile,
            pixelFormat: AVPixelFormat(rawValue: codecpar.pointee.format)
        )
    }

    /// AV_PROFILE_H264_HIGH_422, HIGH_444, HIGH_444_PREDICTIVE and CAVLC_444.
    private static let h264ExtendedChromaProfiles: Set<Int32> = [122, 144, 244, 44]
    private static let h264IntraFlag: Int32 = 2048

    /// AV_PROFILE_H264_HIGH_10 and its intra variant, which Swift does not
    /// import.
    private static let h264High10Profile: Int32 = 110
    private static let h264High10IntraProfile: Int32 = 110 | 2048

    /// The script header of an ASS or SSA stream: its codec private data.
    static func styledSubtitleHeader(_ codecpar: UnsafePointer<AVCodecParameters>) -> String? {
        let codec = codecpar.pointee.codec_id
        guard codec == AV_CODEC_ID_ASS || codec == AV_CODEC_ID_SSA,
              let bytes = codecpar.pointee.extradata,
              codecpar.pointee.extradata_size > 0 else { return nil }
        let header = String(
            decoding: UnsafeBufferPointer(start: bytes, count: Int(codecpar.pointee.extradata_size)),
            as: UTF8.self
        )
        return header.contains("[Script Info]") ? header : nil
    }

    /// Bytes the attached fonts may add up to. Each is held here, in FFmpeg's
    /// extradata and in every libass library made from them. A font past the
    /// budget is skipped, and a script naming it falls back to CoreText.
    static let subtitleFontBudget = 64 << 20

    static func fits(_ font: SubtitleFontAttachment, besides kept: [SubtitleFontAttachment]) -> Bool {
        kept.reduce(font.data.count) { $0 + $1.data.count } <= subtitleFontBudget
    }

    /// A font attachment, recognised by MIME type or file extension.
    private static func fontAttachment(_ stream: UnsafeMutablePointer<AVStream>) -> SubtitleFontAttachment? {
        guard let par = stream.pointee.codecpar,
              let bytes = par.pointee.extradata,
              par.pointee.extradata_size > 0 else { return nil }
        let name = metadata(stream, key: "filename") ?? "attachment"
        let isFont = par.pointee.codec_id == AV_CODEC_ID_TTF
            || par.pointee.codec_id == AV_CODEC_ID_OTF
            || fontCodec(name: name, mime: metadata(stream, key: "mimetype")) != nil
        guard isFont else { return nil }
        return SubtitleFontAttachment(
            name: name,
            data: Data(bytes: bytes, count: Int(par.pointee.extradata_size))
        )
    }

    /// A Matroska ASS block as libass takes it: the event line, with its
    /// start and duration in milliseconds. Nil when a damaged stamp puts
    /// either beyond what a millisecond count holds.
    static func styledChunk(
        _ packet: UnsafePointer<AVPacket>,
        timeBase: AVRational?
    ) -> StyledSubtitleChunk? {
        guard let timeBase, timeBase.den > 0,
              let data = packet.pointee.data, packet.pointee.size > 0,
              packet.pointee.pts != avNoPTS else { return nil }
        let millisecondsPerTick = 1000 * Double(timeBase.num) / Double(timeBase.den)
        guard let start = Int64(exactly: (Double(packet.pointee.pts) * millisecondsPerTick).rounded()),
              let duration = Int64(exactly: (Double(max(packet.pointee.duration, 0)) * millisecondsPerTick).rounded()),
              !start.addingReportingOverflow(duration).overflow else { return nil }
        return StyledSubtitleChunk(
            data: Data(bytes: data, count: Int(packet.pointee.size)),
            startMilliseconds: start,
            durationMilliseconds: duration
        )
    }

    /// Rates a display can match. A header that rounds one of these to the
    /// millisecond is corrected back to it.
    private static let standardFrameRates: [AVRational] = [
        AVRational(num: 24_000, den: 1001), AVRational(num: 24, den: 1),
        AVRational(num: 25, den: 1), AVRational(num: 30_000, den: 1001),
        AVRational(num: 30, den: 1), AVRational(num: 48_000, den: 1001),
        AVRational(num: 48, den: 1), AVRational(num: 50, den: 1),
        AVRational(num: 60_000, den: 1001), AVRational(num: 60, den: 1),
    ]

    /// The rate to snap timestamps to and ask the display for.
    ///
    /// Some Matroska muxers round the default frame duration to the
    /// millisecond, declaring 23.976 fps as 42 ms (23.81 fps). The display
    /// refuses that mode and the frame grid drifts off the real stamps. When
    /// a standard rate rounds to that duration on a 1 ms time base, and
    /// mkvmerge's frame count and duration statistics agree with it, the
    /// standard rate wins. Without the statistics, 23.976 and 24 look the
    /// same, so the guess stands.
    static func correctedFrameRate(
        guessed: AVRational,
        timeBase: AVRational,
        frameCountTag: String?,
        durationTag: String?
    ) -> AVRational {
        guard guessed.num > 0, guessed.den > 0,
              timeBase.num == 1, timeBase.den == 1000 else { return guessed }
        let declaredMilliseconds = 1000 * Double(guessed.den) / Double(guessed.num)
        guard abs(declaredMilliseconds - declaredMilliseconds.rounded()) < 1e-9,
              let frameCount = frameCountTag.flatMap({ Double($0) }), frameCount > 0,
              let duration = durationTag.flatMap(Self.seconds(statisticsDuration:)), duration > 0 else {
            return guessed
        }
        let measured = frameCount / duration
        // 23.976 and 24 differ by 0.1%: the tolerance must stay under half that.
        let match = standardFrameRates
            .map { (rate: $0, fps: Double($0.num) / Double($0.den)) }
            .filter { (1000 / $0.fps).rounded() == declaredMilliseconds.rounded() }
            .filter { abs(measured - $0.fps) / $0.fps < 0.0004 }
            .min { abs(measured - $0.fps) < abs(measured - $1.fps) }
        return match?.rate ?? guessed
    }

    /// Seconds in a Matroska statistics `DURATION` tag, `HH:MM:SS.nnnnnnnnn`.
    static func seconds(statisticsDuration tag: String) -> Double? {
        let parts = tag.split(separator: ":")
        guard parts.count == 3,
              let hours = Double(parts[0]),
              let minutes = Double(parts[1]),
              let seconds = Double(parts[2]) else { return nil }
        return hours * 3600 + minutes * 60 + seconds
    }

    func outputsDecodedAudio(streamIndex: Int32) -> Bool {
        audioDecoders[streamIndex] != nil
    }

    // Set at shutdown, polled by FFmpeg's interrupt callback inside blocked
    // I/O, so a wedged open or read cannot hang teardown.
    private let interruptLock = NSLock()
    nonisolated(unsafe) private var interruptedFlag = false

    var isInterrupted: Bool {
        interruptLock.lock()
        defer { interruptLock.unlock() }
        return interruptedFlag
    }

    func interrupt() {
        interruptLock.lock()
        interruptedFlag = true
        interruptLock.unlock()
    }

    func open(
        url: String,
        cacheSession: PlaybackCacheSession? = nil,
        disc: DiscPlaybackRequest? = nil,
        recommendedPixelBufferAttributes: CVPixelBufferAttributes,
        authorization: MediaRequestAuthorization? = nil
    ) throws {
        close()
        transportFailures.reset()
        let onStartupStage = onStartupStage
        transportFailures.onFirstServedRead(onStartupStage.map { report in { @Sendable in report(.firstByte) } })
        formatContext = avformat_alloc_context()
        guard let allocated = formatContext else {
            throw DemuxError.openFailed("out of memory")
        }
        var completedOpen = false
        defer {
            // One cleanup path for every throw. avformat_open_input updates
            // this pointer and frees it on failure.
            if !completedOpen { close() }
        }
        installTransport(on: allocated, cacheSession: cacheSession, authorization: authorization)
        try attachByteSource(to: allocated, cacheSession: cacheSession, disc: disc)
        let ctx = try openInput(url: url)

        if ctx.pointee.duration > 0 {
            durationSeconds = Double(ctx.pointee.duration) / avTimeBase
        }
        recordStreamStartOffsets(ctx)

        let bestVideo = av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        guard bestVideo >= 0, let stream = ctx.pointee.streams[Int(bestVideo)] else {
            throw DemuxError.openFailed("no video stream")
        }
        let programStreams = hlsProgramStreams(ctx, containing: bestVideo)
        try configureVideoStream(
            ctx,
            stream: stream,
            index: bestVideo,
            recommendedPixelBufferAttributes: recommendedPixelBufferAttributes
        )
        configureOtherStreams(
            ctx,
            bestVideo: bestVideo,
            programStreams: programStreams,
            isHLS: ctx.pointee.iformat.map { String(cString: $0.pointee.name) == "hls" } ?? false
        )

        guard let packet = av_packet_alloc() else {
            throw DemuxError.openFailed("out of memory")
        }
        self.packet = packet
        completedOpen = true
    }

    private func installTransport(
        on allocated: UnsafeMutablePointer<AVFormatContext>,
        cacheSession: PlaybackCacheSession?,
        authorization: MediaRequestAuthorization?
    ) {
        allocated.pointee.interrupt_callback = AVIOInterruptCB(
            callback: { opaque in
                guard let opaque else { return 0 }
                return Unmanaged<FFmpegDemuxer>.fromOpaque(opaque).takeUnretainedValue().isInterrupted ? 1 : 0
            },
            opaque: Unmanaged.passUnretained(self).toOpaque()
        )
        // Every http(s) open, including HLS children, goes through this
        // transport: libavformat has no network stack. With a custom `pb`
        // below, the root never calls io_open.
        let transport = FFmpegNetworkTransport(
            isInterrupted: { [weak self] in self?.isInterrupted ?? true },
            hlsCache: cacheSession?.hlsScope,
            sessionConfiguration: transportSessionConfiguration,
            authorization: authorization,
            failures: transportFailures
        )
        self.transport = transport
        transport.install(on: allocated)
    }

    private func attachByteSource(
        to allocated: UnsafeMutablePointer<AVFormatContext>,
        cacheSession: PlaybackCacheSession?,
        disc: DiscPlaybackRequest?
    ) throws {
        if let disc, let cacheScope = cacheSession?.directScope {
            do {
                let volume = try UDFVolume(
                    source: PlaybackCacheDiscSource(source: cacheScope, failures: transportFailures),
                    budget: DiscReadBudget(isCancelled: { [weak self] in self?.isInterrupted ?? true })
                )
                let title = try DiscTitle.mainTitle(
                    in: volume,
                    runtimeSeconds: disc.runtimeSeconds
                )
                let cachedIO = try FFmpegCachedIO(
                    source: DiscImageStream(source: cacheScope, map: title.stream),
                    failures: transportFailures
                )
                allocated.pointee.pb = cachedIO.context
                allocated.pointee.flags |= customIOFlag
                self.cachedIO = cachedIO
            } catch let error as DiscImageError {
                throw DemuxError.openFailed(error.errorDescription ?? "unreadable disc image")
            }
        } else if let cacheScope = cacheSession?.directScope {
            let cachedIO = try FFmpegCachedIO(source: cacheScope, failures: transportFailures)
            allocated.pointee.pb = cachedIO.context
            allocated.pointee.flags |= customIOFlag
            self.cachedIO = cachedIO
        }
    }

    private func openInput(url: String) throws -> UnsafeMutablePointer<AVFormatContext> {
        // Without FFmpeg's HTTP protocol, persistent HLS connections leak one
        // AVIOContext per segment. Off, hls.c closes each via io_close2.
        var options: OpaquePointer?
        av_dict_set(&options, "http_persistent", "0", 0)
        if startSeconds > 0 {
            av_dict_set(&options, "vod_start_time", String(format: "%.3f", startSeconds), 0)
        }
        defer { av_dict_free(&options) }

        var status = avformat_open_input(&formatContext, url, nil, &options)
        guard status >= 0, let ctx = formatContext else {
            #if DEBUG
            print("FFmpegDemuxer open failed \(status) for \(url)")
            #endif
            throw DemuxError.openFailed(Self.errorText(status), code: status)
        }
        onStartupStage?(.containerOpened)
        sizeBitmapSubtitlesFromVideo(ctx)
        nameAttachmentCodecs(ctx)
        sizeAttachedPictures(ctx)
        status = avformat_find_stream_info(ctx, nil)
        guard status >= 0 else {
            throw DemuxError.openFailed(Self.errorText(status), code: status)
        }
        probedBytes = ctx.pointee.pb.map { max(avio_seek($0, 0, SEEK_CUR), 0) } ?? 0
        onStartupStage?(.streamsProbed)
        return ctx
    }

    /// The stream probe holds a PGS track open until it knows the track's
    /// size, which only a subtitle's own segments carry, and reads up to its
    /// limit (5 MB or 5 s) to find one. PGS is drawn on the video's plane, so
    /// the video's size is the answer it would find.
    private func sizeBitmapSubtitlesFromVideo(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        let parameters = (0..<Int(ctx.pointee.nb_streams)).compactMap { ctx.pointee.streams[$0]?.pointee.codecpar }
        guard let video = parameters.first(where: {
            $0.pointee.codec_type == AVMEDIA_TYPE_VIDEO && $0.pointee.width > 0 && $0.pointee.height > 0
        }) else { return }
        for subtitle in parameters where subtitle.pointee.codec_id == AV_CODEC_ID_HDMV_PGS_SUBTITLE
            && subtitle.pointee.width == 0 {
            subtitle.pointee.width = video.pointee.width
            subtitle.pointee.height = video.pointee.height
        }
    }

    /// The stream probe also waits on a stream with no codec, and an
    /// attachment never gets one later: libavformat names it from its MIME
    /// type while the header is read, or not at all. It knows three font
    /// types, and MKVToolNix writes `font/ttf` and `font/otf`. Nothing here
    /// decodes an attachment, so naming one costs nothing.
    private func nameAttachmentCodecs(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        for index in 0..<Int(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[index], let par = stream.pointee.codecpar,
                  par.pointee.codec_type == AVMEDIA_TYPE_ATTACHMENT,
                  par.pointee.codec_id == AV_CODEC_ID_NONE else { continue }
            par.pointee.codec_id = Self.fontCodec(
                name: Self.metadata(stream, key: "filename"),
                mime: Self.metadata(stream, key: "mimetype")
            ) ?? AV_CODEC_ID_BIN_DATA
        }
    }

    /// Cover art is a video stream of one picture, and the probe waits for
    /// its size as for any video. It decodes the picture to learn it, so one
    /// that does not decode holds every start to the limit. Nothing here
    /// shows cover art, so any size will do.
    private func sizeAttachedPictures(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        for index in 0..<Int(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[index], let par = stream.pointee.codecpar,
                  stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC != 0,
                  par.pointee.codec_type == AVMEDIA_TYPE_VIDEO,
                  par.pointee.width == 0 else { continue }
            par.pointee.width = 1
            par.pointee.height = 1
            if par.pointee.format == AV_PIX_FMT_NONE.rawValue {
                par.pointee.format = AV_PIX_FMT_YUVJ420P.rawValue
            }
        }
    }

    /// The codec of a font attachment libavformat left unnamed, or nil for
    /// one that is not a font.
    static func fontCodec(name: String?, mime: String?) -> AVCodecID? {
        let name = name?.lowercased() ?? ""
        let mime = mime?.lowercased() ?? ""
        if mime.contains("otf") || mime.contains("opentype") || name.hasSuffix(".otf") || name.hasSuffix(".otc") {
            return AV_CODEC_ID_OTF
        }
        if mime.contains("font") || mime.contains("truetype") || name.hasSuffix(".ttf") || name.hasSuffix(".ttc") {
            return AV_CODEC_ID_TTF
        }
        return nil
    }

    private func recordStreamStartOffsets(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        // Use the format's origin, not each stream's, to keep the offsets
        // between streams: a late-starting audio track is content, not clock.
        var openedSegmentStart: Int64 = 0
        _ = av_opt_get_int(ctx, "vod_start_offset", AV_OPT_SEARCH_CHILDREN, &openedSegmentStart)
        let startTime = ContainerTimeline.playlistStartTime(
            startTime: ctx.pointee.start_time,
            openedSegmentStart: openedSegmentStart
        )
        for index in 0..<Int(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[index] else { continue }
            let offset = ContainerTimeline.startOffset(
                startTime: startTime,
                timeBase: stream.pointee.time_base
            )
            if offset != 0 {
                streamStartOffsets[stream.pointee.index] = offset
            }
        }
    }

    /// The stream indexes of the program holding the chosen video, or empty
    /// when no program does.
    private func hlsProgramStreams(
        _ ctx: UnsafeMutablePointer<AVFormatContext>,
        containing bestVideo: Int32
    ) -> Set<Int32> {
        // In an HLS master each variant is a program. Keep only the chosen
        // video's program, or other variants duplicate the track list and
        // keep downloading.
        var programStreams: Set<Int32> = []
        for programIndex in 0..<Int(ctx.pointee.nb_programs) {
            guard let program = ctx.pointee.programs[programIndex] else { continue }
            let members = (0..<Int(program.pointee.nb_stream_indexes)).map {
                Int32(program.pointee.stream_index[$0])
            }
            if members.contains(bestVideo) {
                programStreams = Set(members)
                break
            }
        }
        return programStreams
    }

    private func configureVideoStream(
        _ ctx: UnsafeMutablePointer<AVFormatContext>,
        stream: UnsafeMutablePointer<AVStream>,
        index bestVideo: Int32,
        recommendedPixelBufferAttributes: CVPixelBufferAttributes
    ) throws {
        let videoPar = stream.pointee.codecpar!
        videoStreamIndex = bestVideo
        videoTimeBase = stream.pointee.time_base
        let guessedRate = Self.correctedFrameRate(
            guessed: av_guess_frame_rate(ctx, stream, nil),
            timeBase: stream.pointee.time_base,
            frameCountTag: Self.metadata(stream, key: "NUMBER_OF_FRAMES")
                ?? Self.metadata(stream, key: "NUMBER_OF_FRAMES-eng"),
            durationTag: Self.metadata(stream, key: "DURATION")
                ?? Self.metadata(stream, key: "DURATION-eng")
        )
        if guessedRate.num > 0, guessedRate.den > 0 {
            videoFrameRate = Double(guessedRate.num) / Double(guessedRate.den)
            outputFrameRate = videoFrameRate
        }
        let videoIsInterlaced = Self.isInterlaced(fieldOrder: videoPar.pointee.field_order)
        let videoNeedsSoftwareH264 = Self.isHighBitDepthH264(videoPar) || Self.isExtendedChromaH264(videoPar)
        let vp9Record = VP9ConfigurationRecord(codecpar: videoPar, frameRate: videoFrameRate)
        let videoNeedsSoftwareVP9 = videoPar.pointee.codec_id == AV_CODEC_ID_VP9 && vp9Record?.is420 != true
        let usesCompressedVideo = Self.usesCompressedVideoPath(
            codecID: videoPar.pointee.codec_id,
            capabilities: capabilities,
            interlaced: videoIsInterlaced,
            outsideHardwareProfile: videoNeedsSoftwareH264 || videoNeedsSoftwareVP9
        ) && (videoPar.pointee.codec_id != AV_CODEC_ID_AV1 || routesAV1ToVideoToolbox)
            && (videoPar.pointee.codec_id != AV_CODEC_ID_VP9 || routesVP9ToVideoToolbox)
        // Catch missing or Annex B parameter sets before building the
        // description: it builds either way and only the decoder refuses,
        // looking like "no hardware decoder".
        let annexBParameterSets = usesCompressedVideo
            ? annexBParameterSets(codecpar: videoPar)
            : nil
        videoUsesStartCodes = annexBParameterSets != nil
        let harvestedParameterSets = usesCompressedVideo && annexBParameterSets == nil
            ? harvestedHEVCParameterSets(ctx: ctx, streamIndex: bestVideo, codecpar: videoPar)
            : nil
        // Converted start-code streams always carry four-byte lengths.
        let filterNALLengthSize: Int? = videoUsesStartCodes
            ? Int(AnnexBStream.nalUnitHeaderLength)
            : videoPar.pointee.extradata.flatMap { extradata in
                videoPar.pointee.extradata_size > 0
                    ? HEVCNALUnitRewriter.nalLengthSize(
                        hvcc: Data(bytes: extradata, count: Int(videoPar.pointee.extradata_size))
                    )
                    : nil
            }
        let firstRPU = videoUsesStartCodes
            ? nil
            : firstDolbyVisionRPU(
                ctx: ctx,
                streamIndex: bestVideo,
                codecpar: videoPar,
                lengthSize: filterNALLengthSize
            )
        let dolbyVisionOverride = configureDolbyVisionRewrite(
            videoPar: videoPar,
            filterNALLengthSize: filterNALLengthSize,
            firstRPU: firstRPU
        )
        // Last of the looks at the bitstream: the ones above rewind, and
        // this one leaves its packets for the demux loop.
        let bitstreamMetadata = usesCompressedVideo
            ? bitstreamStaticMetadata(
                ctx: ctx,
                streamIndex: bestVideo,
                codecpar: videoPar,
                lengthSize: videoUsesStartCodes ? nil : filterNALLengthSize
            )
            : HDRStaticMetadata()
        var videoDescription: CMFormatDescription? = if usesCompressedVideo {
            SampleBufferFactory.videoFormatDescription(
                codecpar: videoPar,
                parameterSets: annexBParameterSets ?? harvestedParameterSets.map {
                    SampleBufferFactory.BitstreamParameterSets(
                        sets: $0,
                        nalUnitHeaderLength: Int32(
                            videoPar.pointee.extradata.flatMap { extradata in
                                HEVCNALUnitRewriter.nalLengthSize(
                                    hvcc: Data(
                                        bytes: extradata,
                                        count: Int(videoPar.pointee.extradata_size)
                                    )
                                )
                            } ?? 4
                        )
                    )
                },
                dolbyVisionOverride: dolbyVisionOverride,
                firstRPUProfile: firstRPU?.profile,
                bitstreamMetadata: bitstreamMetadata,
                frameRate: videoFrameRate
            )
        } else {
            nil
        }
        if videoDescription == nil,
           SoftwareVideoDecoder.supports(
               codecID: videoPar.pointee.codec_id,
               interlaced: videoIsInterlaced,
               outsideHardwareProfile: videoNeedsSoftwareH264
           ) {
            let decoder = try SoftwareVideoDecoder(
                codecpar: videoPar,
                timeBase: videoTimeBase,
                frameRate: guessedRate,
                recommendedPixelBufferAttributes: recommendedPixelBufferAttributes
            )
            softwareVideoDecoder = decoder
            softwareGridDescription = decoder.gridDescription
            outputsDecodedVideo = true
            if decoder.outputsFieldRate {
                outputFrameRate = videoFrameRate * 2
            }
            videoDescription = decoder.formatDescription
        }
        guard let videoDescription else {
            throw DemuxError.unsupportedVideo(String(cString: avcodec_get_name(videoPar.pointee.codec_id)))
        }
        if !outputsDecodedVideo {
            configureVideoRandomAccess(videoPar: videoPar, guessedRate: guessedRate)
        }
        // MPEG-TS and HLS carry their own presentation timestamps.
        if videoPar.pointee.video_delay > 0,
           !videoUsesStartCodes,
           Self.isMatroska(ctx) || Self.isMP4(ctx),
           let reader = H264PictureOrderReader(codecpar: videoPar) {
            pictureOrderReader = reader
            presentationOrder = H264PresentationOrder(depth: min(Int(videoPar.pointee.video_delay), 16))
        }
        configureClosedCaptions(videoPar: videoPar)
        videoStream = DemuxedStream(
            streamIndex: bestVideo,
            codecName: String(cString: avcodec_get_name(videoPar.pointee.codec_id)),
            language: Self.metadata(stream, key: "language"),
            title: Self.metadata(stream, key: "title"),
            channels: 0,
            isAtmos: false,
            formatDescription: videoDescription,
            fallbackPacketDuration: 0,
            videoReorderDepth: Int(videoPar.pointee.video_delay)
        )
    }

    /// Sets up the profile 7 converter or the RPU repeater when the stream
    /// needs one. Returns the record that overrides the description's Dolby
    /// Vision configuration, if any.
    private func configureDolbyVisionRewrite(
        videoPar: UnsafeMutablePointer<AVCodecParameters>,
        filterNALLengthSize: Int?,
        firstRPU: DolbyVisionRecordPolicy.FirstRPU?
    ) -> AVDOVIDecoderConfigurationRecord? {
        var dolbyVisionOverride: AVDOVIDecoderConfigurationRecord?
        if videoPar.pointee.codec_id == AV_CODEC_ID_HEVC,
           let dovi = SampleBufferFactory.doviConfiguration(codecpar: videoPar),
           dovi.dv_profile == 7,
           let lengthSize = filterNALLengthSize {
            videoNALLengthSize = lengthSize
            switch dolbyVisionProfile7Mode {
            case .convert:
                profile7Converter = DolbyVisionProfileConverter(record: dovi)
                dolbyVisionOverride = profile7Converter?.synthesizedRecord
            case .stripToHDR10:
                stripStatsLock.lock()
                stripStats = DolbyVisionRewriteStats(mode: .stripToHDR10)
                stripStatsLock.unlock()
            }
        } else if videoPar.pointee.codec_id == AV_CODEC_ID_HEVC,
                  dolbyVisionProfile7Mode == .convert,
                  let dovi = SampleBufferFactory.doviConfiguration(codecpar: videoPar),
                  DolbyVisionRecordPolicy.convertsProfile7RPUs(
                      container: dovi,
                      stream: DolbyVisionRecordPolicy.Stream(codecpar: videoPar, frameRate: videoFrameRate),
                      firstRPU: firstRPU
                  ),
                  let lengthSize = filterNALLengthSize,
                  let converter = DolbyVisionProfileConverter(profile8RecordOverProfile7RPUs: dovi) {
            videoNALLengthSize = lengthSize
            profile7Converter = converter
            dolbyVisionOverride = converter.synthesizedRecord
        } else if videoPar.pointee.codec_id == AV_CODEC_ID_HEVC,
                  let dovi = SampleBufferFactory.signalledDolbyVision(
                      codecpar: videoPar,
                      firstRPUProfile: firstRPU?.profile,
                      frameRate: videoFrameRate
                  ),
                  DolbyVisionRPURepeater.applies(toProfile: dovi.dv_profile),
                  dovi.rpu_present_flag != 0,
                  let lengthSize = filterNALLengthSize {
            videoNALLengthSize = lengthSize
            rpuRepeater = DolbyVisionRPURepeater()
        }
        return dolbyVisionOverride
    }

    private func configureClosedCaptions(videoPar: UnsafeMutablePointer<AVCodecParameters>) {
        closedCaptions = nil
        pendingCaptionEvents.removeAll()
        let extradata = videoPar.pointee.extradata.flatMap { bytes in
            videoPar.pointee.extradata_size > 0
                ? Data(bytes: bytes, count: Int(videoPar.pointee.extradata_size)) : nil
        }
        switch videoPar.pointee.codec_id {
        case AV_CODEC_ID_H264:
            closedCaptionCodec = .h264
            closedCaptionNALLengthSize = extradata.flatMap { $0.count >= 7 && $0[0] == 1 ? Int($0[4] & 0x03) + 1 : nil }
        case AV_CODEC_ID_HEVC:
            closedCaptionCodec = .hevc
            closedCaptionNALLengthSize = extradata.flatMap { HEVCNALUnitRewriter.nalLengthSize(hvcc: $0) }
        case AV_CODEC_ID_MPEG2VIDEO:
            closedCaptionCodec = .mpeg2
            closedCaptionNALLengthSize = nil
        default:
            closedCaptionCodec = nil
        }
    }

    /// Reads one video packet's captions, before either decode path takes it.
    private func readClosedCaptions(_ packet: UnsafeMutablePointer<AVPacket>) {
        guard let codec = closedCaptionCodec, let data = packet.pointee.data, packet.pointee.size > 0,
              let pts = Self.presentationTimestamp(packet) else { return }
        let payload = UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size))
        let captions = ClosedCaptionExtractor.captions(
            in: payload,
            codec: codec,
            nalLengthSize: ClosedCaptionExtractor.framedLengthSize(of: payload, declared: closedCaptionNALLengthSize)
        )
        guard !captions.isEmpty else { return }
        if closedCaptions == nil {
            let depth = Int(formatContext?.pointee.streams[Int(videoStreamIndex)]?.pointee.codecpar.pointee.video_delay ?? 0)
            closedCaptions = ClosedCaptionTrack(timeBase: videoTimeBase, depth: depth + 1)
        }
        pendingCaptionEvents += closedCaptions?.add(captions, pts: pts) ?? []
    }

    private func configureVideoRandomAccess(
        videoPar: UnsafeMutablePointer<AVCodecParameters>,
        guessedRate: AVRational
    ) {
        videoTimeline = VideoFrameTimeline(
            frameRateNum: guessedRate.num,
            frameRateDen: guessedRate.den
        )
        // The only length-prefixed NAL codecs on the compressed path.
        switch videoPar.pointee.codec_id {
        case AV_CODEC_ID_H264: videoRandomAccessCodec = .h264
        case AV_CODEC_ID_HEVC: videoRandomAccessCodec = .hevc
        default: videoRandomAccessCodec = nil
        }
        if let codec = videoRandomAccessCodec {
            // Converted start-code payloads carry four-byte lengths.
            videoPayloadNALLengthSize = videoUsesStartCodes
                ? Int(AnnexBStream.nalUnitHeaderLength)
                : videoPar.pointee.extradata.flatMap { extradata in
                    videoPar.pointee.extradata_size > 0
                        ? VideoRandomAccessPoint.nalLengthSize(
                            configurationRecord: Data(
                                bytes: extradata,
                                count: Int(videoPar.pointee.extradata_size)
                            ),
                            codec: codec
                        )
                        : nil
                }
        }
    }

    private func configureOtherStreams(
        _ ctx: UnsafeMutablePointer<AVFormatContext>,
        bestVideo: Int32,
        programStreams: Set<Int32>,
        isHLS: Bool
    ) {
        let pictureTransfer = bestVideo >= 0
            ? ctx.pointee.streams[Int(bestVideo)]?.pointee.codecpar?.pointee.color_trc
            : nil
        for index in 0..<Int(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[index], let par = stream.pointee.codecpar else { continue }
            if !programStreams.isEmpty, !programStreams.contains(Int32(index)) {
                stream.pointee.discard = AVDISCARD_ALL
                continue
            }
            switch par.pointee.codec_type {
            case AVMEDIA_TYPE_AUDIO:
                configureAudioStream(stream, par: par, index: index)
            case AVMEDIA_TYPE_SUBTITLE:
                configureSubtitleStream(
                    stream,
                    par: par,
                    index: index,
                    isHLS: isHLS,
                    pictureTransfer: pictureTransfer
                )
            case AVMEDIA_TYPE_VIDEO:
                if Int32(index) != bestVideo {
                    stream.pointee.discard = AVDISCARD_ALL
                }
            case AVMEDIA_TYPE_ATTACHMENT:
                // Matroska delivers each attachment whole in the stream's
                // extradata while the header is read.
                stream.pointee.discard = AVDISCARD_ALL
                if let font = Self.fontAttachment(stream), Self.fits(font, besides: subtitleFonts) {
                    subtitleFonts.append(font)
                }
            default:
                stream.pointee.discard = AVDISCARD_ALL
            }
        }
    }

    private func configureAudioStream(
        _ stream: UnsafeMutablePointer<AVStream>,
        par: UnsafeMutablePointer<AVCodecParameters>,
        index: Int
    ) {
        var description: CMFormatDescription?
        var fallbackDuration: Double = 0
        if Self.audioDisabledForDiagnostics {
            stream.pointee.discard = AVDISCARD_ALL
            return
        }
        let requiresLocalPCM = AudioDecodePolicy.requiresLocalPCM(
            codecID: par.pointee.codec_id,
            softwareVideoDecoded: outputsDecodedVideo,
            hasCodecConfiguration: par.pointee.extradata != nil && par.pointee.extradata_size > 0
        )
        if !requiresLocalPCM,
           let (passthrough, framesPerPacket) = SampleBufferFactory.audioFormatDescription(
               codecpar: par,
               bareAACConfig: describesAACWithBareConfig
           ) {
            description = passthrough
            fallbackDuration = Double(framesPerPacket) / Double(max(par.pointee.sample_rate, 1))
            passthroughFormats[Int32(index)] = passthrough
            passthroughTimelines[Int32(index)] = PassthroughAudioTimeline(
                sampleRate: par.pointee.sample_rate,
                framesPerPacket: framesPerPacket
            )
        }
        if description == nil || audioShaping.isActive,
           let decoder = makeAudioDecoder(par, stream: stream, index: Int32(index)) {
            description = decoder.formatDescription
            audioDecoders[Int32(index)] = decoder
        }
        guard let description else {
            stream.pointee.discard = AVDISCARD_ALL
            return
        }
        audioTimeBases[Int32(index)] = stream.pointee.time_base
        audioStreams.append(DemuxedStream(
            streamIndex: Int32(index),
            codecName: String(cString: avcodec_get_name(par.pointee.codec_id)),
            language: Self.metadata(stream, key: "language"),
            title: Self.metadata(stream, key: "title"),
            channels: Int(par.pointee.ch_layout.nb_channels),
            // AV_PROFILE_EAC3_DDP_ATMOS and AV_PROFILE_TRUEHD_ATMOS
            // share the value 30.
            isAtmos: (par.pointee.codec_id == AV_CODEC_ID_EAC3 || par.pointee.codec_id == AV_CODEC_ID_TRUEHD)
                && par.pointee.profile == 30,
            formatDescription: description,
            fallbackPacketDuration: fallbackDuration,
            videoReorderDepth: 0
        ))
    }

    private func configureSubtitleStream(
        _ stream: UnsafeMutablePointer<AVStream>,
        par: UnsafeMutablePointer<AVCodecParameters>,
        index: Int,
        isHLS: Bool,
        pictureTransfer: AVColorTransferCharacteristic?
    ) {
        // List every subtitle stream, decodable or not, so per-type
        // ordinals match the host's stream list. Every decodable one is read,
        // selected or not, so its packets are stored.
        stream.pointee.discard = AVDISCARD_ALL
        // In an HLS input a WebVTT stream is a rendition with its own playlist.
        if isHLS, par.pointee.codec_id == AV_CODEC_ID_WEBVTT {
            unreadSubtitleStreamIndices.insert(Int32(index))
        } else if let decoder = SubtitleDecoder(
            codecpar: par,
            timeBase: stream.pointee.time_base,
            palette: BitmapSubtitlePalette.of(codec: par.pointee.codec_id, pictureTransfer: pictureTransfer)
        ) {
            subtitleDecoders[Int32(index)] = decoder
            stream.pointee.discard = AVDISCARD_DEFAULT
            if Self.isTextSubtitle(par.pointee.codec_id) {
                textSubtitleStreamIndices.insert(Int32(index))
            }
        }
        if let header = Self.styledSubtitleHeader(par) {
            styledSubtitleHeaders[Int32(index)] = header
        }
        subtitleStreams.append(DemuxedStream(
            streamIndex: Int32(index),
            codecName: String(cString: avcodec_get_name(par.pointee.codec_id)),
            language: Self.metadata(stream, key: "language"),
            title: Self.metadata(stream, key: "title"),
            channels: 0,
            isAtmos: false,
            formatDescription: nil,
            fallbackPacketDuration: 0,
            videoReorderDepth: 0
        ))
    }

    /// Rebuilds every audio decoder for the new shaping, and moves streams
    /// that can pass through between passthrough and decoding. Takes effect
    /// from the next packet, so the engine seeks to apply it.
    func setAudioShaping(_ shaping: AudioShaping) {
        guard shaping != audioShaping else { return }
        audioShaping = shaping
        rebuildAudioDecoders()
    }

    /// Decodes these streams to LPCM whatever shaping says, for a track an
    /// audio renderer would not take compressed. Like shaping, it takes
    /// effect from the next packet, so the engine seeks to apply it.
    func setLocallyDecodedAudio(_ streams: Set<Int32>) {
        guard streams != locallyDecodedAudio else { return }
        locallyDecodedAudio = streams
        rebuildAudioDecoders()
    }

    private func rebuildAudioDecoders() {
        guard let ctx = formatContext else { return }
        for audio in audioStreams {
            let index = audio.streamIndex
            guard let stream = ctx.pointee.streams[Int(index)], let par = stream.pointee.codecpar else { continue }
            let refused = refusesLocalAudioDecodingForTesting && !audioShaping.isActive
            if passthroughFormats[index] != nil, !audioShaping.isActive, !locallyDecodedAudio.contains(index) || refused {
                audioDecoders[index] = nil
                passthroughTimelines[index]?.reset()
            } else if let decoder = makeAudioDecoder(par, stream: stream, index: index) {
                audioDecoders[index] = decoder
            }
        }
    }

    private func makeAudioDecoder(
        _ parameters: UnsafeMutablePointer<AVCodecParameters>,
        stream: UnsafeMutablePointer<AVStream>,
        index: Int32
    ) -> AudioDecoder? {
        var history: LoudnessHistory?
        if audioShaping.loudnessTarget != nil {
            history = loudnessHistories[index] ?? LoudnessHistory()
            loudnessHistories[index] = history
        }
        return AudioDecoder(
            codecpar: parameters,
            timeBase: stream.pointee.time_base,
            shaping: audioShaping,
            loudness: history
        )
    }

    /// Demuxes only the chosen audio stream: libavformat discards the rest.
    func selectAudio(streamIndex: Int32?) {
        guard let ctx = formatContext else { return }
        let previous = selectedAudioStreamIndex
        selectedAudioStreamIndex = streamIndex ?? -1
        for stream in audioStreams {
            ctx.pointee.streams[Int(stream.streamIndex)]?.pointee.discard =
                stream.streamIndex == streamIndex ? AVDISCARD_DEFAULT : AVDISCARD_ALL
        }
        // A reopen selects the same stream again, from a new context.
        if selectedAudioStreamIndex != previous || (listensForSpeech && speechDetector == nil) {
            rebuildSpeechDetector()
        }
    }

    /// Takes effect from the next packet read.
    func setListensForSpeech(_ listens: Bool) {
        guard listens != listensForSpeech else { return }
        listensForSpeech = listens
        rebuildSpeechDetector()
    }

    private func rebuildSpeechDetector() {
        speechDetector?.stop()
        speechDetector = nil
        guard listensForSpeech, selectedAudioStreamIndex >= 0, let ctx = formatContext,
              let stream = ctx.pointee.streams[Int(selectedAudioStreamIndex)],
              let parameters = stream.pointee.codecpar else { return }
        speechDetector = SpeechDetector(
            codecpar: parameters,
            timeBase: stream.pointee.time_base,
            makeClassifier: makeSpeechClassifier
        )
    }

    /// Discards video during background audio-only playback.
    func setVideoDiscarded(_ discarded: Bool) {
        guard let ctx = formatContext, let videoStream else { return }
        ctx.pointee.streams[Int(videoStream.streamIndex)]?.pointee.discard =
            discarded ? AVDISCARD_ALL : AVDISCARD_DEFAULT
    }

    /// Nil when subtitles are off or external. Text streams are read whatever
    /// is selected. A bitmap stream chosen at `seconds` returns its stored
    /// events from a little before it, so the line on screen shows without a
    /// re-demux. A text stream's recent lines come from the engine's backlog.
    @discardableResult
    func selectSubtitle(streamIndex: Int32?, at seconds: Double? = nil) -> [SubtitleEvent] {
        guard let ctx = formatContext else { return [] }
        selectedSubtitleStreamIndex = streamIndex ?? -1
        for stream in subtitleStreams {
            let read = !unreadSubtitleStreamIndices.contains(stream.streamIndex)
                && (stream.streamIndex == streamIndex || subtitleDecoders[stream.streamIndex] != nil)
            ctx.pointee.streams[Int(stream.streamIndex)]?.pointee.discard = read ? AVDISCARD_DEFAULT : AVDISCARD_ALL
        }
        guard let streamIndex, let seconds, !textSubtitleStreamIndices.contains(streamIndex) else { return [] }
        return replaySubtitles(streamIndex: streamIndex, from: seconds, through: nil)
    }

    /// Decodes a stream's stored packets from `subtitleReplayLookback` before
    /// `seconds` to `through` (seconds, or everything read), from a clean
    /// decoder.
    private func replaySubtitles(streamIndex: Int32, from seconds: Double, through: Double?) -> [SubtitleEvent] {
        guard let decoder = subtitleDecoders[streamIndex],
              let timeBase = formatContext?.pointee.streams[Int(streamIndex)]?.pointee.time_base,
              timeBase.num > 0, timeBase.den > 0 else { return [] }
        let ticks = { (seconds: Double) in Int64(seconds * Double(timeBase.den) / Double(timeBase.num)) }
        let lower = ticks(seconds - Self.subtitleReplayLookback)
        let upper = through.map(ticks) ?? .max
        let packets = subtitlePackets.packets(for: streamIndex, in: lower...max(lower, upper))
        decoder.flush()
        guard let last = packets.last, let replay = av_packet_alloc() else { return [] }
        var owned: UnsafeMutablePointer<AVPacket>? = replay
        defer { av_packet_free(&owned) }
        var events: [SubtitleEvent] = []
        for stored in packets {
            guard av_new_packet(replay, Int32(stored.data.count)) >= 0 else { break }
            stored.data.copyBytes(to: replay.pointee.data, count: stored.data.count)
            replay.pointee.pts = stored.pts
            replay.pointee.dts = replay.pointee.pts
            replay.pointee.duration = stored.duration
            events += subtitleEvents(decoder: decoder, packet: replay, streamIndex: streamIndex)
            av_packet_unref(replay)
        }
        replayedThrough[streamIndex] = last.pts
        return events
    }

    /// A codec whose events are text, not bitmaps: SubRip, ASS, WebVTT,
    /// mov_text and the like.
    static func isTextSubtitle(_ codec: AVCodecID) -> Bool {
        guard let descriptor = avcodec_descriptor_get(codec) else { return false }
        return descriptor.pointee.props & AV_CODEC_PROP_TEXT_SUB != 0
    }

    /// Packets to read looking for in-band parameter sets. They open the first
    /// video access unit, so this only covers interleaved audio before it.
    private static let parameterSetProbeLimit = 64

    /// Parameter sets from a start-code delimited record (MPEG-TS), or nil
    /// for length-prefixed containers.
    private func annexBParameterSets(
        codecpar: UnsafeMutablePointer<AVCodecParameters>
    ) -> SampleBufferFactory.BitstreamParameterSets? {
        let codec: AnnexBStream.Codec
        switch codecpar.pointee.codec_id {
        case AV_CODEC_ID_HEVC: codec = .hevc
        case AV_CODEC_ID_H264: codec = .h264
        default: return nil
        }
        guard let extradata = codecpar.pointee.extradata,
              codecpar.pointee.extradata_size > 0 else { return nil }
        let record = Data(bytes: extradata, count: Int(codecpar.pointee.extradata_size))
        guard AnnexBStream.usesStartCodes(record),
              let sets = AnnexBStream.parameterSets(inAnnexB: record, codec: codec) else {
            return nil
        }
        return SampleBufferFactory.BitstreamParameterSets(
            sets: sets,
            nalUnitHeaderLength: AnnexBStream.nalUnitHeaderLength
        )
    }

    /// VPS, SPS and PPS read from the bitstream, for an HEVC track whose
    /// `hvcC` declares none. Rewinds afterwards, since the demux loop has not
    /// started. nil (no reads) for a complete `hvcC`.
    private func harvestedHEVCParameterSets(
        ctx: UnsafeMutablePointer<AVFormatContext>,
        streamIndex: Int32,
        codecpar: UnsafeMutablePointer<AVCodecParameters>
    ) -> [Data]? {
        guard codecpar.pointee.codec_id == AV_CODEC_ID_HEVC,
              let extradata = codecpar.pointee.extradata,
              codecpar.pointee.extradata_size > 0 else { return nil }
        let hvcc = Data(bytes: extradata, count: Int(codecpar.pointee.extradata_size))
        guard !SampleBufferFactory.hevcExtradataCarriesParameterSets(hvcc),
              // The header's length size is valid even with no arrays.
              let lengthSize = HEVCNALUnitRewriter.nalLengthSize(hvcc: hvcc),
              let probe = av_packet_alloc() else { return nil }
        var owned: UnsafeMutablePointer<AVPacket>? = probe
        defer { av_packet_free(&owned) }

        var sets: [UInt8: Data] = [:]
        var packetsRead = 0
        while packetsRead < Self.parameterSetProbeLimit, sets.count < 3 {
            guard av_read_frame(ctx, probe) >= 0 else { break }
            packetsRead += 1
            if probe.pointee.stream_index == streamIndex, let data = probe.pointee.data {
                Self.collectParameterSets(
                    from: UnsafeRawBufferPointer(start: data, count: Int(probe.pointee.size)),
                    lengthSize: lengthSize,
                    into: &sets
                )
            }
            av_packet_unref(probe)
        }

        // Rewind either way. Failing costs the opening packets, not fatal.
        if avformat_seek_file(ctx, streamIndex, Int64.min, 0, 0, 0) < 0 {
            _ = av_seek_frame(ctx, streamIndex, 0, seekBackwardFlag)
        }

        // VPS, SPS, PPS, in decoder order.
        let ordered = [32, 33, 34].compactMap { sets[UInt8($0)] }
        return ordered.count == 3 ? ordered : nil
    }

    /// What libdovi reads from the stream's first RPU, when
    /// `DolbyVisionRecordPolicy` cannot trust the record without it. Rewinds
    /// afterwards. nil (no reads) otherwise.
    private func firstDolbyVisionRPU(
        ctx: UnsafeMutablePointer<AVFormatContext>,
        streamIndex: Int32,
        codecpar: UnsafeMutablePointer<AVCodecParameters>,
        lengthSize: Int?
    ) -> DolbyVisionRecordPolicy.FirstRPU? {
        guard let lengthSize,
              DolbyVisionRecordPolicy.needsFirstRPU(
                  container: SampleBufferFactory.doviConfiguration(codecpar: codecpar),
                  stream: DolbyVisionRecordPolicy.Stream(codecpar: codecpar, frameRate: videoFrameRate),
                  isMatroska: Self.isMatroska(ctx)
              ),
              let probe = av_packet_alloc() else { return nil }
        var owned: UnsafeMutablePointer<AVPacket>? = probe
        defer { av_packet_free(&owned) }

        var firstRPU: DolbyVisionRecordPolicy.FirstRPU?
        var packetsRead = 0
        while packetsRead < Self.parameterSetProbeLimit {
            guard av_read_frame(ctx, probe) >= 0 else { break }
            packetsRead += 1
            defer { av_packet_unref(probe) }
            guard probe.pointee.stream_index == streamIndex, let data = probe.pointee.data else { continue }
            firstRPU = DolbyVisionRecordPolicy.firstRPU(
                in: UnsafeRawBufferPointer(start: data, count: Int(probe.pointee.size)),
                lengthSize: lengthSize
            )
            break
        }

        if avformat_seek_file(ctx, streamIndex, Int64.min, 0, 0, 0) < 0 {
            _ = av_seek_frame(ctx, streamIndex, 0, seekBackwardFlag)
        }
        return firstRPU
    }

    /// HDR10 static metadata the container does not declare: from the SEI an
    /// `hvcC` may carry, then from the first video access unit, where a disc
    /// remux keeps it. The packets read on the way stay in `readAhead`.
    /// Empty (no reads) unless the stream is HEVC in PQ with a value missing.
    private func bitstreamStaticMetadata(
        ctx: UnsafeMutablePointer<AVFormatContext>,
        streamIndex: Int32,
        codecpar: UnsafeMutablePointer<AVCodecParameters>,
        lengthSize: Int?
    ) -> HDRStaticMetadata {
        var found = HDRStaticMetadata()
        guard codecpar.pointee.codec_id == AV_CODEC_ID_HEVC,
              codecpar.pointee.color_trc == AVCOL_TRC_SMPTE2084 else { return found }
        let declared = SampleBufferFactory.containerStaticMetadata(codecpar)
        guard !declared.isComplete else { return found }
        if !videoUsesStartCodes, let extradata = codecpar.pointee.extradata, codecpar.pointee.extradata_size > 0 {
            found = HDRStaticMetadata.read(hvcC: Data(bytes: extradata, count: Int(codecpar.pointee.extradata_size)))
        }
        // Without a length size the units of a length-prefixed packet cannot
        // be told apart.
        guard !declared.filled(from: found).isComplete, videoUsesStartCodes || lengthSize != nil else {
            return found
        }
        while readAhead.count < Self.parameterSetProbeLimit, let probe = av_packet_alloc() {
            guard av_read_frame(ctx, probe) >= 0 else {
                var unused: UnsafeMutablePointer<AVPacket>? = probe
                av_packet_free(&unused)
                break
            }
            readAhead.append(probe)
            guard probe.pointee.stream_index == streamIndex, let data = probe.pointee.data else { continue }
            found = found.filled(from: HDRStaticMetadata.read(
                hevcAccessUnit: UnsafeRawBufferPointer(start: data, count: Int(probe.pointee.size)),
                nalLengthSize: lengthSize
            ))
            break
        }
        return found
    }

    private func freeReadAhead() {
        for packet in readAhead {
            var held: UnsafeMutablePointer<AVPacket>? = packet
            av_packet_free(&held)
        }
        readAhead.removeAll()
    }

    private static func collectParameterSets(
        from payload: UnsafeRawBufferPointer,
        lengthSize: Int,
        into sets: inout [UInt8: Data]
    ) {
        guard let base = payload.baseAddress, (1...4).contains(lengthSize) else { return }
        let count = payload.count
        var offset = 0
        while offset + lengthSize <= count {
            var nalLength = 0
            for index in 0..<lengthSize {
                nalLength = nalLength << 8 | Int(payload[offset + index])
            }
            let start = offset + lengthSize
            let end = start + nalLength
            guard nalLength > 0, end <= count else { return }
            let nalType = (payload[start] >> 1) & 0x3F
            if (32...34).contains(nalType), sets[nalType] == nil {
                sets[nalType] = Data(bytes: base.advanced(by: start), count: nalLength)
            }
            offset = end
        }
    }

    func seek(toSeconds seconds: Double) throws {
        guard let ctx = formatContext else {
            throw DemuxError.seekFailed("demuxer not open")
        }
        // Seek on the video stream's clock, not stream -1: HLS may default
        // to a separate audio rendition, leaving video behind. Add the
        // container origin back.
        let timestamp = Int64(
            seconds * Double(videoTimeBase.den) / Double(max(videoTimeBase.num, 1))
        ) + (streamStartOffsets[videoStreamIndex] ?? 0)
        freeReadAhead()
        try Self.validateSeekStatus(repositionWithinDeadline(ctx, to: timestamp, seconds: seconds))
        // A container with no index may land on any packet.
        alignLandingToKeyframe(ctx, target: timestamp)
        // The landing may not be a decoder start point, and packets right
        // behind it may present before it. Decided on the first video packet.
        postSeekVideoFilter = videoRandomAccessCodec != nil ? .awaitingAnchor : .idle
        cachedIO?.setTimelineAnchor(seconds: seconds, duration: durationSeconds)
        didDrainAudioAtEOF = false
        for decoder in audioDecoders.values {
            decoder.flush()
        }
        speechDetector?.restart()
        for index in passthroughTimelines.keys {
            passthroughTimelines[index]?.reset()
        }
        videoTimeline?.reset()
        freeHeldVideoPackets()
        pictureOrderReader?.reset()
        closedCaptions?.flush()
        pendingCaptionEvents.removeAll()
        // Not the software decoder: the decode stage resets it on its own
        // queue, and flushing here would touch libavcodec from two queues.
        for decoder in subtitleDecoders.values {
            decoder.flush()
        }
        // A line that began before the landing keyframe is in the store.
        replayedThrough.removeAll()
        pendingSubtitleReplay = nil
        // Handed out by the next read, which follows every seek.
        if selectedSubtitleStreamIndex >= 0 {
            let events = replaySubtitles(streamIndex: selectedSubtitleStreamIndex, from: seconds, through: seconds)
            pendingSubtitleReplay = events.isEmpty ? nil : (events, selectedSubtitleStreamIndex)
        }
        ioLock.withLock {
            ioReadSeconds = 0
            ioPackets = 0
            ioStartedAt = nil
        }
    }

    /// Without Cues, a Matroska seek reads its way to the target. Once one
    /// runs past `seekReadDeadline`, it and every later seek start from a
    /// cluster near the target. One that still runs out of time fails rather
    /// than land wherever the demuxer got to. Other formats seek unbounded.
    private func repositionWithinDeadline(
        _ ctx: UnsafeMutablePointer<AVFormatContext>,
        to timestamp: Int64,
        seconds: Double
    ) -> Int32 {
        guard Self.isMatroska(ctx), let cachedIO else { return reposition(ctx, to: timestamp) }
        if seeksFromClusters {
            seedIndex(ctx, near: timestamp, seconds: seconds)
        }
        var (status, timedOut) = boundedReposition(ctx, to: timestamp, io: cachedIO)
        if timedOut, !seeksFromClusters, !isInterrupted {
            seeksFromClusters = true
            if seedIndex(ctx, near: timestamp, seconds: seconds) {
                (status, timedOut) = boundedReposition(ctx, to: timestamp, io: cachedIO)
            }
        }
        return timedOut ? avErrorExit : status
    }

    private func boundedReposition(
        _ ctx: UnsafeMutablePointer<AVFormatContext>,
        to timestamp: Int64,
        io: FFmpegCachedIO
    ) -> (status: Int32, timedOut: Bool) {
        io.deadline = ContinuousClock.now + seekReadDeadline
        let status = reposition(ctx, to: timestamp)
        let timedOut = io.deadlineExpired
        io.deadline = nil
        return (status, timedOut)
    }

    private static func isMP4(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> Bool {
        guard let name = ctx.pointee.iformat?.pointee.name else { return false }
        return String(cString: name).hasPrefix("mov,")
    }

    private static func isMatroska(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> Bool {
        guard let name = ctx.pointee.iformat?.pointee.name else { return false }
        return String(cString: name).contains("matroska")
    }

    /// Seconds before the target the estimate aims for.
    private static let clusterSearchLead = 5.0

    /// Adds an index entry at the last cluster found at or before `timestamp`,
    /// estimating its byte offset from the file's size and duration, and
    /// stepping back when the estimate overshoots. False when none is found.
    @discardableResult
    private func seedIndex(_ ctx: UnsafeMutablePointer<AVFormatContext>, near timestamp: Int64, seconds: Double) -> Bool {
        guard let cachedIO, let length = cachedIO.contentLength, length > 0,
              durationSeconds > 0, videoStreamIndex >= 0 else { return false }
        let window = Int64(clusterSearchWindow)
        let estimate = Int64(Double(length) * max(seconds - Self.clusterSearchLead, 0) / durationSeconds)
        let ticksPerSecond = Double(videoTimeBase.den) / Double(max(videoTimeBase.num, 1))
        guard let cluster = MatroskaClusterLocator.lastCluster(
            atOrBefore: timestamp,
            estimate: estimate,
            window: window,
            length: length,
            ticksPerSecond: ticksPerSecond,
            durationSeconds: durationSeconds,
            read: { cachedIO.bytes(at: $0, count: $1) }
        ) else { return false }
        av_add_index_entry(ctx.pointee.streams[Int(videoStreamIndex)], cluster.offset, cluster.timestamp, 0, 0, indexKeyframeFlag)
        return true
    }

    /// `avformat_seek_file`, which moves split HLS audio and video together,
    /// falling back to `av_seek_frame` for demuxers without it. A max_ts of
    /// the target asks for the keyframe at or before it.
    private func reposition(_ ctx: UnsafeMutablePointer<AVFormatContext>, to timestamp: Int64) -> Int32 {
        let status = avformat_seek_file(ctx, videoStreamIndex, Int64.min, timestamp, timestamp, 0)
        return status < 0 ? av_seek_frame(ctx, videoStreamIndex, timestamp, seekBackwardFlag) : status
    }

    /// Seconds a mid-GOP landing searches back for its keyframe, widened
    /// once for long GOPs.
    private static let landingSearchWindows: [Double] = [8, 24]
    /// Packets one search pass may read, in case timestamps never reach the
    /// target. 24 s at 24 fps is ~580 video packets plus audio.
    private static let landingSearchPacketBudget = 4_000
    /// Seconds before the keyframe's decode stamp to seek to, so the binary
    /// search cannot step past it. The read path drops forward onto it.
    private static let landingSeekMargin = 0.5
    /// Packets to read for a landing's first video packet.
    private static let landingProbePacketBudget = 480

    /// Walks a mid-GOP seek back to the last keyframe at or before the target.
    ///
    /// MPEG-TS has no index, so the binary search often lands mid-GOP, and
    /// the renderer fails the first sample (-8969), which the ladder reads as
    /// `.undecodable`. Early is safe: `PlaybackClockAnchor` holds the clock
    /// at the target and the audio floor drops the run-in, where late would
    /// skip content.
    ///
    /// Seekable byte streams only. `AVFMT_NOFILE` demuxers fetch their own
    /// media, and HLS lands on segment boundaries, which are keyframes.
    private func alignLandingToKeyframe(_ ctx: UnsafeMutablePointer<AVFormatContext>, target: Int64) {
        guard videoRandomAccessCodec != nil, videoStreamIndex >= 0,
              let format = ctx.pointee.iformat, format.pointee.flags & noFileFormatFlag == 0,
              let byteStream = ctx.pointee.pb, byteStream.pointee.seekable != 0,
              let probe = av_packet_alloc() else { return }
        var owned: UnsafeMutablePointer<AVPacket>? = probe
        defer { av_packet_free(&owned) }
        // Usually a keyframe: reposition once to undo the probe's reads.
        guard landingIsMidGOP(ctx, probe: probe) else {
            _ = reposition(ctx, to: target)
            return
        }
        let ticksPerSecond = Double(videoTimeBase.den) / Double(max(videoTimeBase.num, 1))
        // Container clock throughout: origin not yet removed.
        let origin = streamStartOffsets[videoStreamIndex] ?? 0
        let margin = Int64(Self.landingSeekMargin * ticksPerSecond)
        for window in Self.landingSearchWindows {
            let from = max(target - Int64(window * ticksPerSecond), origin)
            guard reposition(ctx, to: from) >= 0 else { break }
            if let keyframe = lastKeyframe(ctx, probe: probe, notAfter: target),
               reposition(ctx, to: max(keyframe - margin, origin)) >= 0 {
                return
            }
            if from == origin { break }
        }
        // No keyframe in reach: the read path drops forward to the next one.
        _ = reposition(ctx, to: target)
    }

    /// Whether the landing's first video packet is not a keyframe. The
    /// caller repositions afterwards.
    private func landingIsMidGOP(
        _ ctx: UnsafeMutablePointer<AVFormatContext>,
        probe: UnsafeMutablePointer<AVPacket>
    ) -> Bool {
        var packets = 0
        while packets < Self.landingProbePacketBudget, !isInterrupted {
            guard av_read_frame(ctx, probe) >= 0 else { return false }
            packets += 1
            let isVideo = probe.pointee.stream_index == videoStreamIndex
            let isKeyframe = probe.pointee.flags & keyPacketFlag != 0
            av_packet_unref(probe)
            if isVideo { return !isKeyframe }
        }
        return false
    }

    /// The decode stamp of the last video keyframe presented at or before
    /// `target`, reading forward from the cursor. Presentation time decides
    /// "early enough". Decode time is returned because an unindexed seek
    /// compares decode stamps. The post-seek filter still handles open GOPs.
    private func lastKeyframe(
        _ ctx: UnsafeMutablePointer<AVFormatContext>,
        probe: UnsafeMutablePointer<AVPacket>,
        notAfter target: Int64
    ) -> Int64? {
        var packets = 0
        var latest: Int64?
        while packets < Self.landingSearchPacketBudget, !isInterrupted {
            guard av_read_frame(ctx, probe) >= 0 else { break }
            packets += 1
            let isVideo = probe.pointee.stream_index == videoStreamIndex
            let isKeyframe = probe.pointee.flags & keyPacketFlag != 0
            let presentation = Self.presentationTimestamp(probe)
            let decode = probe.pointee.dts != avNoPTS ? probe.pointee.dts : presentation
            av_packet_unref(probe)
            guard isVideo, let presentation else { continue }
            if presentation > target { break }
            if isKeyframe { latest = decode ?? presentation }
        }
        return latest
    }

    /// `av_read_frame`, timed: the transport cost (cache or network), kept
    /// apart from decode.
    private func readFrameTimed(
        _ ctx: UnsafeMutablePointer<AVFormatContext>,
        _ packet: UnsafeMutablePointer<AVPacket>
    ) -> Int32 {
        if !readAhead.isEmpty {
            var next: UnsafeMutablePointer<AVPacket>? = readAhead.removeFirst()
            av_packet_unref(packet)
            av_packet_move_ref(packet, next)
            av_packet_free(&next)
            return 0
        }
        let started = ProcessInfo.processInfo.systemUptime
        let status = av_read_frame(ctx, packet)
        let finished = ProcessInfo.processInfo.systemUptime
        ioLock.withLock {
            if ioStartedAt == nil { ioStartedAt = started }
            ioReadSeconds += finished - started
            ioLastReadAt = finished
            if status >= 0 { ioPackets += 1 }
        }
        return status
    }

    static func validateSeekStatus(_ status: Int32) throws {
        guard status >= 0 else {
            throw DemuxError.seekFailed(errorText(status), code: status)
        }
    }

    /// Rewrites one video payload for the armed profile 7 mode. Strip mode
    /// calls `rewrite` directly, not `strippingEnhancementLayer`, to count
    /// RPU and EL units separately.
    private func rewrittenDolbyVisionPayload(
        payload: UnsafeRawBufferPointer,
        lengthSize: Int
    ) -> Data? {
        if let profile7Converter {
            return profile7Converter.convert(payload: payload, lengthSize: lengthSize)
        }
        if let rpuRepeater {
            return rpuRepeater.fill(payload: payload, lengthSize: lengthSize)
        }
        var rpuDropped = 0
        var enhancementDropped = 0
        guard let filtered = HEVCNALUnitRewriter.rewrite(payload: payload, lengthSize: lengthSize, transform: { nalType, _ in
            switch nalType {
            case 62:
                rpuDropped += 1
                return .drop
            case 63:
                enhancementDropped += 1
                return .drop
            default:
                return .keep
            }
        }) else { return nil }
        stripStatsLock.lock()
        var stats = stripStats ?? DolbyVisionRewriteStats(mode: .stripToHDR10)
        stats.packets += 1
        stats.rpusDropped += rpuDropped
        stats.enhancementUnitsDropped += enhancementDropped
        stats.bytesRemoved += Int64(payload.count - filtered.count)
        stripStats = stats
        stripStatsLock.unlock()
        return filtered
    }

    /// What a seek left the compressed video stream doing.
    private enum PostSeekVideoFilter {
        case idle
        /// The next video packet is where the decoder restarts.
        case awaitingAnchor
        /// Landed mid-GOP, dropping until a start point.
        case droppingToKeyframe(dropped: Int)
        /// Landed on an *open* GOP keyframe. Pictures after it in decode
        /// order but presented before it reference the flushed GOP.
        case droppingLeadingPictures(anchor: Int64, dropped: Int)
    }

    /// Cap on dropped leading pictures (real open GOPs have about two), so a
    /// stream with bad timestamps keeps its video.
    private static let leadingPictureDropLimit = 32

    /// Whether to drop this packet after a seek.
    ///
    /// Leading pictures of an open GOP reference the GOP the flush destroyed.
    /// Apple's decoder fails them (libavcodec does not), and the ladder would
    /// read `.undecodable` and transcode. They present before the target, so
    /// dropping them loses nothing. Only armed for a non-IDR/IRAP keyframe.
    private func postSeekVideoDecision(
        packet: UnsafeMutablePointer<AVPacket>,
        payload: Data?
    ) -> PostSeekVideoDecision {
        switch postSeekVideoFilter {
        case .idle:
            return .keep
        case .awaitingAnchor:
            return anchorDecision(packet: packet, payload: payload, dropped: 0)
        case .droppingToKeyframe(let dropped):
            return anchorDecision(packet: packet, payload: payload, dropped: dropped)
        case .droppingLeadingPictures(let anchor, let dropped):
            guard let pts = Self.presentationTimestamp(packet), dropped < Self.leadingPictureDropLimit else {
                postSeekVideoFilter = .idle
                return .keep
            }
            guard pts < anchor else {
                // Past the anchor: trailing pictures from here.
                postSeekVideoFilter = .idle
                if ProcessCPUTrace.enabled, dropped > 0 {
                    print(String(
                        format: "SeekLeadingPictures dropped=%d anchor=%.3f",
                        dropped,
                        Double(anchor) * Double(videoTimeBase.num) / Double(max(videoTimeBase.den, 1))
                    ))
                }
                return .keep
            }
            postSeekVideoFilter = .droppingLeadingPictures(anchor: anchor, dropped: dropped + 1)
            return .drop
        }
    }

    /// Cap on packets dropped looking for a keyframe, so a stream that never
    /// flags one keeps its video.
    private static let keyframeSearchDropLimit = 600

    /// Classifies the first video packet a seek is willing to deliver, and
    /// keeps dropping while the container is still inside a GOP.
    private func anchorDecision(
        packet: UnsafeMutablePointer<AVPacket>,
        payload: Data?,
        dropped: Int
    ) -> PostSeekVideoDecision {
        postSeekVideoFilter = .idle
        guard let codec = videoRandomAccessCodec,
              let lengthSize = videoPayloadNALLengthSize,
              let anchor = Self.presentationTimestamp(packet) else { return .keep }
        let isStartPoint: Bool? = if let payload {
            payload.withUnsafeBytes {
                VideoRandomAccessPoint.isDecoderStartPoint(
                    lengthPrefixed: $0, lengthSize: lengthSize, codec: codec
                )
            }
        } else if let data = packet.pointee.data {
            VideoRandomAccessPoint.isDecoderStartPoint(
                lengthPrefixed: UnsafeRawBufferPointer(
                    start: data, count: Int(packet.pointee.size)
                ),
                lengthSize: lengthSize,
                codec: codec
            )
        } else {
            nil
        }
        switch isStartPoint {
        case .some(false) where packet.pointee.flags & keyPacketFlag == 0:
            // Mid-GOP: references flushed pictures. Drop to the next start.
            guard dropped < Self.keyframeSearchDropLimit else { return .keep }
            if ProcessCPUTrace.enabled, dropped == 0 {
                print(String(
                    format: "SeekMidGOPLanding at=%.3f",
                    Double(anchor) * Double(videoTimeBase.num) / Double(max(videoTimeBase.den, 1))
                ))
            }
            postSeekVideoFilter = .droppingToKeyframe(dropped: dropped + 1)
            return .drop
        case .some(false):
            // Open GOP: keep it, drop the pictures presented before it.
            postSeekVideoFilter = .droppingLeadingPictures(anchor: anchor, dropped: 0)
            return .keep
        default:
            // true: a clean start. nil: cannot tell, so leave it alone.
            return .keep
        }
    }

    private enum PostSeekVideoDecision {
        case keep
        case drop
    }

    private func settle(_ settled: [(UnsafeMutablePointer<AVPacket>, Int64)]) {
        for (held, timestamp) in settled {
            held.pointee.pts = timestamp
            settledVideoPackets.append(held)
        }
    }

    private func releaseSettledVideoPacket() -> ReadResult {
        var held: UnsafeMutablePointer<AVPacket>? = settledVideoPackets.removeFirst()
        defer { av_packet_free(&held) }
        return videoResult(held!)
    }

    private func freeHeldVideoPackets() {
        for packet in (presentationOrder?.reset() ?? []) + settledVideoPackets {
            var held: UnsafeMutablePointer<AVPacket>? = packet
            av_packet_free(&held)
        }
        settledVideoPackets.removeAll()
    }

    private func videoResult(_ packet: UnsafeMutablePointer<AVPacket>) -> ReadResult {
        // After the presentation order rebuild, so captions take its times.
        readClosedCaptions(packet)
        if outputsDecodedVideo {
            // Detached from the reusable packet so the decode stage can keep it.
            guard let detached = SoftwareVideoPacket(cloning: packet, timeBase: videoTimeBase) else {
                return .failed("out of memory copying a video packet")
            }
            return .videoPacket(detached)
        }
        guard let description = videoStream?.formatDescription else { return .skipped }
        // Convert start codes first, so everything below sees one framing.
        var strippedPayload: Data?
        if videoUsesStartCodes, let data = packet.pointee.data {
            strippedPayload = AnnexBStream.lengthPrefixed(
                UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size))
            )
        }
        if let lengthSize = videoNALLengthSize {
            let filtered: Data? = if let converted = strippedPayload {
                converted.withUnsafeBytes {
                    rewrittenDolbyVisionPayload(payload: $0, lengthSize: lengthSize)
                }
            } else if let data = packet.pointee.data {
                rewrittenDolbyVisionPayload(
                    payload: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)),
                    lengthSize: lengthSize
                )
            } else {
                nil
            }
            if let filtered {
                strippedPayload = filtered
            }
        }
        // Drop mid-GOP and leading pictures after a seek. Before the snap,
        // so a dropped packet never anchors the frame grid.
        if case .drop = postSeekVideoDecision(packet: packet, payload: strippedPayload) {
            return .skipped
        }
        // Snap pts to the frame grid. dts stays the container's.
        var timing: CMSampleTimingInfo?
        if videoTimeline != nil, packet.pointee.pts != avNoPTS {
            let containerSeconds = Double(packet.pointee.pts)
                * Double(videoTimeBase.num) / Double(max(videoTimeBase.den, 1))
            if let snapped = videoTimeline!.snapped(containerSeconds: containerSeconds) {
                let scaledDTS = packet.pointee.dts == avNoPTS
                    ? nil
                    : packet.pointee.dts.multipliedReportingOverflow(by: Int64(videoTimeBase.num))
                let dts: CMTime = if let scaledDTS, !scaledDTS.overflow {
                    CMTime(value: scaledDTS.partialValue, timescale: max(videoTimeBase.den, 1))
                } else {
                    .invalid
                }
                timing = CMSampleTimingInfo(
                    duration: videoTimeline!.frameDuration,
                    presentationTimeStamp: snapped,
                    decodeTimeStamp: dts
                )
            }
        }
        guard let buffer = SampleBufferFactory.sampleBuffer(
            packet: packet,
            formatDescription: description,
            timeBase: videoTimeBase,
            isVideo: true,
            fallbackDuration: 0,
            isKeyFrame: packet.pointee.flags & keyPacketFlag != 0,
            timingOverride: timing,
            payloadOverride: strippedPayload,
            markDroppableFrames: markDroppableFrames
        ) else { return .skipped }
        return .video(buffer)
    }

    private static func presentationTimestamp(
        _ packet: UnsafeMutablePointer<AVPacket>
    ) -> Int64? {
        let stamp = packet.pointee.pts != avNoPTS ? packet.pointee.pts : packet.pointee.dts
        return stamp != avNoPTS ? stamp : nil
    }

    /// `stamp` less the stream's start offset, nil when a damaged stamp
    /// would overflow or land on the no-timestamp value. No timestamp stays
    /// no timestamp.
    static func rebased(_ stamp: Int64, by offset: Int64) -> Int64? {
        guard stamp != avNoPTS else { return stamp }
        let (value, overflow) = stamp.subtractingReportingOverflow(offset)
        return overflow || value == avNoPTS ? nil : value
    }

    func readNext() -> ReadResult {
        guard let ctx = formatContext, let packet else { return .failed("demuxer not open") }
        if let replay = pendingSubtitleReplay {
            pendingSubtitleReplay = nil
            return .subtitle(replay.events, streamIndex: replay.streamIndex)
        }
        if !pendingCaptionEvents.isEmpty {
            defer { pendingCaptionEvents.removeAll() }
            return .subtitle(pendingCaptionEvents, streamIndex: ClosedCaptionTrack.streamIndex)
        }
        if !settledVideoPackets.isEmpty {
            return releaseSettledVideoPacket()
        }
        var status = readFrameTimed(ctx, packet)
        // Only AVERROR_EOF ends the stream. Other errors (past the
        // transport's own retries) retry briefly, then fail rather than end
        // playback silently.
        var attempts = 0
        while status < 0, status != avErrorEOF, !isInterrupted, attempts < 2 {
            attempts += 1
            Thread.sleep(forTimeInterval: 0.2 * Double(attempts))
            status = readFrameTimed(ctx, packet)
        }
        if status == avErrorEOF || isInterrupted {
            if let held = presentationOrder?.drain(), !held.isEmpty {
                settle(held)
                return releaseSettledVideoPacket()
            }
            if let tail = closedCaptions?.drain(), !tail.isEmpty {
                return .subtitle(tail, streamIndex: ClosedCaptionTrack.streamIndex)
            }
            // The decode stage drains video. Emit the audio decoder's tail
            // before declaring the end.
            if !didDrainAudioAtEOF {
                didDrainAudioAtEOF = true
                if selectedAudioStreamIndex >= 0,
                   let decoder = audioDecoders[selectedAudioStreamIndex] {
                    let tail = decoder.drain()
                    if !tail.isEmpty {
                        return .audio(tail, streamIndex: selectedAudioStreamIndex)
                    }
                }
            }
            return .endOfFile
        }
        if status < 0 {
            return .failed(Self.errorText(status))
        }
        defer { av_packet_unref(packet) }
        // First: everything downstream expects media time from zero.
        if let offset = streamStartOffsets[packet.pointee.stream_index] {
            guard let pts = Self.rebased(packet.pointee.pts, by: offset),
                  let dts = Self.rebased(packet.pointee.dts, by: offset) else { return .skipped }
            packet.pointee.pts = pts
            packet.pointee.dts = dts
        }
        let streamIndex = packet.pointee.stream_index
        if streamIndex == selectedAudioStreamIndex {
            speechDetector?.hear(packet)
        }

        if streamIndex == videoStreamIndex {
            let timestamp = packet.pointee.pts != avNoPTS
                ? packet.pointee.pts
                : packet.pointee.dts
            if timestamp != avNoPTS {
                let seconds = Double(timestamp)
                    * Double(videoTimeBase.num) / Double(max(videoTimeBase.den, 1))
                cachedIO?.setTimelineAnchor(
                    byteOffset: packet.pointee.pos,
                    seconds: seconds,
                    duration: durationSeconds
                )
            }
        }

        if streamIndex == videoStreamIndex, let presentationOrder, let pictureOrderReader,
           let timestamp = Self.presentationTimestamp(packet) {
            guard let held = av_packet_clone(packet) else {
                return .failed("out of memory copying a video packet")
            }
            let picture = pictureOrderReader.picture(in: packet)
            var order = presentationOrder
            settle(order.append(held, .init(order: picture.order, isIDR: picture.isIDR, timestamp: timestamp)))
            self.presentationOrder = order
            return settledVideoPackets.isEmpty ? .skipped : releaseSettledVideoPacket()
        }
        if streamIndex == videoStreamIndex {
            return videoResult(packet)
        }
        if let decoder = audioDecoders[streamIndex] {
            let buffers = decoder.decode(packet: packet)
            return buffers.isEmpty ? .skipped : .audio(buffers, streamIndex: streamIndex)
        }
        if let audio = audioStreams.first(where: { $0.streamIndex == streamIndex }),
           let description = passthroughFormats[streamIndex],
           let timeBase = audioTimeBases[streamIndex] {
            // Sample-exact pts: the container stamp only anchors the chain.
            let ptsValue = packet.pointee.pts != avNoPTS ? packet.pointee.pts : packet.pointee.dts
            let containerSeconds: Double? = ptsValue == avNoPTS
                ? nil
                : Double(ptsValue) * Double(timeBase.num) / Double(max(timeBase.den, 1))
            let timing = passthroughTimelines[streamIndex]?.timing(containerSeconds: containerSeconds)
            if let timeline = passthroughTimelines[streamIndex], timeline.lastPacketWasOverlapping {
                audioDropLock.lock()
                audioDroppedPackets += 1
                worstAudioOverlapSeconds = max(worstAudioOverlapSeconds, timeline.lastOverlapSeconds)
                droppedAudioPacketSeconds = timeline.packetSeconds
                audioDropLock.unlock()
                return .skipped
            }
            guard let buffer = SampleBufferFactory.sampleBuffer(
                packet: packet,
                formatDescription: description,
                timeBase: timeBase,
                isVideo: false,
                fallbackDuration: audio.fallbackPacketDuration,
                isKeyFrame: true,
                timingOverride: timing
            ) else { return .skipped }
            return .audio([buffer], streamIndex: streamIndex)
        }
        if let decoder = subtitleDecoders[streamIndex] {
            if packet.pointee.pts != avNoPTS, let data = packet.pointee.data, packet.pointee.size > 0 {
                subtitlePackets.add(.init(
                    pts: packet.pointee.pts,
                    duration: packet.pointee.duration,
                    data: Data(bytes: data, count: Int(packet.pointee.size))
                ), streamIndex: streamIndex)
                if let through = replayedThrough[streamIndex] {
                    // Read again after a seek, and already shown by the replay.
                    if packet.pointee.pts <= through { return .skipped }
                    replayedThrough[streamIndex] = nil
                }
            }
            // An unselected bitmap stream is only stored: its pictures cost.
            guard streamIndex == selectedSubtitleStreamIndex || textSubtitleStreamIndices.contains(streamIndex) else {
                return .skipped
            }
            let events = subtitleEvents(decoder: decoder, packet: packet, streamIndex: streamIndex)
            return events.isEmpty ? .skipped : .subtitle(events, streamIndex: streamIndex)
        }
        return .skipped
    }

    private func subtitleEvents(
        decoder: SubtitleDecoder,
        packet: UnsafeMutablePointer<AVPacket>,
        streamIndex: Int32
    ) -> [SubtitleEvent] {
        var events = decoder.decode(packet: packet)
        if styledSubtitleHeaders[streamIndex] != nil,
           let chunk = Self.styledChunk(packet, timeBase: formatContext?.pointee.streams[Int(streamIndex)]?.pointee.time_base) {
            events.append(.styledChunk(chunk))
        }
        return events
    }

    func close() {
        freeHeldVideoPackets()
        freeReadAhead()
        presentationOrder = nil
        pictureOrderReader = nil
        subtitlePackets.removeAll()
        replayedThrough.removeAll()
        pendingSubtitleReplay = nil
        selectedSubtitleStreamIndex = -1
        if packet != nil {
            av_packet_free(&packet)
        }
        if formatContext != nil {
            avformat_close_input(&formatContext)
        }
        cachedIO?.close()
        cachedIO = nil
        transport?.closeAll()
        transport = nil

        // Free decoder C resources here, on the demux queue, rather than
        // whenever the engine is released.
        speechDetector?.stop()
        speechDetector = nil
        audioDecoders.removeAll(keepingCapacity: false)
        passthroughFormats.removeAll(keepingCapacity: false)
        subtitleDecoders.removeAll(keepingCapacity: false)
        styledSubtitleHeaders.removeAll(keepingCapacity: false)
        textSubtitleStreamIndices.removeAll(keepingCapacity: false)
        unreadSubtitleStreamIndices.removeAll(keepingCapacity: false)
        subtitleFonts.removeAll(keepingCapacity: false)
        locallyDecodedAudio.removeAll(keepingCapacity: false)
        softwareVideoDecoder = nil
        audioStreams.removeAll(keepingCapacity: false)
        subtitleStreams.removeAll(keepingCapacity: false)
        videoStream = nil
    }

    private static func metadata(_ stream: UnsafeMutablePointer<AVStream>, key: String) -> String? {
        guard let entry = av_dict_get(stream.pointee.metadata, key, nil, 0),
              let value = entry.pointee.value else { return nil }
        return String(cString: value)
    }

    private static func errorText(_ code: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 128)
        av_strerror(code, &buffer, buffer.count)
        return String(cString: buffer)
    }
}
