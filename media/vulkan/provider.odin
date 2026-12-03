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
	packet:      [dynamic]u8, // the encoder appends each packet here, cleared per call
	frame:       [dynamic]u8, // each decoded frame is written here in turn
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
	return .None
}

@(private)
encode_video_vulkan :: proc(
	session: ^media.Session,
	frame: media.Video_Frame,
	receiver: media.Receiver,
) -> media.Error {
	s := (^State)(session.state)
	clear(&s.packet)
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
	if len(s.packet) > 0 && receiver.packet != nil do receiver.packet({data = s.packet[:], framing = .Annex_B}, receiver.user)
	return .None
}

@(private)
drain_vulkan :: proc(session: ^media.Session, receiver: media.Receiver) -> media.Error {
	state := (^State)(session.state)
	if session.config.operation == .Encode {
		for {
			clear(&state.packet)
			if err := flush_encoder(&state.encoder, &state.packet); err != .None do return map_error(err)
			if len(state.packet) == 0 do return .None
			if receiver.packet != nil do receiver.packet({data = state.packet[:], framing = .Annex_B}, receiver.user)
		}
	}
	#partial switch session.config.codec {
	case .H264:
		if err := flush_h264_decoder(&state.avc_decoder); err != .None do return map_error(err)
	case .AV1:
		if err := flush_av1_decoder(&state.av1_decoder); err != .None do return map_error(err)
	case .H265:
		if err := flush_h265_decoder(&state.decoder); err != .None do return map_error(err)
	case:
		return .Unsupported
	}
	return deliver_video(state, session.config.codec, receiver)
}

// Hands every frame due to the receiver, each written into the session's
// one frame buffer (warm after the first) and lent for the callback.
@(private)
deliver_video :: proc(s: ^State, codec: media.Codec, receiver: media.Receiver) -> media.Error {
	for {
		decoded: Decoder_Frame
		ready: bool
		err: Error
		#partial switch codec {
		case .H264:
			decoded, ready, err = receive_h264_frame(&s.avc_decoder, &s.frame)
		case .AV1:
			decoded, ready, err = receive_av1_frame(&s.av1_decoder, &s.frame)
		case:
			decoded, ready, err = receive_h265_frame(&s.decoder, &s.frame)
		}
		if err != .None do return map_error(err)
		if !ready do return .None
		if receiver.video == nil do continue
		frame := media.Video_Frame {
			width        = decoded.width,
			height       = decoded.height,
			coded_width  = decoded.coded_width,
			coded_height = decoded.coded_height,
			crop_x       = decoded.crop_x,
			crop_y       = decoded.crop_y,
			bit_depth    = decoded.bit_depth,
			storage_bits = decoded.storage_bits,
			chroma       = .YUV420,
			poc          = decoded.poc,
		}
		// Tight planes; chroma of an odd size (AV1) covers the last luma row
		// and column.
		for i in 0 ..< 3 {
			rows := i == 0 ? decoded.height : (decoded.height + 1) / 2
			frame.planes[i] = {s.frame[decoded.offsets[i]:][:rows * decoded.strides[i]], decoded.strides[i]}
		}
		receiver.video(frame, receiver.user)
	}
}

@(private)
decode_vulkan :: proc(
	session: ^media.Session,
	packet: media.Packet,
	receiver: media.Receiver,
) -> media.Error {
	state := (^State)(session.state)
	if session.config.codec == .AV1 {
		if packet.framing != .Frame do return .Invalid_Input
		e := decode_av1_temporal_unit(&state.av1_decoder, packet.data)
		if e == .Invalid_Argument do return .Invalid_Input
		if e != .None do return map_error(e)
		return deliver_video(state, session.config.codec, receiver)
	}
	it := media.Nal_Iterator {
		packet = packet,
	}
	for {
		nal, done, err := media.next_nal(&it)
		if err != .None do return err
		if done do break
		e: Error
		if session.config.codec ==
		   .H264 {e = decode_h264_nal(&state.avc_decoder, nal)} else {e = decode_h265_nal(&state.decoder, nal)}
		if e == .Invalid_Argument do return .Invalid_Input
		if e != .None do return map_error(e)
		// A packet may hold several pictures: each is taken as it becomes due,
		// so the decoder never holds more than it must.
		deliver_video(state, session.config.codec, receiver) or_return
	}
	return .None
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
	delete(s.frame)
	free(s)
}
