import Foundation

/// How automatic sync maps a subtitle track's own times onto playback: a cue
/// at file time `t` shows at `t × scale + offset`.
public nonisolated struct SubtitleTiming: Hashable, Sendable {
    /// 1 for a file timed at the picture's frame rate. A file timed for 25
    /// frames a second on a 23.976 picture needs 25 / 23.976.
    public var scale: Double
    /// Seconds. Positive shows subtitles later.
    public var offset: Double

    public static let unchanged = SubtitleTiming(scale: 1, offset: 0)

    public init(scale: Double = 1, offset: Double = 0) {
        self.scale = scale
        self.offset = offset
    }
}

/// What automatic subtitle sync is doing for the selected track.
public nonisolated enum SubtitleSyncState: Hashable, Sendable {
    /// Not listening: sync is off and was not requested for the selected
    /// track, the track is not side-loaded, the viewer undid it, or 15
    /// minutes of audio found no fit.
    case idle
    /// Listening to the audio for a fit. Nothing has moved yet.
    case listening
    /// The track plays on this timing, found from the audio or restored. It
    /// is still checked: a broadcast recording can jump at an ad break.
    case synced(SubtitleTiming)
}
