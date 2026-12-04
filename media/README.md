# Common codec API

`media` owns provider selection and each session's send, receive and drain
state.
The `native`, `vulkan`, `videotoolbox`, `mediafoundation`, `audiotoolbox` and
`avcodec` child packages are explicit providers.
They use our own Odin codecs, Odin's `vendor:vulkan` bindings (Vulkan is loaded
with `core:dynlib` at runtime), and Apple's VideoToolbox through
[`videotoolbox`](videotoolbox/README.md); no external codec library is
linked. The VideoToolbox provider reports itself unavailable off Apple
platforms, so it can be listed everywhere.

| Operation | Native provider | Vulkan provider | VideoToolbox provider |
| --- | --- | --- | --- |
| H.264 encode | `OICUT_PATENTED` builds: progressive 8-bit 4:2:0, constant QP, periodic IDR/P | High, 8-bit 4:2:0, constant QP, periodic IDR/P | High, 8-bit 4:2:0, constant QP, periodic IDR/P (I420 or NV12) |
| H.264 decode | `OICUT_PATENTED` builds: supported progressive tools; 4:0:0, 4:2:0, 4:2:2 or 4:4:4, 8 to 10 bits, lossless | Baseline/Main/High, progressive 8-bit 4:2:0 | Baseline/Main/High, progressive 8-bit 4:2:0, host output |
| HEVC encode | `OICUT_PATENTED` builds: 8/10-bit, 4:2:0/4:2:2/4:4:4/mono, periodic IDR/P | Main/Main10, 8/10-bit 4:2:0, periodic IDR/P | Main, 8-bit 4:2:0, constant QP, periodic IDR/P (I420 or NV12) |
| HEVC decode | `OICUT_PATENTED` builds: implemented Main/Main10 and RExt tools | Main/Main10 4:2:0, 8/10-bit | Main/Main10 4:2:0, 8/10-bit, host output |
| AAC encode/decode | AAC-LC, 1..8 channels, 960/1024 samples, standard 7350..96000-Hz rates | Unsupported; selects native in Automatic mode | Unsupported |
| ProRes decode | 422 Proxy/LT/Standard/HQ (10-bit), 4444/XQ (12-bit) with alpha, interlaced | Unsupported | Unsupported |
| VP9 decode | Profiles 0–3, 8/10/12-bit, 4:2:0/4:2:2/4:4:4/sRGB, alpha stream | Unsupported | Unsupported |
| FLAC decode | RFC 9639: 4–32-bit, 1–8 channels, every subframe type and stereo mode | Unsupported | Unsupported |
| ALAC decode | 16/20/24/32-bit, 1–8 channels (MPEG/AAC canonical order); see [`alac`](../audio/alac/README.md) | Unsupported | Unsupported |
| MP3 decode | MPEG-1/2/2.5 Layer III, mono/stereo (Layers I/II and free format refused) | Unsupported | Unsupported |
| Opus decode | SILK, hybrid and CELT at 48 kHz, DTX, multistream up to 255 channels (Opus mapping order); see [`opus`](../audio/opus/README.md) | Unsupported | Unsupported |
| Opus encode | CELT-only, mono/stereo, 48 kHz, 20 ms packets, VBR (6..510 kb/s); a silent frame on drain covers the 120-sample delay | Unsupported | Unsupported |
| AV1 encode | Profiles 0–2, 8/10/12-bit, 4:2:0/4:2:2/4:4:4/mono, `av1_q_index(qp)` (calibrated to H.264/HEVC QP), periodic keyframes | Unsupported; selects native in Automatic mode | Unsupported |
| AV1 decode | Profiles 0–2, 8/10/12-bit, 4:2:0/4:2:2/4:4:4/mono, film grain; identical to dav1d | Main 4:2:0, 8/10-bit, host output; see [`av1`](../video/av1/README.md) | Unsupported |

Hardware capabilities depend on the actual device, driver, dimensions, profile,
bit depth, formats and queue operations. Driver support is separate from
implemented Annex-B support. Vulkan Video has no AAC codec operation.

Native H.264 and HEVC, decoding and encoding, are compiled in only with
`-define:OICUT_PATENTED=true` (`OICUT_NATIVE_H264` or `OICUT_NATIVE_H265` for
one of them). Both formats are licensed by patent pools, so a default build
leaves their software codecs out: the native provider refuses H.264 and HEVC as
`Unavailable`, they go through VideoToolbox (hardware, or Apple's software
codecs in `Automatic` mode) or Vulkan Video (Linux and Windows), and only the
header parsing and reference bookkeeping those providers use is linked. HEVC
with an alpha layer (decoding and encoding) and RExt formats need the define:
the hardware decoders refuse alpha streams.

```odin
import media "../media"
import native "../media/native"
import vulkan "../media/vulkan"

providers := []media.Provider{native.provider(), vulkan.provider()}
config := media.default_config(.H264, .Encode)
config.width, config.height = 1920, 1080
// Default video GOP is 15: IDR followed by P pictures. GOP 1 is all-intra.
session: media.Session
err := media.open(&session, config, providers)
// Check err. session.backend/provider_name identify the selected implementation.
defer media.close(&session)

packet: [dynamic]u8 // the caller's, reused for every packet
defer delete(packet)
for frame in frames {
    err = media.encode_video(&session, frame) // check each call
    for {
        p, ready, e := media.receive_packet(&session, &packet)
        if e != .None || !ready do break
        write(packet[:p.size]) // one access unit
    }
}
err = media.drain(&session)
// Then receive_packet until nothing is ready, as above, and close.
```

Sessions send and receive, as FFmpeg's codecs do. A send (`decode`,
`encode_video`, `encode_audio`, `drain`) takes input, and what it completes
becomes ready; `receive_video`, `receive_audio` and `receive_packet` write
the next output into memory the caller owns and describe it
(`Decoded_Video`, `Decoded_Audio`, `Encoded_Packet`). Receive until nothing
is ready, then send: a send while an output is ready returns
`Output_Pending` and takes nothing. After `drain`, receives give every
remaining output, then none. Each receive takes a fixed span (`[]u8`, or
`[]f32` for audio) or a `^[dynamic]` the caller keeps. A span shorter than
the output returns `Output_Too_Small` with the output's description (its
size and layout) and takes nothing, so the caller can size its memory
before the fill; an empty span asks only that. A `^[dynamic]` is written up
to its capacity, grown only when that is short (keeping the largest
output's), and resized to the output, or left as it was on an error.
`Output_Pending`, `Output_Too_Small` and `Out_Of_Memory` leave the session
as it was. Nothing a session holds is lent: each output is written once,
into the caller's memory, and stays there.

A decoded picture is tight (`tight_layout`): Y', Cb and Cr one after
another at `offsets`, rows `strides` bytes apart without padding, cropped to
the visible picture, then alpha at `alpha_offset` (`alpha_stride` 0 without
it); bytes at 8 bits and LSB-aligned u16 above, from every provider.

A `Packet` is one access unit: one H.264 or H.265 picture (its parameter
sets in it or in an earlier packet; a packet of parameter sets alone shows
nothing), one VP9 frame or superframe, one AV1 temporal unit, one ProRes
frame, or one audio packet. H.264 and H.265 come as Annex B, as an MP4 or
Matroska sample (`Framing.Length_Prefixed` with `Packet.nal_length_size`),
or a NAL unit at a time (`Framing.NAL`; a picture then takes the packet of
its first slice). `access_units` splits a raw Annex-B stream into access
units (H.264 7.4.1.2.3, H.265 7.4.2.4.4, an alpha layer's NAL units with
their picture). `Packet.pts` is opaque and comes back on every frame the
packet shows, in whatever order the codec shows them (AV1's
`show_existing_frame` shows in the packet that says so); an encoder carries
`Video_Frame.pts` to the packet that codes it. `Packet.discard` decodes for
reference only, for a seek's pre-roll: nothing the packet shows is output
(AV1 still keeps its showable hidden frames, and intra-only ProRes skips
the decode). `reset` drops every output not yet received and the stream's
decoding state, keeping the session's memory and parameter sets: the next
packet starts at a random access point. It undoes `drain`; a failed session
stays failed.

`Automatic` tries implemented hardware providers (`Tier.Hardware`: `Vulkan`,
`VideoToolbox`), then native ones (`Tier.Native`), then system providers
(`Tier.System`: `MediaFoundation` on Windows and `AudioToolbox` on macOS, then
`AVCodec`; see [`mediafoundation`](mediafoundation/README.md),
[`audiotoolbox`](audiotoolbox/README.md) and [`avcodec`](avcodec/README.md)) for
what neither admits, regardless of array order. `Require_Hardware` returns an
error when hardware admission fails and never accepts a software system codec;
`Native` bypasses hardware and system providers. VideoToolbox counts as
hardware here: in `Automatic` it may use Apple's software codecs, under
`Require_Hardware` only the hardware ones. In automatic mode `hardware_error`
records the hardware admission failure when a system or native provider is
selected. Both providers retain temporal encoding for an explicit GOP request.
Vulkan's GOP range is 1..32768; native HEVC's advanced API keeps its existing
unbounded low-delay behavior when `idr_period=0`, independently of the common
API's default.

Fallback happens at initialization. For video decoding, supply indexed source
width, height, chroma and bit depth; native also accepts unspecified dimensions.
Optional `profile_idc` is source metadata for hardware admission (AVC 66/77/100;
HEVC 1/2, or 4 for RExt). A known RExt source selects native before stream input
(refused without `OICUT_PATENTED`).
Unknown SPS tools, DPB requirements, reordering or resource changes can still
produce a typed refusal when parsed. A stream failure requires a new session
and replay from a random-access point; the API never switches codec history
after consuming input. `error_detail` carries the native codec diagnostic where
available. A failed session rejects further calls until close/reopen.

Keep sessions at stable addresses and close before reuse. Calls execute on
the caller's thread. Re-entry returns `Busy`. The selected allocator
owns session allocations, including when a different ambient allocator is
active at close. The API does not create playback threads or service audio.
Serialize calls on each session; `Busy` is a re-entry guard, not a cross-thread
lock. Native H.264 encoder/decoder APIs return their typed `Error` enums,
including encoder initialization, cancellation and checkpoint release.
`error_description` and `error_detail` are diagnostics; branch on the error enum
or the decoder's `is_unsupported` predicate.

Native video scheduling is an explicit provider binding:

```odin
import work "deps:oplat/work"

pool: work.Pool
work.pool_init(&pool, work.default_threads())
defer work.pool_destroy(&pool) // after every bound session closes
options := native.Options{
    pool=&pool,
    h264_slice_count=4,
    h264_cabac=true, h264_transform_8x8=true,
    h265_tile_cols=2, h265_tile_rows=2,
}
providers := []media.Provider{native.provider(&options), vulkan.provider()}
```

Keep the provider binding alive while probing/opening. Each native session
snapshots the scalar geometry and borrows the pool through close. A zero slice
count preserves H.264's four-slice default; `h264_cabac` and `h264_transform_8x8`
enable Main/High profile CABAC and 8x8 transforms; zero tile dimensions preserve
untiled HEVC. Probe validates geometry for the corresponding encode operation.
H.264 slice coding/interpolation and HEVC tile search run synchronous disjoint
ranges over retained codec state. Pool size does not change slice/tile geometry.
Use one submitting owner per pool; do not run concurrent or nested codec calls
through the same pool. Native decoders and AAC do not use this binding for
within-stream parallelism.

Video input is planar Y/U/V, with byte strides and explicit `storage_bits`.
A native decoder keeps a picture it shows in its own buffers until the
picture is received, then takes the buffers back; its references stay in
the DPB. Native HEVC borrows aligned 16-bit input with positive even byte strides and
equal chroma strides, validating every active sample before advancing history.
It copies/pads into the codec-owned source during the synchronous call; the
adapter adds no packing pass for this input. Byte input, unaligned/odd strides
and unequal chroma strides use retained conversion scratch. Input planes may be
released after the call returns.

Every video encoder's packet is one access unit: in Annex B for H.264 and
H.265, an IDR's parameter sets first. Native H.264 codes its slices into
lanes, which the receive writes one after another into the caller's memory,
with no concatenation in between. The common provider uses zero checkpoint
capacity. Codec-specific `encode_frame_lanes` cannot share a seekable
contiguous output history or retain checkpoints; use the contiguous encoder
API when those features are required. Vulkan and VideoToolbox keep three
pictures in flight: the first two encodes make nothing ready, each later
one the packet of the picture two before, and drain the rest.

An H.264 SPS without a bitstream-restriction reorder bound implies the full DPB
as reorder depth; when the container shows presentation order equals decode
order (no composition offsets), set `Config.no_reordering` on the decoder so
pictures are output as they complete. Encoders refuse it.

To share one GPU among several sessions, initialize a stable `vulkan.Context`
with the required decode/encode `vulkan.Request` list, then supply
`vulkan.provider(&shared)` to `media.open`. Probing and opening use that Context's
physical device and dispatch; they do not select another GPU. `Provider.user`
is the borrowed binding passed to both provider callbacks. The common `Config`
stays independent of backend types. Lazy decoder frontends retain the Context
before the first SPS; `vulkan.destroy_context` returns `Busy` while sessions hold
it. Close every bound session before destroying the Context. Serialize common
API calls on its sessions.

ProRes, VP9, AV1 (a temporal unit) and FLAC take one container sample per
packet with `Framing.Frame`; AV1's `av1C` configuration OBUs may be sent
first as a packet of their own (MP3 likewise, one frame per packet; a stream that switches
between mono and stereo frames is delivered at the session's channel count,
and a frame whose bit reservoir is missing after a seek decodes as
silence). A FLAC session needs `Config.extradata` with the stream's
metadata (Matroska CodecPrivate, MP4 `dfLa`, or a bare streaminfo block);
its audio frames are interleaved `f32` at sample / 2^(bits-1), positioned
by the packet's `sample_index` when `sample_rate` is set, else by the frame
header. `is_audio` tells AAC, FLAC and MP3 from the video codecs.
HEVC with an auxiliary alpha layer (H.265 Annex F: a second layer whose
VPS extension gives it AuxId 1, as Apple's "HEVC with alpha" and x265
`--alpha` write) decodes natively (`OICUT_PATENTED` builds): the VPS starts a second decoder for that
layer, each decoder ignores the other layer's NAL units, and each base
picture comes with the alpha picture of the same POC as its alpha plane.
A packet holds both layers' NAL units of its picture. Other second layers (MV-HEVC's second view) are
ignored, and Vulkan Video, which decodes the base layer only, is not used
for alpha streams. Alpha layers that signal a POC LSB in IDR slices or the
multilayer SPS form are refused until a sample with them is available.
For VP9, `Packet.alpha` carries the alpha stream's frame (WebM
`BlockAdditional` 1). The session decodes it with its own decoder and gives
its luma as the picture's alpha plane, with the luma's size, depth and
storage. ProRes 4444 alpha arrives the same way. ProRes frames are 16-bit
storage at 10 bits (4:2:2) or 12 bits (4:4:4). VP9 frames are bytes at 8
bits and 16-bit storage otherwise. Both decode synchronously: a packet's
picture is ready when its `decode` returns, and a VP9 packet holding only
hidden frames makes none ready. `Decoded_Video.color` reports the
bitstream's colour description; matrix 0 (identity) marks VP9 sRGB stored as G, B, R planes.
The native options' pool runs ProRes slices, VP9 tile columns and loop
filter waves. Neither codec has an encoder.

`decode` takes H.264 and H.265 access units as above, and AAC ADTS, raw AAC
or LOAS packets. Packet fragments, container demuxing and muxing are outside
this layer: [`mp4`](../container/mp4/README.md) muxes/demuxes MP4, and
[`video`](../video/README.md) joins both for RGBA/PCM files. The session
carries `pts` from packet to frame and never reads it; time bases and edit
lists belong to the caller. A frame shows at its own packet's time, so a
file with B-frames muxed without composition offsets gives frames whose
times are out of order, as FFmpeg does.

Encoders write `Config.color` (ITU-T H.273 primaries/transfer/matrix and
range) into the SPS VUI, so players convert to RGB as intended; BT.709
limited range is `{1, 1, 1, false}`. The zero value leaves the VUI as before,
byte-identical. Native H.264 then also signals zero reordering in the VUI
bitstream restriction. Optional `frame_rate_num/frame_rate_den` select the
level for the frame rate (native H.264 above 30 fps, native HEVC at any rate)
and the HEVC VUI timing.

AAC input is exactly N interleaved finite `f32` samples per channel in [-1,1].
Set `Config.frame_samples` to 960 or 1024; zero resolves to 1024. Configure a
standard sample rate and 1..8 channels before opening. Output follows canonical
AAC front/side/back/LFE element order, with left/right within each CPE. Standard
eight-channel configuration 7 is wide 7.1; seven channels use a PCE. See the
[native AAC API](../audio/aac/README.md) for each standard layout and further tools.

`Config.audio_transport` selects encoder `ADTS`, `Raw` or `LOAS` framing.
ADTS encoding with N=960 returns `Unsupported` during admission; Raw/LOAS can
signal that frame size through ASC. Decoder input uses `Packet.framing` values
`ADTS`, `Raw_AAC` or `LOAS`. Optional `Config.extradata` is a borrowed ASC read
only during open; its parsed program is copied into codec state and must match
the configured sample rate, channels and resolved N. ADTS supports CRC and up
to four AUs per transport frame; native LOAS supports one synchronous program/
layer and up to 64 AUs. Native output is full-range PCM; parsed DRC remains
metadata. HE-AAC/SBR/PS and Main/SSR/LTP profiles remain unsupported.

The first accepted encoder input retains lookahead and makes no packet
ready. Each later call makes at most one AU ready. After drain, receives
give the pending AU and then the final overlap AU, each coded as it is
received, then none; repeating drain does nothing. AAC packets carry
`sample_rate`, `duration_samples=N` and `sample_index`, measured per channel in
the input PCM timeline. Priming begins at `sample_index=-N`; discarding N decoded
samples places input sample zero at time zero. Preserve the original unpadded
input length separately for final trimming. There is no container gapless
metadata in this API.

AAC decoding gives one N-sample output per AU, even when the transport
carried several; the other audio decoders give one per packet. Their
`sample_index` follows explicit incoming packet timing when
`Packet.sample_rate` is nonzero; otherwise the session advances its default
timeline from -N. AAC decoder sessions retain a bounded 64-AU PCM area; the
encoder adds no output concatenation or per-AU allocation. Each stream's
overlap/noise history remains ordered. Schedule independent sessions
concurrently for aggregate throughput, retaining one owner per stream.

Use codec-specific APIs for further native options, hierarchical GOPs, rate
control and native H.264 checkpoints. Hardware sessions can pause
while their resources stay alive. Durable resume/rewind belongs in an export
layer using independently decodable GOP/chunk boundaries, saved edit recipes
and mux timestamps. The common API has no persistent checkpoint facility.

Validation:

```sh
odin test media -o:speed
odin test media/native -o:speed -define:OICUT_PATENTED=true
odin test media/vulkan -o:speed -define:OICUT_PATENTED=true
odin build tests/media_gpu.odin -file -o:speed -define:OICUT_PATENTED=true -out:/tmp/oicut-media-gpu
/tmp/oicut-media-gpu --hardware /tmp/oicut-media h264 8 15 37
ffmpeg -v error -i /tmp/oicut-media.264 -f rawvideo -pix_fmt yuv420p -y /tmp/oicut-media-reference.yuv
cmp /tmp/oicut-media.yuv /tmp/oicut-media-reference.yuv
```

`media_gpu` also accepts `h265`, depth 8/10, GOP/frame count and optional width/
height. The hardware gate requires both encode and decode, checks multiple IDRs
and the final drained picture, and compares native/GPU pixels. Run without
`--hardware` in a software-only environment to verify automatic fallback.
FFmpeg and HM are optional validation oracles, never runtime dependencies.
