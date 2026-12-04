import CoreMedia
import CoreVideo
import Foundation
import Libavutil
import Testing
@testable import LagoonEngine

/// Off the main actor, which the playback tests wait on: a debug build takes
/// seconds to filter a minute of audio.
@Suite("Loudness")
nonisolated struct LoudnessTests {
    // MARK: - Meter

    @Test func kWeightingAt48kIsTheStandardsTable() {
        let weighting = KWeighting(sampleRate: 48_000)
        #expect(abs(weighting.shelf.b0 - 1.53512485958697) < 1e-9)
        #expect(abs(weighting.shelf.b1 + 2.69169618940638) < 1e-9)
        #expect(abs(weighting.shelf.b2 - 1.19839281085285) < 1e-9)
        #expect(abs(weighting.shelf.a1 + 1.69065929318241) < 1e-9)
        #expect(abs(weighting.shelf.a2 - 0.73248077421585) < 1e-9)
        #expect(abs(weighting.highPass.a1 + 1.99004745483398) < 1e-9)
        #expect(abs(weighting.highPass.a2 - 0.99007225036621) < 1e-9)
    }

    /// BS.1770's own check: a full-scale 997 Hz tone in one front channel.
    @Test func aFullScaleToneInOneFrontChannelReadsMinusThree() throws {
        let tone = Self.tone(997, decibels: 0, seconds: 5, channels: 2, sounding: [0])
        let reading = try #require(Self.measure([tone], weights: [1, 1]))
        #expect(abs(reading.loudness + 3.01) < 0.05, "\(reading)")
    }

    /// EBU Tech 3341's gating case, at half its lengths: the stretches 13 dB
    /// down fall under the relative gate and the near-silent ones under the
    /// absolute one. Ungated, the same audio reads -24.2.
    @Test func quietStretchesAreGatedOut() throws {
        let stretches: [(Float, Double)] = [(-72, 5), (-36, 5), (-23, 30), (-36, 5), (-72, 5)]
        let audio = stretches.map { Self.tone(1_000, decibels: $0.0, seconds: $0.1, channels: 2, sounding: [0, 1]) }
        let reading = try #require(Self.measure(audio, weights: [1, 1]))
        #expect(abs(reading.loudness + 23) < 0.1, "\(reading)")
    }

    /// A tone on for 100 ms and off for 100 ms. Every 400 ms block holds
    /// half of it and reads 3 dB under the tone. A shorter block would read
    /// the tone itself and gate the gaps out.
    @Test func aBlockIsFourHundredMilliseconds() throws {
        var pulsed = Self.tone(1_000, decibels: -20, seconds: 10, channels: 2, sounding: [0, 1])
        for index in pulsed.indices where (index / 2 / 4_800) % 2 == 1 {
            pulsed[index] = 0
        }
        let reading = try #require(Self.measure([pulsed], weights: [1, 1]))
        #expect(abs(reading.loudness + 23.01) < 0.1, "\(reading)")
    }

    @Test func blocksUnderTheAbsoluteGateNeverCount() throws {
        let history = LoudnessHistory()
        for _ in 0..<90 { history.add(blockEnergy: Self.energy(ofLoudness: -75)) }
        #expect(history.integrated == nil)
        for _ in 0..<10 { history.add(blockEnergy: Self.energy(ofLoudness: -62)) }
        let reading = try #require(history.integrated)
        #expect(abs(reading.loudness + 62) < 0.01)
        #expect(reading.blocks == 10)
    }

    @Test func surroundsCountMoreAndTheLFENotAtAll() throws {
        var surround = AVChannelLayout()
        av_channel_layout_default(&surround, 6)
        let weights = LoudnessMeter.channelWeights(for: &surround)
        #expect(weights == [1, 1, 1, 0, 1.41, 1.41])

        let front = try #require(Self.measure([Self.tone(1_000, decibels: -20, seconds: 3, channels: 6, sounding: [0])], weights: weights))
        let side = try #require(Self.measure([Self.tone(1_000, decibels: -20, seconds: 3, channels: 6, sounding: [4])], weights: weights))
        #expect(abs(side.loudness - front.loudness - 1.49) < 0.02)
        #expect(Self.measure([Self.tone(60, decibels: -6, seconds: 3, channels: 6, sounding: [3])], weights: weights) == nil)
    }

    // MARK: - The gain rule

    @Test func theGoalIsTheDistanceToTheTargetWithinItsLimits() {
        func decibels(_ target: Double, _ loudness: Double, blocks: Int = 100) -> Double {
            20 * log10(LoudnessLift.goal(target: target, integrated: (loudness, blocks)))
        }
        #expect(abs(decibels(-24, -34) - 10) < 1e-9)
        #expect(abs(decibels(-24, -40) - 12) < 1e-9)
        #expect(decibels(-24, -20) == 0)
        #expect(decibels(-24, -34, blocks: 99) == 0)
        #expect(LoudnessLift.goal(target: -24, integrated: nil) == 1)
    }

    /// A stereo 1 kHz tone reads its own peak level in LUFS.
    @Test func aQuietTitleIsLiftedToTheTargetAndALoudOneLeftAlone() {
        var quiet = AudioShaper(shaping: AudioShaping(loudnessTarget: -24), sampleRate: 48_000, channels: 2)
        let lifted = Self.shaped(&quiet, Self.tone(1_000, decibels: -34, seconds: 30, channels: 2, sounding: [0, 1]))
        #expect(abs(Self.peakDecibels(lifted.suffix(96_000)) + 24) < 0.1)

        var quieter = AudioShaper(shaping: AudioShaping(loudnessTarget: -24), sampleRate: 48_000, channels: 2)
        let capped = Self.shaped(&quieter, Self.tone(1_000, decibels: -44, seconds: 30, channels: 2, sounding: [0, 1]))
        #expect(abs(Self.peakDecibels(capped.suffix(96_000)) + 44 - 12) < 0.1)

        var loud = AudioShaper(shaping: AudioShaping(loudnessTarget: -24), sampleRate: 48_000, channels: 2)
        let original = Self.tone(1_000, decibels: -18, seconds: 30, channels: 2, sounding: [0, 1])
        #expect(Self.shaped(&loud, original) == original)
    }

    /// A target of -6 is held to -12 and one of -50 to -36, so each tone is
    /// lifted 8 dB. Unheld, the first would get the full 12 and the second
    /// nothing.
    @Test func aTargetOutsideTheRangeIsHeldInside() {
        var high = AudioShaper(shaping: AudioShaping(loudnessTarget: -6), sampleRate: 48_000, channels: 2)
        let loud = Self.shaped(&high, Self.tone(1_000, decibels: -20, seconds: 30, channels: 2, sounding: [0, 1]))
        #expect(abs(Self.peakDecibels(loud.suffix(96_000)) + 12) < 0.1)

        var low = AudioShaper(shaping: AudioShaping(loudnessTarget: -50), sampleRate: 48_000, channels: 2)
        let quiet = Self.shaped(&low, Self.tone(1_000, decibels: -44, seconds: 30, channels: 2, sounding: [0, 1]))
        #expect(abs(Self.peakDecibels(quiet.suffix(96_000)) + 36) < 0.1)
    }

    /// The lift comes first: night mode then finds the tone at -24, over
    /// its threshold, and gives it 6 dB. The other way round, night mode's
    /// own 10 dB would be measured and nothing lifted, leaving it at -24.
    @Test func nightModeWorksOnTheLiftedLevel() {
        var shaper = AudioShaper(
            shaping: AudioShaping(nightMode: true, loudnessTarget: -24),
            sampleRate: 48_000,
            channels: 2
        )
        let shaped = Self.shaped(&shaper, Self.tone(1_000, decibels: -34, seconds: 30, channels: 2, sounding: [0, 1]))
        #expect(abs(Self.peakDecibels(shaped.suffix(96_000)) + 18) < 0.3)
    }

    /// The hundredth block ends at 10.3 s. From there the gain climbs.
    @Test func theLiftWaitsForTenSecondsThenRisesADecibelASecond() {
        var shaper = AudioShaper(shaping: AudioShaping(loudnessTarget: -24), sampleRate: 48_000, channels: 2)
        let original = Self.tone(1_000, decibels: -34, seconds: 15, channels: 2, sounding: [0, 1])
        let shaped = Self.shaped(&shaper, original)
        #expect(Array(shaped.prefix(10 * 96_000)) == Array(original.prefix(10 * 96_000)))
        let twelfth = Self.peakDecibels(shaped[(12 * 96_000)..<(13 * 96_000)])
        let thirteenth = Self.peakDecibels(shaped[(13 * 96_000)..<(14 * 96_000)])
        #expect(abs(thirteenth - twelfth - 1) < 0.05)
    }

    @Test func aLiftThatIsTooHighFallsSixDecibelsASecond() {
        let history = LoudnessHistory()
        history.gain = pow(10, 12.0 / 20)
        var shaper = AudioShaper(
            shaping: AudioShaping(loudnessTarget: -24),
            sampleRate: 48_000,
            channels: 2,
            loudnessHistory: history
        )
        let original = Self.tone(1_000, decibels: -18, seconds: 3, channels: 2, sounding: [0, 1])
        let shaped = Self.shaped(&shaper, original)
        let afterOneSecond = Self.peakDecibels(shaped[96_000..<(96_000 + 960)])
        #expect(abs(afterOneSecond + 18 - 6) < 0.1)
        #expect(Array(shaped.suffix(48_000)) == Array(original.suffix(48_000)))
    }

    /// A seek resets the shaper and a reopen builds another one. Neither
    /// may start the title's level over.
    @Test func aSeekAndARebuiltShaperKeepTheLift() {
        let history = LoudnessHistory()
        let shaping = AudioShaping(loudnessTarget: -24)
        var shaper = AudioShaper(shaping: shaping, sampleRate: 48_000, channels: 2, loudnessHistory: history)
        _ = Self.shaped(&shaper, Self.tone(1_000, decibels: -34, seconds: 30, channels: 2, sounding: [0, 1]))
        let second = Self.tone(1_000, decibels: -34, seconds: 1, channels: 2, sounding: [0, 1])

        shaper.reset()
        #expect(abs(Self.peakDecibels(Self.shaped(&shaper, second).prefix(9_600)) + 24) < 0.1)

        var rebuilt = AudioShaper(shaping: shaping, sampleRate: 48_000, channels: 2, loudnessHistory: history)
        #expect(abs(Self.peakDecibels(Self.shaped(&rebuilt, second).prefix(9_600)) + 24) < 0.1)

        var fresh = AudioShaper(shaping: shaping, sampleRate: 48_000, channels: 2)
        #expect(Self.shaped(&fresh, second) == second)
    }

    // MARK: - In the demuxer

    /// `minute.mp4` is a minute of a 24 kHz mono tone that ffmpeg's
    /// `ebur128` filter reads at -21.7 LUFS. A target under that lifts
    /// nothing, so what comes out is the decoded tone.
    @Test func theMeterAgreesWithFFmpegOnAFixtureAtAnotherRate() throws {
        let demuxer = try Self.openMinute(AudioShaping(loudnessTarget: -36))
        defer { demuxer.close() }
        let reading = try #require(Self.measure([try Self.audio(demuxer)], weights: [1], sampleRate: 24_000))
        #expect(abs(reading.loudness + 21.7) < 0.1, "\(reading)")
    }

    /// The decoders are rebuilt for a shaping change and again for a reopen.
    /// The title's lift, 9.7 dB to a target of -12, has to outlive both.
    @Test func theLiftOutlivesARebuiltDecoderAndAReopen() throws {
        let raw = try Self.openMinute(AudioShaping(loudnessTarget: -36))
        let original = try Self.audio(raw)
        raw.close()
        let opening = Self.levelDecibels(original.prefix(24_000))

        let demuxer = try Self.openMinute(AudioShaping(loudnessTarget: -12))
        defer { demuxer.close() }
        let played = try Self.audio(demuxer)
        #expect(abs(Self.levelDecibels(played.prefix(24_000)) - opening) < 0.1)
        let lift = Self.levelDecibels(played.suffix(24_000)) - Self.levelDecibels(original.suffix(24_000))
        #expect(abs(lift - 9.7) < 0.2, "\(lift)")

        demuxer.setAudioShaping(AudioShaping(channelLimit: .surround, loudnessTarget: -12))
        try demuxer.seek(toSeconds: 0)
        let rebuilt = Self.levelDecibels(try Self.audio(demuxer, seconds: 1).prefix(24_000)) - opening
        #expect(abs(rebuilt - 9.7) < 0.2, "\(rebuilt)")

        try Self.reopenMinute(demuxer)
        let reopened = Self.levelDecibels(try Self.audio(demuxer, seconds: 1).prefix(24_000)) - opening
        #expect(abs(reopened - 9.7) < 0.2, "\(reopened)")
    }

    @Test func aLoudnessTargetTurnsDecodingOn() {
        #expect(AudioShaping(loudnessTarget: -24).isActive)
    }

    // MARK: - Helpers

    private static func energy(ofLoudness loudness: Double) -> Double {
        pow(10, (loudness + 0.691) / 10)
    }

    /// Interleaved, 48 kHz, with the tone's peak at `decibels` in the
    /// channels listed and silence in the rest.
    private static func tone(
        _ frequency: Float,
        decibels: Float,
        seconds: Double,
        channels: Int,
        sounding: Set<Int>
    ) -> [Float] {
        let frames = Int(seconds * 48_000)
        let peak = powf(10, decibels / 20)
        var samples = [Float](repeating: 0, count: frames * channels)
        for frame in 0..<frames {
            let value = peak * sinf(2 * .pi * frequency * Float(frame % 48_000) / 48_000)
            for channel in sounding {
                samples[frame * channels + channel] = value
            }
        }
        return samples
    }

    /// Fed in the 2048-frame buffers the decoder emits.
    private static func measure(
        _ stretches: [[Float]],
        weights: [Double],
        sampleRate: Double = 48_000
    ) -> (loudness: Double, blocks: Int)? {
        let history = LoudnessHistory()
        var meter = LoudnessMeter(sampleRate: sampleRate, weights: weights)
        for stretch in stretches {
            eachBuffer(of: stretch, channels: weights.count) { samples, frames in
                _ = meter.measure(samples, frames: frames, into: history)
            }
        }
        return history.integrated
    }

    private static func shaped(_ shaper: inout AudioShaper, _ samples: [Float]) -> [Float] {
        var samples = samples
        samples.withUnsafeMutableBufferPointer { buffer in
            let base = buffer.baseAddress!
            var offset = 0
            while offset < buffer.count / 2 {
                let frames = min(2_048, buffer.count / 2 - offset)
                shaper.process(base + offset * 2, frames: frames)
                offset += frames
            }
        }
        return samples
    }

    private static func eachBuffer(of samples: [Float], channels: Int, _ body: (UnsafePointer<Float>, Int) -> Void) {
        samples.withUnsafeBufferPointer { buffer in
            let total = buffer.count / channels
            var offset = 0
            while offset < total {
                let frames = min(2_048, total - offset)
                body(buffer.baseAddress! + offset * channels, frames)
                offset += frames
            }
        }
    }

    private static func peakDecibels(_ samples: some Sequence<Float>) -> Float {
        20 * log10f(samples.reduce(0) { max($0, abs($1)) })
    }

    /// The mean level. The fixture's tone does not hold one peak.
    private static func levelDecibels(_ samples: some Collection<Float>) -> Float {
        10 * log10f(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
    }

    private static func openMinute(_ shaping: AudioShaping) throws -> FFmpegDemuxer {
        let demuxer = FFmpegDemuxer()
        demuxer.setAudioShaping(shaping)
        try reopenMinute(demuxer)
        return demuxer
    }

    private static func reopenMinute(_ demuxer: FFmpegDemuxer) throws {
        let url = try #require(Bundle.module.url(forResource: "minute", withExtension: "mp4", subdirectory: "AAC"))
        try demuxer.open(url: url.path(percentEncoded: false), recommendedPixelBufferAttributes: CVPixelBufferAttributes())
        let audio = try #require(demuxer.audioStreams.first)
        demuxer.selectAudio(streamIndex: audio.streamIndex)
    }

    /// The mono samples from here to the end, or the first `seconds` of them.
    private static func audio(_ demuxer: FFmpegDemuxer, seconds: Double? = nil) throws -> [Float] {
        var samples: [Float] = []
        let wanted = seconds.map { Int($0 * 24_000) } ?? .max
        while samples.count < wanted {
            switch demuxer.readNext() {
            case .audio(let buffers, _):
                for buffer in buffers {
                    let block = try #require(CMSampleBufferGetDataBuffer(buffer))
                    let length = CMBlockBufferGetDataLength(block)
                    var decoded = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
                    let status = decoded.withUnsafeMutableBytes {
                        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
                    }
                    #expect(status == noErr)
                    samples += decoded
                }
            case .endOfFile, .failed:
                return samples
            default:
                continue
            }
        }
        return samples
    }
}
