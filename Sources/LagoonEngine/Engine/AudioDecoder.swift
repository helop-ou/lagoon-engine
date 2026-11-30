import AudioToolbox
import CoreMedia
import Foundation
import Libavcodec
import Libavutil
import Libswresample

/// Decodes codecs CoreAudio won't take compressed (DTS, TrueHD, FLAC, Opus,
/// Vorbis, …), and every codec while `AudioShaping` is on, into interleaved
/// Float32 LPCM. Runs on the demux queue.
nonisolated final class AudioDecoder {
    private let codecContext: UnsafeMutablePointer<AVCodecContext>
    private let frame: UnsafeMutablePointer<AVFrame>
    private let timeBase: AVRational
    private let sampleRate: Int32
    private let channels: Int32
    private var resampler: OpaquePointer?
    /// What the resampler was built for. A stream can change any of the three
    /// mid-way (a TV recording joining a stereo advert to a 5.1 programme),
    /// and a resampler built for six planes reads past a two-plane frame.
    private var resamplerInputFormat = AV_SAMPLE_FMT_NONE
    private var resamplerInputRate: Int32 = 0
    private var resamplerInputLayout = AVChannelLayout()
    /// The declared layout `formatDescription` promises, or the channel
    /// limit's; every rebuild resamples to it, never to what the decoder
    /// reports now.
    private var outputLayout = AVChannelLayout()
    private let shaping: AudioShaping
    private var shaper: AudioShaper?

    /// Fixed from the stream's declared rate and layout, so the renderer
    /// format never changes mid-stream.
    let formatDescription: CMFormatDescription

    // TrueHD emits 40-sample frames; coalesce into ~2048-sample buffers.
    // swresample writes straight into this reused buffer, so a tiny frame
    // costs no allocation.
    private var pendingSamples = NSMutableData()
    private var pendingSampleCount = 0
    private var pendingStartSeconds: Double?
    /// Sample-accurate end of everything emitted. Buffers anchor here, not to
    /// container pts: 1 ms Matroska stamps on 0.83 ms TrueHD frames jitter
    /// every boundary, heard as clicking.
    private var continuationSeconds: Double?

    init?(codecpar: UnsafeMutablePointer<AVCodecParameters>, timeBase: AVRational, shaping: AudioShaping = .off) {
        guard let codec = avcodec_find_decoder(codecpar.pointee.codec_id),
              let context = avcodec_alloc_context3(codec) else {
            return nil
        }
        guard avcodec_parameters_to_context(context, codecpar) >= 0 else {
            var ctx: UnsafeMutablePointer<AVCodecContext>? = context
            avcodec_free_context(&ctx)
            return nil
        }
        context.pointee.pkt_timebase = timeBase
        var options: OpaquePointer?
        for (name, value) in Self.openOptions(for: codecpar.pointee.codec_id) {
            av_dict_set(&options, name, value, 0)
        }
        defer { av_dict_free(&options) }
        guard avcodec_open2(context, codec, &options) >= 0, let frame = av_frame_alloc() else {
            var ctx: UnsafeMutablePointer<AVCodecContext>? = context
            avcodec_free_context(&ctx)
            return nil
        }

        let rate = max(codecpar.pointee.sample_rate, 1)
        let declaredChannels = max(codecpar.pointee.ch_layout.nb_channels, 1)
        var layout = AVChannelLayout()
        if codecpar.pointee.ch_layout.order == AV_CHANNEL_ORDER_UNSPEC
            || av_channel_layout_copy(&layout, &codecpar.pointee.ch_layout) < 0 {
            av_channel_layout_default(&layout, declaredChannels)
        }
        var describedLayout = codecpar.pointee.ch_layout
        var channelCount = declaredChannels
        if let limit = shaping.channelLimit, declaredChannels > limit.rawValue {
            av_channel_layout_uninit(&layout)
            av_channel_layout_default(&layout, limit.rawValue)
            describedLayout = layout
            channelCount = limit.rawValue
        }
        guard let description = Self.lpcmFormatDescription(
            sampleRate: rate,
            channels: channelCount,
            layout: describedLayout
        ) else {
            av_channel_layout_uninit(&layout)
            var ctx: UnsafeMutablePointer<AVCodecContext>? = context
            avcodec_free_context(&ctx)
            var framePtr: UnsafeMutablePointer<AVFrame>? = frame
            av_frame_free(&framePtr)
            return nil
        }

        codecContext = context
        self.frame = frame
        self.timeBase = timeBase
        sampleRate = rate
        channels = channelCount
        formatDescription = description
        outputLayout = layout
        self.shaping = shaping
        if shaping.isActive {
            shaper = AudioShaper(shaping: shaping, sampleRate: rate, channels: Int(channelCount))
        }
        pendingSamples = NSMutableData(
            capacity: 2048 * Int(channelCount) * MemoryLayout<Float32>.size
        ) ?? NSMutableData()
    }

    /// What the decoder is opened with. AC-3 and E-AC-3 carry gain words
    /// that compress the programme, and libavcodec applies them unless told
    /// not to. Apple's decoder, which plays the same track passed through,
    /// ignores them, so decoding here must not make a track quieter and
    /// flatter than it is there. Night mode is the one place that compresses.
    static func openOptions(for codec: AVCodecID) -> [String: String] {
        switch codec {
        case AV_CODEC_ID_AC3, AV_CODEC_ID_EAC3: ["drc_scale": "0"]
        default: [:]
        }
    }

    deinit {
        if resampler != nil {
            swr_free(&resampler)
        }
        av_channel_layout_uninit(&resamplerInputLayout)
        av_channel_layout_uninit(&outputLayout)
        var framePtr: UnsafeMutablePointer<AVFrame>? = frame
        av_frame_free(&framePtr)
        var ctx: UnsafeMutablePointer<AVCodecContext>? = codecContext
        avcodec_free_context(&ctx)
    }

    func decode(packet: UnsafeMutablePointer<AVPacket>) -> [CMSampleBuffer] {
        guard avcodec_send_packet(codecContext, packet) >= 0 else { return [] }
        var buffers: [CMSampleBuffer] = []
        while avcodec_receive_frame(codecContext, frame) >= 0 {
            accumulate(frame, into: &buffers)
            av_frame_unref(frame)
        }
        return buffers
    }

    func flush() {
        avcodec_flush_buffers(codecContext)
        pendingSamples.length = 0
        pendingSampleCount = 0
        pendingStartSeconds = nil
        continuationSeconds = nil
        shaper?.reset()
    }

    /// End of stream: emits the remaining frames, then flushes so a later
    /// seek can reuse the decoder.
    func drain() -> [CMSampleBuffer] {
        var buffers: [CMSampleBuffer] = []
        avcodec_send_packet(codecContext, nil)
        while avcodec_receive_frame(codecContext, frame) >= 0 {
            accumulate(frame, into: &buffers)
            av_frame_unref(frame)
        }
        emitPending(into: &buffers)
        avcodec_flush_buffers(codecContext)
        return buffers
    }

    /// A decoded frame from elsewhere, as `decode` would pass one on. Tests
    /// feed synthetic frames here: libavcodec here has no encoders to make a
    /// stream that changes shape.
    func append(decodedFrame: UnsafeMutablePointer<AVFrame>) -> [CMSampleBuffer] {
        var buffers: [CMSampleBuffer] = []
        accumulate(decodedFrame, into: &buffers)
        return buffers
    }

    // MARK: - Frame → coalesced LPCM

    private func accumulate(_ frame: UnsafeMutablePointer<AVFrame>, into buffers: inout [CMSampleBuffer]) {
        let frameSeconds: Double? = frame.pointee.pts == Int64.min
            ? nil
            : Double(frame.pointee.pts) * Double(timeBase.num) / Double(max(timeBase.den, 1))

        // A pts jump beyond quantization is a gap: emit and re-anchor.
        let expected = pendingStartSeconds.map { $0 + Double(pendingSampleCount) / Double(sampleRate) }
            ?? continuationSeconds
        if let frameSeconds, let expected, abs(frameSeconds - expected) > 0.05 {
            emitPending(into: &buffers)
            continuationSeconds = nil
        }

        guard let convertedSamples = appendConverted(frame) else { return }
        if pendingStartSeconds == nil {
            pendingStartSeconds = continuationSeconds ?? frameSeconds
        }
        pendingSampleCount += convertedSamples

        if pendingSampleCount >= 2048 {
            emitPending(into: &buffers)
        }
    }

    /// Converts directly into the coalescing buffer, rebuilding the resampler
    /// whenever the input's format, rate or layout moves.
    private func appendConverted(_ frame: UnsafeMutablePointer<AVFrame>) -> Int? {
        let inputFormat = AVSampleFormat(rawValue: frame.pointee.format)
        let inputRate = frame.pointee.sample_rate
        let layoutChanged = av_channel_layout_compare(&frame.pointee.ch_layout, &resamplerInputLayout) != 0
        if resampler == nil || resamplerInputFormat != inputFormat || resamplerInputRate != inputRate || layoutChanged {
            if resampler != nil {
                swr_free(&resampler)
            }
            resamplerInputFormat = AV_SAMPLE_FMT_NONE
            av_channel_layout_uninit(&resamplerInputLayout)
            var context: OpaquePointer?
            let status = swr_alloc_set_opts2(
                &context,
                &outputLayout, AV_SAMPLE_FMT_FLT, sampleRate,
                &frame.pointee.ch_layout, inputFormat, inputRate,
                0, nil
            )
            if status >= 0, let matrix = AudioShapingMatrix.coefficients(
                from: &frame.pointee.ch_layout,
                to: &outputLayout,
                liftingCentre: shaping.dialogueBoost
            ) {
                swr_set_matrix(context, matrix, Int32(AudioShapingMatrix.stride))
            }
            guard status >= 0, swr_init(context) >= 0 else {
                swr_free(&context)
                return nil
            }
            resampler = context
            resamplerInputFormat = inputFormat
            resamplerInputRate = inputRate
            av_channel_layout_copy(&resamplerInputLayout, &frame.pointee.ch_layout)
            shaper?.liftsSpeechBand = av_channel_layout_index_from_channel(
                &frame.pointee.ch_layout, AV_CHAN_FRONT_CENTER
            ) < 0
        }

        let inSamples = Int(frame.pointee.nb_samples)
        // Upsampling a lower-rate stretch needs more room than it came in.
        let capacity = Int(swr_get_out_samples(resampler, Int32(inSamples))) + 256
        let bytesPerFrame = Int(channels) * MemoryLayout<Float32>.size
        let previousLength = pendingSamples.length
        pendingSamples.length = previousLength + capacity * bytesPerFrame
        var outPointer: UnsafeMutablePointer<UInt8>? = pendingSamples.mutableBytes
            .advanced(by: previousLength)
            .assumingMemoryBound(to: UInt8.self)
        let inPointers = UnsafeMutableRawPointer(frame.pointee.extended_data)?
            .assumingMemoryBound(to: UnsafePointer<UInt8>?.self)
        let convertedSamples = withUnsafeMutablePointer(to: &outPointer) { outArray in
            swr_convert(resampler, outArray, Int32(capacity), inPointers, Int32(inSamples))
        }
        guard convertedSamples > 0 else {
            pendingSamples.length = previousLength
            return nil
        }
        pendingSamples.length = previousLength + Int(convertedSamples) * bytesPerFrame
        return Int(convertedSamples)
    }

    private func emitPending(into buffers: inout [CMSampleBuffer]) {
        defer {
            // Length only: keeps the allocation.
            pendingSamples.length = 0
            pendingSampleCount = 0
            pendingStartSeconds = nil
        }
        guard pendingSampleCount > 0 else { return }
        if let start = pendingStartSeconds {
            continuationSeconds = start + Double(pendingSampleCount) / Double(sampleRate)
        }
        shaper?.process(pendingSamples.mutableBytes.assumingMemoryBound(to: Float.self), frames: pendingSampleCount)
        guard let buffer = makeSampleBuffer(
            data: pendingSamples,
            samples: pendingSampleCount,
            startSeconds: pendingStartSeconds
        ) else { return }
        buffers.append(buffer)
    }

    /// Copies the LPCM into a CoreMedia-owned block. A zero-copy handoff via
    /// CMBlockBufferCustomBlockSource leaked the whole stream (~2.3 MB/s on
    /// TrueHD 7.1) until jetsam killed the app. The copy costs ~0.03% of a core.
    private func makeSampleBuffer(data: NSMutableData, samples: Int, startSeconds: Double?) -> CMSampleBuffer? {
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: data.length,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: data.length,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == noErr, let blockBuffer else { return nil }
        guard CMBlockBufferReplaceDataBytes(
            with: data.bytes,
            blockBuffer: blockBuffer,
            offsetIntoDestination: 0,
            dataLength: data.length
        ) == noErr else { return nil }

        // Timescale is the sample rate so buffers are exactly adjacent;
        // 90 kHz rounding is audible as clicks.
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: sampleRate),
            presentationTimeStamp: startSeconds.map {
                CMTime(value: CMTimeValue(($0 * Double(sampleRate)).rounded()), timescale: sampleRate)
            } ?? .invalid,
            decodeTimeStamp: .invalid
        )
        var sampleSize = Int(channels) * MemoryLayout<Float32>.size
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: samples,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        ) == noErr else { return nil }
        return sampleBuffer
    }

    // MARK: - Format description

    private static func lpcmFormatDescription(
        sampleRate: Int32,
        channels: Int32,
        layout: AVChannelLayout
    ) -> CMFormatDescription? {
        let bytesPerFrame = UInt32(channels) * UInt32(MemoryLayout<Float32>.size)
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var channelLayout = coreAudioLayout(for: layout, channels: channels)
        var description: CMFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: MemoryLayout<AudioChannelLayout>.size,
            layout: &channelLayout,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &description
        )
        return status == noErr ? description : nil
    }

    /// FFmpeg's native mask and CoreAudio's bitmap agree on the first 18
    /// bits (FL…TBR), so a mask under 1<<18 maps straight across. Anything
    /// else falls back to discrete channels.
    private static func coreAudioLayout(for layout: AVChannelLayout, channels: Int32) -> AudioChannelLayout {
        var result = AudioChannelLayout()
        let mask: UInt64 = layout.order == AV_CHANNEL_ORDER_NATIVE ? layout.u.mask : 0
        if mask != 0, mask < (1 << 18) {
            result.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelBitmap
            result.mChannelBitmap = AudioChannelBitmap(rawValue: UInt32(mask))
        } else if channels == 1 {
            result.mChannelLayoutTag = kAudioChannelLayoutTag_Mono
        } else if channels == 2 {
            result.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        } else {
            result.mChannelLayoutTag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)
        }
        return result
    }
}
