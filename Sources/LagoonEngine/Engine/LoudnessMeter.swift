import Foundation
import Libavutil

/// A stream's loudness so far and the lift it has reached. Outlives the
/// decoder, so one rebuilt after a reopen or a shaping change carries on
/// instead of starting from silence.
nonisolated final class LoudnessHistory {
    static let absoluteGate = -70.0
    static let relativeGate = -10.0
    static let binsPerUnit = 10.0
    static let binCount = 800

    /// Blocks by loudness, a bin per 0.1 LU from the absolute gate up: a
    /// film is tens of thousands of blocks, and a seek adds more.
    private var counts = [Int](repeating: 0, count: binCount)
    private var energies = [Double](repeating: 0, count: binCount)
    /// Linear.
    var gain = 1.0

    static func loudness(ofEnergy energy: Double) -> Double {
        -0.691 + 10 * log10(energy)
    }

    func add(blockEnergy: Double) {
        guard blockEnergy > 0 else { return }
        let loudness = Self.loudness(ofEnergy: blockEnergy)
        guard loudness > Self.absoluteGate else { return }
        let bin = min(Int((loudness - Self.absoluteGate) * Self.binsPerUnit), Self.binCount - 1)
        counts[bin] += 1
        energies[bin] += blockEnergy
    }

    /// ITU-R BS.1770 integrated loudness in LUFS, and how many blocks passed
    /// both gates. Nil until one has.
    var integrated: (loudness: Double, blocks: Int)? {
        var count = 0
        var energy = 0.0
        for bin in 0..<Self.binCount {
            count += counts[bin]
            energy += energies[bin]
        }
        guard count > 0 else { return nil }
        let gate = Self.loudness(ofEnergy: energy / Double(count)) + Self.relativeGate
        let first = max(Int(((gate - Self.absoluteGate) * Self.binsPerUnit).rounded(.up)), 0)
        count = 0
        energy = 0
        for bin in first..<Self.binCount {
            count += counts[bin]
            energy += energies[bin]
        }
        guard count > 0 else { return nil }
        return (Self.loudness(ofEnergy: energy / Double(count)), count)
    }
}

/// Feeds a `LoudnessHistory` from interleaved Float32 LPCM: K-weighting per
/// channel, then 400 ms blocks every 100 ms.
nonisolated struct LoudnessMeter {
    static let hopsPerBlock = 4

    private let channels: Int
    private let weights: [Double]
    private let coefficients: KWeighting
    private var states: [KWeighting.State]
    private let hopFrames: Int
    private var hopEnergy = 0.0
    private var hopFill = 0
    private var hops = [Double](repeating: 0, count: hopsPerBlock)
    private var hopCount = 0

    /// One weight per output channel, as `channelWeights(for:)` gives them.
    init(sampleRate: Double, weights: [Double]) {
        channels = weights.count
        self.weights = weights
        coefficients = KWeighting(sampleRate: sampleRate)
        states = [KWeighting.State](repeating: KWeighting.State(), count: weights.count)
        hopFrames = max(Int((sampleRate / 10).rounded()), 1)
    }

    /// BS.1770's weights: surrounds count 1.5 dB more, the LFE not at all.
    static func channelWeights(for layout: UnsafePointer<AVChannelLayout>) -> [Double] {
        (0..<UInt32(max(layout.pointee.nb_channels, 0))).map { index in
            switch av_channel_layout_channel_from_index(layout, index) {
            case AV_CHAN_LOW_FREQUENCY, AV_CHAN_LOW_FREQUENCY_2: 0
            case AV_CHAN_SIDE_LEFT, AV_CHAN_SIDE_RIGHT, AV_CHAN_BACK_LEFT, AV_CHAN_BACK_RIGHT: 1.41
            default: 1
            }
        }
    }

    /// Filter memory and the block in progress go. The history stays: a seek
    /// is the same programme.
    mutating func reset() {
        for index in states.indices { states[index] = KWeighting.State() }
        hopEnergy = 0
        hopFill = 0
        hopCount = 0
    }

    /// True when a block reached the history.
    mutating func measure(_ samples: UnsafePointer<Float>, frames: Int, into history: LoudnessHistory) -> Bool {
        var added = false
        var offset = 0
        while offset < frames {
            let count = min(frames - offset, hopFrames - hopFill)
            hopEnergy += weightedEnergy(samples + offset * channels, frames: count)
            hopFill += count
            offset += count
            guard hopFill == hopFrames else { continue }
            hops[hopCount % Self.hopsPerBlock] = hopEnergy
            hopCount += 1
            hopEnergy = 0
            hopFill = 0
            guard hopCount >= Self.hopsPerBlock else { continue }
            history.add(blockEnergy: hops.reduce(0, +) / Double(Self.hopsPerBlock * hopFrames))
            added = true
        }
        return added
    }

    private mutating func weightedEnergy(_ samples: UnsafePointer<Float>, frames: Int) -> Double {
        let channels = channels
        let coefficients = coefficients
        return states.withUnsafeMutableBufferPointer { states in
            weights.withUnsafeBufferPointer { weights in
                var energy = 0.0
                for frame in 0..<frames {
                    for channel in 0..<channels where weights[channel] > 0 {
                        let weighted = coefficients.process(Double(samples[frame * channels + channel]), &states[channel])
                        energy += weights[channel] * weighted * weighted
                    }
                }
                return energy
            }
        }
    }
}

/// BS.1770's K-weighting: a high shelf for the head, then a high-pass. The
/// standard tabulates 48 kHz only. Other rates come from the same analogue
/// prototypes.
nonisolated struct KWeighting {
    /// Double: the high-pass poles sit too close to 1 for Float.
    struct State {
        var shelf = (0.0, 0.0)
        var highPass = (0.0, 0.0)
    }

    let shelf: (b0: Double, b1: Double, b2: Double, a1: Double, a2: Double)
    let highPass: (a1: Double, a2: Double)

    init(sampleRate: Double) {
        let gain = pow(10, 3.999843853973347 / 20)
        let band = pow(gain, 0.4996667741545416)
        var k = tan(.pi * 1681.974450955533 / sampleRate)
        var q = 0.7071752369554196
        var a0 = 1 + k / q + k * k
        shelf = (
            (gain + band * k / q + k * k) / a0,
            2 * (k * k - gain) / a0,
            (gain - band * k / q + k * k) / a0,
            2 * (k * k - 1) / a0,
            (1 - k / q + k * k) / a0
        )
        k = tan(.pi * 38.13547087602444 / sampleRate)
        q = 0.5003270373238773
        a0 = 1 + k / q + k * k
        highPass = (2 * (k * k - 1) / a0, (1 - k / q + k * k) / a0)
    }

    /// Transposed direct form II, both sections.
    @inline(__always)
    func process(_ input: Double, _ state: inout State) -> Double {
        let shelved = shelf.b0 * input + state.shelf.0
        state.shelf.0 = shelf.b1 * input - shelf.a1 * shelved + state.shelf.1
        state.shelf.1 = shelf.b2 * input - shelf.a2 * shelved
        let output = shelved + state.highPass.0
        state.highPass.0 = -2 * shelved - highPass.a1 * output + state.highPass.1
        state.highPass.1 = shelved - highPass.a2 * output
        return output
    }
}

/// Lifts a title quieter than the target towards it, and leaves a louder one
/// alone. The gain moves slowly, so it reads as the title's level and not as
/// a compressor.
nonisolated struct LoudnessLift {
    static let targetRange = -36.0 ... -12.0
    static let maximumDecibels = 12.0
    static let riseDecibelsPerSecond = 1.0
    static let fallDecibelsPerSecond = 6.0
    /// Ten seconds of programme. Less says too little about a title's level.
    static let minimumBlocks = 100

    private let target: Double
    private let rise: Double
    private let fall: Double
    private let channels: Int
    private var meter: LoudnessMeter
    private let history: LoudnessHistory
    private var goal: Double

    init(target: Double, sampleRate: Double, weights: [Double], history: LoudnessHistory) {
        self.target = min(max(target, Self.targetRange.lowerBound), Self.targetRange.upperBound)
        rise = pow(10, Self.riseDecibelsPerSecond / 20 / sampleRate)
        fall = pow(10, -Self.fallDecibelsPerSecond / 20 / sampleRate)
        channels = weights.count
        meter = LoudnessMeter(sampleRate: sampleRate, weights: weights)
        self.history = history
        goal = Self.goal(target: self.target, integrated: history.integrated)
    }

    /// The linear gain to head for.
    static func goal(target: Double, integrated: (loudness: Double, blocks: Int)?) -> Double {
        guard let integrated, integrated.blocks >= minimumBlocks else { return 1 }
        return pow(10, min(max(target - integrated.loudness, 0), maximumDecibels) / 20)
    }

    mutating func reset() {
        meter.reset()
    }

    /// Measures the buffer as it came, then lifts it in place.
    mutating func process(_ samples: UnsafeMutablePointer<Float>, frames: Int) {
        if meter.measure(samples, frames: frames, into: history) {
            goal = Self.goal(target: target, integrated: history.integrated)
        }
        var gain = history.gain
        guard gain != 1 || goal != 1 else { return }
        for frame in 0..<frames {
            if gain < goal {
                gain = min(gain * rise, goal)
            } else if gain > goal {
                gain = max(gain * fall, goal)
            }
            let factor = Float(gain)
            for channel in 0..<channels {
                samples[frame * channels + channel] *= factor
            }
        }
        history.gain = gain
    }
}
