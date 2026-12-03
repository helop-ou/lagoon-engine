import CoreVideo
import Foundation
import Libavcodec
import Libavutil
import Testing
@testable import LagoonEngine

@Suite("Speech timeline")
nonisolated struct SpeechTimelineTests {
    @Test func aWindowVotesForItsCentralHop() {
        var timeline = SpeechTimeline()
        timeline.record(speech: true, centredAt: 10.5, hop: 0.25)
        #expect(timeline.startFrame == 1_037)
        #expect(timeline.votes == [UInt8](repeating: 1, count: 26))
        timeline.record(speech: false, centredAt: 10.75, hop: 0.25)
        #expect(timeline.endSeconds == 10.88)
        #expect(timeline.votes[25] == 1)
        #expect(timeline.votes.suffix(25) == [UInt8](repeating: 0, count: 25))
    }

    @Test func aWindowBeforeTheFirstHeardIsNotEvidence() {
        var timeline = SpeechTimeline()
        timeline.record(speech: false, centredAt: 5, hop: 0.25)
        timeline.record(speech: true, centredAt: 2, hop: 0.25)
        #expect(timeline.startFrame == 487)
        #expect(!timeline.votes.contains(1))
    }

    @Test func shortGapsInsideSpeechCloseAndShortBlipsDrop() {
        let gap = SpeechTimeline.closedGapFrames
        let blip = SpeechTimeline.shortestRunFrames
        var votes: [UInt8] = []
        votes += [UInt8](repeating: 1, count: 30) + [UInt8](repeating: 0, count: gap)
        votes += [UInt8](repeating: 1, count: 30) + [UInt8](repeating: 0, count: gap + 1)
        votes += [UInt8](repeating: 1, count: 30) + [UInt8](repeating: 0, count: 40)
        votes += [UInt8](repeating: 1, count: blip - 1) + [UInt8](repeating: 0, count: 40)
        votes += [UInt8](repeating: 1, count: blip) + [UInt8](repeating: 0, count: 40)
        let speech = Self.timeline(votes).speech()
        #expect(speech[30..<(30 + gap)].allSatisfy { $0 == 1 })
        #expect(speech[(60 + gap)..<(61 + 2 * gap)].allSatisfy { $0 == 0 })
        let blipStart = 131 + 2 * gap
        #expect(speech[blipStart..<(blipStart + blip - 1)].allSatisfy { $0 == 0 })
        let runStart = blipStart + blip - 1 + 40
        #expect(speech[runStart..<(runStart + blip)].allSatisfy { $0 == 1 })
    }

    /// Votes from frame 0, one window per frame.
    private static func timeline(_ votes: [UInt8]) -> SpeechTimeline {
        var timeline = SpeechTimeline()
        for (frame, vote) in votes.enumerated() {
            timeline.record(speech: vote == 1, centredAt: (Double(frame) + 0.5) / 100, hop: 0.001)
        }
        return timeline
    }
}

/// Off the main actor, which the playback tests wait on: debug-build
/// matching and synthesis hold a thread for seconds.
@Suite("Speech detector")
nonisolated struct SpeechDetectorTests {
    @Test func speechIsPlacedByTheStampsNotBySampleCount() throws {
        let detector = try Self.detector(channels: 2)
        Self.hear(detector, channels: 2, from: 0, seconds: 2, loud: [0, 1])
        // A hole in the audio: the next packet is stamped 8 s later.
        Self.hear(detector, channels: 2, from: 10, seconds: 2, loud: [0, 1])
        detector.flush()
        let timeline = detector.timeline
        #expect(abs(timeline.startSeconds) < 0.06)
        #expect(Self.speechFraction(timeline, from: 0.2, to: 1.8) == 1)
        #expect(Self.speechFraction(timeline, from: 2.2, to: 9.8) == 0)
        #expect(Self.speechFraction(timeline, from: 10.2, to: 11.8) == 1)
    }

    @Test func aSurroundTrackIsHeardThroughItsCentre() throws {
        // 5.1: FL FR FC LFE BL BR.
        let fronts = try Self.detector(channels: 6)
        Self.hear(fronts, channels: 6, from: 0, seconds: 2, loud: [0, 1])
        fronts.flush()
        #expect(Self.speechFraction(fronts.timeline, from: 0.2, to: 1.8) == 0)

        let centre = try Self.detector(channels: 6)
        Self.hear(centre, channels: 6, from: 0, seconds: 2, loud: [2])
        centre.flush()
        #expect(Self.speechFraction(centre.timeline, from: 0.2, to: 1.8) == 1)
    }

    @Test func theDialogueMixTakesTheCentreOrTheMid() {
        func mix(_ channels: Int32) -> [Double] {
            var layout = AVChannelLayout()
            av_channel_layout_default(&layout, channels)
            defer { av_channel_layout_uninit(&layout) }
            return SpeechDetector.dialogueMix(for: &layout)
        }
        #expect(mix(1) == [1])
        #expect(mix(2) == [0.5, 0.5])
        #expect(mix(6) == [0, 0, 1, 0, 0, 0])
        #expect(mix(8) == [0, 0, 1, 0, 0, 0, 0, 0])
        var unspecified = AVChannelLayout()
        unspecified.order = AV_CHANNEL_ORDER_UNSPEC
        unspecified.nb_channels = 6
        #expect(SpeechDetector.dialogueMix(for: &unspecified) == [0, 0, 1, 0, 0, 0])
    }

    @Test func aRestartForgetsWhatWasHeard() throws {
        let detector = try Self.detector(channels: 2)
        Self.hear(detector, channels: 2, from: 0, seconds: 2, loud: [0, 1])
        detector.flush()
        detector.restart()
        #expect(detector.timeline.isEmpty)
        Self.hear(detector, channels: 2, from: 60, seconds: 2, loud: [0, 1])
        detector.flush()
        let timeline = detector.timeline
        #expect(abs(timeline.startSeconds - 60) < 0.06)
        #expect(Self.speechFraction(timeline, from: 60.2, to: 61.8) == 1)
    }

    @Test func aNewOverlapTakesEffectFromTheNextPacket() throws {
        let made = OverlapLog()
        let detector = try Self.detector(channels: 2, made: made)
        Self.hear(detector, channels: 2, from: 0, seconds: 1, loud: [0, 1])
        detector.flush()
        detector.setOverlap(SpeechDetector.watchingOverlap)
        Self.hear(detector, channels: 2, from: 1, seconds: 1, loud: [0, 1])
        detector.flush()
        #expect(made.all == [SpeechDetector.listeningOverlap, SpeechDetector.watchingOverlap])
    }

    @Test func audioBeyondTheBacklogIsDropped() throws {
        let gate = OneShotGate()
        let detector = try Self.detector(channels: 2, gate: gate)
        Self.hear(detector, channels: 2, from: 0, seconds: 60, loud: [0, 1])
        gate.signal()
        detector.flush()
        let end = detector.timeline.endSeconds
        #expect(end > SpeechDetector.backlogLimitSeconds - 1)
        #expect(end < SpeechDetector.backlogLimitSeconds + 2)
    }

    /// Through the demuxer: the selected track reaches the detector, and a
    /// seek starts it again where the seek landed.
    @Test func theDemuxerFeedsTheSelectedTrackAndRestartsOnSeek() throws {
        let url = try #require(Bundle.module.url(forResource: "minute", withExtension: "mp4", subdirectory: "AAC"))
        let demuxer = FFmpegDemuxer()
        demuxer.makeSpeechClassifier = { _, report in LoudnessClassifier(report: report) }
        try demuxer.open(url: url.path(percentEncoded: false), recommendedPixelBufferAttributes: CVPixelBufferAttributes())
        defer { demuxer.close() }
        let audio = try #require(demuxer.audioStreams.first)
        demuxer.setListensForSpeech(true)
        demuxer.selectAudio(streamIndex: audio.streamIndex)
        let detector = try #require(demuxer.speechDetector)

        try Self.read(demuxer, untilAudioPast: 20)
        detector.flush()
        #expect(detector.timeline.startSeconds < 0.1)
        #expect(detector.timeline.endSeconds > 15)
        #expect(Self.speechFraction(detector.timeline, from: 1, to: 15) == 1)

        try demuxer.seek(toSeconds: 40)
        try Self.read(demuxer, untilAudioPast: 50)
        detector.flush()
        #expect(detector.timeline.startSeconds > 25)
        #expect(detector.timeline.endSeconds > 45)

        demuxer.setListensForSpeech(false)
        #expect(demuxer.speechDetector == nil)
    }

    // MARK: - Helpers

    private static let rate: Int32 = 48_000
    private static let timeBase = AVRational(num: 1, den: rate)
    private static let packetSamples = 1_024

    private static func detector(channels: Int32, gate: OneShotGate? = nil, made: OverlapLog? = nil) throws -> SpeechDetector {
        var parameters: UnsafeMutablePointer<AVCodecParameters>? = avcodec_parameters_alloc()
        defer { avcodec_parameters_free(&parameters) }
        let current = try #require(parameters)
        current.pointee.codec_type = AVMEDIA_TYPE_AUDIO
        current.pointee.codec_id = AV_CODEC_ID_PCM_F32LE
        current.pointee.sample_rate = rate
        av_channel_layout_default(&current.pointee.ch_layout, channels)
        return try #require(SpeechDetector(
            codecpar: current,
            timeBase: timeBase,
            makeClassifier: { overlap, report in
                made?.append(overlap)
                return LoudnessClassifier(report: report, gate: gate)
            }
        ))
    }

    /// Interleaved float packets of 1,024 samples from `from` seconds, a
    /// tone at half scale on the `loud` channels and silence elsewhere.
    private static func hear(_ detector: SpeechDetector, channels: Int32, from: Double, seconds: Double, loud: Set<Int>) {
        let count = Int(seconds * Double(rate)) / packetSamples
        let start = Int64((from * Double(rate)).rounded())
        // One packet, reused: the classifier here only measures loudness.
        var tone = [Float](repeating: 0, count: packetSamples * Int(channels))
        for sample in 0..<packetSamples {
            let value = Float(sin(2 * Double.pi * 300 * Double(sample) / Double(rate)) * 0.5)
            for channel in loud where channel < Int(channels) {
                tone[sample * Int(channels) + channel] = value
            }
        }
        for index in 0..<count {
            var packet: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
            defer { av_packet_free(&packet) }
            let current = packet!
            av_new_packet(current, Int32(tone.count * MemoryLayout<Float>.size))
            tone.withUnsafeBytes { current.pointee.data!.update(from: $0.baseAddress!.assumingMemoryBound(to: UInt8.self), count: $0.count) }
            current.pointee.pts = start + Int64(index * packetSamples)
            current.pointee.dts = current.pointee.pts
            current.pointee.duration = Int64(packetSamples)
            detector.hear(current)
        }
    }

    private static func speechFraction(_ timeline: SpeechTimeline, from: Double, to: Double) -> Double {
        let speech = timeline.speech()
        let first = Int(from * SpeechTimeline.framesPerSecond) - timeline.startFrame
        let end = Int(to * SpeechTimeline.framesPerSecond) - timeline.startFrame
        guard first >= 0, end <= speech.count, end > first else { return -1 }
        return Double(speech[first..<end].reduce(0) { $0 + Int($1) }) / Double(end - first)
    }

    private static func read(_ demuxer: FFmpegDemuxer, untilAudioPast seconds: Double) throws {
        let detector = try #require(demuxer.speechDetector)
        for _ in 0..<20_000 {
            if case .endOfFile = demuxer.readNext() { return }
            detector.flush()
            if detector.timeline.endSeconds > seconds { return }
        }
    }
}

/// Speech wherever the signal is loud: one 0.1 s window per 0.1 s of audio.
private nonisolated final class LoudnessClassifier: SpeechClassifier {
    private let report: @Sendable (SpeechWindow) -> Void
    private let gate: OneShotGate?
    private var pending: [Float] = []
    private var pendingPosition: Int64 = 0

    init(report: @escaping @Sendable (SpeechWindow) -> Void, gate: OneShotGate? = nil) {
        self.report = report
        self.gate = gate
    }

    func analyze(_ samples: UnsafeBufferPointer<Float>, atFramePosition position: Int64) {
        gate?.passOnce()
        if position != pendingPosition + Int64(pending.count) {
            pending.removeAll()
            pendingPosition = position
        }
        pending += samples
        let block = 1_600
        while pending.count >= block {
            let power = pending[..<block].reduce(0) { $0 + $1 * $1 } / Float(block)
            report(SpeechWindow(
                centreSeconds: (Double(pendingPosition) + Double(block) / 2) / 16_000,
                hopSeconds: 0.1,
                isSpeech: power.squareRoot() > 0.02
            ))
            pending.removeFirst(block)
            pendingPosition += Int64(block)
        }
    }
}

@Suite("SoundAnalysis speech classifier")
struct SoundAnalysisSpeechClassifierTests {
    @Test func windowsLandAtTheFramePositionGiven() async throws {
        let windows = WindowLog()
        let classifier = try SoundAnalysisSpeechClassifier(overlap: SpeechDetector.listeningOverlap) { windows.append($0) }
        let rate = SoundAnalysisSpeechClassifier.sampleRate
        let tone = Self.tone(seconds: 3)
        var position = Int64(20 * rate)
        for start in stride(from: 0, to: tone.count, by: SpeechDetector.chunkSamples) {
            let chunk = tone[start..<min(start + SpeechDetector.chunkSamples, tone.count)]
            chunk.withUnsafeBufferPointer { classifier.analyze($0, atFramePosition: position) }
            position += Int64(chunk.count)
        }
        try await waitUntil { windows.all.contains { $0.centreSeconds > 22.4 } }
        let all = windows.all
        #expect(all.first.map { abs($0.centreSeconds - 20.5) < 0.01 } == true)
        #expect(all.allSatisfy { (20.5...22.5).contains($0.centreSeconds) })
        #expect(all.allSatisfy { abs($0.hopSeconds - 0.1) < 0.001 })
        #expect(!all.contains { $0.isSpeech })
    }

    /// Fed straight on after a jump in frame position, the analyzer labels
    /// the audio it held from before the jump with times after it.
    @Test func aHoleInTheAudioStartsAFreshAnalyzer() async throws {
        let windows = WindowLog()
        var parameters: UnsafeMutablePointer<AVCodecParameters>? = avcodec_parameters_alloc()
        defer { avcodec_parameters_free(&parameters) }
        let current = try #require(parameters)
        current.pointee.codec_type = AVMEDIA_TYPE_AUDIO
        current.pointee.codec_id = AV_CODEC_ID_PCM_F32LE
        current.pointee.sample_rate = 16_000
        av_channel_layout_default(&current.pointee.ch_layout, 1)
        let detector = try #require(SpeechDetector(
            codecpar: current,
            timeBase: AVRational(num: 1, den: 16_000),
            makeClassifier: { overlap, report in
                try SoundAnalysisSpeechClassifier(overlap: overlap) { window in
                    windows.append(window)
                    report(window)
                }
            }
        ))
        let tone = Self.tone(seconds: 3)
        for startSeconds in [20.0, 60.0] {
            for start in stride(from: 0, to: tone.count, by: 1_024) {
                let samples = tone[start..<min(start + 1_024, tone.count)]
                var packet: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
                defer { av_packet_free(&packet) }
                let held = try #require(packet)
                av_new_packet(held, Int32(samples.count * MemoryLayout<Float>.size))
                samples.withUnsafeBytes { held.pointee.data!.update(from: $0.baseAddress!.assumingMemoryBound(to: UInt8.self), count: $0.count) }
                held.pointee.pts = Int64(startSeconds * 16_000) + Int64(start)
                held.pointee.duration = Int64(samples.count)
                detector.hear(held)
            }
        }
        detector.flush()
        try await waitUntil { windows.all.contains { $0.centreSeconds > 62.4 } }
        let all = windows.all
        #expect(all.contains { $0.centreSeconds < 23 })
        #expect(
            !all.contains { $0.centreSeconds > 22.6 && $0.centreSeconds < 60.45 },
            "\(all.map { String(format: "%.2f", $0.centreSeconds) })"
        )
    }

    /// A 300 Hz tone at 16 kHz: a sound, but not speech.
    private static func tone(seconds: Double) -> [Float] {
        let rate = SoundAnalysisSpeechClassifier.sampleRate
        return (0..<Int(seconds * rate)).map { Float(sin(2 * Double.pi * 300 * Double($0) / rate) * 0.25) }
    }
}

/// Holds the first caller until opened, and no one after: the detector
/// makes a new classifier after the gap its dropped backlog leaves, and that
/// one must not wait for a second opening that never comes.
private nonisolated final class OneShotGate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var held = false

    func passOnce() {
        let first = lock.withLock {
            defer { held = true }
            return !held
        }
        if first { semaphore.wait() }
    }

    func signal() {
        semaphore.signal()
    }
}

private nonisolated final class OverlapLog: @unchecked Sendable {
    private let lock = NSLock()
    private var overlaps: [Double] = []

    var all: [Double] { lock.withLock { overlaps } }

    func append(_ overlap: Double) {
        lock.withLock { overlaps.append(overlap) }
    }
}

private nonisolated final class WindowLog: @unchecked Sendable {
    private let lock = NSLock()
    private var windows: [SpeechWindow] = []

    var all: [SpeechWindow] { lock.withLock { windows } }

    func append(_ window: SpeechWindow) {
        lock.withLock { windows.append(window) }
    }
}
