import Foundation
@testable import LagoonEngine

/// Twenty minutes of made-up dialogue: lines with pauses, the odd long
/// stretch of music, and speech as a detector hears it, starting a little
/// before each line and broken by short pauses, with stray speech-like
/// sounds between lines. `onsetJitter` moves each line's speech by up to
/// that much either way, as a real detector and real timing do.
nonisolated struct Dialogue: Sendable {
    var spans: [SpokenSpan] = []
    var speech = [UInt8](repeating: 0, count: 120_000)

    init(seed: UInt64, onsetJitter: Double = 0) {
        var random = SeededRandom(seed: seed)
        var time = 5.0
        while time < 1_190 {
            let length = random.next(in: 0.8...4)
            spans.append(SpokenSpan(start: time, end: time + length))
            time += length + (random.next(in: 0...1) < 0.08 ? random.next(in: 10...25) : random.next(in: 0.3...5))
        }
        let lead = SubtitleSpeechMatch.detectorLeadSeconds
        for span in spans {
            let jitter = onsetJitter > 0 ? random.next(in: -onsetJitter...onsetJitter) : 0
            var frame = Int(((span.start - lead + jitter) * 100).rounded())
            let end = Int(((span.end - lead + jitter) * 100).rounded())
            while frame < end {
                let run = Int(random.next(in: 20...80))
                for index in frame..<min(frame + run, end) { speech[index] = 1 }
                frame += run + (random.next(in: 0...1) < 0.3 ? Int(random.next(in: 10...25)) : 0)
            }
        }
        for _ in 0..<40 {
            let start = Int(random.next(in: 0...119_000))
            for index in start..<(start + Int(random.next(in: 30...150))) { speech[index] = 1 }
        }
    }
}

nonisolated struct SeededRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next(in range: ClosedRange<Double>) -> Double {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        value ^= value >> 31
        return range.lowerBound + Double(value >> 11) / Double(1 << 53) * (range.upperBound - range.lowerBound)
    }
}
