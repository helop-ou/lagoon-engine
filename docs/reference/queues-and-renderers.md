# Queue and renderer behavior

Demux threading, seeks, tagging, stalls and audio starvation. The contract is
in the [engine guide](../engine.md).

## Threading

- The demux loop runs on a serial queue and feeds two condition-protected
  sample-buffer queues. Renderer pumps drain them through
  `requestMediaDataWhenReady`. State and transport live on the main actor.
- Video and audio have independent high- and low-water marks. A full queue
  blocks the producer, and a consumer crossing its low mark wakes it: no
  polling, no sleeps.
- Every renderer data request is paired with `stopRequestingMediaData` before
  release.
- Teardown removes each renderer asynchronously at `.invalid` (Apple's
  immediate-removal sentinel) and waits for both completion callbacks before
  the next episode may attach a renderer set.

## Seeks and clock starts

- A seek stops the clock, serializes renderer flushes with enqueueing, resets
  the queues, seeks with `avformat_seek_file` on the selected video stream
  (`av_seek_frame` only as a demuxer compatibility fallback), then re-primes
  about 12 video buffers.
- The request flushes on the pump queue without waiting for it. On the Apple
  TV 4K (3rd gen), 4K HEVC with DTS decoded to LPCM, the synchronous flush
  held the main thread for 47–58 ms per seek, 38–40 ms of it in the audio
  renderer's `flush()`, and a seek cost 95–111 ms in all. Queued before the
  seek is published, the flush runs ahead of the demux loop's own, which is
  the barrier, and a seek costs 35–52 ms, almost all of it
  `synchronizer.rate = 0`.
- The flush empties the queues and intake before it flushes the renderers.
  Emptying them wakes a demux loop waiting for room, which then starts its
  seek during the audio renderer's flush instead of after it. Nothing
  enqueues in between: the flush runs on the pump queue.
- While a seek is pending the pump hands no parked video to the decoders
  (`drainsVideoIntake`). What is parked is from before the seek, and
  decoding it kept the demux loop in its wait for room. Together the two cut
  the time from a seek request to the loop picking it up from 30–130 ms to
  about 10 ms on the Apple TV. `SeekPickupTests` pins both.
- Every rate change runs on one serial clock queue. A stop (pause, seek,
  stall) is not waited for: seek and pause cost 0.1–0.3 ms on the main
  thread, and the clock still stops within 2 ms of the call. A start is
  waited for, because `clockPosition` and SyncPlay's Ready read the clock
  right after it, and being on the same queue it can never be overtaken by a
  stop still running. Play costs about 16 ms. Code that reads the rate on the
  main thread reads `requestedClockRate`, the rate last asked for.
- A seek moves the stopped clock to its target (`setRate(0, time:)`), not
  just stops it. Left at the old position, a seek back made every new
  picture late: on the Apple TV, F1 S07E01 (4K HEVC, 10 s GOP) seeking back
  30 s, the renderer took 30 s of pictures in 13 s behind the loading
  indicator, and the seek was ready after 15–16 s. With the clock at the
  target it takes about eight pictures and is ready in 1.5–2.9 s.
- Playback binds the first presentable media time to a near-future host time
  with `setRate(_:time:atHostTime:)`, so audio and video start on one
  deadline, 0.25 s ahead (`PlaybackClockStart.leadSeconds`). On the Apple TV
  4K (3rd gen) over HDMI, with 1080p H.264 at 24 Hz, a lead of 0.1 s lost
  one or two pictures after a seek in eight of nine runs, and 0.25 s lost
  none in eight. 0.4 s was no better. The pictures lost at a start were the
  display's mode switch, not the lead: once the start waits for the switch
  ([display mode matching](system-integration.md#display-mode-matching-tvos)),
  a start loses none at either lead.
- Not on an AirPlay route (`PlaybackClockStart`). The receiver buffers about
  two seconds and cannot meet a deadline that near. On an iPhone AirPlaying
  to an Apple TV, every seek left the audio renderer holding two to four
  seconds it never played while the clock ran on, silent until the next route
  change. `setRate(_:time:)` lets the synchronizer wait until the renderers
  have enough, which fixed it on the same device. A group start is not
  honoured there either.
- A generation token stops an older priming callback from restarting playback
  after a newer seek.
- When AVFoundation sets `requiresFlushToResumeDecoding`, the engine runs the
  same seek-and-flush. Resume uses the same path.

## Audio tracks and delay

- Tracks are listed from the demuxer with per-type 1-based ordinals, the
  convention a server's `DefaultAudioStreamIndex` maps to. Switching
  re-demuxes from the current position with the new stream selected and the
  rest discarded inside libavformat.
- Audio delay follows mpv: positive delays audio. It re-stamps buffers at
  enqueue (`CMSampleBufferCreateCopyWithNewTiming`) and re-demuxes from the
  current position on change.
- Subtitle offset: positive shows subtitles later, up to 30 s either way.
  `SubtitleStore` looks cues up at the position minus the offset and libass
  renders at its clock minus it, so text, bitmap and styled tracks move
  together, at once and without a re-demux. A positive offset shows cues
  already passed, since the store keeps a cue until it ends at the shifted
  time. A negative one shows cues only as far ahead as the demuxer has read.

## HDR and Dolby Vision tagging

Without these tags the display renders BT.2020 PQ as washed-out SDR.

- The video format description carries colorimetry (primaries, transfer,
  matrix, range, chroma siting from codecpar) and HDR10 static metadata
  (mdcv/clli payloads rebuilt big-endian from FFmpeg side data).
- H.274 ambient viewing environment side data becomes Apple's 8-byte `amve`
  format-description extension and, after HEVC decode-ahead, a propagating
  sample attachment.
- Dolby Vision profile 5 becomes a `dvh1` sample entry with a `dvcC` atom
  (IPTPQc2 is unwatchable without the DoVi path). Profile 8 stays `hvc1` with a
  supplementary `dvvC`, so non-DoVi displays fall back to the base layer's
  HDR10/HLG tags. Profile 4 gets no atom and plays as HDR10 from the base
  layer.
- Profile 8 with a base layer compatibility id other than 1, 2 or 4 is
  outside Dolby's spec. Real files carry id 6 (the Blu-ray HDR10 base layer,
  "profile 8.6") on disc remuxes and id 0 on some web releases, and
  VideoToolbox refuses a session for id 6 (`-12909` on an Apple TV 4K with
  tvOS 27). Whether it refuses 0, 3 and 5 as well has not been checked on a
  device. The `dvvC` of any of them names the base layer the stream itself
  declares instead: id 1 over a PQ or undeclared transfer function, which
  then decodes as 8.1, and id 4 over HLG. Over any other transfer function
  the record is dropped and the base plays, as for 8.2. On an HDR10 display
  the result plays as HDR10. Whether a Dolby Vision display engages from its
  RPUs is untested.
- Such a stream is usually a profile 7 disc whose enhancement layer was
  dropped, and its RPUs may never have been converted. So over a PQ base the
  demuxer reads the first RPU at open. When libdovi reads it as profile 7
  with a full enhancement layer (FEL), every RPU goes through the profile 7
  conversion below, because its mapping curves assume a residual that is
  gone. An RPU that already reads as profile 8, one written for a minimal
  enhancement layer (MEL), and one that cannot be read all leave the stream
  relabelled only, with its RPUs untouched. A start-code stream (MPEG-TS) is
  never read this way, so it is relabelled only. The profile 7 strip flag
  does not apply to these streams.
- `DolbyVisionRecordPolicy` fixes a record before it is signalled. Profile
  8.2 has an SDR base layer, so its record is dropped and the base plays.
  Profile 10 is never signalled, so 10.2 already plays its base. The
  out-of-spec profile 8 ids above and two more cases need the first RPU,
  which the demuxer reads at open and then rewinds, as it does for missing
  parameter sets. A profile 5 record over a stream whose VUI
  says BT.2020 PQ is signalled as 8.1 when libdovi reads that RPU as profile
  8, or its YCbCr would show as IPTPQc2. A 10-bit Matroska HEVC stream with no
  record and no colorimetry gets a synthesized profile 5 record when its RPU
  reads as profile 5, or it would show green and purple. Its level comes from
  FFmpeg's level table. Neither case has been seen on a real title yet.

## Profile 7 conversion

Profile 7 (`DOVIWithEL`/`DOVIWithELHDR10Plus`) is an HDR10 base layer with
type-63 enhancement-layer and type-62 RPU NAL units interleaved in one HEVC
track. `DolbyVisionProfileConverter` converts it to profile 8.1 in flight:

- Each type-62 RPU is rewritten with libdovi: `dovi_parse_unspec62_nalu` →
  `dovi_convert_rpu_with_mode(rpu, 2)` → `dovi_write_unspec62_nalu`, the same
  transform as `dovi_tool -m 2`. Type-63 units are dropped.
- The track is tagged `hvc1` with a supplementary profile 8.1 `dvvC`
  synthesized from the source record: profile 8, level and version copied,
  `rpu_present` 1, `el_present` 0, `bl_present` 1, BL signal compatibility id
  1.
- MEL sources keep their mapping curves and every trim. FEL sources lose the
  enhancement layer's residual (unusable on any Apple TV), and mode 2 also
  resets their luma and chroma curves to identity, because a FEL mapping needs
  that residual. Mode 4 is dovi_tool's mapping-preserving alternative. DM
  trims survive either way.
- A libdovi failure drops that packet's RPU and counts an error; it never
  stalls the stream. The HUD reports converted RPUs, dropped EL units, bytes,
  the EL type (FEL/MEL, also logged once per playback) and the error count.
- An RPU whose CRC32 is wrong is dropped the same way before libdovi sees it
  (`DolbyVisionRPUChecksum`). libdovi 3.4 parses the whole RPU before it
  compares the CRC, and a corrupt mapping can reach an `unimplemented!()`
  there, which aborts the process because the library is built panic=abort.
  Flipping each bit of dovi_tool's MEL and FEL fixture RPUs aborted it 11
  times in 4,456. An RPU crafted with a valid CRC can still reach that panic.
- Only a single-track profile 7 with a DoVi configuration record in the
  container is converted, which means MKV remuxes. Disc images (MPEG-TS, no
  record) play as HDR10.
- An out-of-spec profile 8 stream whose first RPU still expects a full
  enhancement layer takes the same path (see the tagging rules above). It
  has no type-63 units to drop, and the HUD and bench report it as a
  profile 7 conversion.
- libdovi is vendored, not built here, and its tvOS simulator slice is arm64
  only, so a host sets `EXCLUDED_ARCHS[sdk=appletvsimulator*] = x86_64`.
  Provenance and hashes: [`Libdovi.README.md`](../../Artifacts/Libdovi.README.md).

**Compatibility fallback.** The engine flag `debug.stripDoviEL` (default off)
drops both unit types and plays profile 7 as HDR10 from the base layer. A host
may expose it however it likes. `HEVCNALUnitRewriter` is the shared
length-prefixed NAL walker (keep, drop or replace) behind both paths.
Malformed payloads pass through untouched, and a rewritten packet loses
zero-copy. The EL and RPU units are 14.5% of an 86 Mbps bitstream, about four
units of parse-and-skip per frame for the hardware decoder, yet the one
hardware sample with stripping on measured worse (3.14% lost, 13 stalls, on a
degrading source). Neither default is settled on hardware.

## Stall recovery

- A stall is the clock reaching the last delivered video pts with a dry video
  queue before end of file. An empty queue must stay empty for one second
  before the engine pauses the shared clock, so one 100 ms scheduling tick
  cannot become a visible micro-stall.
- A dry video queue is not a stall where the title has no picture. Some
  titles carry a minute of sound after the last frame. On a cached stream
  the demux loop parks there on a full audio queue (270 buffers, 5.7 s of
  AAC or more), so the video queue is empty and never finishes until end of
  file. The engine used to stop the clock for 5 s at the last frame and then
  re-prime. Audio queued 3 s or more past the last video read means no
  picture is coming: more than any muxer interleaves, and under what the
  parked loop holds. A slow network runs both queues dry together and still
  stalls. `ShortPictureTests` plays such a title.
- The engine holds the synchronizer (buffering) and resumes at the demuxer's
  12-frame low-water cushion. If that cushion is not rebuilt within 5 s, it
  re-primes audio, video, renderers and the clock at the current position.
  The `StallRecoveryPolicy` unit test fails if this ever becomes an unbounded
  rate-zero polling loop.
- A seek ends the recovery it interrupts. The poll used to stop only while
  the seek was still waiting to be picked up, which takes a few
  milliseconds. After that it read the seek's own queues: at 12 frames it
  ended buffering and started the clock while the seek was still priming
  its audio, and at 5 s since the stall it seeked again and reported a
  reprime. `StallRecoverySeekTests` pins it.
- `av_read_frame` separates `AVERROR_EOF` from read failures. Transient errors
  retry briefly; persistent ones surface as an error, never a fake end of file
  (which would move a host's resume point).
- At real EOF the audio decoder drains its coalescing tail.
- In an HLS master, the working set is restricted to the chosen video's
  program, so other variants never download segments or duplicate the track
  list.
- Completion is armed at the last observed audio or video sample end through
  the synchronizer's boundary observer. It waits for AVFoundation's internal
  queues, works when the container duration is unknown, and is never inferred
  from queue depth.

## Audio starvation

**Starvation is a question about both queues, but `audioQueue` depth does not
measure it.** `pumpAudio` drains the queue into `AVSampleBufferAudioRenderer`
for as long as the renderer is ready, so the buffered audio lives inside the
renderer and the engine's queue sits near zero on a healthy title. Buffered
seconds of that queue are the same mistake in different units. A version that
stopped the clock on an empty audio queue put every title into a
buffer/play/buffer loop.

The signal sits on the renderer side. The **delivery lead** is the
presentation end of the last audio sample enqueued into the renderer, minus
the synchronizer clock.

- It is nil until the first sample reaches the renderer, so startup and seeks
  cannot fake an event, and it resets on seek, flush and renderer replacement.
- Below 0.25 s times the playback rate, it records one `aDry` episode. By
  default it never stops the clock.
- `PlaybackStarvationPolicy` answers `.none`, `.video` or `.audio`. `.video`
  confirms and stops the clock. `.audio` is counted per episode: `aDry` in the
  HUD, `audioDry` in the bench. The bench's `audioStalls` is the audio-caused
  subset of confirmed stalls, not the dry count.
- `StallRecoveryPolicy` is video-only. Gating it on audio would hang every
  video stall until `reprimeAfter`, because the audio cushion it would wait
  for is not normally there. Tests pin both.
- The HUD shows `lead` beside Apple's
  `hasSufficientMediaDataForReliablePlaybackStart`, labelled `ready`. On the
  Apple TV `ready` reads 0 through an entire healthy direct play (lead 1.9–2.2
  s), so **nothing may gate on it alone.**

What the counter catches: a delivery dip shorter than the video cushion but
longer than what the audio renderer holds. The delivery-stall regression below
reaches a 0.15 s lead and one `aDry` with 45 video frames still queued, and the
HLS interleave produced the same shape until the intake fixed it.

**Simulate Audio Starvation** (Debug only) stops feeding the audio renderer
once per engine, five seconds in, for three seconds. Override both with
`-debug.starvationInjectionDelaySeconds` and
`-debug.starvationInjectionDurationSeconds`.
`testRendererSideAudioStarvationIsDetectedAndRecovers`, in a host's hardware
regression suite, proves the lead crosses the floor, `aDry` increments once,
the picture clock keeps running and the lead recovers. On release, the hold
discards audio that ended before the clock: a real recovery never sends the
renderer such samples, and they would use up the acceptance budget the resume
rule depends on. Nobody has checked by ear that sound returns in sync rather
than replaying the withheld seconds.

**Buffer on audio starvation** (`debug.bufferOnAudioStarvation`, off by
default). With it on:

- An audio episode takes the same one-second confirmation as video, stops the
  clock and counts as an audio stall (`stalls N (M audio)`).
- Recovery waits for the renderer to report sufficient data for a reliable
  start and be half a second clear of the floor, or to hold a full second of
  lead, as well as for its video frames. The renderer's flag decides because a
  renderer with the clock stopped takes about a second of audio and then stops
  asking; a fixed one-second threshold parked at 0.996 s.
- Audio in the engine's own queue does not count, for audio or video stalls:
  audio behind a renderer that is not taking it will not play, and counting it
  resumed into silence three times in four seconds.
- An `aDry` episode spans its own stall, or the dip right after resume counts
  twice.
- The default stays off. The Release `aDry` counter is the evidence that would
  justify turning it on.

Not solved: an audio-caused stall with the video backlog already at its
bounds cannot refill audio through the demuxer, because the backpressure wait
wakes only on a video dequeue, which a stopped clock never makes. The intake
below reads past the video limit for audio, so this now needs an interleave
skewed beyond the intake bounds. The five-second seek fallback repairs it.

## HLS packet order and the video intake

**An HLS fMP4 fragment is not interleaved.** Each fragment's `mdat` is one
video block followed by one audio block (72 HEVC samples, then 92–94 E-AC-3
samples). libavformat's HLS demuxer hands the inner MP4 demuxer a non-seekable
stream, so `av_read_frame` emits the whole video block before any of that
fragment's audio. Every direct-played MKV, by contrast, is finely interleaved.

Against a decoded video queue capped at 30 frames (1.25 s), priming used to
fill 30 frames, hit the hard limit and start the clock with no audio. The loop
then read one packet per video dequeue, so each fragment's audio arrived
roughly a fragment late. On the Apple TV (1080p HEVC, E-AC-3, video pinned at
`30/30/30`): the 3 s-fragment transcode rung swung the lead between +1 and
−1.2 s with 22 `aDry` in 70 s; the remux rung, one source GOP per fragment
(up to 10 s), reached −7 s with 13. The server was keeping up. The cache does
not change it: it changes delivery, not packet order.

**The fix: a compressed video intake in front of every decoder.**

- `VideoIntakeQueue` holds video read past the decoded-frame limit, still
  compressed: a `CMSampleBuffer` for VideoToolbox or the compressed renderer
  path, a `SoftwareVideoPacket` for the software stage. At 4K a decoded
  overshoot is unaffordable.
- `step()` hands video to `admitVideo`, which delivers straight through while
  the intake is empty and the decoded backlog is under its hard limit, and
  parks it otherwise. Decode order is always read order.
- When the stream has audio, `DemuxBackpressurePolicy.decision` keeps
  returning `.read` at the video hard limit until the app-side audio queue
  reaches its high water (180 packets cached, 360 uncached) or the intake
  reaches 600 access units or 128 MB. Both bounds hold a whole fragment,
  because the audio sits behind the video block.
- Priming does the same: at the decoded limit with audio short of its 1.25 s
  reserve, it parks video and reads on. The reserve is renderer-side delivery
  plus the app-side queue.
- End of file with video parked is pending; the loop drains the intake as the
  decoded queue makes room. Seek, flush and teardown empty the intake.
- The older `audioCanCoverDrain` gate reads app-side buffered seconds, which
  are near zero on any title with audio, so its batch-drain branch is
  effectively unreachable. The read-ahead rule is what keeps audio fed.

Learned on hardware:

- **A lead-triggered read-ahead is not enough.** Reading on only when the lead
  fell under a threshold still gave a 4K Dolby Vision remux seven dry episodes
  in 70 s: reading a 60 MB video block over the network outlasts any cushion
  the renderer holds. The read starts the moment the decoded queue is full,
  bounded by the audio high water. Direct play reaches audio within a few
  packets and is unaffected.
- **The intake drains from the consumer side.** The loop can sit in network
  reads for seconds, and when only it drained the intake the decoded queue ran
  dry behind a full one (`video=0/30/30 intake=151/151`). `pumpVideo` drains
  after every dequeue, under a feed lock shared with `admitVideo` so the two
  cannot interleave packets. The loop's backpressure waits are bounded at
  250 ms, because with the clock stopped nothing dequeues.
- **Audio from before the resume position must not count.** A fallback engine
  resumes partway into a fragment whose audio starts at the keyframe, and
  that stale audio filled the high water just when the renderer held least.
  `step()` drops audio ending at or before the last start position
  (`startFloorSeconds`, set by every prime), and priming measures its
  reserve as renderer-side delivery plus `bufferedDuration(after:)` the target.
- **Nor may video.** A start or seek lands on the keyframe before its target,
  and the decoder needs every picture from there, up to a GOP of them. They
  reach the renderer late, and it showed them as fast as it could until it
  caught the clock up: a visible fast-forward into the target after each seek.
  Decoded pictures that end at or before the floor are dropped, and on the
  compressed path, where the display layer decodes, they are marked
  `DoNotDisplay`. `SeekLandingTests` pins both, on H.264 and on VP9.
- **So priming drains the intake itself.** A dropped picture never reaches
  the decoded queue, and a queued picture was what started the pump that
  moves parked video into the decoder. Once one packet was parked on the way
  to a target far from its keyframe, the software decoder ran dry behind the
  intake and the title never started: after about 40 pictures at 1080p, and
  about 9 at 4K, where the byte budget holds fewer. `primeAndStart` now drains
  before each read, as `readOrWait` does.
  `aTargetFarFromItsKeyframeStillStarts` pins it on a clip with one keyframe.
  The fixtures before it all had a keyframe a second.
- **And what nothing references is not decoded at all.** Reaching the target
  is most of a seek's time: about 8 ms a picture for 4K HEVC on the Apple TV,
  up to a 10 s GOP of them. `UnreferencedPictureReader` reads the NAL headers:
  H.264 slices with `nal_ref_idc` 0, and HEVC sub-layer non-reference slices
  in the highest temporal sub-layer. Before the start floor those samples are
  never handed on. Half of F1 S07E01's pictures are `TRAIL_N`, and six seeks
  went from 0.60–4.30 s to 0.56–2.42 s.

Result on the Apple TV, 60 s bench windows: every rung `stalls 0 · audioDry 0`,
decoded queue `30/30/30`, lead 3.9–4.3 s, 0.21–0.69% dropped. Intake peaks: 216
on the 3 s transcode rung, 409 on the one-GOP remux, 277 on a 73 Mbps 4K DoVi
title (790–877 MB footprint), 102 on direct play (footprint unchanged at about
205 MB, lead up from 2 s to 4 s). A transcode that starves with intake, decoded
queue and audio all at zero is the server's encoder running below real time;
stall recovery is the answer to that.

Where it shows: `V cur/peak/hard +cur/peak` in the HUD, `intake=cur/peak` in
`DecodeTrace`, `videoIntake`/`videoIntakeMax` in the regression probe, beside
a `rung=` field the host names (a server's play-method vocabulary usually
reports remux and transcode the same). `DemuxReadAheadPolicyTests`,
`VideoIntakeQueueTests` and `SampleBufferQueueTests` pin the policy, the queue
and the post-target measure; `testForcedRemuxKeepsAudioFedWithinTheIntakeBound`
pins the bounds and `aDry` on a forced remux in the simulator.

**Simulate Delivery Stall** (Debug only, same timing overrides as Simulate
Audio Starvation). `testBoundedDeliveryOutageRecoversThroughStallWithoutReprime`
drives an eight-second demux outage into buffering and back out with the video
backlog inside the hard limit. It asserts no seek fallback only when the
confirmed stall was clearly shorter than the five-second rule, because the
compressed path coasts on up to 120 queued frames and a decoded path on 30. It
pins stall recovery, not the read-ahead. The Release HUD keeps
`V current/max/hard` and `reprime N`.

## Uncached streams get a bigger audio cushion

The sparse cache is on for direct play and direct stream, and off for an HLS
transcode, whose manifests change underneath it. Without a cache the demux
queues are the only buffer, so a segment hitch drains both and audio goes
silent at once. So the queues grow when there is no cache:

- **It keys on the cache, not the play method.** A transcode with
  `debug.experimentalPlaybackCache` on is cached; a direct play that fell back
  to the native transport is not.
- **Only audio grows.** Video holds decoded frames (24.9 MB each at 4K 10-bit,
  hence the hard limit of 30); audio holds compressed packets at about
  80 KB/s. Doubling the audio cushion costs about 1.5 MB, 26 MB in the worst
  case (8-channel float LPCM), against 746 MB already allowed for video.
- **The safety margin grows too**, from 1.25 s to 3 s. It is how much audio
  video must leave covered before parking on its own high water, and without a
  cache the drain it must survive is a network round trip.

The HUD shows the target depth (`A 200/360`). Turning the HLS cache on does
not fix the periodic HLS dropout: that is packet order, above.

The audio high water is a count of sample buffers, and a buffer's length
depends on the path: passthrough AAC arrived at about 128 ms each in the HLS
fixture, decoded LPCM is coalesced to about 2048 samples (43 ms at 48 kHz). So
360 buffers is anywhere from about 15 s to 46 s of audio, and on a transcode
it is not what binds. `demuxReadAheadSeconds` (media read past the clock) and
`demuxReadAheadLimit` (what last stopped the read) say what does.

Measured November 2026 in the tvOS simulator on a jaflix HEVC title the
simulator receives as an H.264 transcode at 24 fps, sampled every 20 s over
150 s: 7 to 10 s read ahead, stopped by `video` throughout. The compressed
video queue waits to drain from its high water (90 of 120 frames, about 5 s)
whenever audio covers the drain, and audio sat at 207 to 235 buffers. A
time-based cushion for uncached streams therefore has to move the video
watermarks too, not only audio's.

So an uncached stream now reads on past the watermarks until it is 30 s of
media ahead of the clock (scaled by rate), and only then falls back to them.
The ceilings do not move: the decoded queue's hard limit and the intake's
128 MB budget still stop it. Audio is bounded by bytes instead of buffers,
at what the old 540-buffer hard water cost at worst (2048 samples of
8-channel float each, about 35 MB): on the transcode below its buffers were
about 30 ms, so 540 of them stopped the read at 16 s with 4 MB held. Only the
intake's unit count rises, to 1,800 (30 s at 60 fps), because units cost no
memory the byte budget does not already bound. A 4K remux at 80 Mbps reaches
the 128 MB first, about 13 s ahead. Until the clock runs the target is off, so
a start or a seek primes on the old watermarks. `demuxReadAheadLimit` reads
`target` once it is reached.

On the same transcode afterwards, sampled the same way: 30.0 s read ahead
from about 10 s in, stopped by `target`, with about 560 frames in the intake
and 1,150 to 1,280 audio buffers queued. The footprint was 91 to 111 MB,
against 77 to 99 MB before. No stalls and no dropped frames in either run.

The HLS fixture cannot show the difference: it is 12 fps with 128 ms audio
buffers, so even the old watermarks read about 70 s ahead of it. The policy's
unit tests pin the rule instead.

## Accepted platform limits

TrueHD Atmos objects cannot be preserved on tvOS. An HLS transcode carries no
subtitles.
