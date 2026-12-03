import AVFoundation
import Foundation
import SoundAnalysis

/// One classifier window: where its centre falls in media time, how far
/// apart window centres are, and whether it heard speech.
nonisolated struct SpeechWindow: Equatable, Sendable {
    var centreSeconds: Double
    var hopSeconds: Double
    var isSpeech: Bool
}

/// Hears 16 kHz mono audio placed at a frame position, which is media time
/// in samples, and reports each window it classifies. Called on one serial
/// queue. Windows may be reported from another thread.
nonisolated protocol SpeechClassifier: AnyObject {
    func analyze(_ samples: UnsafeBufferPointer<Float>, atFramePosition position: Int64)
}

nonisolated enum SpeechClassifierFactory {
    /// `overlap` is the share of each window the next one repeats: higher
    /// hears more finely and costs more.
    typealias Make = (_ overlap: Double, _ report: @escaping @Sendable (SpeechWindow) -> Void) throws -> SpeechClassifier

    static let soundAnalysis: Make = { overlap, report in
        try SoundAnalysisSpeechClassifier(overlap: overlap, report: report)
    }
}

/// Apple's built-in sound classifier, reading its speech labels.
nonisolated final class SoundAnalysisSpeechClassifier: NSObject, SpeechClassifier, SNResultsObserving {
    static let sampleRate = 16_000.0
    static let windowSeconds = 1.0
    /// A window is speech when any of these is at least this confident.
    static let threshold = 0.5
    static let speechLabels: Set<String> = [
        "speech", "conversation", "narration_monologue", "whispering", "shout", "yell", "children_shouting",
    ]

    private let format: AVAudioFormat
    private let analyzer: SNAudioStreamAnalyzer
    private let request: SNClassifySoundRequest
    private let labels: Set<String>
    private let overlap: Double
    private let report: @Sendable (SpeechWindow) -> Void

    init(overlap: Double, report: @escaping @Sendable (SpeechWindow) -> Void) throws {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw SpeechClassifierError.unsupportedFormat
        }
        self.format = format
        analyzer = SNAudioStreamAnalyzer(format: format)
        request = try SNClassifySoundRequest(classifierIdentifier: .version1)
        request.windowDuration = CMTime(seconds: Self.windowSeconds, preferredTimescale: 1_000)
        request.overlapFactor = overlap
        labels = Self.speechLabels.intersection(request.knownClassifications)
        self.overlap = overlap
        self.report = report
        super.init()
        guard !labels.isEmpty else { throw SpeechClassifierError.noSpeechLabels }
        // The analyzer holds its observer weakly.
        try analyzer.add(request, withObserver: self)
    }

    func analyze(_ samples: UnsafeBufferPointer<Float>, atFramePosition position: Int64) {
        guard let base = samples.baseAddress, !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return }
        channel.update(from: base, count: samples.count)
        buffer.frameLength = AVAudioFrameCount(samples.count)
        analyzer.analyze(buffer, atAudioFramePosition: position)
    }

    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let result = result as? SNClassificationResult else { return }
        let confidence = result.classifications
            .lazy
            .filter { self.labels.contains($0.identifier) }
            .map(\.confidence)
            .max() ?? 0
        let range = result.timeRange
        report(SpeechWindow(
            centreSeconds: range.start.seconds + range.duration.seconds / 2,
            hopSeconds: range.duration.seconds * (1 - overlap),
            isSpeech: confidence >= Self.threshold
        ))
    }
}

nonisolated enum SpeechClassifierError: Error {
    case unsupportedFormat
    case noSpeechLabels
}
