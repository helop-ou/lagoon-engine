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
        /// Whether the renderer is ready for more.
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

/// What ends a jam, by how many came one after another.
nonisolated enum AudioRendererJamRecovery: String, Equatable {
    /// A fresh renderer, as for one that failed outright.
    case replaceRenderer = "replaced"
    /// A fresh renderer fed PCM decoded here. Both jams known so far came
    /// from how a compressed track was described to CoreAudio, which PCM
    /// does not depend on.
    case decodeLocally = "decodedLocally"
    /// Nothing left to try. The host is told, and may ask for the media
    /// another way.
    case giveUp = "exhausted"

    /// A jam this long after the last recovery is a new one, not the same
    /// one coming back.
    static let streakWindow: Duration = .seconds(30)

    static func step(jamsInARow: Int, passesThrough: Bool) -> AudioRendererJamRecovery {
        switch jamsInARow {
        case 0: .replaceRenderer
        case 1: passesThrough ? .decodeLocally : .giveUp
        default: .giveUp
        }
    }
}

/// The jams of one audio track, so the same one coming back is met with the
/// next step and not the same one again.
nonisolated struct AudioRendererJamStreak: Equatable {
    private var jams = 0
    private var lastRecovery: ContinuousClock.Instant?

    /// The step for a jam confirmed now, counting it.
    mutating func next(passesThrough: Bool, at now: ContinuousClock.Instant) -> AudioRendererJamRecovery {
        if let lastRecovery, now - lastRecovery > AudioRendererJamRecovery.streakWindow {
            jams = 0
        }
        let step = AudioRendererJamRecovery.step(jamsInARow: jams, passesThrough: passesThrough)
        jams += 1
        lastRecovery = now
        return step
    }

    /// Another track, or another title.
    mutating func reset() {
        self = AudioRendererJamStreak()
    }
}
