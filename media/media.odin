package media

import work "deps:oplat/work"
import "core:mem"

// Providers are explicit imports. Applications using only hardware need not
// import/link the native codecs, and native-only applications need no GPU loader.
Codec :: enum {
	H264,
	H265,
	AAC,
	ProRes, // decode only; one frame per packet (Framing.Frame)
	VP9,    // a frame or superframe per packet, alpha in Packet.alpha; native encode is profile 0 (8-bit 4:2:0)
	FLAC,   // decode only; one frame per packet (Framing.Frame), streaminfo in Config.extradata
	MP3,    // decode only; MPEG-1/2/2.5 Layer III, one frame per packet (Framing.Frame)
	AV1,    // one temporal unit per packet (Framing.Frame); native supports Profiles 0-2, Vulkan Video decodes Main 4:2:0 8/10-bit
	Opus,   // 48 kHz; one packet per Packet (Framing.Frame); decode: OpusHead in Config.extradata, channels in the Opus mapping order; encode (native): mono or stereo, 960 samples per frame, CELT-only
	ALAC,   // decode only; one packet per Packet (Framing.Frame), 24-byte ALACSpecificConfig in Config.extradata
	Vorbis, // decode only; one packet per Packet (Framing.Frame), the three headers Xiph-laced in Config.extradata (Matroska's CodecPrivate)
}

is_audio :: proc(codec: Codec) -> bool {
	return codec == .AAC || codec == .FLAC || codec == .MP3 || codec == .Opus || codec == .ALAC || codec == .Vorbis
}
Operation :: enum {
	Decode,
	Encode,
}
Backend :: enum {
	Native,
	Vulkan,
	VideoToolbox,
	AVCodec,
	MediaFoundation,
	AudioToolbox,
}
// Automatic tries the tiers in this order: hardware, then oicut's own codecs,
// then a system library (libavcodec) for what neither has.
Tier :: enum {
	Hardware,
	Native,
	System,
}

provider_tier :: proc(backend: Backend) -> Tier {
	switch backend {
	case .Vulkan, .VideoToolbox:
		return .Hardware
	case .AVCodec, .MediaFoundation, .AudioToolbox:
		return .System
	case .Native:
		return .Native
	}
	return .Native
}
Preference :: enum {
	Automatic,
	Require_Hardware,
	Native,
}
Chroma :: enum {
	YUV420,
	YUV422,
	YUV444,
	Monochrome,
}
Framing :: enum {
	Annex_B,
	NAL, // one NAL unit, without a start code
	Length_Prefixed, // NAL units, each after its big-endian length in Packet.nal_length_size bytes (MP4 and Matroska samples)
	ADTS,
	Raw_AAC,
	LOAS,
	Frame, // one complete coded frame (ProRes), VP9 frame/superframe or AV1 temporal unit
}
Audio_Transport :: enum {
	ADTS,
	Raw,
	LOAS,
}
// ITU-T H.273 colour code points (the H.264/H.265 VUI and MP4 `colr`
// values). Zero primaries means no colour description. BT.709 limited range
// is {1, 1, 1, false}.
Color :: struct {
	primaries, transfer, matrix_coeffs: u8,
	full_range:                         bool,
}

Error :: enum {
	None,
	Invalid_Config,
	Invalid_Input,
	Unsupported,
	Unavailable,
	Driver_Error,
	Codec_Error,
	Closed,
	Wrong_Operation,
	Busy,
	Ended,
	Failed,
	Stopped, // the stop flag of the job it ran in cut its work short (oplat:work)
	// An output waits to be received: the send call took nothing. Receive
	// until none is ready, then send again.
	Output_Pending,
	// The destination is smaller than the output's size, which the call
	// returns; nothing was taken.
	Output_Too_Small,
	Out_Of_Memory, // growing the caller's destination failed; nothing was taken
}

Config :: struct {
	codec:                           Codec,
	operation:                       Operation,
	preference:                      Preference,
	width, height:                   int,
	bit_depth:                       int, // 0 means 8; native HEVC may store 8-bit samples in u16.
	profile_idc:                     int, // decode: indexed source profile for hardware admission; 0 is unspecified
	// decode: the container shows presentation order equals decode order
	// (no reordered samples). H.264 then outputs each picture as soon as it
	// completes even when the SPS declares no reorder bound.
	no_reordering:                   bool,
	chroma:                          Chroma,
	// encode: colour description written to the SPS VUI, so players convert
	// to RGB with the intended matrix and range. Zero leaves it unsignalled.
	color:                           Color,
	// encode: nominal frame rate for level selection; zero means unspecified.
	frame_rate_num, frame_rate_den:  int,
	qp:                              i32,
	gop_size:                        int, // 0 uses the provider default; 1 requests all-intra encoding.
	sample_rate, channels, bit_rate: int,
	frame_samples:                   int, // AAC: 0 means 1024; 960 is available with Raw/LOAS.
	audio_transport:                 Audio_Transport, // AAC encoder framing; decode uses Packet.framing.
	extradata:                       []u8, // decode: borrowed AudioSpecificConfig, read during open only
	// encode: also code Video_Frame.alpha: an auxiliary alpha layer (H.265,
	// Annex F) or a second stream (VP9, Packet.alpha). alpha_premultiplied
	// says the colour planes are premultiplied by it (H.265 signals it as
	// alpha_channel_use_idc 1; VP9 colour is always straight).
	alpha:                           bool,
	alpha_premultiplied:             bool,
	// encode: prefer encode speed over size. Against the default at equal
	// quality (BD-rate over QP 22-34 on four 720p and 1080p clips), native
	// H.264 takes 0.55-0.58 of the time for 1% smaller to 32% larger output
	// and H.265 0.32-0.37 of the time for 28-66% larger. VP9 and the
	// hardware encoders do not use it yet.
	ultrafast:                       bool,
}

// Strides and lengths are in bytes. Each slice starts at the visible origin;
// it must contain (height-1)*stride + width*storage_bits/8 bytes.
// A plane the caller owns: rows `stride` bytes apart from the visible origin,
// at least (height-1)*stride + width*storage_bits/8 bytes.
Plane :: struct {
	data:   []u8,
	stride: int,
}

// What a picture is, for the frames encoders take and the ones decoders give.
Video_Format :: struct {
	width, height:                             int,
	coded_width, coded_height, crop_x, crop_y: int,
	bit_depth, storage_bits:                   int,
	chroma:                                    Chroma,
	// The colour planes are premultiplied by alpha (HEVC
	// alpha_channel_use_idc 1); false for straight colour.
	alpha_premultiplied:                       bool,
	// The colour description the bitstream carries (decode) or the encoder
	// writes; zero primaries when there is none. Matrix 0 (identity) marks
	// RGB stored as G, B, R planes.
	color:                                     Color,
}

// A picture to encode, in planes the caller owns, read during the call only.
Video_Frame :: struct {
	using format:       Video_Format,
	planes:             [3]Plane,
	// 4:2:0: planes[1] holds Cb and Cr interleaved (NV12, Vulkan Video's own
	// layout) and planes[2] is unused.
	chroma_interleaved: bool,
	// Alpha with the luma plane's size, depth and storage; empty without
	// alpha (Config.alpha).
	alpha:              Plane,
	pts:                i64, // opaque; comes back on its packet
}

// A decoded picture as receive_video wrote it into the caller's destination:
// each plane at its offset, rows `strides` bytes apart with no padding,
// bytes at 8 bits and LSB-aligned u16 above; `size` bytes in all. Alpha
// (ProRes 4444, VP9 with an alpha stream, HEVC with an auxiliary alpha
// layer) follows the colour planes; alpha_stride 0 means none.
Decoded_Video :: struct {
	using format:               Video_Format,
	offsets, strides:           [3]int,
	alpha_offset, alpha_stride: int,
	size:                       int,
	pts:                        i64, // of the packet that shows it
}

// PCM to encode, read during the call only.
Audio_Frame :: struct {
	samples:                                    []f32, // interleaved; exactly samples_per_channel*channels values
	sample_rate, channels, samples_per_channel: int,
	sample_index:                               i64,
}

// Decoded PCM as receive_audio wrote it: samples_per_channel * channels
// interleaved values at the start of the destination.
Decoded_Audio :: struct {
	sample_rate, channels, samples_per_channel: int,
	sample_index:                               i64,
	pts:                                        i64, // of the packet it came from
}

// Coded input to decode, read during the call only. A packet is one access
// unit: one picture (H.264 and H.265, its parameter sets in it or an earlier
// packet; a packet of parameter sets alone shows nothing), one
// VP9 frame or superframe, one AV1 temporal unit, one ProRes frame, or one
// audio packet. Raw streams are split by their demuxer.
Packet :: struct {
	data:            []u8,
	framing:         Framing,
	nal_length_size: int, // Length_Prefixed: 1, 2 or 4
	// Opaque, never ordered: it comes back on every frame this packet shows
	// (AV1's show_existing_frame shows in the packet that says so).
	pts:          i64,
	// Decode for reference only: nothing this packet shows is output (a
	// seek's pre-roll). AV1 still keeps its showable hidden frames.
	discard:      bool,
	// Audio: a nonzero sample_rate marks explicit timing, the packet's first
	// sample at sample_index of that rate.
	sample_index: i64,
	sample_rate:  int,
	// VP9: the alpha stream's frame for this packet (WebM BlockAdditional 1),
	// decoded by its own decoder into the alpha plane. Nil without alpha.
	alpha:        []u8,
}

// An encoded packet as receive_packet wrote it: `size` bytes, then VP9's
// alpha stream packet, `alpha_size` bytes.
Encoded_Packet :: struct {
	size, alpha_size: int,
	framing:          Framing,
	keyframe:         bool, // VP9 and AV1 (H.264 and H.265 say so in their NAL units)
	pts:              i64, // of the frame it codes
	// AAC and Opus samples/channel, in the input PCM timeline. AAC output
	// starts at -frame_samples for priming; input sample zero follows that
	// delay. Preserve the unpadded input length separately for final padding.
	sample_index:     i64,
	duration_samples: int,
	sample_rate:      int,
}

// What a session gives: decoders frames, encoders packets.
Output :: union {
	Decoded_Video,
	Decoded_Audio,
	Encoded_Packet,
}

output_size :: proc(output: Output) -> int {
	switch o in output {
	case Decoded_Video:
		return o.size
	case Decoded_Audio:
		return o.samples_per_channel * o.channels * size_of(f32)
	case Encoded_Packet:
		return o.size + o.alpha_size
	}
	return 0
}

Provider :: struct {
	backend: Backend,
	name:    string,
	// Optional provider binding, borrowed through every session opened with it.
	user:    rawptr,
	// Probe describes implemented support for this exact config, not merely
	// extensions advertised by a driver. Open performs final resource admission.
	probe:   proc(config: Config, user: rawptr) -> Error,
	open:    proc(session: ^Session, config: Config, user: rawptr) -> Error,
}

Session :: struct {
	config:              Config,
	backend:             Backend,
	provider_name:       string,
	// Automatic mode preserves the hardware admission error when using native.
	hardware_error:      Error,
	error_detail:        string, // provider-owned diagnostic, valid until the next call/close
	allocator:           mem.Allocator,
	state:               rawptr,
	// Providers. Sends take their input and leave what it completes for
	// next_impl; media refuses a send while next_impl has one ready.
	decode_impl:         proc(session: ^Session, packet: Packet) -> Error,
	video_impl:          proc(session: ^Session, frame: Video_Frame) -> Error,
	audio_impl:          proc(session: ^Session, frame: Audio_Frame) -> Error,
	drain_impl:          proc(session: ^Session) -> Error,
	reset_impl:          proc(session: ^Session) -> Error, // decoders
	// The next output ready to receive, described (its size) but not taken;
	// ready is false when none is. After drain it may produce the next.
	next_impl:           proc(session: ^Session) -> (output: Output, ready: bool, err: Error),
	// Writes the output next_impl described into dst, exactly its size, and
	// drops it.
	take_impl:           proc(session: ^Session, dst: []u8) -> Error,
	close_impl:          proc(session: ^Session),
	busy, ended, failed: bool,
	// The provider's decode_impl, video_impl and drain_impl have sync points
	// (oplat:work): every lane calls them, and with `skip` set by lane 0 they
	// take nothing and only pass those points.
	lanes, skip:         bool,
}

default_config :: proc(codec: Codec, operation: Operation) -> Config {
	config := Config {
		codec     = codec,
		operation = operation,
		qp        = 26,
		bit_depth = 8,
	}
	if !is_audio(codec) && operation == .Encode do config.gop_size = 15
	return config
}

validate_config :: proc(config: Config) -> Error {
	if config.codec == .Opus {
		if config.channels < 1 || config.channels > 255 || config.sample_rate != 48000 || config.bit_rate < 0 do return .Invalid_Config // multistream
		// Encoding: CELT-only mono or stereo in 20 ms packets.
		if config.operation == .Encode && (config.channels > 2 || (config.frame_samples != 0 && config.frame_samples != 960) || len(config.extradata) != 0) do return .Unsupported
		return .None
	}
	if config.codec == .FLAC || config.codec == .MP3 || config.codec == .ALAC {
		if config.channels < 1 || config.channels > (config.codec == .MP3 ? 2 : 8) || config.sample_rate <= 0 do return .Invalid_Config
		return config.operation == .Decode ? .None : .Unsupported
	}
	if config.codec == .AAC {
		if config.channels < 1 || config.channels > 8 || config.sample_rate <= 0 || config.bit_rate < 0 do return .Invalid_Config
		if config.frame_samples != 0 && config.frame_samples != 1024 && config.frame_samples != 960 do return .Invalid_Config
		if config.operation == .Encode && len(config.extradata) != 0 do return .Invalid_Config
		return .None
	}
	depth := config.bit_depth == 0 ? 8 : config.bit_depth
	if depth != 8 && depth != 10 && depth != 12 do return .Unsupported
	if config.width < 0 || config.height < 0 || config.gop_size < 0 || config.profile_idc < 0 do return .Invalid_Config
	if config.frame_rate_num < 0 || config.frame_rate_den < 0 || (config.frame_rate_num == 0) != (config.frame_rate_den == 0) do return .Invalid_Config
	if config.alpha && config.operation != .Encode do return .Invalid_Config
	if config.alpha && config.codec != .H265 && config.codec != .VP9 do return .Unsupported
	if config.alpha_premultiplied && config.codec == .VP9 do return .Invalid_Config
	if config.operation == .Encode {
		if config.profile_idc != 0 || config.no_reordering do return .Invalid_Config
		if config.width == 0 || config.height == 0 do return .Invalid_Config
		if config.qp < -6 * i32(depth - 8) || config.qp > 51 do return .Invalid_Config
		sw, sh := chroma_subsampling(config.chroma)
		if config.width % sw != 0 || config.height % sh != 0 do return .Invalid_Config
	}
	return .None
}

// Keep the Session at a stable address, do not copy it, and close before reuse.
// Fallback occurs only during open, never after consuming stream input.
open :: proc(
	session: ^Session,
	config: Config,
	providers: []Provider,
	allocator := context.allocator,
) -> Error {
	if session == nil do return .Invalid_Input
	if session.state != nil || session.busy do return .Busy
	if err := validate_config(config); err != .None do return err
	context.allocator = allocator
	last: Error = .Unavailable
	hardware_error: Error = config.preference == .Native ? .None : .Unavailable
	tiers := [3]Tier{.Hardware, .Native, .System}
	for tier in tiers {
		if tier != .Native && config.preference == .Native do continue
		if tier != .Hardware && config.preference == .Require_Hardware do continue
		for provider in providers {
			if provider_tier(provider.backend) != tier do continue
			if provider.probe == nil || provider.open == nil do continue
			err := provider.probe(config, provider.user)
			if err == .None {
				session^ = {
					config         = config,
					backend        = provider.backend,
					provider_name  = provider.name,
					allocator      = allocator,
					hardware_error = hardware_error,
				}
				err = provider.open(session, config, provider.user)
				if err == .None {
					missing_handler :=
						config.operation == .Decode ? session.decode_impl == nil || session.reset_impl == nil : (is_audio(config.codec) ? session.audio_impl == nil : session.video_impl == nil)
					if session.state == nil ||
					   session.close_impl == nil ||
					   session.drain_impl == nil ||
					   session.next_impl == nil ||
					   session.take_impl == nil ||
					   missing_handler {
						if session.close_impl != nil do session.close_impl(session)
						session^ = {}
						return .Invalid_Config
					}
					if tier == .Hardware do session.hardware_error = .None
					return .None
				}
				if session.state != nil && session.close_impl != nil do session.close_impl(session)
				session^ = {}
			}
			last = err
			if tier == .Hardware do hardware_error = err
		}
	}
	return last
}

close :: proc(session: ^Session) -> Error {
	if session == nil do return .Invalid_Input
	if session.busy do return .Busy
	if session.state == nil do return .None
	context.allocator = session.allocator
	session.close_impl(session)
	session^ = {}
	return .None
}

@(private)
begin_call :: proc(session: ^Session, operation: Operation) -> Error {
	if session == nil || session.state == nil do return .Closed
	if session.busy do return .Busy
	if session.failed do return .Failed
	if session.ended do return .Ended
	if session.config.operation != operation do return .Wrong_Operation
	session.error_detail = ""
	session.busy = true
	return .None
}

// Sessions send and receive, as FFmpeg's codecs do. A send (decode,
// encode_video, encode_audio, drain) takes input; what it completes becomes
// ready, and receive_video, receive_audio or receive_packet writes each into
// memory the caller owns. A send refuses with Output_Pending, taking
// nothing, while an output is ready: receive until none is, then send. After
// drain, receives give every remaining output, then none.

// A ready output refuses the send that would overwrite it.
@(private)
refuse_pending :: proc(session: ^Session) -> Error {
	_, ready, err := session.next_impl(session)
	if err != .None {
		session.failed = true
		return err
	}
	return ready ? .Output_Pending : .None
}

@(private)
keeps_session :: proc(err: Error) -> bool {
	return err == .None || err == .Busy || err == .Output_Pending || err == .Output_Too_Small || err == .Out_Of_Memory
}

// decode, encode_video and drain may be made by every lane of a lane program
// (oplat:work), each on the same session: lane 0's call is the send, and its
// result the one that counts. A provider whose sends have sync points sets
// session.lanes, and then every lane is in its decode_impl, video_impl or
// drain_impl. When lane 0 has nothing to send (a refused call), it still
// makes the provider's call, with session.skip set, so that the lanes pass
// those points together.

@(private)
skip_send :: proc(session: ^Session, impl: $P, input: $T) {
	if session == nil || !session.lanes || impl == nil do return
	session.skip = true
	impl(session, input)
	session.skip = false
}

decode :: proc(session: ^Session, packet: Packet) -> Error {
	checks :: proc(session: ^Session, packet: Packet) -> Error {
		if session.decode_impl == nil do return .Unsupported
		if len(packet.data) == 0 do return .Invalid_Input
		return refuse_pending(session)
	}
	lane, _ := work.lane_here()
	if lane != 0 {
		if session != nil && session.lanes && session.decode_impl != nil do session.decode_impl(session, packet)
		return .None
	}
	if err := begin_call(session, .Decode); err != .None {
		skip_send(session, session == nil ? nil : session.decode_impl, packet)
		return err
	}
	defer session.busy = false
	context.allocator = session.allocator
	if err := checks(session, packet); err != .None {
		skip_send(session, session.decode_impl, packet)
		return err
	}
	err := session.decode_impl(session, packet)
	// A rejected codec call may have advanced references or completed
	// outputs. Recovery starts a new session at a random-access point, never
	// switches backends in the middle of a stream.
	if !keeps_session(err) do session.failed = true
	return err
}

encode_video :: proc(session: ^Session, frame: Video_Frame) -> Error {
	checks :: proc(session: ^Session, frame: Video_Frame) -> Error {
		if is_audio(session.config.codec) || session.video_impl == nil do return .Wrong_Operation
		if frame.width != session.config.width || frame.height != session.config.height || frame.chroma != session.config.chroma || frame.bit_depth != (session.config.bit_depth == 0 ? 8 : session.config.bit_depth) do return .Invalid_Input
		validate_frame(frame) or_return
		return refuse_pending(session)
	}
	lane, _ := work.lane_here()
	if lane != 0 {
		if session != nil && session.lanes && session.video_impl != nil do session.video_impl(session, frame)
		return .None
	}
	if err := begin_call(session, .Encode); err != .None {
		skip_send(session, session == nil ? nil : session.video_impl, frame)
		return err
	}
	defer session.busy = false
	context.allocator = session.allocator
	if err := checks(session, frame); err != .None {
		skip_send(session, session.video_impl, frame)
		return err
	}
	err := session.video_impl(session, frame)
	if err == .Codec_Error || err == .Driver_Error do session.failed = true
	return err
}

encode_audio :: proc(session: ^Session, frame: Audio_Frame) -> Error {
	if err := begin_call(session, .Encode); err != .None do return err
	defer session.busy = false
	context.allocator = session.allocator
	if (session.config.codec != .AAC && session.config.codec != .Opus) || session.audio_impl == nil do return .Wrong_Operation
	// AAC frames are 1024 samples (or 960); Opus's 960 (20 ms).
	n := session.config.frame_samples != 0 ? session.config.frame_samples : (session.config.codec == .Opus ? 960 : 1024)
	if frame.sample_rate != session.config.sample_rate || frame.channels != session.config.channels || frame.samples_per_channel != n || len(frame.samples) != n * frame.channels do return .Invalid_Input
	if err := refuse_pending(session); err != .None do return err
	err := session.audio_impl(session, frame)
	if err == .Codec_Error || err == .Driver_Error do session.failed = true
	return err
}

// Ends the input. Receives then give every remaining output, then none.
drain :: proc(session: ^Session) -> Error {
	checks :: proc(session: ^Session) -> (err: Error, ended: bool) {
		if session == nil || session.state == nil do return .Closed, false
		if session.busy do return .Busy, false
		if session.failed do return .Failed, false
		return .None, session.ended
	}
	skip :: proc(session: ^Session) {
		if session == nil || !session.lanes || session.drain_impl == nil do return
		session.skip = true
		session.drain_impl(session)
		session.skip = false
	}
	lane, _ := work.lane_here()
	if lane != 0 {
		if session != nil && session.lanes && session.drain_impl != nil do session.drain_impl(session)
		return .None
	}
	if err, ended := checks(session); err != .None || ended {
		skip(session)
		return err
	}
	session.busy = true
	defer session.busy = false
	session.error_detail = ""
	context.allocator = session.allocator
	if err := refuse_pending(session); err != .None {
		skip(session)
		return err
	}
	err := session.drain_impl(session)
	if err == .None do session.ended = true
	if !keeps_session(err) do session.failed = true
	return err
}

// Drops every output not yet received and the stream's decoding state,
// keeping the session's memory and parameter sets, for a seek: the next
// packet starts at a random access point. It undoes drain; a failed
// session stays failed.
reset :: proc(session: ^Session) -> Error {
	if session == nil || session.state == nil do return .Closed
	if session.busy do return .Busy
	if session.failed do return .Failed
	if session.config.operation != .Decode do return .Wrong_Operation
	session.busy = true
	defer session.busy = false
	session.error_detail = ""
	context.allocator = session.allocator
	err := session.reset_impl(session)
	if err == .None {session.ended = false} else {session.failed = true}
	return err
}

@(private)
receive :: proc(session: ^Session, operation: Operation, audio: bool, dst: []u8) -> (output: Output, ready: bool, err: Error) {
	if session == nil || session.state == nil do return nil, false, .Closed
	if session.busy do return nil, false, .Busy
	if session.failed do return nil, false, .Failed
	if session.config.operation != operation || is_audio(session.config.codec) != audio do return nil, false, .Wrong_Operation
	session.busy = true
	defer session.busy = false
	session.error_detail = ""
	context.allocator = session.allocator
	defer if !keeps_session(err) do session.failed = true
	output, ready = session.next_impl(session) or_return
	if !ready do return nil, false, .None
	size := output_size(output)
	if len(dst) < size do return output, false, .Output_Too_Small
	if err = session.take_impl(session, dst[:size]); err != .None do return output, false, err
	return output, true, .None
}

// Writes the next ready picture into dst; ready is false when none is. A
// dst smaller than the picture returns Output_Too_Small with its layout
// (frame.size) and takes nothing.
receive_video_span :: proc(session: ^Session, dst: []u8) -> (frame: Decoded_Video, ready: bool, err: Error) {
	output: Output
	output, ready, err = receive(session, .Decode, false, dst)
	if output != nil do frame = output.(Decoded_Video)
	return
}

// As receive_video_span, into a buffer the caller owns: written up to its
// capacity, grown only when that is short (to the largest picture's, never
// shrinking), and resized to the picture; left as it was on an error.
receive_video_into :: proc(session: ^Session, into: ^[dynamic]u8) -> (frame: Decoded_Video, ready: bool, err: Error) {
	output: Output
	output, ready, err = receive_into(session, .Decode, false, into)
	if output != nil do frame = output.(Decoded_Video)
	return
}

// Receives into the capacity of a buffer the caller owns, grown to the
// output's size only when short; on success its length is the output's,
// otherwise what it was.
@(private)
receive_into :: proc(session: ^Session, operation: Operation, audio: bool, into: ^[dynamic]$T) -> (output: Output, ready: bool, err: Error) {
	if into == nil do return nil, false, .Invalid_Input
	room :: proc(into: ^[dynamic]$T) -> []u8 {return ([^]u8)(raw_data(into^))[:cap(into^) * size_of(T)]}
	used := len(into^)
	output, ready, err = receive(session, operation, audio, room(into))
	if err == .Output_Too_Small {
		if non_zero_resize(into, output_size(output) / size_of(T)) != nil do return output, false, .Out_Of_Memory
		output, ready, err = receive(session, operation, audio, room(into))
	}
	non_zero_resize(into, ready ? output_size(output) / size_of(T) : used)
	return
}

receive_video :: proc {
	receive_video_span,
	receive_video_into,
}

// Writes the next ready PCM into dst; as receive_video_span.
receive_audio_span :: proc(session: ^Session, dst: []f32) -> (frame: Decoded_Audio, ready: bool, err: Error) {
	output: Output
	output, ready, err = receive(session, .Decode, true, ([^]u8)(raw_data(dst))[:len(dst) * size_of(f32)])
	if output != nil do frame = output.(Decoded_Audio)
	return
}

receive_audio_into :: proc(session: ^Session, into: ^[dynamic]f32) -> (frame: Decoded_Audio, ready: bool, err: Error) {
	output: Output
	output, ready, err = receive_into(session, .Decode, true, into)
	if output != nil do frame = output.(Decoded_Audio)
	return
}

receive_audio :: proc {
	receive_audio_span,
	receive_audio_into,
}

// Writes the next ready packet into dst; as receive_video_span.
receive_packet_span :: proc(session: ^Session, dst: []u8) -> (packet: Encoded_Packet, ready: bool, err: Error) {
	output: Output
	output, ready, err = receive(session, .Encode, is_audio(session.config.codec) if session != nil else false, dst)
	if output != nil do packet = output.(Encoded_Packet)
	return
}

receive_packet_into :: proc(session: ^Session, into: ^[dynamic]u8) -> (packet: Encoded_Packet, ready: bool, err: Error) {
	output: Output
	output, ready, err = receive_into(session, .Encode, is_audio(session.config.codec) if session != nil else false, into)
	if output != nil do packet = output.(Encoded_Packet)
	return
}

receive_packet :: proc {
	receive_packet_span,
	receive_packet_into,
}

// The tight layout of a picture of this format, as receive_video writes it:
// the planes one after another, rows without padding, then alpha.
tight_layout :: proc(format: Video_Format, alpha: bool) -> (layout: Decoded_Video) {
	layout.format = format
	size := format.storage_bits / 8
	sw, sh := chroma_subsampling(format.chroma)
	planes := format.chroma == .Monochrome ? 1 : 3
	at := 0
	for i in 0 ..< planes {
		w := i == 0 ? format.width : (format.width + sw - 1) / sw
		h := i == 0 ? format.height : (format.height + sh - 1) / sh
		layout.offsets[i], layout.strides[i] = at, w * size
		at += w * size * h
	}
	if alpha {
		layout.alpha_offset, layout.alpha_stride = at, format.width * size
		at += format.width * size * format.height
	}
	layout.size = at
	return
}

// Copies a picture's visible samples into dst (at least layout.size bytes)
// in its tight layout. An interleaved (NV12) source is split.
copy_tight :: proc(src: Video_Frame, layout: Decoded_Video, dst: []u8) {
	size := src.storage_bits / 8
	planes := src.chroma == .Monochrome ? 1 : 3
	rows :: proc(dst: []u8, dst_stride: int, src: Plane, row_bytes, height: int) {
		if src.stride == dst_stride {
			copy(dst[:dst_stride * height], src.data[:(height - 1) * src.stride + row_bytes])
			return
		}
		for y in 0 ..< height do copy(dst[y * dst_stride:][:row_bytes], src.data[y * src.stride:][:row_bytes])
	}
	_, sh := chroma_subsampling(src.chroma)
	for i in 0 ..< planes {
		h := i == 0 ? src.height : (src.height + sh - 1) / sh
		stride := layout.strides[i]
		out := dst[layout.offsets[i]:]
		if i > 0 && src.chroma_interleaved {
			// Cb, Cr pairs of `size` bytes each.
			pairs := src.planes[1]
			w := stride / size
			for y in 0 ..< h {
				row := pairs.data[y * pairs.stride:][:2 * w * size]
				o := out[y * stride:][:stride]
				for x in 0 ..< w do for b in 0 ..< size do o[x * size + b] = row[(2 * x + i - 1) * size + b]
			}
			continue
		}
		rows(out, stride, src.planes[i], stride, h)
	}
	if layout.alpha_stride != 0 do rows(dst[layout.alpha_offset:], layout.alpha_stride, src.alpha, layout.alpha_stride, src.height)
}

chroma_subsampling :: proc(chroma: Chroma) -> (int, int) {
	switch chroma {
	case .YUV420:
		return 2, 2
	case .YUV422:
		return 2, 1
	case .YUV444, .Monochrome:
		return 1, 1
	}
	return 1, 1
}

validate_frame :: proc(frame: Video_Frame) -> Error {
	if frame.width <= 0 || frame.height <= 0 do return .Invalid_Input
	if frame.storage_bits != 8 && frame.storage_bits != 16 do return .Invalid_Input
	if frame.bit_depth <= 0 || frame.bit_depth > frame.storage_bits do return .Invalid_Input
	if frame.chroma_interleaved && frame.chroma != .YUV420 do return .Invalid_Input
	sw, sh := chroma_subsampling(frame.chroma)
	planes := frame.chroma == .Monochrome ? 1 : (frame.chroma_interleaved ? 2 : 3)
	for i in 0 ..< planes {
		w := i == 0 ? frame.width : 1 + (frame.width - 1) / sw
		if i == 1 && frame.chroma_interleaved do w *= 2 // Cb, Cr pairs
		h := i == 0 ? frame.height : 1 + (frame.height - 1) / sh
		if w > max(int) / (frame.storage_bits / 8) do return .Invalid_Input
		row := w * (frame.storage_bits / 8)
		p := frame.planes[i]
		if p.stride < row || len(p.data) < row do return .Invalid_Input
		// Division avoids overflowing the required buffer length.
		if h - 1 > (len(p.data) - row) / p.stride do return .Invalid_Input
	}
	return .None
}

// Borrowed NAL framing shared by native and hardware providers. Each input
// packet contains complete units; there is no retained packet-fragment state.
Nal_Iterator :: struct {
	packet:            Packet,
	offset:            int,
	started, finished: bool,
}

@(private)
find_start_code :: proc(data: []u8, off: int) -> (payload, start: int, ok: bool) {
	for i := off; i + 2 < len(data); i += 1 {
		if data[i] != 0 || data[i + 1] != 0 do continue
		if data[i + 2] == 1 do return i + 3, i, true
		if i + 3 < len(data) && data[i + 2] == 0 && data[i + 3] == 1 do return i + 4, i, true
	}
	return 0, 0, false
}

next_nal :: proc(it: ^Nal_Iterator) -> (data: []u8, done: bool, err: Error) {
	if it == nil do return nil, false, .Invalid_Input
	if it.finished do return nil, true, .None
	if len(it.packet.data) == 0 do return nil, false, .Invalid_Input
	if it.packet.framing == .NAL {
		it.finished = true
		return it.packet.data, false, .None
	}
	if it.packet.framing == .Length_Prefixed {
		units, size := it.packet.data, it.packet.nal_length_size
		if size != 1 && size != 2 && size != 4 do return nil, false, .Invalid_Input
		for it.offset < len(units) {
			if size > len(units) - it.offset do return nil, false, .Invalid_Input
			n := 0
			for b in units[it.offset:][:size] do n = n << 8 | int(b)
			it.offset += size
			if n > len(units) - it.offset do return nil, false, .Invalid_Input
			if n == 0 do continue
			it.offset += n
			return units[it.offset - n:it.offset], false, .None
		}
		it.finished = true
		return nil, true, .None
	}
	if it.packet.framing != .Annex_B do return nil, false, .Invalid_Input
	if !it.started {
		payload, start, found := find_start_code(it.packet.data, 0)
		if !found do return nil, false, .Invalid_Input
		for b in it.packet.data[:start] do if b != 0 do return nil, false, .Invalid_Input
		it.offset, it.started = payload, true
	}
	pos := it.offset
	next, end, more := find_start_code(it.packet.data, pos)
	if !more do end = len(it.packet.data)
	for end > pos && it.packet.data[end - 1] == 0 do end -= 1
	if end <= pos do return nil, false, .Invalid_Input
	if more {it.offset = next} else {it.finished = true}
	return it.packet.data[pos:end], false, .None
}

// Splits an Annex B stream of H.264 or H.265 into access units, one packet
// each, as a demuxer would. A unit starts the next access unit once the one
// gathered holds a picture and the unit is a picture's first slice or one
// that may only come before it (H.264 7.4.1.2.3, H.265 7.4.2.4.4); an H.265
// alpha layer's units stay with their base-layer picture (F.7.4.2.4.4).
Access_Unit_Iterator :: struct {
	nals:    Nal_Iterator,
	codec:   Codec,
	start:   int, // where the access unit being gathered starts in the stream
	picture: bool, // it holds a picture
}

access_units :: proc(stream: []u8, codec: Codec) -> Access_Unit_Iterator {
	return {nals = {packet = {data = stream, framing = .Annex_B}}, codec = codec}
}

// The next access unit, Annex B framed and borrowed from the stream.
next_access_unit :: proc(it: ^Access_Unit_Iterator) -> (unit: []u8, done: bool, err: Error) {
	if it == nil || it.codec != .H264 && it.codec != .H265 do return nil, false, .Invalid_Input
	stream := it.nals.packet.data
	for {
		nal, last, e := next_nal(&it.nals)
		if e != .None do return nil, false, e
		if last {
			if it.start == len(stream) do return nil, true, .None
			unit, it.start = stream[it.start:], len(stream)
			return unit, false, .None
		}
		if it.picture && starts_access_unit(it.codec, nal) {
			// Its start code begins 3 bytes before it; a fourth, leading
			// zero is the last unit's trailing_zero_8bits.
			at := int(uintptr(raw_data(nal)) - uintptr(raw_data(stream))) - 3
			unit = stream[it.start:at]
			it.start, it.picture = at, is_picture_unit(it.codec, nal)
			return unit, false, .None
		}
		it.picture ||= is_picture_unit(it.codec, nal)
	}
}

@(private)
starts_access_unit :: proc(codec: Codec, nal: []u8) -> bool {
	if codec == .H264 {
		switch nal[0] & 0x1F {
		case 1, 5:
			return len(nal) > 1 && nal[1] & 0x80 != 0 // first_mb_in_slice == 0
		case 6, 7, 8, 9, 13 ..= 18:
			return true
		}
		return false
	}
	if len(nal) < 3 || (nal[0] & 1) << 5 | nal[1] >> 3 != 0 do return false // nuh_layer_id above 0
	switch (nal[0] >> 1) & 0x3F {
	case 0 ..= 31:
		return nal[2] & 0x80 != 0 // first_slice_segment_in_pic_flag
	case 32 ..= 35, 39, 41 ..= 44, 48 ..= 55:
		return true
	}
	return false
}

@(private)
is_picture_unit :: proc(codec: Codec, nal: []u8) -> bool {
	return codec == .H264 ? nal[0] & 0x1F >= 1 && nal[0] & 0x1F <= 5 : (nal[0] >> 1) & 0x3F < 32
}
