# Codec, timing and subtitle details

Per-codec behaviour, timestamp handling and subtitles. The generated
[codec support table](../codec-support.md) says what decodes; this says how.

## Codec and timing details

### Compressed packets stay zero-copy

- Matroska stores h264 and hevc the way CoreMedia wants, so a packet becomes a
  sample buffer with no repacking.
- CoreAudio takes aac, mp3, ac3 and eac3 compressed. ac3 and eac3 describe
  themselves; aac needs its AudioSpecificConfig as the magic cookie, inside
  an ES descriptor (see [The AAC magic cookie](#the-aac-magic-cookie)).
- Packet cadence prefers FFmpeg's parsed `frame_size` and falls back by codec,
  including 576 samples for MPEG-2/2.5 Layer III at 24 kHz and below.
- The CoreMedia block holds the packet's `AVBufferRef` (`av_buffer_ref`) and
  releases it after decode: no clone, no second allocation, no payload copy.
- pts, dts and duration convert to `CMTime` in the stream's exact rational
  time base, never through floating point or a fixed 90 kHz scale.

### Audio decode

Audio CoreAudio will not take compressed (DTS, TrueHD, FLAC, Opus, Vorbis,
anything else FFmpeg decodes) goes through `AudioDecoder`: libavcodec, then
swresample, then interleaved Float32 LPCM, coalesced to about 2048-sample
chunks because TrueHD frames are only 40 samples. swresample writes into a
reused allocation, and each chunk is then **copied** into a CoreMedia-owned
block at emit. Do not remove that copy: skipping it leaked the whole decoded
audio stream (see [the decoded-frame memory
ceiling](frame-loss-bench.md#decoded-frame-memory-ceiling)).

FFmpeg's native channel order matches CoreAudio's channel bitmap on the first
18 positions, so a native layout mask maps straight into the
`AudioChannelLayout`.

The renderer's format is fixed at open from the stream's declared rate and
layout, and every resampler resamples to that. A stream can change shape
mid-way: a TV recording that joins a stereo advert to a 5.1 programme, or a
44.1 kHz stretch in 48 kHz, which ADTS AAC in MPEG-TS carries per frame. So
`AudioDecoder` rebuilds its resampler whenever the input's sample format,
rate or channel layout changes, and sizes each conversion from
`swr_get_out_samples`, since upsampling needs more room than came in. It
used to rebuild only for a new sample format: a resampler kept for six planes
read past a stereo frame's two and crashed, and a 44.1 kHz stretch played at
48 kHz, fast and sharp.

AAC with no codec configuration is decoded here too, not passed through
(`AudioDecodePolicy`). That is ADTS, as MPEG-TS carries it: a seven-byte
header on every frame and no AudioSpecificConfig for the magic cookie.
CoreAudio never played it, and the clock waited on the audio: on the Apple
TV 4K (3rd gen) a TS recording with AAC stalled a second in, buffering, with
no error, while the same audio in MKV and AC-3 in TS played. Decoded here it
plays, and it follows the stereo and 5.1 changes broadcast streams make,
which a passthrough format fixed at open cannot. A TS clip whose AAC went
stereo, 5.1, then stereo at 44.1 kHz stalled at 0.97 s on 1.0.11 and played
all nine seconds after.

#### The AAC magic cookie

The magic cookie CoreAudio expects for AAC is the ES descriptor MP4 stores
(ISO/IEC 14496-1), with the AudioSpecificConfig inside it as the decoder
specific info. `SampleBufferFactory.aacMagicCookie` builds it from the
stream's own config. Through 2.1.0 the engine handed over the bare config.
Stereo played that way. 5.1 did not: `AVSampleBufferAudioRenderer` took about
a second and a half and then never played it or asked for more, with no
error, no flush notification and a status that stayed `rendering`, while the
clock ran on.

- **On the Apple TV 4K (3rd gen, tvOS 27.2) with AirPods**, a 5.1 AAC-LC film
  in MP4 was silent. The engine's audio queue climbed to its 270-packet hard
  water, the demuxer parked on it, video ran dry, and playback stalled 8.1 s
  after every start. E-AC-3 5.1 on the same route played. With the
  descriptor the film played for nine minutes, still passed through, with
  nothing starved, and then over HDMI to a soundbar the same way. A stereo
  AAC film started twice on that build, passed through as before.
- **A probe on macOS 26.7** over the built-in stereo speakers fed the
  renderer the same packets, one per sample buffer as the engine does. With
  the bare config, 5.1 from three encoders stopped after 71 packets. With the
  descriptor it played. Stereo played either way. A channel layout in the
  description, the AAC-LC format flag and the spatialization setting changed
  nothing.
- **AVFoundation's own description** of the stream, read with
  `AVAssetReaderTrackOutput` and no output settings, carries the descriptor
  as its cookie, and its buffers play.
- **HE-AAC fails outright with the bare config.** Its config is longer, to
  declare the extension, and the renderer went to `failed` on the first
  packet with AVFoundation's `-11800` over an unsupported-format status
  (`fmt?`). HE-AAC and HE-AAC v2 did so in the probe, and both play with the
  descriptor. A host had reported exactly that failure at the start of a
  stereo AAC title. Plain AAC-LC in mono, in stereo and at 44.1 kHz played
  either way.
- **The simulator does not show the 5.1 fault**: 5.1 plays there with the
  bare config too, so no test plays it. It does show the HE-AAC one, so
  `AACMagicCookieTests` plays an HE-AAC track through the engine and expects
  no renderer recovery. It also pins the bytes, has CoreAudio read the shape
  back out of the cookie, and checks a 5.1 track through the demuxer
  (`Fixtures/AAC`: `sine` beside `testsrc2`, panned to 5.1 in one file and
  encoded as HE-AAC in the other).

A renderer that stops like this reports nothing itself. The engine now
notices one and recovers in steps: see [An audio renderer that stops taking
audio](system-integration.md#an-audio-renderer-that-stops-taking-audio).

`AudioDecoderResampleTests` feeds synthetic frames that change shape; its
opt-in test reads `LAGOON_LAYOUT_CHANGE_TS_FIXTURE_URL`. The fixture is three
two-second MPEG-TS clips joined with `cat`: `sine` encoded with `-c:a aac -f
mpegts` as stereo 48 kHz, 5.1 48 kHz (`pan=5.1|c0=c0|…`) and stereo 44.1 kHz.

### Audio shaping

`setAudioShaping(_:)` takes a night mode, a dialogue boost, a channel limit,
whether a downmix keeps the LFE, and a loudness target. All of it runs in
`AudioDecoder`, so while any of them but the LFE option is on, every track
decodes to LPCM, including AC-3, E-AC-3 and AAC that would otherwise pass
through. That loses Atmos.
Turned off, those streams pass through again. A change applies through a
re-demux from the current position, as the audio delay does.

- **Channel limit.** The output layout becomes the limit's (stereo or 5.1)
  and swresample downmixes to it with its own default levels.
- **LFE.** Swresample's default drops the LFE from an output without one.
  With `keepsLFE` the matrix is built with an LFE mix level of 1, which
  swresample splits between the front pair at -3 dB a side. Full level on
  both sides would add up nearer to a 5.1 system's LFE, but a loud LFE alone
  would then reach the limiter and pull the dialogue down with it. An output
  that has an LFE channel keeps it there, and the option alone does not turn
  decoding on.
- **Dialogue boost.** With a centre channel, the remix matrix
  (`AudioShapingMatrix`) is swresample's own with the centre 3 dB up and every
  other channel 3 dB down. Stereo has no centre, so `AudioShaper` adds the
  1 kHz band-pass of the mid signal back to both sides, about 6 dB at 1 kHz.
  Sound panned to one side has little mid and stays as it was.
- **Loudness target.** `LoudnessMeter` measures ITU-R BS.1770 integrated
  loudness over everything decoded so far: K-weighting, 400 ms blocks every
  100 ms, the absolute gate at -70 LUFS and the relative one 10 LU under the
  mean. `LoudnessLift` raises the title by its distance to the target, never
  lowers it, and stops at 12 dB. It waits for ten seconds of gated blocks,
  then moves the gain at most 1 dB/s up and 6 dB/s down. It sits in front
  of night mode and the limiter. The measurement and the gain live in a
  `LoudnessHistory` the demuxer keeps per stream, so a seek, a reopen and a
  shaping change carry on from the level the title had reached.
- **Night mode.** A feed-forward compressor linked across channels: -30 dB
  threshold, 4:1, 10 dB makeup, 10 ms attack, 250 ms release.
- **Limiter.** While anything is on, a peak limiter with instant attack holds
  every sample under -1 dBFS.
- A sample that is not a number (float PCM carries whatever the file holds)
  is shaped as silence, so it cannot stay in the filter or the envelope.

No stage waits for a sample past the buffer in hand, so shaping adds no
latency and the clock needs no correction. `AudioShapingTests` and
`LoudnessTests` pin each stage on generated signals.

The meter against ffmpeg 9.1's `ebur128` filter, and the lift to a target of
-24 LUFS, on ten minutes of two titles:

| Title | ffmpeg | The meter, same samples | Lift | Samples at the limiter |
| --- | --- | --- | --- | --- |
| A quiet film, AC-3 5.1, loudness range 20 LU | -33.0 | -33.02 | 11 dB for three minutes, then 7.4 to 9.0 | 7 of 173 million |
| A sitcom episode, AAC 5.1 | -20.0 | -20.03 | none, the samples are untouched | |

The film's lift overshoots by 2 dB while only its quiet opening has been
heard, and settles as louder scenes arrive. The engine's own AC-3 decode
reads the film 0.15 LU louder than ffmpeg's decode of the same stream, a
difference in the decoders and not in the meter.

### Compression words in AC-3 and E-AC-3

Both codecs carry gain words (`dynrng`) that compress the programme.
libavcodec applies them by default (`drc_scale` 1), and Apple's decoder, which
plays the same track when it passes through, ignores them. So a track decoded
here, beside software-decoded video or while shaping is on, came out quieter
and flatter than the same track passed through. `AudioDecoder` now opens
`ac3` and `eac3` with `drc_scale` 0, and night mode is the one place that
compresses.

Four minutes of two films, measured on a Mac with FFmpeg's `ebur128` over
stock FFmpeg and over `afconvert` for Apple's decoder:

| Track | FFmpeg default | FFmpeg, `drc_scale` 0 | Apple's decoder |
| --- | --- | --- | --- |
| AC-3 5.1, 640 kbps | -25.8 LUFS, range 9.9 LU | -22.9 LUFS, 13.3 LU | -22.9 LUFS, 14.2 LU |
| E-AC-3 5.1, 768 kbps | -25.0 LUFS, 11.6 LU | -24.4 LUFS, 12.7 LU | -24.5 LUFS, 12.7 LU |

Not measured: the engine's own FFmpeg build against the decoder on an Apple
TV, by ear or by meter.

`Fixtures/AC3/compression-words.mkv` is a second of a tone at -12 dBFS from
FFmpeg's `ac3` encoder at 192 kbps. That encoder writes no gain words, so
every syncframe then had one put in by hand: `dynrnge` set in the first block
and a `dynrng` of `0xC0`, a 12 dB cut. The eight added bits come out of the
zero padding before the frame's last 18 bits, and both CRCs are recomputed. FFmpeg decodes it, CRC checked, 12 dB down by
default and to the same PCM as before the change with `drc_scale` 0. Apple's
decoder gives -12 dBFS for both files.

### Atmos from E-AC3 JOC

When FFmpeg reports `AV_PROFILE_EAC3_DDP_ATMOS`, the track is described the
way AVFoundation describes the same track read from an MP4:

- the ordinary **`ec-3`** media subtype with the stream's own channel count;
- the synthesized `dec3` box (ETSI TS 102 366 Annex F) **whole, size and type
  included**, as the magic cookie, with `flag_ec3_extension_type_a` set and a
  complexity index of 16;
- the box's payload as the `dec3` extension atom.

The flag in the cookie is what engages Atmos. A device with the Atmos decoder
renders the objects, and a device without it plays the 5.1 underneath.

CoreAudio reads the cookie as a box. From the whole box
`kAudioFormatProperty_FormatInfo` returns six channels and 1536 frames per
packet. From the payload alone it returns what it returns for no cookie at
all: one channel and no packet length.

#### What this replaced

The engine used to pass the payload alone, so the system never saw the flag.
Atmos was reached another way instead: the `'ec+3'` subtype (Apple's "Enhanced
AC-3 with JOC", no public constant) with `mChannelsPerFrame = 16`. That
engaged Atmos on an Apple TV 4K. On a device with no decoder for `'ec+3'` the
renderer failed on the first packet with
`kAudioFormatUnsupportedDataFormatError` under AVFoundation's -11800, and a
viewer's Apple TV HD reported that error at the start of an E-AC-3 title.

The notes of that time also say that plain `ec-3` decoded only the DD+ core
and reported "Multichannel", with or without
`kAudioChannelLayoutTag_Atmos_9_1_6`. Those checks all ran with the payload as
the cookie.

#### Evidence, November 2026

- **Apple TV 4K (3rd generation), tvOS 27.2, into a Samsung HW-QS700F over
  eARC.** With this description the soundbar signals Atmos on an Atmos track.
  It does not on the plain DD+ track of the same file, and it does again after
  switching back. With the payload alone as the cookie, flag set and still
  `ec-3`, the Atmos track plays and the soundbar signals nothing. CoreAudio
  there lists `'ec+3'` among its decoders.
- **macOS 26.7.** `'ec+3'` is missing from
  `kAudioFormatProperty_DecodeFormatIDs` and `AudioConverterNew` refuses it.
  The old description fails `AVSampleBufferAudioRenderer` on its first packet
  with the error above, and this one plays, for the Atmos track and the plain
  one. The simulators behave the same, which is how the tests reproduce the
  fault.
- **AVFoundation.** `AVAssetReaderTrackOutput` with no output settings hands
  over an Atmos track as `ec-3` with six channels and the whole box as the
  cookie, byte for byte what the engine now builds.

Not checked: an Apple TV HD itself, and 7.1 E-AC-3 with Atmos, for want of a
sample.

`Fixtures/EAC3/atmos-flagged.mkv` is five seconds of a tone in 5.1 from
FFmpeg's `eac3` encoder at 96 kbps, with every syncframe then flagged by hand:
`addbsie` set, `addbsil` 1 and `addbsi` `01 10`. The 22 added bits come out of
the zero padding before the frame's last 18 bits, and `crc2` is recomputed.
FFmpeg reports the Atmos profile for it and decodes it, CRC checked, to the
same PCM as before the change. It carries no objects, so it shows that a
flagged track plays, never that Atmos is rendered.

### Timestamps

- **LPCM.** Each buffer is stamped at the sample-exact end of the previous
  one, at the stream's own sample rate, re-anchoring to container pts only on
  jumps over 50 ms. Matroska stamps to 1 ms but TrueHD frames are 0.83 ms, and
  90 kHz cannot represent 48 kHz boundaries. Either mismatch is steady
  clicking.
- **Passthrough audio.** An AAC frame is 1024 samples, 21.33 ms, which
  Matroska's 1 ms stamps cannot hold, so pts jitters up to about 1.7 ms and
  each jump crackles. (EAC3's 1536 samples are exactly 32 ms, so it was
  immune.) `PassthroughAudioTimeline` chains pts sample-exactly from one
  anchor and re-anchors only on forward gaps over **half a packet**, so one
  missing packet cannot become a permanent A/V offset (a 50 ms tolerance would
  hide it). Backward packets past that tolerance overlap queued audio and are
  dropped until the container catches up; this absorbs the HLS AAC boundary
  sequence (four 1-sample packets, then a short preroll packet). Seeks reset
  the chain. The HUD's `aGaps` must read 0 during untouched playback.
- **Video frame grid.** Matroska quantizes video pts to 1 ms; a 23.976 fps
  frame is 41.708 ms. `VideoFrameTimeline` snaps each pts to the nearest whole
  frame step from the previous snapped stamp, in signed steps (decode order
  walks backwards through B-frames), in exact integer arithmetic in the frame
  rate's timescale. Stamps more than 5 ms off (VFR, broken mux) pass through
  and re-anchor. Decode stamps stay the container's. This is scheduling
  accuracy, **not** a frame-loss fix: hardware A/Bs dropped at the same rate
  either way, so do not blame frame loss on timestamp jitter. The HUD's
  `Vtime: grid N/D` line is the check.
- **H.264 presentation order a container lost.** An MP4 without `ctts` has
  every pts equal to its dts, and some Matroska files store timestamps in
  coding order, so B-frames would show in decode order. For H.264 in MP4 or
  Matroska with a reorder depth, `H264PresentationOrder` reads each access
  unit's picture order count with FFmpeg's H.264 parser and bumps pictures in
  that order, holding back the reorder depth as a decoder does. The k-th
  picture shown takes the k-th smallest timestamp. On a correct file that is
  each picture's own, so nothing changes until the two orders first disagree.
  A count the parser cannot read, a field picture, or a count that goes back
  within an IDR period passes the stream through untouched from there. Both
  decode paths see the rebuilt timestamps, since it runs before them. A seek
  drops what it held.
- **A rate rounded to the millisecond.** Some mkvmerge files declare 23.976
  fps as a 42 ms default duration, which FFmpeg reports as 500/21 (23.81).
  Trusting it kept the display at 60 Hz and pushed the grid out of tolerance
  every ~17 frames: judder with zero dropped frames. The demuxer corrects it
  to the standard rate when the `NUMBER_OF_FRAMES`/`DURATION` statistics
  agree. A `grid 500/21` or `1000/33` in the HUD means a file without them.

### Decode-ahead and presentation order

Handing compressed full-raster 4K Main10 straight to the renderer drops
frames. `VideoToolboxDecoder` decodes HEVC ahead, in the engine, and wraps the
IOSurface-backed pixel buffers as ready sample buffers.

Progressive H.264 takes the same route. Handed to the display layer
compressed, H.264 High 1080p 23.976 with B-pyramids (The Rookie S4E7, 925 s)
lost 5.06, 5.12 and 5.26% of frames on the Apple TV 4K (3rd gen) at 24 Hz,
and 4.95, 4.86 and 5.16% at 60 Hz, in bursts in one scene with every queue
full. Decoded here, the same window lost 0.14, 0.14 and 0% at 24 Hz and none
at 60 Hz, for about 135 MB more footprint. If no session can be made for
H.264, it goes to the display layer compressed as before, without Picture in
Picture subtitles.

- The pool reconciles tvOS 26's `recommendedPixelBufferAttributes` with the
  engine's IOSurface and Metal needs. Pixel format stays unconstrained, so
  VideoToolbox keeps native bit depth and colour attachments. Ambient viewing
  environment metadata is restored on output as a fallback.
- Decoder callbacks are not in presentation order. A bounded PTS queue holds
  at least six frames, or FFmpeg's reported codec delay capped at 16, and emits
  strict display order.
- Seek recreates the decoder and discards the old callback generation. EOF
  finishes delayed frames before waiting.
- A seek-preroll `kVTVideoDecoderReferenceMissingErr` is scoped to that access
  unit: drop the frame, let the session recover at the next reference picture,
  never abort.
- The decoded queue's **18-frame high / 12-frame low watermark** is a
  0.50–0.75 s cushion at 23.976 fps. On the Apple TV 4K (3rd generation) it
  took the original 4K HDR10 failure from about 10% loss to **0 / 1462**, with
  zero stalls and audio gaps. On Snowden's 610 s stress scene the earlier 12/8
  lost 1.25–1.65% with 3–11 stalls and `minQ=0`; 18/12 gave **0 / 1438** with
  `minQ=10`. Measure with the HUD off: the same build dropped 5 / 1445 with the
  overlay up. See the [bench procedure](frame-loss-bench.md#frame-loss-bench).
- No sub-second cushion survives a feed below real time (sustained 91 Mbps
  pulls slowed even probing to 20–40 s). Those cases correctly buffer.

### VC-1

tvOS has no VC-1 VideoToolbox decoder, but the renderer accepts ready Core
Video image buffers.

- The engine keeps the original MKV and audio, decodes progressive 8-bit VC-1
  with libavcodec, copies planar 4:2:0 into renderer-recommended NV12
  IOSurface/Metal buffers, carries colorimetry and exact timing, and wraps
  each image with `CMSampleBufferCreateReadyWithImageBuffer`.
- The advertised profile is capped at 1080p progressive; anything else takes a
  server transcode.
- With VC-1, AC-3 is decoded locally to LPCM. That keeps the file in one
  original stream and avoids the HLS fragment boundary that caused repeating
  audio cut-outs. E-AC-3/Atmos, and AC-3 beside other video, stay
  passthrough.
- Chroma interleaving is an ARM NEON C primitive with a scalar fallback.
  Software VC-1 holds a 30/24-frame decoded reserve with a 42-frame hard
  ceiling.
- Each packet iteration has its own autorelease pool. The demux worker is one
  long-lived dispatch item, so its outer pool would hold Core Media scratch
  allocations until dismissal.

### MPEG-4 Part 2

Xvid/DivX AVI uses the same libavcodec → Core Video path:
`SoftwareVideoDecoder.supports`, an `avi` container and a bounded `mpeg4`
profile. Simple and Advanced Simple Profile are 8-bit 4:2:0 by specification,
exactly what the software decoder takes. AC-3 beside it decodes locally
through `AudioDecodePolicy.requiresLocalPCM`, which keys on
`softwareVideoDecoded`, not on VC-1.

**Packed bitstream.** Old rips pack two VOPs into one AVI chunk, followed by a
7-byte "VOP not coded" packet. libavcodec logs `Discarding excessive bitstream
in packed xvid` and handles it, with exact frame accounting. A sweep of 197
AVI titles found 29 packed, 1 damaged (the server transcode fails on it too)
and no zero-size packets. That matters: a zero-size packet is libavcodec's
drain signal and would end the stream. The `mpeg4_unpack_bframes` BSF is in
the build if a defect appears; the demuxer has no bitstream-filter plumbing
yet.

### MPEG-2, PCM and DVB subtitles

- Progressive SDR MPEG-2 uses the 8-bit 4:2:0 software path up to 1080p;
  interlaced MPEG-2 plays too.
- MPEG program stream, transport stream and VOB containers are included, for
  DVD and recorded TV.
- PCM variants, Blu-ray LPCM and DVD LPCM use the libavcodec → Float32 LPCM
  path.
- DVB bitmap subtitles use the paletted-rectangle decoder and overlay that PGS
  and VobSub use.

### Deinterlacing

The software path makes interlaced video progressive before copying it out.
It is written here, not linked: yadif lives in libavfilter, which is not
among the artifacts, and adding it is a dependency decision.

By default it runs at field rate on the GPU (`FieldRateDeinterlacer`): every
interlaced frame leaves as two pictures, one per field, half a frame apart,
so 50i plays at 50 pictures a second and motion keeps all its moments.

- The shown field's rows are copied. Each missing row is predicted along the
  edge direction that fits best, then held inside the range the same row
  takes in the other parity's fields either side (`FieldDeinterlace.metal`),
  as yadif does. A still shot, where those fields agree, comes back whole,
  detail finer than a field included. Where they differ, the spatial guess
  stands.
- That needs the next frame, so the stage holds one frame: one frame of
  delay, and the last frame's fields leave at the drain.
- The output is a planar frame in the source's own format over GPU-written
  memory, handed to the same path a decoded frame takes. 8- and 10-bit 4:2:0
  are taken; chroma rows alternate fields too and are treated the same way.
- A progressive frame inside an interlaced stream is shown twice, so the
  rate the display was set to holds. The display match asks for the field
  rate (`FFmpegDemuxer.outputFrameRate`), and the demux backpressure counts
  pictures at it.
- A broadcast stream can change size or depth at a programme boundary. The
  stage copies by the size it was built for, so it shows what it holds and
  is rebuilt for the new one, and refuses a frame of any other size. Where
  it cannot be rebuilt, frames go out as decoded.
- A frame with no duration of its own lasts until the next frame starts.
  With neither, there is no second field: a picture without a time has no
  place on the timeline.
- `EngineTuning.deinterlacesAtFrameRate` turns it off and brings back the CPU
  pass below, one picture per frame.
- `FieldRateDeinterlacerTests` pins the kept rows, the field order, still
  pictures and fine still detail coming back whole, motion not combing, the
  timings, and an interlaced MPEG-2 file leaving the decoder at 50 pictures a
  second. Not yet measured on the Apple TV: the frame-loss bench on the 1080i
  titles at field rate.

The CPU pass, `Deinterlacer`, is yadif's spatial half, used when Metal is
unavailable or the tuning asks for it: predict along the direction the image
runs, and keep the original sample wherever the two fields agree. That
agreement test stands in for the temporal half, so a still shot keeps full
vertical resolution and only motion is interpolated.

- Against yadif on a real interlaced frame: 0.34 levels per pixel of 255, at
  1.61 ms per frame at 720x576.
- The frame is made writable first: it may still be a reference for later
  pictures.

Only codecs with a software route lose their `IsInterlaced` guard (MPEG-2,
and H.264 below). Without that, a server answers an interlaced DVD image with
a transcode and the image never reaches the engine.

### Interlaced H.264

A device profile cannot say "interlaced only", so the demuxer splits it:
`FFmpegDemuxer.isInterlaced(fieldOrder:)` reads the probed field order.

- Interlaced H.264 goes to `SoftwareVideoDecoder` and the deinterlacer.
  `supports` accepts H.264 only on that route, so a failed hardware
  description for progressive H.264 still fails instead of decoding on the
  CPU.
- Progressive H.264 is decoded ahead by VideoToolbox. Unknown field order
  counts as progressive.
- HEVC keeps its guard: it has no software route, and interlaced HEVC is rare
  in libraries.
- Tests: `interlacedAndTenBitH264AreRoutedToSoftwareAndPlainH264IsNot`. The
  opt-in `interlacedH264FixtureDecodesInSoftwareWithoutCombing` opens
  `LAGOON_INTERLACED_H264_FIXTURE_URL` and scores every frame for row
  alternation (a woven field pair on motion scores above 1.5, deinterlaced
  output below 1), with `LAGOON_PROGRESSIVE_H264_FIXTURE_URL` as the control
  that must stay off the software path.

### 10-bit H.264

No Apple hardware decoder takes H.264 High 10 (Hi10P, common in older anime
releases), so VideoToolbox refuses it and the demuxer sends it to software
too. `FFmpegDemuxer.isHighBitDepthH264` reads what the probe parsed from the
SPS: a 10-bit pixel format, else a sample depth above 8, else the High 10
profile. A stream whose container or server metadata names no profile is
still caught. Anything unknown counts as 8-bit and stays on hardware.

- The output is P010, as for 10-bit AV1 and VP9. Interlaced 10-bit H.264 is
  decoded but not deinterlaced; the deinterlacer is 8-bit only.
- Tests: `tenBitH264IsReadFromTheStreamNotItsLabel`, and the opt-in
  `hi10PH264FixtureProducesReadyP010Frames`, which opens
  `LAGOON_HI10P_H264_FIXTURE_URL`. A fixture:
  `ffmpeg -f lavfi -i testsrc2=size=1920x1080:rate=24 -t 6 -c:v libx264
  -pix_fmt yuv420p10le -profile:v high10 hi10p.mkv`.

### 10-bit AV1 and VP9

- Progressive AV1 Main and VP9 profiles 0/2 play at up to 10-bit.
- AV1 goes to VideoToolbox, with its `av1C` configuration, where the hardware
  reports a decoder, at full resolution. Otherwise dav1d, bounded at
  3840×2160: threaded, 30 s of 4K HDR10+ AV1 decodes in 1.66 s, against
  13.26 s on one core. 8K is out, unmeasured.
- VP9 goes to VideoToolbox where the device decodes it in hardware
  (`PlaybackCapabilities.hardwareVP9`) and the stream is 4:2:0, profiles 0
  and 2. Everywhere else, and for 4:2:2 and 4:4:4, it takes the software
  path. Widen a software ceiling only after the frame-loss and memory benches
  show CPU and jetsam headroom on hardware.
- VP9 is a supplemental decoder. VideoToolbox neither reports nor opens it
  until the process calls `VTRegisterSupplementalVideoDecoderIfAvailable`,
  which exists from iOS and tvOS 26.2. The engine registers it once, before
  the first capability query or session. The Apple TV 4K (3rd gen) on tvOS 27
  then reports hardware VP9. An iPhone has not been asked.
- WebM and Matroska carry no `vpcC`, and FFmpeg's MP4 demuxer does not keep
  the one it reads, so `VP9ConfigurationRecord` writes it from the probed
  stream: profile, level, bit depth, chroma subsampling, range and colour. A
  level the container does not state is the lowest in the VP9 levels table
  that holds the picture size and its rate. Packets pass through as the
  container framed them, a superframe whole with its hidden frame.
- A refused session reopens on the software decoder, once, at open
  (`VideoToolboxRefusal`). VP9 is asked for hardware, since its software
  route is libavcodec, not Apple's. On the Apple TV 4K (3rd gen) an 8-bit
  4K profile 0 file (3840×1632 at 23.976) decoded in hardware with no
  picture lost in three 60 s windows, a correct picture, and four seeks
  played through. The software route lost none there either, so the gain is
  the decode work, not frame loss. A 10-bit HDR stream has not been tried on
  hardware.
- 8-bit planar/NV12 output becomes Core Video NV12. Little-endian planar
  10-bit is shifted to P010's high bits, with U/V interleaved by an ARM NEON
  primitive (scalar fallback). Native P010 is copied stride-aware.
- Colour primaries, transfer, matrix, range, chroma location, pixel aspect and
  exact timing propagate on both paths, and so does HDR10 static metadata. The
  compressed path writes mastering display, content light level and `amve`
  into the format description. The software path attaches the same payloads
  to the pixel buffer, and `CMVideoFormatDescriptionCreateForImageBuffer`
  copies them into the description. The transfer function alone switches tvOS
  into HDR; without the rest, the display tone-maps from its own defaults
  instead of the master's.
- The mastering display and content light level come from the container when
  it declares them. Most HDR10 files do not: a disc remux carries them only in
  the SEI of each key frame, libavformat reports none, and VideoToolbox does
  not copy them from the bitstream onto the frames it decodes. So for HEVC in
  PQ with a value missing, `HDRStaticMetadata` reads the SEI an `hvcC` may
  hold, then the first video access unit. The packets read on the way to that
  access unit are kept and handed to the demux loop in order, so the look
  costs no seek back and no extra request. A seek drops them. AV1 and
  software-decoded frames still take only the container's values.
  Checked on an Apple TV 4K (3rd generation): the frames of a 4K HDR10
  remux came out of VideoToolbox with neither attachment before, and with
  both after, byte for byte what ffprobe reads from the file's first frame.
  That film declares a content light level of 97 nits, and on an HDR10
  television the picture gained brightness and colour once the display was
  told so.

### A stream that changes size

Broadcast MPEG-2 and H.264 switch between SD and HD at programme boundaries,
and joined files do the same. On the Apple TV 4K (3rd gen), 720p, 1080p, 720p
clips with continuous timestamps behaved like this:

- **H.264 through the compressed renderer and HEVC through VideoToolbox**
  played through; the parameter sets travel in the stream. H.264 has since
  moved to VideoToolbox too.
- **The software path** (VP9, AV1 without AV1 silicon, MPEG-2, VC-1, MPEG-4,
  interlaced H.264) failed on its first frame, `.undecodable`, whatever the
  pixel format: its pools, pixel-transfer or Metal stage and format
  description were all built for the size read at open.

`SoftwareVideoDecoder` now rebuilds everything sized to the picture when a
frame of a new size arrives (`reconfigureOutput`), in the output mode chosen at
open, so a new size never changes how frames are coloured. GPU frames still in
flight drain first, since they carry the old description. 8-bit VP9, MPEG-2
576 to 1080, and 10-bit VP9 on the GPU path all played through on the device.

`videoSize` follows too: decoded frames publish their presentation size when
it changes, so a host lays subtitles out against the new picture. A change of bit depth mid-stream is still a verdict.

The opt-in test `aStreamThatChangesSizeDecodesAtEachSize` reads
`LAGOON_RESOLUTION_CHANGE_FIXTURE_URLS`, comma-separated. Make each fixture
by joining same-codec clips of two sizes with ffmpeg's concat demuxer
(`-f concat -c copy`), not `cat`, which restarts the timestamps.

### Anamorphic and non-square pixels

- `SampleBufferFactory` attaches `kCMFormatDescriptionExtension_PixelAspectRatio`
  from the stream's `sample_aspect_ratio`. `SoftwareVideoDecoder` attaches
  `kCVImageBufferPixelAspectRatioKey` to the prototype buffer and every frame.
- `videoDimensions()` returns
  `CMVideoFormatDescriptionGetPresentationDimensions`, not coded dimensions,
  because `videoSize` positions the subtitle overlay.
- **The 1% tolerance is load-bearing.** `pixelAspectRatio` returns nil for
  square, for unknown (libavformat's 0/1) and for anything within 1% of
  square, so those descriptions stay byte-identical. This is on every h264 and
  hevc title's path, and the same description goes to `AVDisplayCriteria` and
  `VTDecompressionSessionCreate`. Of 245 items a test library called
  anamorphic, 203 were genuine (16:15 and 64:45 PAL, 4:3 HDV, 45:44, 8:9) and
  42 were rounding artifacts (1744:1745, 180224:180219).
- Every genuine case there was h264 or mpeg4; all 27 hevc items were
  artifacts. Whether VideoToolbox carries the attachment onto its output is
  untested, and matters only for genuine anamorphic HEVC.
- A host's device profile need not exclude `IsAnamorphic`, interlaced MPEG-2
  or interlaced H.264. Interlaced HEVC still needs a transcode.

## Subtitles

- **Decoding.** Subtitles render as an overlay, never through the renderers.
  Embedded streams decode through `avcodec_decode_subtitle2`, which turns
  srt/ass/ssa/mov_text into ASS event payloads (the text is everything after
  the 8th comma) and PGS/VobSub into paletted rects, converted to CGImages on
  the codec's graphics plane. External vtt, srt and ASS/SSA files download
  and parse into the same cue store; an ASS script's `Dialogue` lines go
  through the same subset parser as embedded events (`SubtitleParser.scriptCues`),
  and the script itself goes to libass.
- **Track list.** Every subtitle stream is listed, even if undecodable, so
  per-type ordinals match the server's stream list. External tracks follow
  embedded ones, and the host maps `DefaultSubtitleStreamIndex` into that
  combined space. Server Forced/SDH/language metadata is merged into embedded
  and sidecar tracks, exposed to Now Playing, and kept when a downloaded
  subtitle is inserted into a running engine.
- **Selection.** Text streams (SubRip, ASS, WebVTT, mov_text) are demuxed
  even while unselected, and `SubtitleBacklog` keeps each one's recent events
  (120 s behind its newest, at most 4,096). Selecting one replays them into
  `SubtitleStore` and libass, so the line already on screen appears at once,
  with no seek. A seek re-demuxed only from the keyframe before the position,
  missing a line that started earlier, and flushed the video on the main
  actor (57–76 ms per switch on an Apple TV 4K). The backlog restarts on a
  seek. PGS cues are open-ended and close on the next composition.
- **Packet store.** Every decodable subtitle stream is read, bitmap ones
  included, and `SubtitlePacketStore` keeps each packet for the session,
  32 MB across all streams, oldest read first out, a packet read again after
  a seek kept once. An unselected bitmap stream is only stored, never
  decoded. Choosing one decodes its stored packets from 30 s before the
  position through what has been read, from a clean decoder, so the line on
  screen shows with no seek and no video flush. The demux loop delivers them
  itself, since past the end of file nothing reads. A seek replays the
  selected stream's packets from 30 s before the target up to it, which
  finds a line that began before the landing keyframe, and the same packets
  read again behind the replay are not decoded twice.
- **Closed captions in the video.** H.264 and HEVC carry CEA-608 in an A/53
  `GA94` registered user-data SEI, and MPEG-2 in picture user data.
  `ClosedCaptionExtractor` reads each video packet's units up to its first
  slice, after the H.264 presentation order rebuild and before either decode
  path takes it. A packet is read by unit lengths when it is such units from
  end to end, and by start codes otherwise: its first bytes do not say, since
  a first unit of 256 to 511 bytes has the length 00 00 01. `ClosedCaptionTrack` puts the `cc_data` back in
  presentation order and decodes it with FFmpeg's `ccaption`. The track has
  no stream in the file, so it is listed only once its first caption is
  read, last and under an id outside the ordinals, so no other track moves.
  Its events are text, so it gets the backlog too.
- **HLS subtitle renditions are listed, never read**, chosen or not. libavformat
  fetches a WebVTT rendition inside the audio and video read: before it hands
  over the next packet it opens the rendition's segments one by one until it
  has a cue. On an Apple TV 4K a remux with 35 renditions blocked 4 s at
  start against a server that had the subtitles ready, and 32 s against one
  extracting them, past a host's start watchdog. Every WebVTT stream in an
  HLS input is taken to be a rendition. Choosing one does not seek.
  A host delivers HLS subtitles as external files, which load beside
  playback.
- **Cue lifetime.** For embedded tracks `SubtitleStore` is a window, not an
  archive. The demux loop appends cues as it reads ahead, and the 10 Hz
  display refresh removes every cue whose end has passed the playhead, so an
  expired bitmap cue frees its RGBA `CGImage` during playback. Eviction keys
  off the position passed to `active(at:)`, never the demux cursor, so
  read-ahead cannot remove a visible cue. Open-ended PGS cues stay until a
  later composition or clear closes them; a clear decoded ahead of the clock
  closes at its own timestamp. A seek or embedded track change resets the
  window. A downloaded external track keeps its full cue list behind a forward
  cursor that rebuilds only when time moves backward, so backward seeks need
  no second download.
- **Download safety.** External sidecars and files a host fetched from a
  provider share an 8 MiB response cap. The `BoundedDownload` URLSession
  delegate checks HTTP status and each delivered chunk (decompressed bytes
  included) before appending, so HTML/JSON responses, incomplete transfers and
  files without readable, finite cues cannot replace a working track.
  Selecting an external track keeps the current selection and captions until
  parsing succeeds. A failed replacement shows a track-specific error with
  Retry in Subtitles, plus a notice over the video when the panel is closed.
  Off, or another selection, cancels superseded work. Request generations stop
  late results taking over, and embedded subtitle writes and replacement
  commits share the engine lock. None of these failures pause or restart
  playback.
- **Styled ASS/SSA (libass).** An ASS or SSA track, embedded or a sidecar,
  renders through libass in `StyledSubtitleRenderer`: named styles, `\fn`,
  `\fs`, karaoke, `\move`, `\fad`, clips, rotation, borders and `\p`
  drawings, in the fonts the file carries as Matroska attachments, then
  CoreText's. libass draws for a moment rather than per cue, so the renderer
  runs on its own queue at the video frame rate (capped at 30 Hz), reads the
  synchronizer's timebase, and publishes premultiplied images through
  `currentSubtitleImages` only when the picture changes: one per cluster of
  overlapping pieces, so a top karaoke line and the bottom dialogue are two
  small images rather than one covering the frame. The overlay treats them
  as it treats PGS. The bench line's `styledSubs` field gives the render and
  composite cost per changed frame; on the Apple TV 4K (3rd gen), a 1080p24
  opening with two `\kf` karaoke lines, `\blur`, a moving sign and dialogue
  cost 10.1 ms average and 47–58 ms peak, with no frames lost (2026-09-29,
  four runs). Splitting the blend into regions did not lower it (9.4 ms with
  one image), so the time is most likely libass's own rendering; the split
  was not measured. Embedded events reach libass as raw Matroska chunks
  (`SubtitleEvent.styledChunk`) beside the parsed cue; libass drops
  duplicates by ReadOrder, so re-demuxing after a seek is harmless. The parsed
  cues still feed `currentSubtitleText` for Media Accessibility, but not the
  overlay. The canvas is the video size capped at 1920×1080, with the storage
  size set to the video so borders and blur scale with it.
  `EngineTuning.rendersStyledSubtitles` (on by default) turns it off, and a
  renderer that fails to start leaves the track to the cue parser below.
  Tests: `StyledSubtitleRendererTests`; the opt-in
  `theFixturesAttachedFontReachesLibass` opens
  `LAGOON_STYLED_ASS_FIXTURE_URL`, a Matroska file whose styles name a font it
  carries as an attachment
  (`ffmpeg … -c:s ass -attach Font.ttf -metadata:s:t:0 mimetype=application/x-truetype-font`).
- **ASS/SSA placement without libass.** `ASSSubtitleTextParser` keeps each
  text composition separate instead of joining simultaneous speakers into one
  bottom-centre block. It reads `PlayResX/Y` from FFmpeg's subtitle header, maps
  `\pos(x,y)` onto the presentation rect, uses `\an1…9` as the anchor, and
  keeps inline primary colour, bold and italic. Every other override is
  ignored on purpose: this is the fallback subset for when libass is off.
  A cue with none of these overrides takes the plain `PlayerSubtitleText`
  path, so SRT, WebVTT and plain ASS dialogue keep the viewer's caption style
  and position.
- **Text encoding.** `SubtitleTextDecoder` tries the BOM, then strict UTF-8,
  then the codepage implied by the track's language (Cyrillic → 1251, Baltic
  → 1257, and so on), then Windows-1252. Never end the chain in `isoLatin1`:
  it maps every byte, so it never fails, and a Windows-1251 file decodes to
  silent mojibake. A subtitle fetched straight from a provider arrives in
  whatever encoding the provider stored. **Known limitation:** with no
  language hint, a legacy file still decodes to mojibake. Telling that from
  real Western European text needs statistical models, and a cheap heuristic
  would mis-decode German as Cyrillic. So every path that fetches a subtitle
  carries a language.

### PGS beside an HDR picture

A UHD disc codes the subtitles of an HDR title like its picture: BT.2020
colours through the PQ curve, with white well under the top of the range.
libavcodec's PGS decoder knows none of that. It turns every palette entry
into RGB with the BT.709 matrix, and the engine handed that to the host as an
ordinary image, so white subtitles drew as grey.

The brightest opaque entry in 40 s of English PGS, read from the stream on
jaflix in November 2026 (white is 235):

| Title | Picture | Brightest luma |
| --- | --- | --- |
| Coyote vs. Acme | HDR | 159 |
| The Dark Knight Rises | HDR | 148 |
| Primitive War | 4K SDR | 235 |

`BitmapSubtitlePalette` now converts each entry of a PGS track whose picture
is PQ (`color_trc` of the chosen video stream): back to Y'CbCr through the
BT.709 matrix libavcodec applied, to R'G'B' through BT.2020's, through the PQ
curve to light, against the 203 nits BT.2408 gives graphics white, to BT.709
primaries, and out as sRGB. 203 nits is 143 on the disc, and the two titles
above put white near 250 and 400 nits, so both come out white. A colour brighter than white is scaled as one, so it keeps
its hue, and one outside BT.709 loses what BT.709 cannot show. HLG titles,
SDR titles, DVD and DVB subtitles are drawn as before.

203 nits is also where the Picture in Picture compositor puts sRGB white in
a PQ frame, so a subtitle burned in there goes back to the light it was
authored at, up to that white.

`Fixtures/HDRSubtitles/pq-pgs.mkv` is the `LatePGS` subtitles with the luma
of every palette entry rescaled so that white is 159, beside six seconds of
`testsrc2` tagged BT.2020 and PQ.

Not checked: how it looks on a television beside a text subtitle, and a disc
whose subtitles were authored well under 203 nits, which would now draw as
light grey.

### PGS and the stream probe

`avformat_find_stream_info` will not finish a PGS track until it knows the
track's size ("unspecified size"), and only a subtitle's own segments carry
it. Matroska does not store it, so the probe read on until a subtitle came or
its limit (5 MB or 5 s) ran out, before playback could start. The demuxer now
gives an unsized PGS track the video's size before probing: PGS draws on the
video's plane, which is the size the first subtitle would have declared.

Measured November 2026 against jaflix, opening through the cache as direct
play does, three runs each:

| Title | Probe read | Open |
| --- | --- | --- |
| Black Box (1080p remux, PGS), before | 5.03 MB, 7 requests | 13.3–17.6 s |
| Black Box, after | 105 KB, 3 requests | 3.9–5.4 s |
| Sintel (no PGS), before | 12 KB, 3 requests | 2.0–2.8 s |
| Sintel, after | 12 KB, 3 requests | 2.5–3.9 s |

The `LatePGS` fixture (first subtitle 11 s in) probed 42 KB before, 6 KB
after, and its subtitles still decode to images.

### Attachments and the stream probe

The same wait holds for any stream the probe cannot finish describing, and
it never checks whether the stream will be read. Two kinds of Matroska
attachment did it, and the demuxer now settles both before probing:

- **An attachment with no codec.** libavformat names an attachment from its
  MIME type while it reads the header, and knows three font types.
  MKVToolNix writes `font/ttf` and `font/otf`, and an attachment of any other
  unknown type (`application/octet-stream`, or `text/plain` on this build)
  stays unnamed too. A font gets the TTF or OTF id by the rule that already
  picks fonts out for libass, and anything else is named as binary data.
  Nothing here decodes an attachment.
- **Cover art that does not decode.** Cover art is a video stream of one
  picture, and the probe decodes it to learn its size. A picture it cannot
  decode never has one. An unsized cover is given a size of one pixel, which
  nothing reads: the engine shows no cover art.

Measured November 2026 with `FFmpegDemuxer.probedBytes`:

| File | Before | After |
| --- | --- | --- |
| Fixture, font typed `font/ttf` | 32 KB | 5 KB |
| Fixture, attachment of no known type | 31 KB | 4 KB |
| Fixture, cover art that does not decode | 31 KB | 4 KB |
| Fixture, all three (`Fixtures/Attachments/probe-holders.mkv`) | 34 KB | 7 KB |
| An episode on jaflix: `credits.txt` and two covers that do not decode | 5.29 MB | 2.46 MB |

The same fixture with the font typed `application/x-truetype-font` read
5 KB before and after. The episode's open took about a quarter of a second
either way from a Mac on a fast link, so the time saved on a slow one is not
measured. What is left of its 2.46 MB is the header and the attachments
themselves, which Matroska stores in front of the first frame. jaflix has no
title with attached fonts, so a release with a large font set is not
measured either.

The fixture is twelve seconds of `testsrc2` at 160x90 with three attachments
of generated bytes: a 2 KB `placeholder.ttf` typed `font/ttf`, a `notes.bin`
typed `application/octet-stream`, and a `thumb.jpeg` typed `image/jpeg` whose
frame header declares a length past its end.

### Picture in Picture

Picture in Picture shows only the display layer, so a host's subtitle
overlay is gone there. `setPictureInPictureSubtitles(_:)` with a
`BurnedInSubtitleStyle` makes the engine draw the selected subtitles into the
frames itself until it is called with nil. Outside Picture in Picture nothing
is drawn and nothing changes.

- **Where.** At the video pump, just before a frame goes to the renderer.
  `SubtitleStore.peek(at:)` finds what shows at the frame's own time without
  dropping cues the display tick still needs, since the pump runs ahead of
  the clock. A libass track renders at the frame's time at most every 100 ms.
- **Drawing.** `SubtitleOverlayRasterizer` draws text with CoreText in the
  host's style, placed as a host's overlay places it, and scales bitmaps
  into their rectangles. It runs only when what shows changes. A cue's
  position and a style's size are whatever a subtitle file or a host gave:
  a position past the frame is moved inside it, and the size is drawn within
  0.01 to 0.25 of the picture's height.
  `SubtitleFrameCompositor` blends the pieces into the 8- or 10-bit 4:2:0
  frame in place on the GPU, touching only their rectangles, and waits for
  the GPU before the frame goes on.
- **Compressed frames.** On a device VideoToolbox hands the renderer
  compressed forms of 4:2:0 (`&xv0` for 10-bit HEVC on an iPhone), which
  have no planes to draw into. A frame with something to show is copied first by
  `UncompressedFrameCopier`, through a `VTPixelTransferSession` into a
  pooled plain buffer of the same depth and range, and the copy goes to the
  renderer with the frame's timing and marks. Frames with nothing to show
  stay as decoded. The simulator decodes to plain formats, so it never takes
  this path, and the tests force it with a test hook.
- **HDR.** Subtitle white goes to the BT.2408 reference white, 203 nits on
  PQ and 75% signal on HLG, in BT.2020, not to the grade's peak.
- **H.264.** Progressive H.264 is decoded here like HEVC, so Picture in
  Picture draws into its frames with no re-demux. H.264 left compressed,
  because no session could be made, shows no subtitles in Picture in Picture.

`PictureInPictureSubtitleTests` pins the blend values, the HDR white levels,
the layout, drawing into decoded H.264, and drawing through a copy.

### Subtitle sync

A side-loaded subtitle file made for another release of a title starts early
or late, drifts when it was timed for another frame rate, or jumps at each ad
break when it was cut from a broadcast. Sync hears where the audio holds
speech and moves the file onto it. Everything runs on the device.

- **Hearing.** `SpeechDetector` decodes the selected audio track again, on
  its own utility queue, from packets the demux loop clones, because
  playback's own output may be shaped, downmixed or never decoded. It mixes
  to the dialogue channel (the centre of a surround track, which carries the
  dialogue while the front pair carries almost none, or the mid of stereo),
  resamples to 16 kHz and hands it to SoundAnalysis's built-in classifier,
  whose speech labels vote for 10 ms frames. A plain energy detector was
  never sure on the right subtitles without also being sure on wrong ones.
- **Placing.** Audio is placed by its packets' timestamps, never by counting
  samples: one test file has holes in its audio, and counting put its speech
  16 s off by the end. SoundAnalysis keeps the last window's audio across a
  jump in frame position and labels it with the new one, so a hole starts a
  fresh analyzer. `aHoleInTheAudioStartsAFreshAnalyzer` pins it.
- **Matching.** `SubtitleSpeechMatcher` scores each candidate fit by the
  speech inside the file's spoken cues, taken less its mean over the second
  around it, over offsets to ±30 s in 50 ms steps and then 10 ms, at the
  plain rate and every pairing of 23.976, 24 and 25 frames a second. A
  stretched fit must score 3% better than the plain one: without that, a
  0.1% stretch won late in an in-step episode. The detector hears speech
  0.115 s before subtitles normally start it, and the correction adds that
  back.
- **Trusting.** A fit counts only with 20 s of speech and 10 cues in the
  window, a peak 6.5 standard deviations above every other fit tried, and an
  offset short of the search's edge by 1.5 s, and subtitles move only when
  two checks 30 s apart agree. An opening theme with a second of speech, and
  fits pushed against the edge, each fooled a looser gate.
- **Following.** `SubtitleSyncDecider` checks a window growing over the last
  20 minutes, and a 3-minute one. The short one moves subtitles already in
  step when two of its checks agree, at a peak of 5, at the same rate, more
  than 0.5 s from what is applied: an ad break. The growing window then
  starts again from the jump, or it pulls the subtitles back once the
  evidence before the jump outweighs what follows. Once in step, a change
  under 0.1 s is ignored, and a fit at the plain rate within 0.15 s leaves
  the file as it is.
- **Cost.** The engine listens only while a side-loaded track is selected,
  sync is on and the viewer has not undone it, and stops for good after 15
  minutes of audio with no fit, twice the slowest first sync measured. Until
  the first sync windows overlap by 0.9, and after it by 0.5, coarse enough
  only to keep checking. On an Apple TV 4K (3rd generation), Release, a TV
  episode with AAC 5.1 (2026-12-04), as a share of one core over sync off:
  decoding and mixing 1.5%, and with SoundAnalysis at 0.5 4.2% in all, at
  0.75 5.9%, at 0.9 10.1%. The classifier costs about 1.2% plus 0.74% for
  each window a second. The Frame-Loss Bench stayed level: 4, 4 and 5
  frames of about 1,450 dropped with sync listening, 4, 3 and 3 without.
  Simulator and Mac figures were a half to a sixth of these. A device that
  cannot spare it pauses listening: `SubtitleSyncStrainWatch` samples every
  5 s, and a 2% share of dropped frames is six times that background rate.
- **Cheaper settings lost accuracy.** Replayed over the corpus below,
  listening at 0.75 synced a minute later with 10% of cues over 0.2 s (5%
  at 0.9), and watching at 0 put 16% over. Listening in bursts after the
  first sync saved little: the rate needs about 10 minutes of continuous
  evidence to settle, and ad-break jumps were then followed up to 10
  minutes late.

Measured on six titles (2026-12-03), each file moved 11 ways and played from
the start and from 40% in, plus every title against another's subtitles:
every moved file synced, in a median of 3 minutes. Cues after sync were
within 0.165 s at the 90th percentile on five titles and 0.19 s on the sixth,
held out from the tuning, none over a second, and no wrong subtitles were ever
applied. An ad-break jump was followed in 2 to 5 minutes.

`SubtitleSyncCorpusTests` holds the controller to those targets. It is
opt-in: `LAGOON_SUBTITLE_SYNC_CORPUS` names a folder with a folder per title
holding `ref.srt`, a text track known to be in step, and `listening.vad` and
`watching.vad`, one byte per 10 ms from the start of the title, 1 where a
classifier window centred there heard speech, at overlap 0.9 and 0.5: a
`SpeechDetector` over the whole title at each overlap, its `votes` padded
from frame 0. Run it with `SWIFT_OPTIMIZATION_LEVEL=-O`, or it takes minutes.
