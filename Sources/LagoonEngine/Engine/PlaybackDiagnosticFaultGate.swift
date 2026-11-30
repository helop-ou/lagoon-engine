import Foundation

#if DEBUG
/// Debug fault gates for diagnostics and the regression suite. The demux
/// side waits on a condition, so an outage costs no CPU and teardown can
/// always wake it.
nonisolated final class PlaybackDiagnosticFaultGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isCancelled = false
    private var isDemuxDeliverySuspended = false
    private var isAudioDeliverySuspended = false
    private var audioRendererJam: AudioRendererJam?
    private var jamBudgetSeconds = 0.0

    /// Which renderers an injected jam stops.
    enum AudioRendererJam: Equatable {
        /// The one playing now. Its replacement is healthy.
        case thisRenderer
        /// Every renderer, while the track is passed through compressed.
        case whilePassedThrough
        /// Every renderer, whatever it is fed.
        case always
    }

    /// What a jammed renderer takes after a flush before it stops: the real
    /// one took a second and a half of 5.1 AAC.
    static let jamBudget = 1.5

    func setAudioRendererJam(_ jam: AudioRendererJam?) {
        condition.lock()
        audioRendererJam = isCancelled ? nil : jam
        jamBudgetSeconds = Self.jamBudget
        condition.unlock()
    }

    /// Whether the injected jam has the renderer refusing audio now.
    func audioRendererRefuses(passesThrough: Bool) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard let audioRendererJam else { return false }
        if audioRendererJam == .whilePassedThrough, !passesThrough { return false }
        return jamBudgetSeconds <= 0
    }

    func noteAudioEnqueued(seconds: Double) {
        condition.lock()
        if audioRendererJam != nil { jamBudgetSeconds -= seconds }
        condition.unlock()
    }

    /// A flushed renderer takes audio again, as the real one did after
    /// every seek.
    func noteAudioFlushed() {
        condition.lock()
        jamBudgetSeconds = Self.jamBudget
        condition.unlock()
    }

    func noteAudioRendererReplaced() {
        condition.lock()
        if audioRendererJam == .thisRenderer { audioRendererJam = nil }
        jamBudgetSeconds = Self.jamBudget
        condition.unlock()
    }

    var audioDeliverySuspended: Bool {
        condition.lock()
        defer { condition.unlock() }
        return isAudioDeliverySuspended
    }

    func setAudioDeliverySuspended(_ suspended: Bool) {
        condition.lock()
        isAudioDeliverySuspended = suspended && !isCancelled
        condition.unlock()
    }

    func setDemuxDeliverySuspended(_ suspended: Bool) {
        condition.lock()
        isDemuxDeliverySuspended = suspended && !isCancelled
        if !isDemuxDeliverySuspended { condition.broadcast() }
        condition.unlock()
    }

    func waitBeforeDemuxStep() {
        condition.lock()
        while isDemuxDeliverySuspended && !isCancelled {
            condition.wait()
        }
        condition.unlock()
    }

    func cancel() {
        condition.lock()
        isCancelled = true
        isDemuxDeliverySuspended = false
        isAudioDeliverySuspended = false
        audioRendererJam = nil
        condition.broadcast()
        condition.unlock()
    }
}
#endif
