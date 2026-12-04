package media_videotoolbox

import media ".."
import "core:fmt"

// H.264 and HEVC on Apple platforms: decoding (host output, 4:2:0; HEVC at 8
// or 10 bits) and encoding (8-bit 4:2:0, I/P, constant QP). Require_Hardware
// admits only the hardware codecs; Automatic lets VideoToolbox fall back to
// Apple's software codecs.
// Elsewhere every probe reports .Unavailable, so the provider can be listed
// unconditionally.
provider :: proc() -> media.Provider {
	return {backend = .VideoToolbox, name = "VideoToolbox", probe = probe, open = open_videotoolbox}
}

probe :: proc(config: media.Config, user: rawptr) -> media.Error {
	if err := media.validate_config(config); err != .None do return err
	if config.codec != .H264 && config.codec != .H265 || config.chroma != .YUV420 do return .Unsupported
	depth := config.bit_depth == 0 ? 8 : config.bit_depth
	if config.operation == .Encode {
		if depth != 8 || config.alpha do return .Unsupported
		return ODIN_OS == .Darwin ? .None : .Unavailable // open admits the hardware encoder
	}
	if config.codec == .H264 {
		if depth != 8 do return .Unsupported
		if config.profile_idc != 0 && config.profile_idc != 66 && config.profile_idc != 77 && config.profile_idc != 100 do return .Unsupported
	} else {
		if depth != 8 && depth != 10 do return .Unsupported
		if config.profile_idc != 0 && config.profile_idc != 1 && config.profile_idc != 2 do return .Unsupported
	}
	if config.preference == .Require_Hardware {
		return hardware_decode_supported(config.codec == .H264 ? .H264 : .HEVC) ? .None : .Unavailable
	}
	return ODIN_OS == .Darwin ? .None : .Unavailable
}

@(private)
State :: struct {
	avc:      H264_Decoder,
	hevc:     H265_Decoder,
	encoder:  Encoder,
	detail:   string,
	// The encoder's packet waiting to be received, borrowed from it until
	// the next encoder call, and the pts of the frames it still holds,
	// oldest first: packets come out in input order.
	packet:   media.Encoded_Packet,
	data:     []u8,
	ready:    bool,
	pts:      [dynamic]i64,
	flushing: bool, // after drain, each receive takes the encoder's next packet
}

@(private)
map_error :: proc(err: Error) -> media.Error {
	switch err {
	case .None:
		return .None
	case .Invalid_Argument:
		return .Invalid_Input
	case .Unsupported:
		return .Unsupported
	case .Unavailable:
		return .Unavailable
	case .Decoder_Error, .Encoder_Error:
		return .Driver_Error
	}
	return .Driver_Error
}

@(private)
open_videotoolbox :: proc(session: ^media.Session, config: media.Config, user: rawptr) -> media.Error {
	s := new(State)
	if config.operation == .Encode do return open_encoder(session, s, config)
	require_hw := config.preference == .Require_Hardware
	err := config.codec == .H264 ? init_h264_decoder(&s.avc, config.no_reordering, require_hw) : init_h265_decoder(&s.hevc, require_hw)
	if err != .None {
		free(s)
		return map_error(err)
	}
	session.state = s
	session.decode_impl = decode_videotoolbox
	session.drain_impl = drain_videotoolbox
	session.reset_impl = reset_videotoolbox
	session.next_impl = next_videotoolbox
	session.take_impl = take_videotoolbox
	session.close_impl = close_videotoolbox
	return .None
}

@(private)
report :: proc(session: ^media.Session, err: Error, status: i32, pixel_format: u32 = 0) -> media.Error {
	if err == .None do return .None
	s := (^State)(session.state)
	delete(s.detail)
	format := transmute([4]u8)u32be(pixel_format)
	if pixel_format == 0 {
		s.detail = fmt.aprintf("VideoToolbox: %v (OSStatus %d)", err, status)
	} else {
		s.detail = fmt.aprintf("VideoToolbox: %v (OSStatus %d, pixel format %s)", err, status, format)
	}
	session.error_detail = s.detail
	return map_error(err)
}

@(private)
decode_videotoolbox :: proc(session: ^media.Session, packet: media.Packet) -> media.Error {
	s := (^State)(session.state)
	// The picture this access unit starts takes its pts and discard.
	if session.config.codec == .H264 {
		s.avc.pts, s.avc.discard = packet.pts, packet.discard
	} else {
		s.hevc.pts, s.hevc.discard = packet.pts, packet.discard
	}
	it := media.Nal_Iterator {
		packet = packet,
	}
	for {
		nal, done, err := media.next_nal(&it)
		if err != .None do return err
		if done do return .None
		if session.config.codec == .H264 {
			if e := decode_h264_nal(&s.avc, nal); e != .None do return report(session, e, s.avc.pictures.session.status, s.avc.pictures.session.pixel_format)
		} else {
			if e := decode_h265_nal(&s.hevc, nal); e != .None do return report(session, e, s.hevc.pictures.session.status, s.hevc.pictures.session.pixel_format)
		}
	}
}

@(private)
drain_videotoolbox :: proc(session: ^media.Session) -> media.Error {
	s := (^State)(session.state)
	if session.config.codec == .H264 do return report(session, flush_h264_decoder(&s.avc), s.avc.pictures.session.status, s.avc.pictures.session.pixel_format)
	return report(session, flush_h265_decoder(&s.hevc), s.hevc.pictures.session.status, s.hevc.pictures.session.pixel_format)
}

@(private)
reset_videotoolbox :: proc(session: ^media.Session) -> media.Error {
	s := (^State)(session.state)
	return map_error(session.config.codec == .H264 ? reset_h264_decoder(&s.avc) : reset_h265_decoder(&s.hevc))
}

@(private)
next_videotoolbox :: proc(session: ^media.Session) -> (media.Output, bool, media.Error) {
	s := (^State)(session.state)
	if session.config.operation == .Encode {
		if !s.ready && s.flushing {
			data, keyframe, more, err := encoder_drain(&s.encoder)
			if err != .None do return nil, false, report(session, err, s.encoder.status)
			if !more {s.flushing = false} else {take_encoded(s, data, keyframe)}
		}
		if !s.ready do return nil, false, .None
		return s.packet, true, .None
	}
	p := session.config.codec == .H264 ? &s.avc.pictures : &s.hevc.pictures
	if len(p.due) == 0 do return nil, false, .None
	f := p.due[0].frame
	// The held buffer is the tight layout: Y', Cb, Cr back to back.
	layout := media.tight_layout(
		{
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
		false,
	)
	layout.pts = f.pts
	return layout, true, .None
}

@(private)
take_videotoolbox :: proc(session: ^media.Session, dst: []u8) -> media.Error {
	s := (^State)(session.state)
	if session.config.operation == .Encode {
		copy(dst, s.data)
		s.ready = false
		return .None
	}
	take_due(session.config.codec == .H264 ? &s.avc.pictures : &s.hevc.pictures, dst)
	return .None
}

@(private)
close_videotoolbox :: proc(session: ^media.Session) {
	s := (^State)(session.state)
	destroy_h264_decoder(&s.avc)
	destroy_h265_decoder(&s.hevc)
	encoder_destroy(&s.encoder)
	delete(s.detail)
	delete(s.pts)
	free(s)
}

@(private)
open_encoder :: proc(session: ^media.Session, s: ^State, config: media.Config) -> media.Error {
	gop := config.gop_size == 0 ? 15 : config.gop_size
	err := encoder_create(&s.encoder, {codec = config.codec == .H264 ? .H264 : .HEVC, width = config.width, height = config.height, qp = int(clamp(config.qp, 1, 51)), keyframe_interval = gop, require_hardware = config.preference == .Require_Hardware})
	session.state = s
	session.video_impl = encode_videotoolbox
	session.close_impl = close_videotoolbox
	session.drain_impl = drain_encoder
	session.next_impl = next_videotoolbox
	session.take_impl = take_videotoolbox
	if err != .None do return report(session, err, s.encoder.status)
	return .None
}

// A packet the encoder gave, borrowed until its next call, waits with its
// frame's pts.
@(private)
take_encoded :: proc(s: ^State, data: []u8, keyframe: bool) {
	if len(data) == 0 do return
	pts: i64
	if len(s.pts) > 0 {
		pts = s.pts[0]
		ordered_remove(&s.pts, 0)
	}
	s.data, s.ready = data, true
	s.packet = {size = len(data), framing = .Annex_B, keyframe = keyframe, pts = pts}
}

// The encoder gives the frames it still holds one packet a call: receives
// take them.
@(private)
drain_encoder :: proc(session: ^media.Session) -> media.Error {
	(^State)(session.state).flushing = true
	return .None
}

@(private)
encode_videotoolbox :: proc(session: ^media.Session, frame: media.Video_Frame) -> media.Error {
	s := (^State)(session.state)
	if frame.storage_bits != 8 do return .Unsupported
	chroma := Encoder_Chroma {
		planes      = {frame.planes[1].data, frame.planes[2].data},
		strides     = {frame.planes[1].stride, frame.planes[2].stride},
		interleaved = frame.chroma_interleaved,
	}
	packet, keyframe, err := encoder_encode(&s.encoder, frame.planes[0].data, frame.planes[0].stride, chroma)
	if err != .None do return report(session, err, s.encoder.status)
	append(&s.pts, frame.pts)
	take_encoded(s, packet, keyframe)
	return .None
}
