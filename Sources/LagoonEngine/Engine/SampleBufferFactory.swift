import AudioToolbox
import CoreMedia
import Foundation
import Libavcodec
import Libavutil

nonisolated private let avNoPTS = Int64.min // AV_NOPTS_VALUE
nonisolated private let eac3AtmosProfile: Int32 = 30 // AV_PROFILE_EAC3_DDP_ATMOS

/// Turns FFmpeg codec parameters and packets into CoreMedia objects for the
/// AVSampleBuffer* renderers.
///
/// Matroska stores H.264/HEVC like MP4 (avcC/hvcC, length-prefixed NALs), so
/// packets wrap as compressed CMSampleBuffers without copying. The same goes
/// for AAC/AC-3/E-AC-3, which CoreAudio decodes.
nonisolated enum SampleBufferFactory {
    /// Whether an HEVC `hvcC` carries the VPS/SPS/PPS.
    ///
    /// hev1-style muxing leaves them empty and sends them in-band. The format
    /// description still builds, but `VTDecompressionSessionCreate` then fails
    /// with -4, which looks like a hardware fault but is the container.
    static func hevcExtradataCarriesParameterSets(_ hvcc: Data) -> Bool {
        // 22 bytes of fixed header, then numOfArrays and the arrays.
        guard hvcc.count > 22 else { return false }
        let base = hvcc.startIndex
        var offset = base + 23
        var sawSPS = false
        var sawPPS = false
        for _ in 0..<Int(hvcc[base + 22]) {
            guard offset + 3 <= hvcc.endIndex else { return false }
            let nalType = hvcc[offset] & 0x3F
            let count = Int(hvcc[offset + 1]) << 8 | Int(hvcc[offset + 2])
            offset += 3
            for _ in 0..<count {
                guard offset + 2 <= hvcc.endIndex else { return false }
                let length = Int(hvcc[offset]) << 8 | Int(hvcc[offset + 1])
                offset += 2 + length
                guard offset <= hvcc.endIndex else { return false }
                if nalType == 33 { sawSPS = true }
                if nalType == 34 { sawPPS = true }
            }
        }
        return sawSPS && sawPPS
    }

    /// Parameter sets that replace the container's record, in decoder order,
    /// with the framing of their samples. For containers that declare none
    /// (in-band only) or declare them in Annex B (MPEG-TS).
    nonisolated struct BitstreamParameterSets {
        let sets: [Data]
        /// Bytes prefixing each NAL in the samples, not in these sets.
        let nalUnitHeaderLength: Int32

        init(sets: [Data], nalUnitHeaderLength: Int32) {
            self.sets = sets
            self.nalUnitHeaderLength = nalUnitHeaderLength
        }
    }

    static func videoFormatDescription(
        codecpar: UnsafeMutablePointer<AVCodecParameters>,
        parameterSets: BitstreamParameterSets? = nil,
        dolbyVisionOverride: AVDOVIDecoderConfigurationRecord? = nil,
        firstRPUProfile: UInt8? = nil,
        bitstreamMetadata: HDRStaticMetadata = HDRStaticMetadata(),
        frameRate: Double = 0
    ) -> CMFormatDescription? {
        var codecType: CMVideoCodecType
        let atomKey: String
        switch codecpar.pointee.codec_id {
        case AV_CODEC_ID_H264:
            codecType = kCMVideoCodecType_H264
            atomKey = "avcC"
        case AV_CODEC_ID_HEVC:
            codecType = kCMVideoCodecType_HEVC
            atomKey = "hvcC"
        case AV_CODEC_ID_AV1:
            codecType = kCMVideoCodecType_AV1
            atomKey = "av1C"
        case AV_CODEC_ID_VP9:
            codecType = kCMVideoCodecType_VP9
            atomKey = "vpcC"
        default:
            return nil
        }
        let containerRecord: Data? = if codecpar.pointee.codec_id == AV_CODEC_ID_VP9 {
            VP9ConfigurationRecord(codecpar: codecpar, frameRate: frameRate)?.payload
        } else if let extradata = codecpar.pointee.extradata, codecpar.pointee.extradata_size > 0 {
            Data(bytes: extradata, count: Int(codecpar.pointee.extradata_size))
        } else {
            nil
        }
        // Openable from bitstream parameter sets alone.
        guard containerRecord != nil || parameterSets != nil else { return nil }
        var atoms: [String: Data] = [:]
        if let containerRecord {
            atoms[atomKey] = containerRecord
        }
        var extensions: [CFString: Any] = [:]

        // Colorimetry. Untagged BT.2020 PQ renders as washed-out SDR.
        if let primaries = colorPrimaries(codecpar.pointee.color_primaries) {
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = primaries
        }
        if let transfer = transferFunction(codecpar.pointee.color_trc) {
            extensions[kCMFormatDescriptionExtension_TransferFunction] = transfer
        }
        if let matrix = yCbCrMatrix(codecpar.pointee.color_space) {
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = matrix
        }
        if let chromaLocation = chromaLocation(codecpar.pointee.chroma_location) {
            extensions[kCMFormatDescriptionExtension_ChromaLocationTopField] = chromaLocation
        }
        switch codecpar.pointee.color_range {
        case AVCOL_RANGE_JPEG:
            extensions[kCMFormatDescriptionExtension_FullRangeVideo] = kCFBooleanTrue
        case AVCOL_RANGE_MPEG:
            extensions[kCMFormatDescriptionExtension_FullRangeVideo] = kCFBooleanFalse
        default:
            break
        }
        // The container's values first: a muxer that wrote them meant them.
        let staticMetadata = containerStaticMetadata(codecpar).filled(from: bitstreamMetadata)
        if let masteringDisplay = staticMetadata.masteringDisplay {
            extensions[kCMFormatDescriptionExtension_MasteringDisplayColorVolume] = masteringDisplay
        }
        if let contentLight = staticMetadata.contentLight {
            extensions[kCMFormatDescriptionExtension_ContentLightLevelInfo] = contentLight
        }
        if let ambient = ambientViewingEnvironment(codecpar) {
            // TN3145: carry `amve` to presentation for HDR adaptation.
            extensions[kCMFormatDescriptionExtension_AmbientViewingEnvironment] = ambient
        }
        // Non-square pixels, e.g. a PAL DVD's 16:15, or it renders squished.
        if let aspect = pixelAspectRatio(codecpar.pointee.sample_aspect_ratio) {
            extensions[kCMFormatDescriptionExtension_PixelAspectRatio] = [
                kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing: aspect.horizontal,
                kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing: aspect.vertical,
            ]
        }

        // Dolby Vision, single-layer only. Profile 5 needs the DoVi path, so
        // it becomes dvh1. Profile 8 keeps hvc1 plus dvvC, so other displays
        // fall back to the base layer's tags. Profile 7 is tagged as 8 when
        // converted (`dolbyVisionOverride`); otherwise it and profile 4 get
        // no atom and play as HDR10. A missing, wrong or out-of-spec record
        // is fixed first (`DolbyVisionRecordPolicy`).
        if let dolbyVisionOverride {
            atoms["dvvC"] = doviConfigurationBox(dolbyVisionOverride)
        } else if codecpar.pointee.codec_id == AV_CODEC_ID_HEVC,
           let dovi = signalledDolbyVision(
               codecpar: codecpar,
               firstRPUProfile: firstRPUProfile,
               frameRate: frameRate
           ) {
            switch dovi.dv_profile {
            case 5:
                codecType = kCMVideoCodecType_DolbyVisionHEVC
                atoms["dvcC"] = doviConfigurationBox(dovi)
            case 8:
                atoms["dvvC"] = doviConfigurationBox(dovi)
            default:
                break
            }
        }

        // From bitstream parameter sets. Colorimetry passes through; the
        // Dolby Vision atoms do not, since this container already failed to
        // describe its bitstream. (MPEG-TS discs carry no DoVi record anyway.)
        if let parameterSets, !parameterSets.sets.isEmpty {
            switch codecpar.pointee.codec_id {
            case AV_CODEC_ID_HEVC:
                return hevcFormatDescription(
                    parameterSets: parameterSets.sets,
                    nalUnitHeaderLength: parameterSets.nalUnitHeaderLength,
                    extensions: extensions
                )
            case AV_CODEC_ID_H264:
                return h264FormatDescription(
                    parameterSets: parameterSets.sets,
                    nalUnitHeaderLength: parameterSets.nalUnitHeaderLength,
                    extensions: extensions
                )
            default:
                break
            }
        }

        extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = atoms
        var description: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: codecType,
            width: codecpar.pointee.width,
            height: codecpar.pointee.height,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &description
        )
        return status == noErr ? description : nil
    }

    /// Runs `body` with the parameter sets in one contiguous buffer that
    /// outlives the CoreMedia call.
    private static func withFlattened<T>(
        _ parameterSets: [Data],
        _ body: (UnsafeBufferPointer<UnsafePointer<UInt8>>, UnsafeBufferPointer<Int>) -> T?
    ) -> T? {
        var flattened: [UInt8] = []
        var sizes: [Int] = []
        for set in parameterSets {
            sizes.append(set.count)
            flattened.append(contentsOf: set)
        }
        return flattened.withUnsafeBufferPointer { bytes -> T? in
            guard let base = bytes.baseAddress else { return nil }
            var pointers: [UnsafePointer<UInt8>] = []
            var offset = 0
            for size in sizes {
                pointers.append(base.advanced(by: offset))
                offset += size
            }
            return pointers.withUnsafeBufferPointer { pointerBuffer in
                sizes.withUnsafeBufferPointer { sizeBuffer in
                    body(pointerBuffer, sizeBuffer)
                }
            }
        }
    }

    /// A copy of `description` with `extensions` added. The H.264 creator
    /// takes none, and losing colorimetry washes out HDR.
    private static func withExtensions(
        _ description: CMFormatDescription,
        _ extensions: [CFString: Any]
    ) -> CMFormatDescription? {
        guard !extensions.isEmpty else { return description }
        var merged = (CMFormatDescriptionGetExtensions(description) as? [CFString: Any]) ?? [:]
        for (key, value) in extensions {
            merged[key] = value
        }
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        var updated: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: CMFormatDescriptionGetMediaSubType(description),
            width: dimensions.width,
            height: dimensions.height,
            extensions: merged as CFDictionary,
            formatDescriptionOut: &updated
        )
        // Untagged beats no decoder.
        return status == noErr ? updated : description
    }

    private static func h264FormatDescription(
        parameterSets: [Data],
        nalUnitHeaderLength: Int32,
        extensions: [CFString: Any]
    ) -> CMFormatDescription? {
        withFlattened(parameterSets) { pointers, sizes in
            var description: CMFormatDescription?
            let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: pointers.count,
                parameterSetPointers: pointers.baseAddress!,
                parameterSetSizes: sizes.baseAddress!,
                nalUnitHeaderLength: nalUnitHeaderLength,
                formatDescriptionOut: &description
            )
            guard status == noErr, let description else { return nil }
            return withExtensions(description, extensions)
        }
    }

    private static func hevcFormatDescription(
        parameterSets: [Data],
        nalUnitHeaderLength: Int32,
        extensions: [CFString: Any]
    ) -> CMFormatDescription? {
        var flattened: [UInt8] = []
        var sizes: [Int] = []
        for set in parameterSets {
            sizes.append(set.count)
            flattened.append(contentsOf: set)
        }
        var description: CMFormatDescription?
        let status: OSStatus = flattened.withUnsafeBufferPointer { bytes in
            guard let base = bytes.baseAddress else { return errSecParam }
            var pointers: [UnsafePointer<UInt8>] = []
            var offset = 0
            for size in sizes {
                pointers.append(base.advanced(by: offset))
                offset += size
            }
            return pointers.withUnsafeBufferPointer { pointerBuffer in
                sizes.withUnsafeBufferPointer { sizeBuffer in
                    CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: pointers.count,
                        parameterSetPointers: pointerBuffer.baseAddress!,
                        parameterSetSizes: sizeBuffer.baseAddress!,
                        nalUnitHeaderLength: nalUnitHeaderLength,
                        extensions: extensions as CFDictionary,
                        formatDescriptionOut: &description
                    )
                }
            }
        }
        return status == noErr ? description : nil
    }

    /// The non-square pixel aspect, or nil when square, within 1%, or unknown
    /// (0/1).
    ///
    /// nil keeps square-pixel descriptions unchanged. The 1% tolerance skips
    /// rounding noise (1744:1745 on a 4K remux); real anamorphic PARs are at
    /// least 6% off square.
    static func pixelAspectRatio(_ sar: AVRational) -> (horizontal: Int32, vertical: Int32)? {
        guard sar.num > 0, sar.den > 0 else { return nil }
        // Exact integer form of |num/den - 1| >= 1%.
        let numerator = Int64(sar.num)
        let denominator = Int64(sar.den)
        guard abs(numerator - denominator) * 100 >= denominator else { return nil }
        return (sar.num, sar.den)
    }

    /// The description plus frames per packet (for fallback durations). AAC
    /// needs its AudioSpecificConfig as the magic cookie, in an ES descriptor.
    static func audioFormatDescription(
        codecpar: UnsafeMutablePointer<AVCodecParameters>,
        bareAACConfig: Bool = false
    ) -> (CMFormatDescription, framesPerPacket: Int)? {
        var formatID: AudioFormatID
        var cookie: Data?
        var atoms: [String: Data]?
        switch codecpar.pointee.codec_id {
        case AV_CODEC_ID_AAC:
            formatID = kAudioFormatMPEG4AAC
            if let extradata = codecpar.pointee.extradata, codecpar.pointee.extradata_size > 0 {
                let config = Data(bytes: extradata, count: Int(codecpar.pointee.extradata_size))
                // The bare config is a fault the regression suite injects:
                // it is what makes a real renderer fail or jam.
                cookie = bareAACConfig ? config : aacMagicCookie(audioSpecificConfig: config, bitRate: codecpar.pointee.bit_rate)
            }
        case AV_CODEC_ID_AC3:
            formatID = kAudioFormatAC3
        case AV_CODEC_ID_EAC3:
            formatID = kAudioFormatEnhancedAC3
            // Atmos is this same format: the box's extension flag is what
            // tells the system to render the objects, and a device with no
            // Atmos decoder plays the 5.1 underneath.
            let payload = dec3Payload(codecpar: codecpar, atmos: codecpar.pointee.profile == eac3AtmosProfile)
            cookie = payload.map(dec3Box)
            atoms = payload.map { ["dec3": $0] }
        case AV_CODEC_ID_MP3:
            formatID = kAudioFormatMPEGLayer3
        default:
            return nil
        }

        guard let framesPerPacket = audioFramesPerPacket(
            codecID: codecpar.pointee.codec_id,
            sampleRate: codecpar.pointee.sample_rate,
            declaredFrameSize: codecpar.pointee.frame_size
        ) else { return nil }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(codecpar.pointee.sample_rate),
            mFormatID: formatID,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(framesPerPacket),
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(max(codecpar.pointee.ch_layout.nb_channels, 1)),
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var extensions: CFDictionary?
        if let atoms {
            extensions = [
                kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: atoms,
            ] as CFDictionary
        }
        var description: CMFormatDescription?
        let status: OSStatus = (cookie ?? Data()).withUnsafeBytes { bytes in
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: cookie?.count ?? 0,
                magicCookie: cookie != nil ? bytes.baseAddress : nil,
                extensions: extensions,
                formatDescriptionOut: &description
            )
        }
        guard status == noErr, let description else { return nil }
        return (description, framesPerPacket)
    }

    /// The AudioSpecificConfig inside the ES descriptor MP4 stores it in
    /// (ISO/IEC 14496-1, 7.2.6), which is the magic cookie CoreAudio expects
    /// for AAC and what AVFoundation's own descriptions carry. Handed the
    /// bare config, the renderer played stereo but took a second and a half
    /// of 5.1 and never played it, with no error.
    static func aacMagicCookie(audioSpecificConfig: Data, bitRate: Int64) -> Data {
        // The four-byte expandable size, as MP4 muxers write it.
        func descriptor(_ tag: UInt8, _ body: Data) -> Data {
            let count = body.count
            var data = Data([
                tag,
                UInt8(count >> 21 & 0x7F) | 0x80,
                UInt8(count >> 14 & 0x7F) | 0x80,
                UInt8(count >> 7 & 0x7F) | 0x80,
                UInt8(count & 0x7F),
            ])
            data.append(body)
            return data
        }
        let rate = UInt32(clamping: max(bitRate, 0))
        let rateBytes = [UInt8(rate >> 24), UInt8(rate >> 16 & 0xFF), UInt8(rate >> 8 & 0xFF), UInt8(rate & 0xFF)]
        // MPEG-4 audio, an audio stream, no buffer size, then the maximum
        // and average bit rate, where zero means unknown.
        var decoderConfig = Data([0x40, 0x15, 0, 0, 0] + rateBytes + rateBytes)
        decoderConfig.append(descriptor(0x05, audioSpecificConfig))
        // ES_ID 0 and no flags, then the decoder configuration and MP4's
        // predefined sync layer.
        var elementaryStream = Data([0, 0, 0])
        elementaryStream.append(descriptor(0x04, decoderConfig))
        elementaryStream.append(descriptor(0x06, Data([0x02])))
        return descriptor(0x03, elementaryStream)
    }

    /// FFmpeg's parsed frame size (960-sample AAC included), else the codec's
    /// standard cadence.
    static func audioFramesPerPacket(
        codecID: AVCodecID,
        sampleRate: Int32,
        declaredFrameSize: Int32
    ) -> Int? {
        if declaredFrameSize > 0 {
            return Int(declaredFrameSize)
        }
        switch codecID {
        case AV_CODEC_ID_AAC:
            return 1024
        case AV_CODEC_ID_AC3, AV_CODEC_ID_EAC3:
            return 1536
        case AV_CODEC_ID_MP3:
            // MPEG-2/2.5 Layer III carries 576 samples; MPEG-1 carries 1152.
            return sampleRate > 0 && sampleRate <= 24_000 ? 576 : 1152
        default:
            return nil
        }
    }

    /// The magic cookie CoreAudio reads for E-AC-3: the `dec3` box whole,
    /// size and type included. It reads nothing from the payload alone.
    private static func dec3Box(_ payload: Data) -> Data {
        var box = Data()
        append(UInt32(payload.count + 8), to: &box)
        box.append(contentsOf: Array("dec3".utf8))
        box.append(payload)
        return box
    }

    /// EC3SpecificBox (dec3) per ETSI TS 102 366 Annex F, built as FFmpeg's
    /// mp4 muxer does. One independent substream; 7.1 adds the dependent
    /// substream's back pair.
    private static func dec3Payload(codecpar: UnsafeMutablePointer<AVCodecParameters>, atmos: Bool) -> Data? {
        let fscod: UInt32 = switch codecpar.pointee.sample_rate {
        case 44_100: 1
        case 32_000: 2
        default: 0 // 48 kHz
        }
        var acmod: UInt32 = 7 // 3/2 front/surround
        var lfeon: UInt32 = 1
        var dependentSubstreams: UInt32 = 0
        var channelLocation: UInt32 = 0
        switch codecpar.pointee.ch_layout.nb_channels {
        case 1:
            acmod = 1
            lfeon = 0
        case 2:
            acmod = 2
            lfeon = 0
        case 6:
            break // 5.1 defaults
        case 8: // 7.1: 5.1 core + Lrs/Rrs in a dependent substream
            dependentSubstreams = 1
            channelLocation = 0b0_0000_0010
        default:
            break
        }

        var packer = BitPacker()
        packer.append(UInt32(clamping: max(codecpar.pointee.bit_rate, 0) / 1000), bits: 13)
        packer.append(0, bits: 3) // num_ind_sub - 1
        packer.append(fscod, bits: 2)
        packer.append(16, bits: 5) // bsid: E-AC3
        packer.append(0, bits: 1) // reserved
        packer.append(0, bits: 1) // asvc
        packer.append(0, bits: 3) // bsmod
        packer.append(acmod, bits: 3)
        packer.append(lfeon, bits: 1)
        packer.append(0, bits: 3) // reserved
        packer.append(dependentSubstreams, bits: 4)
        if dependentSubstreams > 0 {
            packer.append(channelLocation, bits: 9)
        } else {
            packer.append(0, bits: 1) // reserved
        }
        if atmos {
            packer.append(0, bits: 7) // reserved
            packer.append(1, bits: 1) // flag_ec3_extension_type_a (JOC)
            packer.append(16, bits: 8) // complexity_index_type_a (objects)
        }
        return packer.finish()
    }

    /// MSB-first bit packing for the dec3 payload.
    private struct BitPacker {
        private var bytes: [UInt8] = []
        private var buffer: UInt32 = 0
        private var bufferedBits = 0

        mutating func append(_ value: UInt32, bits: Int) {
            for offset in stride(from: bits - 1, through: 0, by: -1) {
                buffer = (buffer << 1) | ((value >> UInt32(offset)) & 1)
                bufferedBits += 1
                if bufferedBits == 8 {
                    bytes.append(UInt8(buffer & 0xFF))
                    buffer = 0
                    bufferedBits = 0
                }
            }
        }

        mutating func finish() -> Data {
            if bufferedBits > 0 {
                bytes.append(UInt8((buffer << (8 - bufferedBits)) & 0xFF))
                buffer = 0
                bufferedBits = 0
            }
            return Data(bytes)
        }
    }

    /// Wraps one packet as a compressed CMSampleBuffer. Video keeps decode
    /// timestamps (for B-frames) and marks non-keyframes NotSync.
    static func sampleBuffer(
        packet: UnsafeMutablePointer<AVPacket>,
        formatDescription: CMFormatDescription,
        timeBase: AVRational,
        isVideo: Bool,
        fallbackDuration: Double,
        isKeyFrame: Bool,
        timingOverride: CMSampleTimingInfo? = nil,
        payloadOverride: Data? = nil,
        markDroppableFrames: Bool = false
    ) -> CMSampleBuffer? {
        let size: Int
        let blockBuffer: CMBlockBuffer?
        if let payloadOverride {
            // A rewritten payload is not FFmpeg's allocation: copy it.
            size = payloadOverride.count
            blockBuffer = copiedBlockBuffer(payloadOverride)
        } else {
            size = Int(packet.pointee.size)
            blockBuffer = referencingBlockBuffer(packet: packet, size: size)
        }
        guard size > 0, let blockBuffer else { return nil }

        let timeScale = max(timeBase.den, 1)
        func time(_ value: Int64) -> CMTime {
            guard value != avNoPTS else { return .invalid }
            let scaled = value.multipliedReportingOverflow(by: Int64(timeBase.num))
            if !scaled.overflow {
                return CMTime(value: scaled.partialValue, timescale: timeScale)
            }
            // Overflow: fall back to floating point, not rejection.
            let seconds = Double(value) * Double(timeBase.num) / Double(timeScale)
            return CMTime(seconds: seconds, preferredTimescale: 90_000)
        }
        var timing: CMSampleTimingInfo
        if let timingOverride {
            timing = timingOverride
        } else {
            let presentation = packet.pointee.pts != avNoPTS ? time(packet.pointee.pts) : time(packet.pointee.dts)
            let duration: CMTime = if packet.pointee.duration > 0 {
                time(packet.pointee.duration)
            } else if fallbackDuration > 0 {
                CMTime(seconds: fallbackDuration, preferredTimescale: 90_000)
            } else {
                .invalid
            }
            timing = CMSampleTimingInfo(
                duration: duration,
                presentationTimeStamp: presentation,
                decodeTimeStamp: isVideo ? time(packet.pointee.dts) : .invalid
            )
        }

        var sampleSize = size
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sampleBuffer else { return nil }

        // Frame dependencies. IsDependedOnByOthers = false marks a frame
        // droppable (absent does not), and lets the renderer drop every
        // non-reference frame: 67% of one stream, with 10.7% visible loss.
        // So false is opt-in (debug.markDroppableFrames); by default it is
        // set true on reference frames only.
        if isVideo,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            func set(_ key: CFString, _ value: Bool) {
                CFDictionarySetValue(
                    dictionary,
                    Unmanaged.passUnretained(key).toOpaque(),
                    Unmanaged.passUnretained(value ? kCFBooleanTrue : kCFBooleanFalse).toOpaque()
                )
            }
            let disposable = (packet.pointee.flags & AV_PKT_FLAG_DISPOSABLE) != 0
            if !isKeyFrame {
                set(kCMSampleAttachmentKey_NotSync, true)
            }
            set(kCMSampleAttachmentKey_DependsOnOthers, !isKeyFrame)
            if !disposable {
                set(kCMSampleAttachmentKey_IsDependedOnByOthers, true)
            } else if markDroppableFrames {
                set(kCMSampleAttachmentKey_IsDependedOnByOthers, false)
            }
        }
        return sampleBuffer
    }

    static func markDoNotDisplay(_ buffer: CMSampleBuffer) {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true),
              CFArrayGetCount(attachments) > 0 else { return }
        let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(
            dictionary,
            Unmanaged.passUnretained(kCMSampleAttachmentKey_DoNotDisplay).toOpaque(),
            Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
        )
    }

    /// Whether a sample can start a decoder, from its NotSync attachment,
    /// for `PlaybackRendererStartPolicy`. Absent means sync, which also suits
    /// decoded frames.
    static func isSyncSample(_ buffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
            buffer,
            createIfNecessary: false
        ) as? [[CFString: Any]],
            let first = attachments.first else { return true }
        return first[kCMSampleAttachmentKey_NotSync] as? Bool != true
    }

    /// The payload copied into a CoreMedia-owned block. Read the leak note
    /// on `AudioDecoder.makeSampleBuffer` before making this a handoff.
    private static func copiedBlockBuffer(_ data: Data) -> CMBlockBuffer? {
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: data.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: data.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == noErr, let blockBuffer else { return nil }
        let copied = data.withUnsafeBytes { bytes -> OSStatus in
            guard let baseAddress = bytes.baseAddress else { return OSStatus(kCMBlockBufferBadPointerParameterErr) }
            return CMBlockBufferReplaceDataBytes(
                with: baseAddress,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: data.count
            )
        }
        return copied == noErr ? blockBuffer : nil
    }

    /// The zero-copy path: retain FFmpeg's payload allocation and hand
    /// CoreMedia a block that releases it after decode.
    private static func referencingBlockBuffer(
        packet: UnsafeMutablePointer<AVPacket>,
        size: Int
    ) -> CMBlockBuffer? {
        guard size > 0 else { return nil }
        // Hold just an AVBufferRef: cloning the packet would also allocate
        // and copy its side data every frame.
        if packet.pointee.buf == nil, av_packet_make_refcounted(packet) < 0 {
            return nil
        }
        guard let packetBuffer = packet.pointee.buf,
              let retainedBuffer = av_buffer_ref(packetBuffer) else { return nil }
        var ownedBuffer: UnsafeMutablePointer<AVBufferRef>? = retainedBuffer
        guard let retainedData = packet.pointee.data else {
            av_buffer_unref(&ownedBuffer)
            return nil
        }
        var blockSource = CMBlockBufferCustomBlockSource(
            version: UInt32(kCMBlockBufferCustomBlockSourceVersion),
            AllocateBlock: nil,
            FreeBlock: { refCon, _, _ in
                guard let refCon else { return }
                var buffer: UnsafeMutablePointer<AVBufferRef>? = refCon.assumingMemoryBound(to: AVBufferRef.self)
                av_buffer_unref(&buffer)
            },
            refCon: UnsafeMutableRawPointer(retainedBuffer)
        )
        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: retainedData,
            blockLength: size,
            blockAllocator: kCFAllocatorNull,
            customBlockSource: &blockSource,
            offsetToData: 0,
            dataLength: size,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == noErr, let blockBuffer else {
            // CoreMedia owns it only on success.
            av_buffer_unref(&ownedBuffer)
            return nil
        }
        return blockBuffer
    }

    // MARK: - HDR / Dolby Vision tagging

    static func colorPrimaries(_ primaries: AVColorPrimaries) -> CFString? {
        switch primaries {
        case AVCOL_PRI_BT709: kCMFormatDescriptionColorPrimaries_ITU_R_709_2
        case AVCOL_PRI_BT470BG: kCMFormatDescriptionColorPrimaries_EBU_3213
        case AVCOL_PRI_SMPTE170M, AVCOL_PRI_SMPTE240M: kCMFormatDescriptionColorPrimaries_SMPTE_C
        case AVCOL_PRI_BT2020: kCMFormatDescriptionColorPrimaries_ITU_R_2020
        case AVCOL_PRI_SMPTE431: kCMFormatDescriptionColorPrimaries_DCI_P3
        case AVCOL_PRI_SMPTE432: kCMFormatDescriptionColorPrimaries_P3_D65
        default: nil
        }
    }

    static func transferFunction(_ transfer: AVColorTransferCharacteristic) -> CFString? {
        switch transfer {
        case AVCOL_TRC_BT709, AVCOL_TRC_SMPTE170M: kCMFormatDescriptionTransferFunction_ITU_R_709_2
        case AVCOL_TRC_BT2020_10, AVCOL_TRC_BT2020_12: kCMFormatDescriptionTransferFunction_ITU_R_2020
        case AVCOL_TRC_SMPTE2084: kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ
        case AVCOL_TRC_ARIB_STD_B67: kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG
        case AVCOL_TRC_SMPTE240M: kCMFormatDescriptionTransferFunction_SMPTE_240M_1995
        case AVCOL_TRC_IEC61966_2_1: kCMFormatDescriptionTransferFunction_sRGB
        case AVCOL_TRC_LINEAR: kCMFormatDescriptionTransferFunction_Linear
        default: nil
        }
    }

    static func yCbCrMatrix(_ space: AVColorSpace) -> CFString? {
        switch space {
        case AVCOL_SPC_BT709: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
        case AVCOL_SPC_BT470BG, AVCOL_SPC_SMPTE170M: kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4
        case AVCOL_SPC_SMPTE240M: kCMFormatDescriptionYCbCrMatrix_SMPTE_240M_1995
        case AVCOL_SPC_BT2020_NCL, AVCOL_SPC_BT2020_CL: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
        default: nil
        }
    }

    static func chromaLocation(_ location: AVChromaLocation) -> CFString? {
        switch location {
        case AVCHROMA_LOC_LEFT: kCMFormatDescriptionChromaLocation_Left
        case AVCHROMA_LOC_CENTER: kCMFormatDescriptionChromaLocation_Center
        case AVCHROMA_LOC_TOPLEFT: kCMFormatDescriptionChromaLocation_TopLeft
        case AVCHROMA_LOC_TOP: kCMFormatDescriptionChromaLocation_Top
        case AVCHROMA_LOC_BOTTOMLEFT: kCMFormatDescriptionChromaLocation_BottomLeft
        case AVCHROMA_LOC_BOTTOM: kCMFormatDescriptionChromaLocation_Bottom
        default: nil
        }
    }

    /// The stream's Dolby Vision configuration, if the container has one.
    static func doviConfiguration(codecpar: UnsafeMutablePointer<AVCodecParameters>) -> AVDOVIDecoderConfigurationRecord? {
        sideData(codecpar, type: AV_PKT_DATA_DOVI_CONF)
    }

    /// The record the stream is signalled with: the container's, unless
    /// `DolbyVisionRecordPolicy` replaces or drops it.
    static func signalledDolbyVision(
        codecpar: UnsafeMutablePointer<AVCodecParameters>,
        firstRPUProfile: UInt8?,
        frameRate: Double
    ) -> AVDOVIDecoderConfigurationRecord? {
        DolbyVisionRecordPolicy.signalled(
            container: doviConfiguration(codecpar: codecpar),
            stream: DolbyVisionRecordPolicy.Stream(codecpar: codecpar, frameRate: frameRate),
            firstRPUProfile: firstRPUProfile
        )
    }

    /// One typed side-data entry from the codec parameters, where FFmpeg
    /// keeps container HDR/DoVi metadata.
    static func sideData<T>(_ codecpar: UnsafeMutablePointer<AVCodecParameters>, type: AVPacketSideDataType) -> T? {
        guard let entry = av_packet_side_data_get(
            codecpar.pointee.coded_side_data,
            codecpar.pointee.nb_coded_side_data,
            type
        ), let data = entry.pointee.data, entry.pointee.size >= MemoryLayout<T>.size else {
            return nil
        }
        return UnsafeRawPointer(data).loadUnaligned(as: T.self)
    }

    /// What the container declares, where libavformat keeps it.
    static func containerStaticMetadata(_ codecpar: UnsafeMutablePointer<AVCodecParameters>) -> HDRStaticMetadata {
        HDRStaticMetadata(
            masteringDisplay: masteringDisplayColorVolume(codecpar),
            contentLight: contentLightLevel(codecpar)
        )
    }

    /// The 24-byte big-endian mdcv payload: primaries in G,B,R order at
    /// 0.00002 steps, luminance at 0.0001 cd/m².
    static func masteringDisplayColorVolume(_ codecpar: UnsafeMutablePointer<AVCodecParameters>) -> Data? {
        guard let metadata: AVMasteringDisplayMetadata = sideData(codecpar, type: AV_PKT_DATA_MASTERING_DISPLAY_METADATA),
              metadata.has_primaries != 0, metadata.has_luminance != 0 else {
            return nil
        }
        let chromaticitySteps: Int64 = 50_000
        let luminanceSteps: Int64 = 10_000
        var payload = Data(capacity: 24)
        for primary in [metadata.display_primaries.1, metadata.display_primaries.2, metadata.display_primaries.0] {
            append(UInt16(clamping: rescale(primary.0, by: chromaticitySteps)), to: &payload)
            append(UInt16(clamping: rescale(primary.1, by: chromaticitySteps)), to: &payload)
        }
        append(UInt16(clamping: rescale(metadata.white_point.0, by: chromaticitySteps)), to: &payload)
        append(UInt16(clamping: rescale(metadata.white_point.1, by: chromaticitySteps)), to: &payload)
        append(UInt32(clamping: rescale(metadata.max_luminance, by: luminanceSteps)), to: &payload)
        append(UInt32(clamping: rescale(metadata.min_luminance, by: luminanceSteps)), to: &payload)
        return payload
    }

    /// 4-byte big-endian MaxCLL + MaxFALL (SEI content_light_level_info /
    /// clli box).
    static func contentLightLevel(_ codecpar: UnsafeMutablePointer<AVCodecParameters>) -> Data? {
        guard let metadata: AVContentLightMetadata = sideData(codecpar, type: AV_PKT_DATA_CONTENT_LIGHT_LEVEL),
              metadata.MaxCLL > 0 || metadata.MaxFALL > 0 else {
            return nil
        }
        var payload = Data(capacity: 4)
        append(UInt16(clamping: metadata.MaxCLL), to: &payload)
        append(UInt16(clamping: metadata.MaxFALL), to: &payload)
        return payload
    }

    /// The 8-byte big-endian `amve` / H.274 payload Apple uses for ambient
    /// HDR adaptation: illuminance at 1/10000 lux, then CIE x/y at 1/50000.
    static func ambientViewingEnvironment(
        _ codecpar: UnsafeMutablePointer<AVCodecParameters>
    ) -> Data? {
        guard let metadata: AVAmbientViewingEnvironment = sideData(
            codecpar,
            type: AV_PKT_DATA_AMBIENT_VIEWING_ENVIRONMENT
        ) else { return nil }
        return ambientViewingEnvironmentPayload(metadata)
    }

    static func ambientViewingEnvironmentPayload(
        _ metadata: AVAmbientViewingEnvironment
    ) -> Data? {
        guard metadata.ambient_illuminance.num > 0,
              metadata.ambient_illuminance.den > 0,
              metadata.ambient_light_x.den > 0,
              metadata.ambient_light_y.den > 0 else { return nil }
        var payload = Data(capacity: 8)
        append(UInt32(clamping: rescale(metadata.ambient_illuminance, by: 10_000)), to: &payload)
        append(UInt16(clamping: rescale(metadata.ambient_light_x, by: 50_000)), to: &payload)
        append(UInt16(clamping: rescale(metadata.ambient_light_y, by: 50_000)), to: &payload)
        return payload
    }

    /// The 24-byte dvcC/dvvC payload, as FFmpeg's ff_isom_put_dvcc_dvvc
    /// writes it.
    private static func doviConfigurationBox(_ record: AVDOVIDecoderConfigurationRecord) -> Data {
        var payload = Data(count: 24)
        payload[0] = record.dv_version_major
        payload[1] = record.dv_version_minor
        payload[2] = ((record.dv_profile & 0x7F) << 1) | ((record.dv_level & 0x3F) >> 5)
        payload[3] = ((record.dv_level & 0x1F) << 3)
            | (min(record.rpu_present_flag, 1) << 2)
            | (min(record.el_present_flag, 1) << 1)
            | min(record.bl_present_flag, 1)
        payload[4] = ((record.dv_bl_signal_compatibility_id & 0x0F) << 4)
            | ((record.dv_md_compression & 0x03) << 2)
        return payload
    }

    private static func rescale(_ value: AVRational, by steps: Int64) -> Int64 {
        let denominator = Int64(max(value.den, 1))
        return (Int64(value.num) * steps + denominator / 2) / denominator
    }

    private static func append(_ value: UInt16, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    private static func append(_ value: UInt32, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }
}
