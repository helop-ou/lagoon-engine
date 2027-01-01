import Foundation

/// Notices an audio renderer that has stopped taking audio without failing.
///
/// A renderer that is not ready for more is normally full: it holds audio
/// ahead of the clock. One that refuses more while the clock has passed
/// everything it took, with audio waiting for it, is jammed. Its status
/// stays `rendering` and no notification comes, so nothing else reports it:
/// the engine's audio queue fills, the demuxer parks on it, and the picture
/// stalls behind it with no sound.
nonisolated struct AudioRendererJamDetector: Equatable {
    struct Observation: Equatable {
        var rendererTakesAudio: Bool
        /// Audio waiting in the engine's queue for it.
        var queuedPackets: Int
        /// Audio handed over beyond the clock. Nil when none has been since
        /// the last flush.
        var deliveryLeadSeconds: Double?
    }

    /// Below zero by more than the slack between a packet's stamp and the
    /// clock's tick. A full renderer holds seconds ahead.
    static let leadFloorSeconds = -0.25

    /// Longer than a flush or a route change leaves a renderer unready.
    static let confirmation: Duration = .seconds(2)

    /// Shortened by tests, which cannot wait as long for each step.
    var confirmation = AudioRendererJamDetector.confirmation

    private var suspectedSince: ContinuousClock.Instant?

    static func looksJammed(_ observation: Observation) -> Bool {
        !observation.rendererTakesAudio
            && observation.queuedPackets > 0
            && (observation.deliveryLeadSeconds ?? -.infinity) < leadFloorSeconds
    }

    /// True once the renderer has looked jammed for `confirmation` without a
    /// break, and then not again until it has for as long once more.
    mutating func observe(_ observation: Observation, at now: ContinuousClock.Instant) -> Bool {
        guard Self.looksJammed(observation) else {
            suspectedSince = nil
            return false
        }
        guard let since = suspectedSince else {
            suspectedSince = now
            return false
        }
        guard now - since >= confirmation else { return false }
        suspectedSince = nil
        return true
    }

    /// A flush, a seek or a new renderer: what was seen no longer counts.
    mutating func reset() {
        suspectedSince = nil
    }
}

/// Counts the refills the system asks for, by flushing the audio renderer or
/// changing its output. A refill restarts the audio, which can make the
/// system ask again: one title went round 90 times in 28 seconds, until it
/// was paused.
nonisolated struct AudioRendererRefillLimit: Equatable {
    /// One route change posts both notifications, and can come in parts.
    static let maximumRefills = 6
    static let window: Duration = .seconds(10)

    private var refills: [ContinuousClock.Instant] = []

    /// Whether another refill is worth trying. Counts it if so, and starts
    /// over if not, as the renderer is replaced then.
    mutating func allowsRefill(at now: ContinuousClock.Instant) -> Bool {
        refills.removeAll { now - $0 > Self.window }
        guard refills.count < Self.maximumRefills else {
            refills.removeAll()
            return false
        }
        refills.append(now)
        return true
    }
}

/// What is done about a renderer that failed, jammed or kept asking for a
/// refill, by how many times one did, one after another, on the same track.
nonisolated enum AudioRendererRecoveryStep: String, Equatable {
    /// A fresh renderer. A failed one cannot be cleared in place.
    case replaceRenderer = "replaced"
    /// A fresh renderer fed PCM decoded here. Every case known so far came
    /// from how a compressed track was described to CoreAudio, which PCM
    /// does not depend on. Replaced alone, such a renderer fails again on
    /// its first packet, without end.
    case decodeLocally = "decodedLocally"
    /// Nothing left to try. The host is told, and may ask for the media
    /// another way.
    case giveUp = "exhausted"

    /// A fault this long after the last recovery is a new one, not the same
    /// one coming back.
    static let streakWindow: Duration = .seconds(30)

    static func step(faultsInARow: Int, passesThrough: Bool) -> AudioRendererRecoveryStep {
        switch faultsInARow {
        case 0: .replaceRenderer
        case 1: passesThrough ? .decodeLocally : .giveUp
        default: .giveUp
        }
    }
}

/// The failures and jams of one audio track, so the same one coming back is
/// met with the next step and not the same one again.
nonisolated struct AudioRendererFaultStreak: Equatable {
    private var faults = 0
    private var lastRecovery: ContinuousClock.Instant?

    /// The step for a fault seen now, counting it.
    mutating func next(passesThrough: Bool, at now: ContinuousClock.Instant) -> AudioRendererRecoveryStep {
        if let lastRecovery, now - lastRecovery > AudioRendererRecoveryStep.streakWindow {
            faults = 0
        }
        let step = AudioRendererRecoveryStep.step(faultsInARow: faults, passesThrough: passesThrough)
        faults += 1
        lastRecovery = now
        return step
    }

    /// Another track, or another title.
    mutating func reset() {
        self = AudioRendererFaultStreak()
    }
}
