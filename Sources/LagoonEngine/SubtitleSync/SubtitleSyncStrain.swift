import Foundation

/// Whether playback is under strain, so subtitle sync should stop listening:
/// video decoded in software, a device running hot, or frames dropping well
/// above the background rate. Fed a sample every few seconds.
nonisolated struct SubtitleSyncStrainWatch {
    struct Sample {
        var seconds: Double
        var droppedFrames: Int
        var totalFrames: Int
        var softwareDecoding: Bool
        var thermalState: ProcessInfo.ThermalState
    }

    /// An Apple TV drops 0.2 to 0.35% of frames with sync listening or not.
    static let droppedShare = 0.02
    static let windowSeconds = 30.0
    /// Fewer frames than this in the window say nothing either way.
    static let fewestFrames = 240
    /// Of no strain before listening again. Doubles each time, so strain
    /// that comes back does not flap.
    static let firstCalmSeconds = 120.0

    private(set) var isPaused = false
    private var samples: [Sample] = []
    private var calmSince: Double?
    private var calmSeconds = Self.firstCalmSeconds

    /// Whether sync should be paused after this sample.
    mutating func note(_ sample: Sample) -> Bool {
        samples.removeAll { $0.seconds < sample.seconds - Self.windowSeconds || $0.seconds > sample.seconds }
        samples.append(sample)
        if strained(sample) {
            isPaused = true
            calmSince = nil
        } else if isPaused {
            let since = calmSince ?? sample.seconds
            calmSince = since
            if sample.seconds - since >= calmSeconds {
                isPaused = false
                calmSince = nil
                calmSeconds *= 2
            }
        }
        return isPaused
    }

    private func strained(_ sample: Sample) -> Bool {
        if sample.softwareDecoding || sample.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            return true
        }
        guard let oldest = samples.first else { return false }
        let frames = sample.totalFrames - oldest.totalFrames
        let dropped = sample.droppedFrames - oldest.droppedFrames
        guard frames >= Self.fewestFrames, dropped >= 0 else { return false }
        return Double(dropped) / Double(frames) > Self.droppedShare
    }
}
