import Foundation
import Testing
@testable import LagoonEngine

/// Subtitle sync over real titles, against the targets it was built to: no
/// wrong subtitles applied, in-step cues within 0.2 s at the 90th percentile
/// and none over a second, and an ad-break jump followed within five minutes
/// and kept. Opt-in: set `LAGOON_SUBTITLE_SYNC_CORPUS` to a folder with one
/// folder per title holding `ref.srt`, `listening.vad` and `watching.vad`
/// (recipe in docs/reference/codecs.md, "Subtitle sync").
@Suite("Subtitle sync corpus")
struct SubtitleSyncCorpusTests {
    @Test func theCorpusMeetsTheTargets() async throws {
        guard let root = ProcessInfo.processInfo.environment["LAGOON_SUBTITLE_SYNC_CORPUS"], !root.isEmpty else { return }
        let titles = try FileManager.default.contentsOfDirectory(atPath: root).sorted().filter {
            FileManager.default.fileExists(atPath: "\(root)/\($0)/ref.srt")
        }
        let corpus = try titles.map { try Title(folder: "\(root)/\($0)") }
        try #require(corpus.count >= 2)
        let report = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.replay(corpus))
            }
        }
        let errors = report.steadyErrors.sorted()
        #expect(report.unsynced.isEmpty, "never synced: \(report.unsynced)")
        #expect(report.wrongApplied.isEmpty, "wrong subtitles applied: \(report.wrongApplied)")
        #expect(errors[Int(Double(errors.count) * 0.9)] <= 0.2)
        #expect(errors.last.map { $0 <= 1 } == true)
        #expect(report.jumpsMissed.isEmpty, "jumps not followed within 5 minutes, or not kept: \(report.jumpsMissed)")
    }

    private typealias Distortion = CorpusDistortion

    private static let steady = [
        Distortion(name: "in step", scale: 1, offset: 0),
        Distortion(name: "0.35 s late", scale: 1, offset: 0.35),
        Distortion(name: "1.3 s early", scale: 1, offset: -1.3),
        Distortion(name: "7 s late", scale: 1, offset: 7),
        Distortion(name: "12.5 s early", scale: 1, offset: -12.5),
        Distortion(name: "21 s late", scale: 1, offset: 21),
        Distortion(name: "25 on 23.976", scale: 23.976 / 25, offset: 0),
        Distortion(name: "23.976 on 25", scale: 25 / 23.976, offset: 0),
        Distortion(name: "24 on 23.976", scale: 23.976 / 24, offset: 0),
        Distortion(name: "25 on 23.976, 3.2 s late", scale: 23.976 / 25, offset: 3.2),
        Distortion(name: "25 on 24, 2 s early", scale: 24.0 / 25, offset: -2),
    ]
    private static let jumps = [
        Distortion(name: "1.5 s then 3 s late", scale: 1, offset: 1.5, jumpAt: 480, offsetAfterJump: 3),
        Distortion(name: "2.2 s then 4.9 s early", scale: 1, offset: -2.2, jumpAt: 600, offsetAfterJump: -4.9),
    ]
    private static let playSeconds = 1_200.0

    private struct Report {
        var steadyErrors: [Double] = []
        var unsynced: [String] = []
        var wrongApplied: [String] = []
        var jumpsMissed: [String] = []
    }

    private static func replay(_ corpus: [Title]) -> Report {
        var report = Report()
        for (index, title) in corpus.enumerated() {
            for start in [0, (title.duration * 0.4).rounded()] {
                for distortion in steady {
                    let log = run(title, file: title.cues(distortedBy: distortion), from: start)
                    if log.isEmpty { report.unsynced.append("\(title.name), \(distortion.name), from \(start)") }
                    report.steadyErrors += errors(title, distortion, log, through: min(start + playSeconds, title.duration))
                }
                let other = corpus[(index + 1) % corpus.count]
                if !run(title, file: other.spans, from: start).isEmpty {
                    report.wrongApplied.append("\(title.name) with \(other.name)'s, from \(start)")
                }
            }
            for distortion in jumps {
                let log = run(title, file: title.cues(distortedBy: distortion), from: 0)
                let target = -distortion.offsetAfterJump
                let followed = log.firstIndex {
                    $0.second > distortion.jumpAt && Self.places(target, $0.timing, at: $0.second, within: 0.3)
                }
                // Not back towards the old timing, which is seconds away.
                let kept = followed.map {
                    log[$0...].allSatisfy { Self.places(target, $0.timing, at: $0.second, within: 1) }
                } ?? false
                if followed.map({ log[$0].second - distortion.jumpAt > 300 }) != false || !kept {
                    report.jumpsMissed.append("\(title.name), \(distortion.name)")
                }
            }
        }
        return report
    }

    /// Whether `timing` puts a cue heard at `seconds` within `tolerance` of
    /// where `offset` would.
    private static func places(_ offset: Double, _ timing: SubtitleTiming, at seconds: Double, within tolerance: Double) -> Bool {
        let file = seconds - offset
        return abs(file * timing.scale + timing.offset - seconds) < tolerance
    }

    /// Each timing handed over, with the second of audio heard when it was.
    private static func run(_ title: Title, file: [SpokenSpan], from start: Double) -> [(second: Double, timing: SubtitleTiming)] {
        let hearing = CorpusHearing(title, from: start)
        let log = TimingLog()
        let cues = file.map { SubtitleCue(start: $0.start, end: $0.end, text: "Line", images: []) }
        let session = SubtitleSyncSession(cues: cues, applied: nil) { log.append($0) }
        session.attach(hearing)
        var now = start
        while now < min(start + playSeconds, title.duration) {
            now = min(now + SubtitleSyncSession.checkSeconds, title.duration)
            log.heardThrough = now
            hearing.hear(through: now)
            session.checkNow()
        }
        session.stop()
        return log.entries
    }

    /// How far from its true time each spoken cue played, from the first
    /// timing to the end of the run, on the timing applied when it played.
    private static func errors(
        _ title: Title,
        _ distortion: Distortion,
        _ log: [(second: Double, timing: SubtitleTiming)],
        through end: Double
    ) -> [Double] {
        guard let first = log.first else { return [] }
        return title.truth.filter { $0.start > first.second && $0.start <= end }.compactMap { cue in
            guard let timing = log.last(where: { $0.second < cue.start })?.timing else { return nil }
            return abs(distortion.fileTime(cue.start) * timing.scale + timing.offset - cue.start)
        }
    }
}

private struct Title {
    let name: String
    let truth: [SubtitleCue]
    let spans: [SpokenSpan]
    let listening: [UInt8]
    let watching: [UInt8]
    var duration: Double { Double(min(listening.count, watching.count)) / 100 }

    init(folder: String) throws {
        name = URL(fileURLWithPath: folder).lastPathComponent
        truth = SubtitleParser.cues(from: try Data(contentsOf: URL(fileURLWithPath: "\(folder)/ref.srt")))
            .filter { SpokenSpan.isSpoken($0.text ?? "") }
        spans = SpokenSpan.spans(in: truth)
        listening = [UInt8](try Data(contentsOf: URL(fileURLWithPath: "\(folder)/listening.vad")))
        watching = [UInt8](try Data(contentsOf: URL(fileURLWithPath: "\(folder)/watching.vad")))
    }

    func cues(distortedBy distortion: CorpusDistortion) -> [SpokenSpan] {
        SpokenSpan.spans(in: truth.map {
            let start = distortion.fileTime($0.start)
            return SubtitleCue(start: start, end: start + ($0.end - $0.start) * distortion.scale, text: $0.text, images: [])
        })
    }
}

/// How a test file is out of step: a cue at true time `t` sits at
/// `t × scale + offset` in it, and at the jump the offset changes.
private struct CorpusDistortion {
    var name: String
    var scale: Double
    var offset: Double
    var jumpAt = Double.infinity
    var offsetAfterJump = 0.0

    func fileTime(_ seconds: Double) -> Double {
        seconds * scale + (seconds >= jumpAt ? offsetAfterJump : offset)
    }
}

/// A title's recorded speech votes, heard 10 ms at a time. The finer votes
/// until the session asks for its watch, the coarser ones after.
private nonisolated final class CorpusHearing: SpeechHearing, @unchecked Sendable {
    private let title: Title
    private let lock = NSLock()
    private var heard = SpeechTimeline()
    private var heardFrames: Int
    private var watching = false

    init(_ title: Title, from seconds: Double) {
        self.title = title
        heardFrames = Int(seconds * 100)
    }

    var timeline: SpeechTimeline { lock.withLock { heard } }

    func setOverlap(_ overlap: Double) {
        lock.withLock { watching = overlap < SpeechDetector.listeningOverlap }
    }

    func hear(through seconds: Double) {
        lock.withLock {
            let votes = watching ? title.watching : title.listening
            let end = min(Int(seconds * 100), votes.count)
            while heardFrames < end {
                heard.record(speech: votes[heardFrames] == 1, centredAt: (Double(heardFrames) + 0.5) / 100, hop: 0.001)
                heardFrames += 1
            }
        }
    }
}

/// The timings a session hands over, with the second of audio heard when
/// each came.
private nonisolated final class TimingLog: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [(second: Double, timing: SubtitleTiming)] = []
    private var heard = 0.0

    var entries: [(second: Double, timing: SubtitleTiming)] { lock.withLock { log } }
    var heardThrough: Double {
        get { lock.withLock { heard } }
        set { lock.withLock { heard = newValue } }
    }

    func append(_ timing: SubtitleTiming) {
        lock.withLock { log.append((heard, timing)) }
    }
}
