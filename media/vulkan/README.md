# Vulkan Video

This package uses Odin's `vendor:vulkan` definitions and loads the system Vulkan
loader (`libvulkan.so.1` on Linux, `vulkan-1.dll` on Windows) through `core:dynlib`. It links no codec library. FFmpeg and HM are used
only as optional test oracles. Use `media` for the
common provider API; `provider()` here is the Vulkan provider, and the
lower-level sessions in this package serve codec-specific callers.

The loader is opened once and one `VkInstance` serves the process; neither is
released, and devices and sessions come and go on it. Creating an instance per
probe let a `vkCreateInstance` overlap another thread's
`vkEnumerateInstanceExtensionProperties` (another library creating its Vulkan
device), which crashed inside the loader with NVIDIA's driver 615.78
installed. One instance leaves a single creation, at first use.

The native codecs own bitstream syntax, POC, reference derivation and display
order. The Vulkan frontends reuse those facts to build StdVideo descriptors and
associate reference pictures with GPU DPB slots. Pixel reconstruction runs in
the driver; decoding through this package does not run the native pixel decoder.

| Operation | Implemented scope |
| --- | --- |
| H.264 encode | High, progressive 8-bit 4:2:0, constant QP, IDR/P pictures |
| H.264 decode | Baseline/Main/High, progressive 8-bit 4:2:0, admitted native syntax |
| HEVC encode | Main 8-bit / Main10 10-bit, progressive 4:2:0, constant QP, IDR/P pictures |
| HEVC decode | Main 8-bit / Main10 8 or 10-bit, progressive 4:2:0, admitted native syntax |
| AV1 decode | Main 8 or 10-bit 4:2:0; syntax from `av1`; see [its scope](../../video/av1/README.md) |

Decoding takes the stream and gives the pictures in two calls, as
FFmpeg's send and receive do. `decode_h264_nal`, `decode_h265_nal` and
`decode_av1_temporal_unit` parse and submit; `receive_h264_frame`,
`receive_h265_frame` and `receive_av1_frame` write the next picture in
display order into the caller's `dst: []u8`, until one says none is due; a
`dst` shorter than the picture returns `Output_Too_Small` with its
`Decoder_Frame` and takes nothing, so the caller sizes its memory from the
layout. After the last packet, `flush_*_decoder` makes every waiting
picture due. Nothing the decoder holds is handed out: the picture is a copy
in the caller's memory, described by `Decoder_Frame` (sizes, crop, POC, pts,
and each plane's offset and stride). It is tight yuv420p at 8 bits and
yuv420p10le (LSB-aligned u16) above, `media.Decoded_Video`'s layout.

Each decode call takes one access unit, and the decoder's `pts` and
`discard`, set before it, go to the picture it starts: `Decoder_Frame.pts`
gives that pts back, and with `discard` the picture is decoded for reference
only and never shown (AV1 still keeps a showable hidden frame, and a
`show_existing_frame` takes the pts of the temporal unit that shows it).
`reset_*_decoder` forgets the stream for a seek, every picture not yet
received included, and keeps the session, its buffers and the parameter
sets; decoding restarts at the next random access point.

The decoder pipelines `DECODE_DEPTH` (3; `-define:OICUT_DECODE_DEPTH=n`)
pictures, each slot with its own output image, bitstream and readback
buffers; `decode_picture` returns a submission number, and `read_picture`
or `release_picture` frees its slot, in any order. A picture due for display
is written straight from its readback buffer into the caller's memory, the
NV12 chroma split and P010 shifted down on the way, once `DECODE_DEPTH`-1
later pictures follow it or the stream is flushed: until then `receive_*`
says none is due, so decoding and readback stay as deep as before. One still waiting for its
turn when its slot is needed, or when a new sequence needs a new session, is
read back into the frontend's own host buffers, which are reused and keep
the largest frame's capacity (`output.odin`). The frontends decide display
order and which pictures they still await, so display order is unchanged.

Decode time per frame through `video.Reader`, one picture in flight against
three (`-define:OICUT_DECODE_DEPTH`), and against FFmpeg's Vulkan Video with
each frame downloaded, is in [BENCHMARKS.md](../../BENCHMARKS.md)
(`bash tests/compare.sh run gpu/decode`, `tests/movie_decode_timing.odin`).

H.265 binds every picture its RPS keeps, the Foll sets included, as FFmpeg
does. RADV's firmware loses what an unbound slot held, and the leading
(RASL) pictures of a mid-stream CRA reference pictures the CRA itself does
not; before, they decoded wrong in open-GOP streams (x265's default).
`bash tests/gpu_check.sh` writes fixtures and runs the hardware tests,
such a stream among them (`hevc_test.odin`).

Encoding supports GOP lengths 1 through 32768, with one preceding reference.
GOP 1 is all-intra; larger GOPs insert IDRs at picture 0, GOP, 2×GOP, and so on.
Each IDR packet carries driver-generated parameter sets. Input is host planar
data. Byte and 16-bit input bounds, sample depth, device limits and feedback
ranges are checked. `encode_frame` and `encode_frame16` append each packet
(parameter sets, then the body) to the caller's `out: ^[dynamic]u8`, growing it
geometrically; the caller tells packets apart by the length of `out` before and
after, and an error leaves `out` as it was. Nothing the encoder holds is handed
out. The common Vulkan media adapter keeps one buffer, cleared per packet, so it
stops allocating once warm.
An invalid input leaves the encoder usable; a failed submission poisons it and
requires a new session.

`Config.frames_in_flight` (up to `MAX_FRAMES_IN_FLIGHT`) pipelines encoding.
Zero or one keeps each call synchronous: it appends its own packet. With N,
each picture gets its own input image, staging buffer, bitstream buffer, query
and command buffers; uploads and encodes chain through two timeline semaphores
with no host wait, and a call appends the oldest packet once N pictures are
queued (nothing before that). After the last picture, call `flush_encoder`
until `out` stops growing. Host planes are copied before
the call returns, so the input borrow still ends with the call. The bitstream is identical at every depth.
The common Vulkan media adapter uses three pictures in flight and flushes them
in `drain` (`-define:OICUT_ENCODE_DEPTH` sets the depth). When it came in, 900 1080p I420 frames through `video.Writer` on an RX 9070 XT
(`tests/movie_encode_timing.odin`): H.264 3.64 → 2.01 ms/frame, HEVC 3.59 →
1.56 ms/frame, with identical MP4 bytes; the hardware encoder became the bound
(the encoding thread about 30% busy). The current figures at depths 1 and 3
are in [BENCHMARKS.md](../../BENCHMARKS.md) (`bash tests/compare.sh run gpu/encode`).

Host pixel staging is allocated on the first validated encode. Compressed
packet storage is on the host because the API returns Annex-B packets.

`probe` checks codec profiles, operation queues, extents, synchronization2,
timeline semaphores, required image usages/formats and decode output layouts.
`driver_supported` describes the driver profile;
`annex_b_implemented` describes the supported frontend/profile/DPB route. Final
initialization also checks image formats, reference bounds and session features.
A positive probe is not a substitute for checking initialization and stream
errors. Explicit unsupported syntax or resource layouts return `Unsupported`.
No codec history is switched after a submission fails.

Decode currently requires distinct output/DPB pictures and separate DPB images.
Drivers requiring a single DPB image are refused by the decode route. Encoding
supports both separate DPB images and one layered DPB image. A real integrated
GPU test exposed the previous unconditional separate-image encoder allocation:
it violated a driver capability requirement and faulted the GPU. The encoder
now uses one two-layer image when `SEPARATE_REFERENCE_IMAGES` is absent, and the
same integrated GPU passed the 37-picture GOP-15 gate after the fix.

The public common API subsequently passed 37-picture GOP-15 roundtrips for
H.264 320×240, HEVC8 320×240 and HEVC10 322×242, with exact native/GPU decoded
pixels. The HEVC encodes used the integrated GPU and therefore exercised the
layered-DPB path, including Main10 SPS cropping.

## Shared device

`init_context` chooses one physical device supporting the union of requested
codec profiles, operations and planned extents. It enables the union of required
Vulkan extensions and deduplicates the decode, encode and transfer queue families.
All sessions borrow the same device and one owned dispatch table:

```odin
requests := []vulkan.Request{
    {codec=.H265, operation=.Decode, width=400, height=256, bit_depth=10},
    {codec=.H265, operation=.Encode, width=386, height=242, bit_depth=10},
}
shared: vulkan.Context
err := vulkan.init_context(&shared, {requests=requests, device_index=-1})
// Check err; keep shared at this address until every session is closed.
providers := []media.Provider{vulkan.provider(&shared)}
// Open decode/encode sessions with these providers.
// Close every session before checking vulkan.destroy_context(&shared).
```

Low-level encoder/decoder configs accept `shared_context: ^Context`; omitting
it preserves the independent device path. `probe_capabilities(request, &shared)` checks only
that Context's physical device. Declared requests establish the enabled codec
operations; each actual session still checks its profile, extents and resources.
The entire union must fit one GPU. For example, this machine's discrete HEVC
encoder has minimum width 384, while its integrated decoder lacks the admitted
DPB layout; combining 320-wide HEVC decode and encode into one Context returns
`Unsupported` rather than selecting different devices.

`destroy_context` returns `Busy` without changing any handles while sessions
are alive, including lazy frontends that have not received an SPS. Sessions
release their holds at close. Empty Context close is idempotent. Context and
sessions must remain at stable addresses. One submitting owner serializes all
host access to Context queues. No lock is held between calls: a picture
just received may be encoded at once by another session on the shared
device.

## Validation

Ordinary tests do not require a GPU. Hardware flags request actual execution
and fail when the required hardware is unavailable.

```sh
odin test media/vulkan -o:speed -define:OICUT_PATENTED=true
odin test media/vulkan -o:speed -define:OICUT_PATENTED=true -define:ODIN_TEST_THREADS=1 -define:OICUT_GPU_TEST=true \
  -define:OICUT_GPU_CODEC=h265 -define:OICUT_GPU_WIDTH=384 \
  -define:OICUT_GPU_HEIGHT=240 -define:OICUT_GPU_DEPTH=10 \
  -define:OICUT_GPU_QP=26 -define:OICUT_GPU_GOP=15 \
  -define:OICUT_GPU_FRAMES=37
ffmpeg -v error -i /tmp/oicut-gpu-h265.265 -f null -
```

Encoder gate flags are `OICUT_GPU_TEST`, `OICUT_GPU_CODEC` (`h264`/`h265`),
`OICUT_GPU_WIDTH`, `OICUT_GPU_HEIGHT`, `OICUT_GPU_DEPTH`, `OICUT_GPU_QP`,
`OICUT_GPU_GOP` and `OICUT_GPU_FRAMES`. Output is
`/tmp/oicut-gpu-h264.264` or `/tmp/oicut-gpu-h265.265`.
`OICUT_GPU_TRACE=true` prints the selected encoder device and decoder failure
stage. The environment must expose a real Vulkan device; device discovery from
a sandbox without `/dev/dri` does not validate execution.

Verified on RX 9070 XT/RADV GFX1201: H.264 18 feature cases plus 54-picture
1080p streams; HEVC 22 Main/Main10 feature cases, including weighted prediction,
TMVP, WPP, reordered/hierarchical B pictures, scaling lists and combined tools;
the original twelve-picture 3840×3840 X5 stream. Valid HEVC RExt RDPCM
fixtures return `Unsupported` through Vulkan while native output matches the
reference. Separate encoder gates validate H.2648/HEVC8/HEVC10 IDR/P streams,
periodic IDRs, cropped dimensions and planar reference decodes. These are
driver-specific correctness gates, not portable throughput measurements.

## Remaining integration

Decoded pictures always come back to the host, into the caller's memory, and
encoders take host planes and append packets to the caller's buffer.
Persistent decoder checkpoints, resumable packet fragments, rate control and
B-picture encoding remain outside this backend. Native codec APIs remain the
first-class route for their broader supported profiles and options.
