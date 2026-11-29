# Codec support

What the engine decodes, and by which path. Generated from `EngineCodecSupport`
by `CodecSupportDocTests`: edit that table, not this file. The test fails and
rewrites this file when the two disagree.

A codec reaching VideoToolbox is handed to AVFoundation in its container's
own bitstream form and never touches this engine's decoder. A software codec
is decoded by libavcodec on the CPU.

## Video

| Codec | Path | Notes |
| --- | --- | --- |
| H.264 | VideoToolbox, software fallback | Progressive 8-bit H.264 is decoded ahead by VideoToolbox, and goes to the renderer compressed only if no session can be made. Interlaced H.264 decodes in software, because that is the only path with a deinterlacer, and so does H.264 outside the hardware profiles, 10-bit (High 10), 4:2:2 and 4:4:4, which no Apple hardware decoder accepts. |
| HEVC | VideoToolbox | Always compressed, interlaced included. There is no software fallback, and a device without HEVC hardware fails the title rather than decoding it on the CPU. |
| AV1 | VideoToolbox, software fallback | VideoToolbox when the device can make a session for the stream, and libdav1d when it cannot. Which one you get is decided by trying, once, at open. |
| VP9 | VideoToolbox, software fallback | VideoToolbox where the device decodes VP9 in hardware and the stream is 4:2:0 (profiles 0 and 2), tried once at open, from iOS 26.2 and tvOS 26.2. libavcodec everywhere else, and for 4:2:2 and 4:4:4. |
| VC-1 | Software | Always software: Apple ships no VideoToolbox decoder for it. |
| WMV3 | Software | Always software: Apple ships no VideoToolbox decoder for it. |
| MPEG-4 Part 2 | Software | Always software. The Xvid and DivX envelope. |
| MPEG-2 | Software | Always software, and deinterlaced when the frames say they are interlaced. |

The software path takes 4:2:0, 4:2:2 and 4:4:4 at 8, 10 or 12 bits. Anything
but 8-bit 4:2:0 goes through the GPU stage, which writes 10-bit 4:2:0: chroma is
averaged down and 12-bit codes are rounded to 10, so those sources lose that
detail. A frame the GPU stage was not set up for fails the title with its pixel
format named.

## Audio

| Codec | Given to the renderer as | Notes |
| --- | --- | --- |
| AAC | kAudioFormatMPEG4AAC | Passed through with the stream's own AudioSpecificConfig. |
| AC-3 | kAudioFormatAC3 | Passed through, except alongside software-decoded video, where it is decoded to PCM instead: the two together interrupted audio. |
| E-AC-3 | kAudioFormatEnhancedAC3 | Passed through with a synthesized EC3SpecificBox. |
| E-AC-3 with Atmos | kAudioFormatEnhancedAC3 | Passed through whole, with the EC3SpecificBox flagging Atmos. A device that decodes Atmos renders the objects, and any other plays the 5.1 underneath. |
| MP3 | kAudioFormatMPEGLayer3 | Passed through. |
| Anything else | Linear PCM | Decoded to linear PCM by the linked FFmpeg build, which is what decides the real list — this engine keeps no allow-list. DTS, TrueHD, FLAC, Opus and Vorbis reach the renderer this way. TrueHD is never passed through, Atmos or not. |

## Dynamic range

HDR10 is carried whole: mastering display colour volume, content light level
and the ambient viewing environment all reach the renderer. HLG and the
ordinary BT.709 and BT.2020 transfers are tagged from the container.

Dolby Vision profile 5 is presented as Dolby Vision. Profile 8 keeps its
base layer's tags and adds the Dolby Vision record beside them, so a display
without Dolby Vision still gets HDR10. Profile 7's enhancement layer is
dropped and its RPU converted to profile 8.1 in flight. Profile 4 and any
other profile play as HDR10 off the colour tags.

HDR10+ is not read, and not removed either: its metadata rides inside the
bitstream on the compressed path. Whether a display acts on it is not
something this engine decides, so it is not claimed here.

On tvOS, HDR that decodes in software is tone-mapped to SDR by default.

## Interlacing

Interlaced H.264, MPEG-2, VC-1, WMV3 and MPEG-4 Part 2 are deinterlaced,
8-bit only, by a spatial filter that weaves where the fields agree and
interpolates along the best-matching direction where they do not.

Interlaced HEVC is not deinterlaced. It stays on the compressed path,
whatever its field order says.
