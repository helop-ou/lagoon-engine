import Foundation
import Libavcodec
import Libavutil
import Libswresample

/// Hears where one audio track holds speech. The demux queue hands it the
/// track's packets and moves on. Decoding, mixing down to the dialogue
/// channel and classifying run on the detector's own queue, from its own
/// decoder: the playback decoder's output may be shaped, downmixed or absent
/// when the track passes through compressed.
///
/// Speech is placed by the packets' timestamps, never by counting samples,
/// so a track with holes in its audio stays in step.
nonisolated final class SpeechDetector: @unchecked Sendable {
    static let sampleRate = Int64(SoundAnalysisSpeechClassifier.sampleRate)
    /// Audio queued for the detector beyond this is dropped, so a burst of
    /// reading after a seek costs no memory.
    static let backlogLimitSeconds = 30.0
    /// A timestamp further than this from where the last frame ended starts
    /// the audio again there. Within it, jitter in the container's stamps is
    /// ignored.
    static let discontinuitySamples: Int64 = 1_600
    static let chunkSamples = 4_096
    /// What a packet without a duration counts toward the backlog.
    static let unstampedPacketSeconds = 0.02
    /// Fine enough to find a fit within a few minutes.
    static let listeningOverlap = 0.9
    /// A fifth of the cost. Enough to keep checking a fit already found.
    static let watchingOverlap = 0.5

    private let queue = DispatchQueue(label: "ee.helop.lagoon.speech", qos: .utility)
    private let timeBase: AVRational
    private let makeClassifier: SpeechClassifierFactory.Make

    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var mailbox: [SpeechPacket] = []
    private var queuedSeconds = 0.0
    private var draining = false
    private var accepting = true
    private var unavailable = false
    private var overlap = SpeechDetector.listeningOverlap
    private var heard = SpeechTimeline()

    // Detector queue only.
    private let codecContext: UnsafeMutablePointer<AVCodecContext>
    private let frame: UnsafeMutablePointer<AVFrame>
    private var resampler: OpaquePointer?
    private var resamplerInputFormat = AV_SAMPLE_FMT_NONE
    private var resamplerInputRate: Int32 = 0
    private var resamplerInputLayout = AVChannelLayout()
    private var classifier: SpeechClassifier?
    private var classifierOverlap: Double?
    private var activeGeneration: UInt64?
    private var converted: [Float] = []
    private var convertedCount = 0
    private var chunk: [Float] = []
    /// Media time, in samples at 16 kHz, of `chunk[0]`. Nil until the first
    /// stamped frame after a restart.
    private var chunkPosition: Int64?
    /// Converted samples still to drop because they fall before media time 0.
    private var leadingSamplesToDrop: Int64 = 0

    /// Nil when there is no decoder for the track.
    init?(
        codecpar: UnsafePointer<AVCodecParameters>,
        timeBase: AVRational,
        makeClassifier: @escaping SpeechClassifierFactory.Make = SpeechClassifierFactory.soundAnalysis
    ) {
        guard let codec = avcodec_find_decoder(codecpar.pointee.codec_id),
              let context = avcodec_alloc_context3(codec) else { return nil }
        context.pointee.pkt_timebase = timeBase
        guard avcodec_parameters_to_context(context, codecpar) >= 0,
              avcodec_open2(context, codec, nil) >= 0,
              let frame = av_frame_alloc() else {
            var pointer: UnsafeMutablePointer<AVCodecContext>? = context
            avcodec_free_context(&pointer)
            return nil
        }
        codecContext = context
        self.frame = frame
        self.timeBase = timeBase
        self.makeClassifier = makeClassifier
        chunk.reserveCapacity(Self.chunkSamples * 2)
    }

    deinit {
        if resampler != nil {
            swr_free(&resampler)
        }
        av_channel_layout_uninit(&resamplerInputLayout)
        var framePointer: UnsafeMutablePointer<AVFrame>? = frame
        av_frame_free(&framePointer)
        var contextPointer: UnsafeMutablePointer<AVCodecContext>? = codecContext
        avcodec_free_context(&contextPointer)
    }

    /// Speech heard since the last restart.
    var timeline: SpeechTimeline {
        lock.withLock { heard }
    }

    /// The classifier could not be made here. Nothing will be heard.
    var isUnavailable: Bool {
        lock.withLock { unavailable }
    }

    /// Takes a reference to the packet's payload and returns at once. Call
    /// from one queue, in decode order, with media-time stamps.
    func hear(_ packet: UnsafeMutablePointer<AVPacket>) {
        let seconds = packet.pointee.duration > 0
            ? Double(packet.pointee.duration) * Double(timeBase.num) / Double(max(timeBase.den, 1))
            : Self.unstampedPacketSeconds
        let schedule: Bool? = lock.withLock {
            guard accepting, !unavailable, queuedSeconds + seconds <= Self.backlogLimitSeconds,
                  let held = SpeechPacket(cloning: packet, seconds: seconds, generation: generation) else { return nil }
            mailbox.append(held)
            queuedSeconds += seconds
            guard !draining else { return false }
            draining = true
            return true
        }
        guard schedule == true else { return }
        queue.async { [weak self] in self?.drain() }
    }

    /// For a seek or a stall: forgets what was heard and drops queued audio.
    /// Audio heard next is placed afresh from its own stamps.
    func restart() {
        lock.withLock {
            generation &+= 1
            mailbox.removeAll()
            queuedSeconds = 0
            heard = SpeechTimeline()
        }
    }

    /// Takes effect from the next packet decoded.
    func setOverlap(_ overlap: Double) {
        lock.withLock { self.overlap = overlap }
    }

    /// Stops taking audio and drops what is queued. Late classifier windows
    /// are ignored.
    func stop() {
        lock.withLock {
            accepting = false
            generation &+= 1
            mailbox.removeAll()
            queuedSeconds = 0
        }
    }

    /// Blocks until the queued audio is decoded, then classifies what was
    /// held back for a full chunk.
    func flush() {
        queue.sync {
            let current = lock.withLock { generation }
            guard activeGeneration == current else { return }
            analyzeChunk()
        }
    }

    private func drain() {
        while true {
            let batch: [SpeechPacket]? = lock.withLock {
                guard !mailbox.isEmpty else {
                    draining = false
                    return nil
                }
                defer { mailbox.removeAll(keepingCapacity: true) }
                return mailbox
            }
            guard let batch else { return }
            for packet in batch {
                let current: (generation: UInt64, overlap: Double)? = lock.withLock {
                    queuedSeconds = max(queuedSeconds - packet.seconds, 0)
                    return packet.generation == generation ? (generation, overlap) : nil
                }
                guard let current else { continue }
                if activeGeneration != current.generation {
                    begin(generation: current.generation, overlap: current.overlap)
                } else if classifierOverlap != current.overlap {
                    analyzeChunk()
                    renewClassifier(overlap: current.overlap)
                }
                decode(packet)
            }
        }
    }

    private func begin(generation: UInt64, overlap: Double) {
        avcodec_flush_buffers(codecContext)
        if resampler != nil {
            swr_free(&resampler)
        }
        resamplerInputFormat = AV_SAMPLE_FMT_NONE
        chunk.removeAll(keepingCapacity: true)
        chunkPosition = nil
        leadingSamplesToDrop = 0
        activeGeneration = generation
        renewClassifier(overlap: overlap)
    }

    /// A classifier left without one stays nil, and the audio queued for it
    /// is decoded for nothing until the mailbox empties.
    private func renewClassifier(overlap: Double) {
        classifier = nil
        classifierOverlap = overlap
        guard let generation = activeGeneration else { return }
        do {
            classifier = try makeClassifier(overlap) { [weak self] window in
                self?.record(window, generation: generation)
            }
        } catch {
            lock.withLock {
                unavailable = true
                mailbox.removeAll()
                queuedSeconds = 0
            }
        }
    }

    private func record(_ window: SpeechWindow, generation: UInt64) {
        lock.withLock {
            guard generation == self.generation else { return }
            heard.record(speech: window.isSpeech, centredAt: window.centreSeconds, hop: window.hopSeconds)
        }
    }

    private func decode(_ packet: SpeechPacket) {
        guard avcodec_send_packet(codecContext, packet.packet) >= 0 else { return }
        while avcodec_receive_frame(codecContext, frame) >= 0 {
            place(frame)
            av_frame_unref(frame)
        }
    }

    private func place(_ frame: UnsafeMutablePointer<AVFrame>) {
        let stamp = frame.pointee.best_effort_timestamp != Int64.min
            ? frame.pointee.best_effort_timestamp
            : frame.pointee.pts
        let start: Int64? = stamp == Int64.min ? nil : Int64(
            (Double(stamp) * Double(timeBase.num) / Double(max(timeBase.den, 1)) * Double(Self.sampleRate)).rounded()
        )
        if let chunkPosition {
            let continuation = chunkPosition + Int64(chunk.count)
            if let start, start - continuation > Self.discontinuitySamples {
                analyzeChunk()
                self.chunkPosition = start
                // SoundAnalysis keeps the last window's audio across a jump in
                // frame position and labels it with the new one.
                renewClassifier(overlap: classifierOverlap ?? Self.listeningOverlap)
            } else if let start, continuation - start > Self.discontinuitySamples {
                return
            }
        } else {
            guard let start else { return }
            chunkPosition = max(start, 0)
            leadingSamplesToDrop = max(-start, 0)
        }
        guard convert(frame) else { return }
        var samples = converted[..<convertedCount]
        if leadingSamplesToDrop > 0 {
            let dropped = min(Int(leadingSamplesToDrop), samples.count)
            samples = samples.dropFirst(dropped)
            leadingSamplesToDrop -= Int64(dropped)
        }
        chunk.append(contentsOf: samples)
        if chunk.count >= Self.chunkSamples {
            analyzeChunk()
        }
    }

    private func analyzeChunk() {
        guard let position = chunkPosition, !chunk.isEmpty else { return }
        chunk.withUnsafeBufferPointer { classifier?.analyze($0, atFramePosition: position) }
        chunkPosition = position + Int64(chunk.count)
        chunk.removeAll(keepingCapacity: true)
    }

    /// Mixes the frame down to its dialogue channel at 16 kHz into `converted`.
    private func convert(_ frame: UnsafeMutablePointer<AVFrame>) -> Bool {
        let format = AVSampleFormat(rawValue: frame.pointee.format)
        let rate = frame.pointee.sample_rate
        if resampler == nil || format != resamplerInputFormat || rate != resamplerInputRate
            || av_channel_layout_compare(&frame.pointee.ch_layout, &resamplerInputLayout) != 0 {
            guard rebuildResampler(for: frame) else { return false }
        }
        let inputSamples = frame.pointee.nb_samples
        let capacity = Int(swr_get_out_samples(resampler, inputSamples)) + 64
        if converted.count < capacity {
            converted = [Float](repeating: 0, count: capacity)
        }
        let inputs = UnsafeMutableRawPointer(frame.pointee.extended_data)?
            .assumingMemoryBound(to: UnsafePointer<UInt8>?.self)
        let produced = converted.withUnsafeMutableBytes { bytes -> Int32 in
            var output: UnsafeMutablePointer<UInt8>? = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return withUnsafeMutablePointer(to: &output) {
                swr_convert(resampler, $0, Int32(capacity), inputs, inputSamples)
            }
        }
        guard produced >= 0 else { return false }
        convertedCount = Int(produced)
        return true
    }

    private func rebuildResampler(for frame: UnsafeMutablePointer<AVFrame>) -> Bool {
        if resampler != nil {
            swr_free(&resampler)
        }
        resamplerInputFormat = AV_SAMPLE_FMT_NONE
        av_channel_layout_uninit(&resamplerInputLayout)
        var mono = AVChannelLayout()
        av_channel_layout_default(&mono, 1)
        defer { av_channel_layout_uninit(&mono) }
        var context: OpaquePointer?
        let format = AVSampleFormat(rawValue: frame.pointee.format)
        guard swr_alloc_set_opts2(
            &context,
            &mono, AV_SAMPLE_FMT_FLT, Int32(Self.sampleRate),
            &frame.pointee.ch_layout, format, frame.pointee.sample_rate,
            0, nil
        ) >= 0 else {
            swr_free(&context)
            return false
        }
        let matrix = Self.dialogueMix(for: &frame.pointee.ch_layout)
        guard swr_set_matrix(context, matrix, Int32(matrix.count)) >= 0, swr_init(context) >= 0 else {
            swr_free(&context)
            return false
        }
        resampler = context
        resamplerInputFormat = format
        resamplerInputRate = frame.pointee.sample_rate
        av_channel_layout_copy(&resamplerInputLayout, &frame.pointee.ch_layout)
        return true
    }

    /// The weight of each input channel in the mono signal: the centre of a
    /// surround track, which carries the dialogue, or the mid of a stereo
    /// one. A surround track's front pair carries almost none.
    static func dialogueMix(for layout: UnsafePointer<AVChannelLayout>) -> [Double] {
        let count = Int(max(layout.pointee.nb_channels, 1))
        var named = AVChannelLayout()
        defer { av_channel_layout_uninit(&named) }
        if layout.pointee.order == AV_CHANNEL_ORDER_UNSPEC || av_channel_layout_copy(&named, layout) < 0 {
            av_channel_layout_default(&named, Int32(count))
        }
        func index(_ channel: AVChannel) -> Int? {
            let found = Int(av_channel_layout_index_from_channel(&named, channel))
            return found >= 0 && found < count ? found : nil
        }
        var weights = [Double](repeating: 0, count: count)
        if count >= 3, let centre = index(AV_CHAN_FRONT_CENTER) {
            weights[centre] = 1
        } else if let left = index(AV_CHAN_FRONT_LEFT), let right = index(AV_CHAN_FRONT_RIGHT) {
            weights[left] = 0.5
            weights[right] = 0.5
        } else if count == 1 {
            weights[0] = 1
        } else {
            weights = [Double](repeating: 1 / Double(count), count: count)
        }
        return weights
    }
}

/// An audio packet detached from the demuxer's reusable one. The clone shares
/// the refcounted payload.
private nonisolated final class SpeechPacket {
    let packet: UnsafeMutablePointer<AVPacket>
    let seconds: Double
    let generation: UInt64

    init?(cloning source: UnsafeMutablePointer<AVPacket>, seconds: Double, generation: UInt64) {
        guard let clone = av_packet_clone(source) else { return nil }
        packet = clone
        self.seconds = seconds
        self.generation = generation
    }

    deinit {
        var pointer: UnsafeMutablePointer<AVPacket>? = packet
        av_packet_free(&pointer)
    }
}
