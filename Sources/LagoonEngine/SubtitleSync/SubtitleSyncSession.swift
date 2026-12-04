import Foundation

nonisolated protocol SpeechHearing: AnyObject, Sendable {
    var timeline: SpeechTimeline { get }
    func setOverlap(_ overlap: Double)
}

extension SpeechDetector: SpeechHearing {}

/// Runs on its own queue, and calls `onTiming` and `onGiveUp` there.
nonisolated final class SubtitleSyncSession: @unchecked Sendable {
    static let checkSeconds = 30.0
    static let shortWindowSeconds = 180.0
    /// Ten minutes was less accurate, and longer costs more per check.
    static let longestWindowSeconds = 1_200.0
    static let pollInterval = DispatchTimeInterval.seconds(5)
    /// Of audio heard without a first fit. Twice the slowest first sync
    /// measured on a file that fits, 450 s, so a file for another cut or
    /// another title stops costing CPU.
    static let giveUpSeconds = 900.0

    private let queue = DispatchQueue(label: "ee.helop.lagoon.subtitlesync", qos: .utility)
    private let cues: [SubtitleCue]
    private let onTiming: @Sendable (SubtitleTiming) -> Void
    private let onGiveUp: @Sendable () -> Void
    private let record: @Sendable ([String: DiagnosticValue]) -> Void

    // Queue only.
    private var readSpans: [SpokenSpan]?
    /// Read here, not by the owner: a long file takes a while.
    private var spans: [SpokenSpan] {
        if let readSpans { return readSpans }
        let spans = SpokenSpan.spans(in: cues)
        readSpans = spans
        return spans
    }
    private var decider: SubtitleSyncDecider
    private var detector: SpeechHearing?
    private var timer: DispatchSourceTimer?
    private var evidenceStartFrame: Int?
    private var checkedThrough = 0.0
    private var growingFrom = 0.0
    private var searchedSeconds = 0.0
    private var countedThrough = 0.0
    private var gaveUp = false

    init(
        cues: [SubtitleCue],
        applied: SubtitleTiming?,
        onTiming: @escaping @Sendable (SubtitleTiming) -> Void,
        onGiveUp: @escaping @Sendable () -> Void = {},
        record: @escaping @Sendable ([String: DiagnosticValue]) -> Void = { EngineDiagnostics.record(.subtitleSync, $0) }
    ) {
        self.cues = cues
        decider = SubtitleSyncDecider(applied: applied)
        self.onTiming = onTiming
        self.onGiveUp = onGiveUp
        self.record = record
    }

    /// Numbers and one closed choice: nothing of the file or the title.
    static func diagnostic(
        outcome: String,
        timing: SubtitleTiming? = nil,
        evidence: SubtitleSpeechMatch? = nil,
        heardSeconds: Double
    ) -> [String: DiagnosticValue] {
        var fields: [String: DiagnosticValue] = [
            "outcome": .string(outcome),
            "heardSeconds": .int(Int(heardSeconds)),
        ]
        if let timing {
            fields["offsetMs"] = .int(Int((timing.offset * 1_000).rounded()))
            fields["scale"] = .double(timing.scale)
        }
        if let evidence {
            fields["zScore"] = .double((evidence.zScore * 10).rounded() / 10)
            fields["speechSeconds"] = .int(Int(evidence.speechSeconds))
        }
        return fields
    }

    /// The detector hearing the selected audio track, or nil while there is
    /// none. Changes with the audio track and with each open.
    func attach(_ detector: SpeechHearing?) {
        queue.async { [self] in
            self.detector = detector
            evidenceStartFrame = nil
            detector?.setOverlap(
                decider.applied == nil ? SpeechDetector.listeningOverlap : SpeechDetector.watchingOverlap
            )
        }
    }

    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + Self.pollInterval, repeating: Self.pollInterval)
            timer.setEventHandler { [weak self] in self?.checkIfDue() }
            self.timer = timer
            timer.resume()
        }
    }

    /// Stops checking. A timing already handed over stays the owner's.
    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
            detector = nil
        }
    }

    /// Runs a due check at once. For tests.
    func checkNow() {
        queue.sync { checkIfDue() }
    }

    private func checkIfDue() {
        guard let detector, !gaveUp else { return }
        let timeline = detector.timeline
        guard !timeline.isEmpty else { return }
        if timeline.startFrame != evidenceStartFrame {
            // A seek or a new detector: the evidence starts again, and a
            // seek back would otherwise wait to pass the last check.
            evidenceStartFrame = timeline.startFrame
            checkedThrough = timeline.startSeconds
            growingFrom = timeline.startSeconds
            countedThrough = timeline.startSeconds
        }
        if decider.applied == nil {
            searchedSeconds += max(timeline.endSeconds - countedThrough, 0)
            countedThrough = timeline.endSeconds
            if searchedSeconds >= Self.giveUpSeconds {
                gaveUp = true
                record(Self.diagnostic(outcome: "gaveUp", heardSeconds: searchedSeconds))
                onGiveUp()
                return
            }
        }
        guard timeline.endSeconds - checkedThrough >= Self.checkSeconds else { return }
        checkedThrough = timeline.endSeconds
        let wasApplied = decider.applied != nil
        let speech = timeline.speech()
        func match(from start: Double) -> SubtitleSpeechMatch? {
            SubtitleSpeechMatcher.match(
                speech: speech,
                startFrame: timeline.startFrame,
                spans: spans,
                from: max(start, timeline.startSeconds),
                to: timeline.endSeconds
            )
        }
        let shortStart = timeline.endSeconds - Self.shortWindowSeconds
        guard let change = decider.check(
            growing: match(from: max(growingFrom, timeline.endSeconds - Self.longestWindowSeconds)),
            short: match(from: shortStart)
        ) else { return }
        if change.isJump {
            growingFrom = shortStart
        }
        if !wasApplied {
            detector.setOverlap(SpeechDetector.watchingOverlap)
        }
        record(Self.diagnostic(
            outcome: change.isJump ? "jumped" : wasApplied ? "moved" : "synced",
            timing: change.timing,
            evidence: decider.evidence,
            heardSeconds: timeline.endSeconds - timeline.startSeconds
        ))
        onTiming(change.timing)
    }
}
