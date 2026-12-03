import Foundation

/// What a session reads: the speech heard so far, and how finely to listen.
nonisolated protocol SpeechHearing: AnyObject, Sendable {
    var timeline: SpeechTimeline { get }
    func setOverlap(_ overlap: Double)
}

extension SpeechDetector: SpeechHearing {}

/// Automatic sync for one subtitle track. Every 30 s of audio heard, it
/// matches the track against the speech over a growing window and a short
/// one, and asks the decider whether the subtitles move. Once they have, the
/// detector drops to its cheaper watch. Runs on its own queue. Timings reach
/// the owner through `onTiming`, from that queue.
nonisolated final class SubtitleSyncSession: @unchecked Sendable {
    static let checkSeconds = 30.0
    static let shortWindowSeconds = 180.0
    /// What the spike measured. Ten minutes was noticeably less accurate,
    /// and a longer window costs more per check.
    static let longestWindowSeconds = 1_200.0
    static let pollInterval = DispatchTimeInterval.seconds(5)

    private let queue = DispatchQueue(label: "ee.helop.lagoon.subtitlesync", qos: .utility)
    private let cues: [SubtitleCue]
    private let onTiming: @Sendable (SubtitleTiming) -> Void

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
    /// Where the growing window starts after a jump.
    private var growingFrom = 0.0

    init(cues: [SubtitleCue], applied: SubtitleTiming?, onTiming: @escaping @Sendable (SubtitleTiming) -> Void) {
        self.cues = cues
        decider = SubtitleSyncDecider(applied: applied)
        self.onTiming = onTiming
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
        guard let detector else { return }
        let timeline = detector.timeline
        guard !timeline.isEmpty else { return }
        if timeline.startFrame != evidenceStartFrame {
            // A seek or a new detector: the evidence starts again, and a
            // seek back would otherwise wait to pass the last check.
            evidenceStartFrame = timeline.startFrame
            checkedThrough = timeline.startSeconds
            growingFrom = timeline.startSeconds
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
        onTiming(change.timing)
    }
}
