package media_vulkan

import media ".."
import "core:slice"

// A shared context is borrowed; keep it at a stable address until all sessions
// opened with this provider have closed. Nil retains independent sessions.
provider :: proc(shared_context: ^Context = nil) -> media.Provider {
	return {
		backend = .Vulkan,
		name = "Vulkan Video",
		user = shared_context,
		probe = probe,
		open = open_vulkan,
	}
}

@(private)
map_error :: proc(err: Error) -> media.Error {
	switch err {
	case .None:
		return .None
	case .Invalid_Argument:
		return .Invalid_Config
	case .Loader_Unavailable, .No_Device:
		return .Unavailable
	case .Unsupported:
		return .Unsupported
	case .Busy:
		return .Busy
	case .Output_Too_Small:
		return .Output_Too_Small
	case .Driver_Error, .Out_Of_Memory, .Output_Overflow:
		return .Driver_Error
	}
	return .Driver_Error
}

probe :: proc(config: media.Config, user: rawptr) -> media.Error {
	if err := media.validate_config(config); err != .None do return err
	if config.alpha do return .Unsupported // single-layer sessions
	if config.chroma != .YUV420 || config.codec != .H264 && config.codec != .H265 && config.codec != .AV1 do return .Unsupported
	// AV1 shows hidden frames again from host copies.
	if config.codec == .AV1 && (config.operation != .Decode || config.profile_idc != 0) do return .Unsupported
	depth := config.bit_depth == 0 ? 8 : config.bit_depth
	if depth != 8 && depth != 10 || config.codec == .H264 && depth != 8 do return .Unsupported
	codec: Codec
	operation: Operation
	if config.operation == .Encode {
		if config.gop_size > 32768 || config.qp < 0 do return .Unsupported
		codec, operation = config.codec == .H264 ? Codec.H264 : .H265, .Encode
		if config.codec == .H264 && config.bit_depth != 0 && config.bit_depth != 8 do return .Unsupported
	} else if config.operation == .Decode {
		// Supply indexed source metadata for reliable hardware admission. Native
		// can still decode streams whose dimensions have not been inspected.
		if config.width <= 0 || config.height <= 0 do return .Unsupported
		if config.codec == .H264 && config.profile_idc != 0 && config.profile_idc != 66 && config.profile_idc != 77 && config.profile_idc != 100 do return .Unsupported
		if config.codec == .H265 && config.profile_idc != 0 && config.profile_idc != 1 && config.profile_idc != 2 do return .Unsupported
		codec, operation = GPU_CODECS[config.codec], .Decode
	} else {return .Unsupported}
	list, err := probe_capabilities(
		{
			codec = codec,
			operation = operation,
			width = config.width,
			height = config.height,
			bit_depth = depth,
			profile_idc = config.profile_idc,
		},
		(^Context)(user),
	)
	defer delete(list)
	if err != .None do return map_error(err)
	for capability in list do if capability.annex_b_implemented do return .None
	return .Unsupported
}

// Encode pictures in flight: each encode call publishes the packet of the
// picture submitted ENCODE_DEPTH-1 calls earlier and drain publishes the rest,
// so upload, encode and readback overlap across pictures. At 1080p on RADV
// two already keep the encoder busy (3.6 -> 2.0 ms/frame H.264).
ENCODE_DEPTH :: #config(OICUT_ENCODE_DEPTH, 3)

@(private, rodata)
GPU_CODECS := #partial [media.Codec]Codec {
	.H264 = .H264,
	.H265 = .H265,
	.AV1  = .AV1,
}

@(private)
State :: struct {
	encoder:     Encoder,
	decoder:     H265_Decoder,
	avc_decoder: H264_Decoder,
	av1_decoder: AV1_Decoder,
	input:       []u16,
	// The encoder's packet waiting to be received, and the pts of the frames
	// still in the encoder, oldest first: packets come out in input order,
	// ENCODE_DEPTH-1 behind.
	packet:      [dynamic]u8,
	ready:       bool,
	packet_pts:  i64,
	pts:         [dynamic]i64,
	flushing:    bool, // after drain, each receive takes the encoder's next packet
}

@(private)
open_vulkan :: proc(session: ^media.Session, config: media.Config, user: rawptr) -> media.Error {
	s := new(State)
	shared := (^Context)(user)
	if config.operation == .Encode {
		gop := config.gop_size == 0 ? 15 : config.gop_size
		if err := init_encoder(
			&s.encoder,
			{
				codec = config.codec == .H264 ? .H264 : .H265,
				bit_depth = config.bit_depth,
				width = config.width,
				height = config.height,
				qp = int(config.qp),
				gop_size = gop,
				device_index = -1,
				shared_context = shared,
				frames_in_flight = ENCODE_DEPTH,
				colour_primaries = config.color.primaries,
				transfer = config.color.transfer,
				matrix_coefficients = config.color.matrix_coeffs,
				full_range = config.color.full_range,
			},
		); err != .None {free(s); return map_error(err)}
	} else if config.codec == .AV1 {
		if err := init_av1_decoder(&s.av1_decoder, {device_index = -1, shared_context = shared}); err != .None {free(s); return map_error(err)}
	} else if config.codec == .H265 {
		if err := init_h265_decoder(
			&s.decoder,
			{
				width = config.width,
				height = config.height,
				bit_depth = config.bit_depth == 0 ? 8 : config.bit_depth,
				profile_idc = config.profile_idc,
				device_index = -1,
				shared_context = shared,
			},
		); err != .None {free(s); return map_error(err)}
	} else {
		if err := init_h264_decoder(
			&s.avc_decoder,
			{
				width = config.width,
				height = config.height,
				bit_depth = config.bit_depth == 0 ? 8 : config.bit_depth,
				profile_idc = config.profile_idc,
				device_index = -1,
				shared_context = shared,
				no_reordering = config.no_reordering,
			},
		); err != .None {free(s); return map_error(err)}
	}
	session.state = s
	session.close_impl = close_vulkan
	session.video_impl = encode_video_vulkan
	session.decode_impl = decode_vulkan
	session.drain_impl = drain_vulkan
	session.reset_impl = reset_vulkan
	session.next_impl = next_vulkan
	session.take_impl = take_vulkan
	return .None
}

@(private)
encode_video_vulkan :: proc(session: ^media.Session, frame: media.Video_Frame) -> media.Error {
	s := (^State)(session.state)
	clear(&s.packet) // the last packet was received before this send
	err: Error
	if frame.chroma_interleaved {
		if frame.storage_bits != 8 do return .Unsupported
		err = encode_frame(&s.encoder, {frame.planes[0].data, frame.planes[0].stride}, {frame.planes[1].data, frame.planes[1].stride}, &s.packet)
	} else if frame.storage_bits == 8 {
		err = encode_frame(
			&s.encoder,
			{frame.planes[0].data, frame.planes[0].stride},
			{frame.planes[1].data, frame.planes[1].stride},
			{frame.planes[2].data, frame.planes[2].stride},
			&s.packet,
		)
	} else {
		planes: [3]Plane16
		direct := true
		for p in frame.planes do if p.stride % 2 != 0 || uintptr(raw_data(p.data)) % align_of(u16) != 0 do direct = false
		if direct {
			for p, i in frame.planes do planes[i] = {slice.reinterpret([]u16, p.data), p.stride / 2}
		} else {
			// Unaligned/odd-stride byte planes remain valid API input. Normalize
			// them into retained u16 scratch instead of casting invalid rows.
			total := frame.width * frame.height * 3 / 2
			if len(s.input) != total {delete(s.input); s.input = make([]u16, total)}
			offset := 0
			for p, i in frame.planes {
				w, h :=
					i == 0 ? frame.width : frame.width / 2,
					i == 0 ? frame.height : frame.height / 2
				for row in 0 ..< h do for col in 0 ..< w {
					at := row * p.stride + col * 2
					s.input[offset + row * w + col] = u16(p.data[at]) | u16(p.data[at + 1]) << 8
				}
				planes[i] = {s.input[offset:][:w * h], w}
				offset += w * h
			}
		}
		err = encode_frame16(&s.encoder, planes[0], planes[1], planes[2], &s.packet)
	}
	if err == .Invalid_Argument do return .Invalid_Input
	if err != .None do return map_error(err)
	append(&s.pts, frame.pts)
	take_encoded(s)
	return .None
}

// The packet the encoder just appended, if any, waits with its frame's pts.
@(private)
take_encoded :: proc(s: ^State) {
	if len(s.packet) == 0 || len(s.pts) == 0 do return
	s.ready, s.packet_pts = true, s.pts[0]
	ordered_remove(&s.pts, 0)
}

@(private)
drain_vulkan :: proc(session: ^media.Session) -> media.Error {
	s := (^State)(session.state)
	if session.config.operation == .Encode {
		// The encoder gives the frames it still holds one packet a call:
		// receives take them.
		s.flushing = true
		return .None
	}
	err: Error
	#partial switch session.config.codec {
	case .H264:
		err = flush_h264_decoder(&s.avc_decoder)
	case .AV1:
		err = flush_av1_decoder(&s.av1_decoder)
	case:
		err = flush_h265_decoder(&s.decoder)
	}
	return map_error(err)
}

@(private)
reset_vulkan :: proc(session: ^media.Session) -> media.Error {
	s := (^State)(session.state)
	err: Error
	#partial switch session.config.codec {
	case .H264:
		err = reset_h264_decoder(&s.avc_decoder)
	case .AV1:
		err = reset_av1_decoder(&s.av1_decoder)
	case:
		err = reset_h265_decoder(&s.decoder)
	}
	return map_error(err)
}

// The frontend's next picture, written into dst; an empty dst only
// describes it (Output_Too_Small).
@(private)
receive_picture :: proc(s: ^State, codec: media.Codec, dst: []u8) -> (frame: Decoder_Frame, ready: bool, err: Error) {
	#partial switch codec {
	case .H264:
		return receive_h264_frame(&s.avc_decoder, dst)
	case .AV1:
		return receive_av1_frame(&s.av1_decoder, dst)
	case:
		return receive_h265_frame(&s.decoder, dst)
	}
}

@(private)
next_vulkan :: proc(session: ^media.Session) -> (media.Output, bool, media.Error) {
	s := (^State)(session.state)
	if session.config.operation == .Encode {
		if !s.ready && s.flushing {
			clear(&s.packet)
			if err := flush_encoder(&s.encoder, &s.packet); err != .None do return nil, false, map_error(err)
			if len(s.packet) == 0 {s.flushing = false} else {take_encoded(s)}
		}
		if !s.ready do return nil, false, .None
		return media.Encoded_Packet{size = len(s.packet), framing = .Annex_B, pts = s.packet_pts}, true, .None
	}
	f, _, err := receive_picture(s, session.config.codec, nil)
	if err == .None do return nil, false, .None
	if err != .Output_Too_Small do return nil, false, err == .Out_Of_Memory ? .Out_Of_Memory : map_error(err)
	return media.Decoded_Video {
			format = {
				width = f.width,
				height = f.height,
				coded_width = f.coded_width,
				coded_height = f.coded_height,
				crop_x = f.crop_x,
				crop_y = f.crop_y,
				bit_depth = f.bit_depth,
				storage_bits = f.storage_bits,
				chroma = .YUV420,
			},
			offsets = f.offsets,
			strides = f.strides,
			size = f.size,
			pts = f.pts,
		},
		true,
		.None
}

@(private)
take_vulkan :: proc(session: ^media.Session, dst: []u8) -> media.Error {
	s := (^State)(session.state)
	if session.config.operation == .Encode {
		copy(dst, s.packet[:])
		s.ready = false
		return .None
	}
	_, ready, err := receive_picture(s, session.config.codec, dst)
	if err == .Out_Of_Memory do return .Out_Of_Memory
	if err != .None do return map_error(err)
	return ready ? .None : .Driver_Error // next_vulkan found it ready
}

@(private)
decode_vulkan :: proc(session: ^media.Session, packet: media.Packet) -> media.Error {
	s := (^State)(session.state)
	if session.config.codec == .AV1 {
		if packet.framing != .Frame do return .Invalid_Input
		s.av1_decoder.pts, s.av1_decoder.discard = packet.pts, packet.discard
		e := decode_av1_temporal_unit(&s.av1_decoder, packet.data)
		if e == .Invalid_Argument do return .Invalid_Input
		return map_error(e)
	}
	// The picture this access unit starts takes its pts and discard. Pictures
	// wait in the frontend's output queue until received.
	if session.config.codec == .H264 {
		s.avc_decoder.pts, s.avc_decoder.discard = packet.pts, packet.discard
	} else {
		s.decoder.pts, s.decoder.discard = packet.pts, packet.discard
	}
	it := media.Nal_Iterator {
		packet = packet,
	}
	for {
		nal, done, err := media.next_nal(&it)
		if err != .None do return err
		if done do return .None
		e: Error
		if session.config.codec == .H264 {e = decode_h264_nal(&s.avc_decoder, nal)} else {e = decode_h265_nal(&s.decoder, nal)}
		if e == .Invalid_Argument do return .Invalid_Input
		if e != .None do return map_error(e)
	}
}

@(private)
close_vulkan :: proc(session: ^media.Session) {
	s := (^State)(session.state)
	destroy_encoder(&s.encoder)
	destroy_h265_decoder(&s.decoder)
	destroy_h264_decoder(&s.avc_decoder)
	destroy_av1_decoder(&s.av1_decoder)
	delete(s.input)
	delete(s.packet)
	delete(s.pts)
	free(s)
}
