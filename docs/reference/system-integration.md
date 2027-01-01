# System integration

The system behaviour `AVPlayer` would otherwise supply, done without a second
player. The contract is in the [engine guide](../engine.md).

## System media integration

### Audio session

The audio session is the host's. The engine never sets a category or
activates a session, and it observes no interruption, route change or
media-services reset. It only reads the current route when it starts the
clock. What a host sets up is in [Using the
engine](../usage.md#what-your-app-sets-up).

What Lagoon does, as one working arrangement: it activates `.playback` /
`.moviePlayback`, enables multichannel content, uses `.longFormVideo` on iOS,
and deactivates with `notifyOthersOnDeactivation` when playback ends.

- Its interruption callbacks are idempotent: they resume only if the item was
  playing and the system sets `shouldResume`.
- Route changes pause when a personal output (wired, Bluetooth, AirPlay)
  disappears, but not on tvOS HDMI mode changes.
- A media-services reset re-establishes the category and the active session,
  then calls `recoverAfterMediaServicesReset()`.

### Audio spatialization

One factory, `SampleBufferPlayerEngine.makeAudioRenderer`, builds every audio
renderer, so a replacement after a failure or reset sounds the same. It sets
spatialization to `monoStereoAndMultichannel`, matching `AVPlayerItem`'s
video default; `AVSampleBufferAudioRenderer` defaults to `multichannel` alone,
which plays stereo soundtracks flat on AirPods. The property only grants
permission: the viewer's Spatial Audio setting still decides, and it does
nothing over HDMI. A test pins both defaults, so an SDK that closes the gap
fails it and the override can go.

### Playback speed

`PlaybackRatePolicy`:

- A fixed envelope from 0.5× to 2×, with six `supported` stops (0.5, 0.75, 1,
  1.25, 1.5, 2) for a stepped control.
- `clamped(_:)` holds any input inside the envelope.
- `stepped(from:by:)` moves to the next stop and clamps at both ends rather
  than wrapping. It starts from the nearest stop, because a system
  integration such as Remote Command Center can set a rate like 1.1.
- `effectiveRate(userRate:correction:)` folds in a drift-correction
  multiplier, so everything downstream scales by one number.
- `title(_:)` formats a rate with no trailing zeros and a multiplication sign;
  `identifier(_:)` gives a stable identifier for accessibility and UI tests.

Pause, seek, buffering, renderer recovery, delivery fallback and handoff to a
successor engine all keep the rate. Every audio renderer uses the time-domain
pitch algorithm, including after a media-services reset, so rate never changes
pitch. Stall recovery, the delivered-PTS margin, priming and demux watermarks
scale their media-time cushions by rate; decoded-frame hard limits stay fixed.

### A shut-down engine is never revived

`attach(displayLayer:)` guards on `shutdownRequested`, not on an empty
renderer: `finishRendererShutdown` nils `videoRenderer`, so emptiness alone
let a retired engine through. SwiftUI does re-mount the player surface after a
failed playback, and its `makeUIView` attaches unconditionally. A revived
engine registers a renderer set it can never detach (`shutdown` returns early
once requested) and starts a **second demux loop**, which for a transcode is a
second server job nobody stops. The stale renderer entry is process-global, so
the next title waited the full 15 s retirement timeout.

Do not clear the lifecycle counters in `deinit` instead: renderer removal is
asynchronous and outlives the Swift object, so only AVFoundation's completion
can balance it, or the lifecycle bench can no longer see a leak.
`debug.playbackLifecycleLog` prints each lifecycle event with the engine id.

### Audio renderer failure

- `WasFlushedAutomatically` and `OutputConfigurationDidChange` are
  recoverable: both reseek from the playhead. That refill restarts the audio,
  which can bring the next notification. An Apple TV playing E-AC-3 over HDMI
  sought to one spot about 90 times in 28 seconds, until it was paused. So
  `AudioRendererRefillLimit` allows six in ten seconds, and the next one
  takes the steps of a renderer that failed (below), reported as
  `rendererUnsettled`. Each refill is recorded with its reason,
  `automaticFlush` or `outputConfiguration`. What started the loop on the
  Apple TV is not known, and the tests inject it
  (`simulateAudioOutputLoopForRegression`).
- A hard failure posts no notification. It shows only in the KVO-observable
  `status` ("terminal status from which recovery is not always possible").
  Unobserved, a failed renderer plays the film in silence and reports nothing.
- The KVO observation hops to the main actor rather than using
  `MainActor.assumeIsolated`, because KVO fires on whichever thread changed
  the property, and CoreMedia does not change it on the main thread.
- Recovery starts with replacement. It shares one path with the media-services reset.
  `AudioRendererReplacement` encodes the difference: after a reset playback
  stays paused (Apple requires a viewer action to resume); after a
  self-failure it resumes. Neither un-pauses a viewer who paused on purpose:
  the refill goes through `seek`, and `beginPlayback` honours `isPaused`.
- The video renderer stays on the synchronizer throughout, so only a few
  hundred milliseconds of audio are lost.
- If the swap itself fails, playback has no audio path and reports
  `.delivery` (see [Stream recovery](stream-recovery.md)).
- Replacement alone is not enough for a track the renderer cannot take. A
  fresh renderer fails on the same first packet, and the engine replaced it
  again: HE-AAC described by its bare config went through 406 renderers in
  eight seconds in the tvOS simulator, with the clock at zero and nothing
  reported to the host. A second failure on the same track within 30 seconds
  now takes the next step below, as a second jam does.
- Testing this needs an injected failure; a renderer cannot be made to report
  `.failed` on demand. `audioRendererRecoveryCount` and
  `mediaServicesResetRecoveryCount` are counted separately, so a replacement
  leaves a trace in a host's diagnostics.

### An audio renderer that stops taking audio

A renderer can stop taking audio while its `status` stays `rendering`. No
notification comes and nothing fails, so none of the above sees it. Both
known cases were a compressed track described to CoreAudio in a way it took
and then choked on (see [the AAC magic
cookie](codecs.md#the-aac-magic-cookie)). The renderer took a second and a
half and went quiet, the engine's audio queue filled behind it, the demuxer
parked on the queue, and the picture stalled a few seconds later, again
after every reprime.

- **Noticing one.** A renderer that is not ready for more is normally full:
  it holds audio ahead of the clock. `AudioRendererJamDetector` calls it
  jammed when it refuses more, audio is waiting in the engine's queue, and
  the clock is more than a quarter of a second past everything it took, for
  two seconds without a break. It is asked at the clock's tick, so only a jam
  that lets the clock run is seen. A renderer that never lets playback start
  is not.
- **Ending one.** In steps (`AudioRendererRecoveryStep`), which a renderer
  that fails outright takes too. First a fresh renderer. If the same track
  fails or jams again within 30 seconds, the track is decoded to LPCM here
  and a fresh renderer is fed that: a description CoreAudio chokes on does
  not reach it. That loses Atmos for the rest of the title, as shaping does.
  If a renderer goes the same way on LPCM too, or a track already decoded
  here does twice, playback reports `.delivery` once and the host decides.
- **Packets from before the switch.** The demux loop takes up local decoding
  at the seek the replacement ends in, and until then it still queues the
  track compressed. The fresh renderer failed on those as the last one did,
  which read as the LPCM failing too and ended in `.delivery`. The audio pump
  now drops a compressed packet of a track that is decoded here. A track the
  demuxer could not open a decoder for is taken out of that set at the same
  seek, so it plays compressed and is not dropped into silence. Seen only
  under load: the full suite failed on it in two runs of two before, and in
  none of four after.
- **Reporting.** Each step is a `playbackRendererRecovery` with `recovery`
  `rendererJammed` or `rendererFailed`, the `step` (`replaced`, `decodedLocally` or `exhausted`),
  `audioCodec`, `audioChannels` and `audioPath`. The fields are a codec
  name, a count and one of two words.
- **This is a net, not a cure.** A jam still means a track is described
  wrongly somewhere, and that stays a bug to find. The report is what makes
  the next one findable.
- **Testing.** The simulators' renderer does fail for real on HE-AAC
  described by its bare config, so one test puts that config back
  (`simulateBareAACConfigForRegression`) and expects the track to play as
  LPCM after two renderers. It does not jam on anything known: 5.1 AAC with
  the bare config plays there. So the jam is injected
  (`simulateAudioRendererJamForRegression`): the renderer takes a second and
  a half after each flush and then no more. `AudioRendererJamTests` plays
  through each of the three endings on `Fixtures/AAC/minute.mp4`, a minute of
  a tone beside a grey picture. Each step takes seconds of the clip and a
  busy runner takes more: a ten-second clip ended before the last step.

Not checked: a real jam, which only hardware shows. The bare AAC config with
a 5.1 track on an Apple TV is the way to make one.

### Picture in Picture and AirPlay

PiP uses `AVPictureInPictureController.ContentSource` over the existing
`AVSampleBufferDisplayLayer`, with an
`AVPictureInPictureSampleBufferPlaybackDelegate` whose play, pause and skip
callbacks drive the same `SampleBufferPlayerEngine`. iOS exposes the system
`AVRoutePickerView` for AirPlay. A host declares
`AVInitialRouteSharingPolicy=LongFormVideo` and the audio background mode in
its own Info.plist.

### Video output suspension

Keeps audio playing while a host stops showing video, such as an iOS app in
the background.

- `setVideoOutputSuspended(true)` flushes the video renderer, intake and queue
  on the pump queue. The demux loop discards the video stream inside
  libavformat (`FFmpegDemuxer.setVideoDiscarded`), and the software decode
  stage resets, so nothing decodes and no GPU work runs.
- Audio, the synchronizer clock, the time observer, subtitles and the finish
  boundary carry on.
- Priming, starvation detection and stall recovery treat a suspended picture
  as a finished video queue, so a stall while suspended recovers on audio
  alone.
- Lifting the suspension while playing restarts only the picture. The demux
  loop moves the container to the keyframe before the clock plus half a
  second, builds a fresh VideoToolbox session that replaces any the system
  invalidated meanwhile, and leaves audio, the clock and the buffering state
  alone. Pictures that would end within 0.1 s of the running clock are
  dropped until one makes it, which ends the resume. Audio and subtitles read
  again from the keyframe are dropped up to what was already queued, and a
  decoded audio buffer that straddles that point is cut. Subtitle events are
  told apart by their time and, among events that share one, by how many had
  been read (`SubtitleReplay.Mark`): a typeset ASS script starts several at
  the same instant, each in its own packet, and a resume taken between two
  of them lost the rest. Until the first picture, video counts as suspended
  for stall detection.
- Paused, buffering, or after the end, lifting it seeks to the current
  position instead, which costs nothing audible. Before the first start the
  current position is the start position: `attach` sets `timePosition` to
  it, because every in-place seek (this one, a rebuilt decode session, an
  audio track change) seeks to `timePosition`, and at 0 a resumed title
  started from the beginning. A seek also cancels a resume
  still in progress. A seek used to be the only way: it flushed the audio
  renderer, a second of silence when an iPhone unlocked, and over AirPlay the
  refilled renderer then stalled.
- A seek applies the suspension again once it is claimed. The demux loop
  reads what is suspended and what seek is pending one after the other, and
  a resume and a seek could both land in between. The seek cancels the
  resume, and it then primed with the container still discarding video: it
  read audio to the end of the file, started on that, and the loop idled at
  the end with the picture gone for the rest of the title. It showed as one
  full test run in about twelve where a seek right after a resume brought no
  picture back. An app meets it when a viewer seeks in the instant after the
  phone unlocks.
- A title without audio does not end where its picture was suspended. Its
  discarded video goes unread, so the container reaches its end at once, and
  the finish boundary was armed at the last picture read before the
  suspension, a few seconds on: a silent video finished shortly after the
  phone locked. Nothing was sampled up to that end, so the boundary is the
  declared duration instead, and none is armed when the container declares
  none. The resume reads the video again and arms the sampled end.
- A successor engine started while the previous one was suspended inherits
  the suspension.
- `setHostInBackground(_:)` says the app is in the background, whether or not
  picture in picture or AirPlay still shows video. A host calls it on every
  background and foreground transition, independent of suspension. There the
  system may take the decode session and refuse a new one, so a session fault
  a rebuild cannot fix suspends video (it *parks*) instead of failing
  playback. Returning to the foreground lifts a park the same way it lifts a
  suspension. See [stream recovery](stream-recovery.md#a-decode-session-the-system-took-back).

## Display mode matching (tvOS)

The engine publishes a `DisplayMatchRequest`: the video's tagged
`CMFormatDescription` plus its frame rate, once the demuxer knows the stream.
The host applies it to a window's `AVDisplayManager.preferredDisplayCriteria`
and clears it on exit. The system's Match Content setting (Settings → Video
and Audio) still decides; with it off, criteria are ignored. The simulator has
no display modes, so there it is a no-op.

Matching is not cosmetic. Without it the display idles at 60 Hz in the UI's
range, and the compositor cadence-converts and tone-maps every frame. Full
3840×2160 HDR10 titles dropped frames that way while a 3840×1600 encode of the
same codec, range and bitrate played clean. With matching, the original 4K
HDR10 failure and Snowden's 610 s stress scene both measured zero loss on
hardware.

The rate in the request is a standard one. A container's rate is often a
little off (23.98, 29.97003), so within half a percent of a rate displays have
a mode for it becomes that rate, with 24000/1001 told from 24
(`DisplayMatchRequest.standardFrameRate`). A rate further from all of them is
asked for as it is.

A switch blanks the panel. On the Apple TV 4K (3rd gen) it began 3 to 35 ms
after the criteria were set and ended 2.9 to 3.0 s later, for a frame rate
change alone and for one with a dynamic range change. A title started 0.4 to
0.55 s after the criteria, so about 2.4 s of it played unseen, and the
renderer dropped 1 to 5 pictures at the start at 24 Hz and 7 to 10 at 50 Hz.

So a host can hold the first start. The engine awaits `startGate` once per
prepared title, with the first picture up and the clock stopped at the start
position, then checks that no seek or shutdown came meanwhile: a seek primes
and starts itself, through the gate again. A pause during the hold stays
paused. The host bounds its own wait, because the end of a switch is not
always announced. Held until the switch ended, the same starts lost no
picture in six of seven runs and one in the seventh.

A seek during the hold calls the gate again while the first call may still
be waiting, so each call returns on its own. The engine is held weakly
across the wait, so a title dismissed during it is released at once, and the
gate closure must not capture the engine strongly, since the engine holds
it. The first frame is up when the hold begins: `startupPhase` reads
`started` and `playbackStartup` records `firstFrameMs` there, so the host's
hold is not counted as a slow start.

## Debug playback HUD

The engine emits the raw material for a host's diagnostic overlay; it draws
none itself.

- Every video-performance poll carries `VideoPerformanceSnapshot.droppedFrames`
  and `.corruptedFrames`, with `.totalFrames`, `.optimizedCompositingFrames`
  and `.accumulatedFrameDelay`.
- A "Video Frame Loss" signpost fires on every increase, with the dropped and
  corrupted deltas and totals, total frames, position, video and audio queue
  depths and the stall count, so a trace can tell decoder pressure from
  starvation.
- Other signposts in the same `PlaybackPerformance` category: "Renderer
  Attach", "Playback Cushion Ready", "Playback Stall", "Playback Stall
  Reprime", "Renderer Recovery", "Renderer Teardown", "Demux Close", "Audio
  Timestamp Gap" and the lifecycle events. Capture them with Instruments'
  **Points of Interest** template. All ship in Release, because real Apple TV
  hardware only runs Release.

An overlay composited over the video costs frames itself: one debug HUD
measured 4–5 drops on a 4K stress scene with it on and zero with it off. Use
signposts or console output, overlay off, for a final frame-loss verdict.

**Frame droppability is opt-in metadata.** Per `CMSampleBuffer.h`, a frame is
droppable only if `kCMSampleAttachmentKey_IsDependedOnByOthers` is present and
false. Marking non-reference frames `false` lets the renderer's pre-decode
dropper take them: 67% of the stream on a title that lost 10.7% at a matched
display rate with full queues. So the engine sets `IsDependedOnByOthers` true
on reference frames and leaves it absent otherwise. `debug.markDroppableFrames`
restores the marking for a hardware A/B. Do not trust a simulator A/B here: the
pre-decode dropper does not engage at 60 Hz with software decode.
