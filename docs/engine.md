# The engine

What the package guarantees, and the invariants a change must not break. The
mechanism and measurements behind each are in [`reference/`](reference/README.md).

## What this is

A sample-buffer playback engine for iOS and tvOS. FFmpeg demuxes;
VideoToolbox decodes, falling back to libavcodec. No `AVPlayer`, no
third-party Swift dependency.

It exists because `AVPlayer` will not play much of what people have: MKV,
Dolby Vision profile 7, interlaced H.264, VC-1, TrueHD, DTS. The engine reads
the container, decides per track whether the hardware takes the bitstream, and
feeds `AVSampleBufferDisplayLayer` and `AVSampleBufferAudioRenderer` under an
`AVSampleBufferRenderSynchronizer`.

## What it is not

It is handed a media source, track metadata, an optional credential and
configuration. Everything else is the host's: which server, which viewer,
which settings, whether diagnostics are collected, and what to do when
playback fails. When the engine needs something from the host's side it takes
an input or states a verdict. [Standards](standards.md#what-belongs-here-and-what-does-not)
has the rule.

## Pipeline

```text
PlayerEngine (protocol)
  └─ SampleBufferPlayerEngine
       ├─ FFmpegDemuxer → compressed packets
       ├─ VideoToolbox, or libavcodec + conversion → decoded frames
       └─ audio/video queues → AVSampleBuffer renderers and synchronizer
```

| Folder | Holds |
| --- | --- |
| `Sources/LagoonEngine/Engine/` | Demux, decode, render |
| `Transport/` | Byte sources, network transport, cache |
| `Subtitles/` | Parsing, decoding, cue lifetime |
| `SubtitleSync/` | Hearing speech in the audio to time subtitles by |
| `Diagnostics/` | Traces, counters, benchmarks |

A host's player UI talks to `PlayerEngine`, never to
`SampleBufferPlayerEngine` directly. The protocol keeps FFmpeg's types out of
a host's build and leaves room for a second implementation. Only the code
that owns the playback names the class: `prepare`, `attach`, `shutdown`, the
callbacks and the cache calls live there. [Using the engine](usage.md) is the
host's side of this.

## Network transport

- Every HTTP open, HLS playlists and segments included, goes through
  `FFmpegNetworkTransport` over URLSession. libavformat is built without its
  network stack. Do not restore FFmpeg's own HTTP or TLS as a cache fallback.
- System certificate trust, the host's credential, redirect rules,
  cancellation and `BoundedDownload`'s size caps (used for subtitles) apply to
  every streamed media path. The cap is a transport safeguard, not a download
  feature.
- Credentials travel in the authorization header, never in the URL.
- An HLS open with a start position begins at the segment holding it
  (`vod_start_time`), so a server transcode starts once, at the resume point.
- An HLS subtitle rendition is never read. libavformat fetches it inside the
  audio and video read, so one slow subtitle segment stalls playback. See
  [subtitles](reference/codecs.md#subtitles).
- Cache incompatibility changes the byte source, never the security policy.
- A host can poll `PlayerEngine.retryingTransportFailure` for the HTTP
  status or URL error while a read waits to retry or tries again. It clears
  when the read succeeds, gives up or is cancelled. Background cache fills
  never set it. A read that gives up still reports its final failure through
  `PlaybackEngineFailure.transport`.
- Failures stay failures: only a successfully read resource ends in EOF.

Details: [transport](reference/transport.md) and the [FFmpeg build
record](../Artifacts/FFmpeg.README.md).

## Lifecycle

Each of these has regressed at least once.

- **Never revive a stopped engine, and never overlap two pipelines.** A
  replacement waits, with a bounded timeout, for the outgoing engine's demux
  loop and renderers to retire. A timeout is not permission to start anyway.
- **Stop is two-phase.** First, immediately: cancel clocks and work, and
  interrupt FFmpeg. Then renderer stop, flush and release run on the pump
  queue, and decoder destruction on the demux queue. Reporting never blocks
  dismissal.
- **The engine keeps the display layer until its renderers are gone.** A
  layer that deallocated while the pump enqueued deadlocked inside
  AVFoundation: the dealloc ran in a Core Animation commit that held the
  video queue's layer lock and waited for the renderer's queue, and the
  enqueue on that queue waited for the lock. The title then sat priming
  forever, or its pump never retired. It showed as about one start in eight
  full test runs never beginning, with a layer only the test had held, and a
  host that drops its view before `shutdown()` could meet it too. The layer
  is let go on the main thread once both renderers are removed.
- **A host holds the engine weakly from anything SwiftUI retains.** View
  builders and gesture closures must not capture an engine strongly: SwiftUI
  can keep old view values after a handoff, and a captured engine outlives its
  playback.
- **One active cache scope, at most one staged successor.** The cache is
  transient playback storage, not a library. One shared coordinator inside the
  package enforces this, not a per-engine property, because a successor is
  warmed while the outgoing engine plays and that engine shuts down before the
  next opens.
- **The engine decides whether to cache, and fills for itself.** A host passes
  an item ID and a `MediaDelivery` to `prepare` and reads `bufferState`. It
  does not build sessions or run the fill loop: everything the pacing reads
  (stall count, rate, duration, buffering) is engine state.

## Memory

- **A frame count alone is not a memory budget.** Decoded-frame byte budgets,
  reorder depth, queue watermarks and backpressure cover queued packets and
  decode work in flight. Forty-two frames is 250 MB at 1080p 10-bit and
  1.05 GB at 4K, in a process the system has killed at 2.1 GB. The arithmetic
  is in [the frame-loss notes](reference/frame-loss-bench.md).
- **Arm `requestMediaDataWhenReady` only while a queue has something to
  give.** A still-armed callback that returns empty-handed is a busy loop.
- **Compressed packets keep their FFmpeg backing buffer; decoded LPCM is
  copied into CoreMedia-owned storage at emit.** A zero-copy LPCM handoff
  leaked the entire decoded audio stream.
- Software 10-bit conversion uses the asynchronous Metal path. Making it
  synchronous loses its performance.
- **libass is budgeted too.** Its desktop defaults allow 128 MB of bitmaps
  per renderer, and attached fonts are held by FFmpeg, by the demuxer and by
  every libass library made from them. `StyledSubtitleRenderer` caps the
  caches and `FFmpegDemuxer.subtitleFontBudget` the fonts. Starting and
  stopping a renderer runs on its own serial queue, never the main actor.

## Verdicts, not decisions

A failed playback produces a `PlaybackEngineFailure` whose `cause` is:

- `.undecodable`: the samples cannot be decoded here; only a re-encode changes
  that.
- `.delivery`: the container, the transport or an AVFoundation object failed;
  the same media may play if it arrives another way.

The verdict is all the engine offers. Whether another way exists, and whether
to try it, is the host's call; the ladder a host descends on `.delivery` is a
host concern.

When the network is why a read failed, `transport` says what it answered: an
HTTP status or an `NSURLErrorDomain` code. A refused credential, a missing
file or a lost network fails every delivery the same way, and a host can tell
from it before asking again.

The ladder descends only on a verdict about the samples. A lost VideoToolbox
session is rebuilt, once per fault burst, not reported as undecodable; in
the background, one that cannot be rebuilt suspends video until the host
returns. A damaged run of pictures in a stream that decodes is dropped, a
damaged picture the renderer plays through is counted rather than judged, a
Dolby Vision frame that lost its RPU is given the previous one, and while
video output is suspended a decode failure is ignored. [Stream
recovery](reference/stream-recovery.md) has all five.

## Driving the clock from outside

For a host whose transport authority is elsewhere: a synchronised group, a
remote control surface, anything that decides when playback starts.

- `clockPosition` is the media clock as the synchronizer reports it, never the
  optimistic position a seek sets before anything is demuxed. While the clock
  is stopped for a load or seek, it returns the target position.
- `play(atHostTime:)` starts so the current position is presented at a named
  instant on `CMClockGetHostTimeClock()`, one every participant agreed on. A
  request that arrives while the engine is still buffering is passed to
  `beginPlayback` in place of its own near-future anchor.
- `setCorrectionRate(_:)` nudges a drifting member without touching `rate`,
  which is the viewer's choice. `PlaybackRatePolicy.effectiveRate` combines
  the two, and every media-time cushion, watermark and synchronizer rate is
  computed from it.
- `onSeekReady` fires from `beginPlayback` on every open and every seek,
  unlike the one-shot `onPlaybackStarted`.
- `startGate` is awaited before a prepared title first starts, with its
  first picture up and the clock stopped. A host waits there for a display
  mode switch to end. See [display mode matching](reference/system-integration.md#display-mode-matching-tvos).
- `startupPhase` says how far a start has got: connecting, opening the
  container once the first byte is back, probing streams, priming the queues,
  started. It only moves forward, and stays `started` through later seeks.
  The first frame records `playbackStartup` with the milliseconds to each
  step. A start with nothing back from the source after 5 s records
  `playbackSlowStart`, so a slow start no longer looks the same as a hung one.
- Before probing streams, a PGS track without a size takes the video's.
  FFmpeg's probe otherwise waits for a subtitle to learn it, reading up to its
  5 MB or 5 s limit, and PGS draws on the video's plane anyway.

## Subtitle sync

A host turns it on with `setAutomaticSubtitleSync(true)`. A side-loaded
subtitle track then syncs itself to the audio, usually within 2 to 3
minutes, and `subtitleSync` says whether the engine is listening or what
timing it applied. `requestSubtitleSync()` does the same for one track
whatever the setting, for a host that offers sync as an action.

- **It listens only while it can help.** Only while a side-loaded track is
  selected, sync is on or was requested for it, the viewer has not undone it
  and 15 minutes of audio have not passed without a fit. After those,
  `subtitleSyncGaveUp` says so for that track. Otherwise the speech detector
  does not exist and costs nothing. Until the first sync it listens finely, about 10% of
  one Apple TV core, and after it about 4%.
- **Playback comes first.** While video is decoded in software, the device
  runs hot, or more than 2% of frames drop over 30 s, it stops listening and
  `subtitleSyncPaused` says so. A timing already found stays. It listens
  again after two minutes without strain, twice as long each time after.
- **It never touches playback.** The detector decodes its own copy of the
  selected audio track on its own queue, and drops what it cannot keep up
  with rather than hold the demux loop.
- **Wrong subtitles never move.** Subtitles move only when two checks agree
  on a clear fit with enough speech behind it.
- **It says what it came to.** Each timing applied, and a give-up, is
  recorded as a `subtitleSync` diagnostic event: an `outcome` of `synced`,
  `moved`, `jumped` or `gaveUp`, the `heardSeconds` listened to, and with a
  timing its `offsetMs` and `scale` and the fit's `zScore` and
  `speechSeconds`. Numbers and that one word, nothing of the file.
- **A timing scales as well as offsets.** A cue at file time `t` plays at
  `t × scale + offset`, for text, bitmap and styled subtitles alike, and the
  viewer's `subtitleOffset` lands on top.
- **Each track keeps its own result.** Switching back to a side-loaded track
  brings back its timing, and `undoSubtitleSync()` keeps the selected track
  on its own timing for as long as the engine runs.
  `restoreSubtitleSync(_:trackID:)`, `undoSubtitleSync(trackID:)` and
  `requestSubtitleSync(trackID:)` carry a timing, an undo or a request over
  from an earlier engine. A restored timing applies only while sync is on or
  was requested for its track, and is still checked.
- **A request starts over.** It clears an undo and a give-up for its track,
  so the viewer can ask again.

The mechanism and its measurements are in [subtitle
sync](reference/codecs.md#subtitle-sync).

## Diagnostics

The engine records events and reports incidents through
`EngineDiagnosticSink`. The default, `DiscardedDiagnostics`, discards
everything: a library that reported by default would report to its author
about someone else's users. A host that wants diagnostics installs a sink with
`EngineDiagnostics.use(_:)`.

`EngineDiagnosticEvent` and `EngineDiagnosticIncident` are structs with a
static constant per value, not enums, so a new one ships in a minor release.
A host's switch over them needs a `default`, and `allCases` is what a host
checks its mapping against.

String fields must pass a token rule (letters, digits, `.`, `_`, `-` and `,`).
A string that fails is dropped, not truncated, because a truncated URL is
still a URL.

## Where the detail lives

The [engineering notes index](reference/README.md) lists each note and what it
covers.
