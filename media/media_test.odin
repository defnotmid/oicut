package media

import "core:testing"

@(private)
Bound_Provider_State :: struct {
	probes, opens, closes: int,
	return_busy:           bool,
}

@(test)
test_provider_binding_and_busy_retry :: proc(t: ^testing.T) {
	probe_bound :: proc(config: Config, user: rawptr) -> Error {
		if user == nil do return .Invalid_Config
		(^Bound_Provider_State)(user).probes += 1
		return .None
	}
	decode_bound :: proc(session: ^Session, packet: Packet) -> Error {
		return (^Bound_Provider_State)(session.state).return_busy ? .Busy : .None
	}
	drain_bound :: proc(session: ^Session) -> Error {
		return (^Bound_Provider_State)(session.state).return_busy ? .Busy : .None
	}
	close_bound :: proc(session: ^Session) {(^Bound_Provider_State)(session.state).closes += 1}
	nothing_ready :: proc(session: ^Session) -> (Output, bool, Error) {return nil, false, .None}
	take_nothing :: proc(session: ^Session, dst: []u8) -> Error {return .None}
	reset_bound :: proc(session: ^Session) -> Error {return .None}
	open_bound :: proc(session: ^Session, config: Config, user: rawptr) -> Error {
		(^Bound_Provider_State)(user).opens += 1
		session.state = user
		session.decode_impl, session.drain_impl, session.close_impl =
			decode_bound, drain_bound, close_bound
		session.next_impl, session.take_impl, session.reset_impl = nothing_ready, take_nothing, reset_bound
		return .None
	}
	bound: Bound_Provider_State
	providers := []Provider {
		{backend = .Vulkan, user = &bound, probe = probe_bound, open = open_bound},
	}
	cfg := default_config(.H264, .Decode)
	cfg.preference = .Require_Hardware
	session: Session
	testing.expect_value(t, open(&session, cfg, providers), Error.None)
	testing.expect(t, bound.probes == 1 && bound.opens == 1 && session.state == &bound)
	byte := [1]u8{1}
	bound.return_busy = true
	testing.expect_value(t, decode(&session, {data = byte[:], framing = .NAL}), Error.Busy)
	testing.expect(t, !session.failed && !session.busy)
	testing.expect_value(t, drain(&session), Error.Busy)
	testing.expect(t, !session.failed && !session.ended && !session.busy)
	bound.return_busy = false
	testing.expect_value(t, decode(&session, {data = byte[:], framing = .NAL}), Error.None)
	testing.expect_value(t, drain(&session), Error.None)
	testing.expect_value(t, close(&session), Error.None)
	testing.expect(t, bound.closes == 1)
}

@(test)
test_provider_cannot_admit_an_unimplemented_operation :: proc(t: ^testing.T) {
	probe_ok :: proc(config: Config, user: rawptr) -> Error {return .None}
	close_dummy :: proc(session: ^Session) {free((^u8)(session.state))}
	drain_dummy :: proc(session: ^Session) -> Error {return .None}
	open_incomplete :: proc(session: ^Session, config: Config, user: rawptr) -> Error {
		session.state = new(u8)
		session.close_impl = close_dummy
		session.drain_impl = drain_dummy
		return .None
	}
	providers := []Provider {
		{backend = .Vulkan, name = "incomplete", probe = probe_ok, open = open_incomplete},
	}
	session: Session
	config := default_config(.H265, .Decode)
	config.preference = .Require_Hardware
	testing.expect_value(t, open(&session, config, providers), Error.Invalid_Config)
	testing.expect_value(t, session.state, rawptr(nil))
	testing.expect_value(t, close(&session), Error.None)
}

@(test)
test_plane_geometry_rejects_overflow_and_short_buffers :: proc(t: ^testing.T) {
	bytes: [16]u8
	frame := Video_Frame {
		width        = 4,
		height       = 4,
		bit_depth    = 8,
		storage_bits = 8,
		chroma       = .Monochrome,
		planes       = {{bytes[:], 4}, {}, {}},
	}
	testing.expect_value(t, validate_frame(frame), Error.None)
	frame.planes[0].data = bytes[:15]
	testing.expect_value(t, validate_frame(frame), Error.Invalid_Input)
	frame.planes[0] = {bytes[:], max(int)}
	testing.expect_value(t, validate_frame(frame), Error.Invalid_Input)
	frame.width, frame.height, frame.storage_bits = max(int), 1, 16
	testing.expect_value(t, validate_frame(frame), Error.Invalid_Input)
	frame.width, frame.height, frame.chroma, frame.storage_bits = max(int), max(int), .YUV420, 8
	testing.expect_value(t, validate_frame(frame), Error.Invalid_Input)
}

@(test)
test_no_reordering_is_a_decode_assertion :: proc(t: ^testing.T) {
	decode := default_config(.H264, .Decode)
	decode.no_reordering = true
	testing.expect_value(t, validate_config(decode), Error.None)
	encode := default_config(.H264, .Encode)
	encode.width, encode.height = 64, 64
	encode.no_reordering = true
	testing.expect_value(t, validate_config(encode), Error.Invalid_Config)
}

@(test)
test_tier_ordering_and_require_hardware_rejects_system :: proc(t: ^testing.T) {
	probe_ok :: proc(config: Config, user: rawptr) -> Error {return .None}
	probe_unavail :: proc(config: Config, user: rawptr) -> Error {return .Unavailable}
	decode_ok :: proc(session: ^Session, packet: Packet) -> Error {return .None}
	drain_ok :: proc(session: ^Session) -> Error {return .None}
	nothing_ready :: proc(session: ^Session) -> (Output, bool, Error) {return nil, false, .None}
	take_nothing :: proc(session: ^Session, dst: []u8) -> Error {return .None}
	reset_ok :: proc(session: ^Session) -> Error {return .None}
	close_ok :: proc(session: ^Session) {free((^u8)(session.state))}
	open_ok :: proc(session: ^Session, config: Config, user: rawptr) -> Error {
		session.state = new(u8)
		session.decode_impl = decode_ok
		session.drain_impl = drain_ok
		session.close_impl = close_ok
		session.next_impl, session.take_impl, session.reset_impl = nothing_ready, take_nothing, reset_ok
		return .None
	}

	// Listed out of order: Native, System (AVCodec), Hardware (Vulkan).
	providers_all := []Provider {
		{backend = .Native, name = "native", probe = probe_ok, open = open_ok},
		{backend = .AVCodec, name = "avcodec", probe = probe_ok, open = open_ok},
		{backend = .Vulkan, name = "vulkan", probe = probe_ok, open = open_ok},
	}

	// Automatic selects Hardware before Native and System.
	session: Session
	cfg := default_config(.H264, .Decode)
	cfg.preference = .Automatic
	testing.expect_value(t, open(&session, cfg, providers_all), Error.None)
	testing.expect_value(t, session.backend, Backend.Vulkan)
	testing.expect_value(t, session.hardware_error, Error.None)
	testing.expect_value(t, close(&session), Error.None)

	// When Hardware is unavailable, Automatic selects Native before System.
	providers_no_hw := []Provider {
		{backend = .Native, name = "native", probe = probe_ok, open = open_ok},
		{backend = .AVCodec, name = "avcodec", probe = probe_ok, open = open_ok},
		{backend = .Vulkan, name = "vulkan", probe = probe_unavail, open = open_ok},
	}
	testing.expect_value(t, open(&session, cfg, providers_no_hw), Error.None)
	testing.expect_value(t, session.backend, Backend.Native)
	testing.expect_value(t, session.hardware_error, Error.Unavailable)
	testing.expect_value(t, close(&session), Error.None)

	// System only when Native refuses too (H.264/H.265 without OICUT_PATENTED).
	providers_system := []Provider {
		{backend = .Native, name = "native", probe = probe_unavail, open = open_ok},
		{backend = .AVCodec, name = "avcodec", probe = probe_ok, open = open_ok},
		{backend = .Vulkan, name = "vulkan", probe = probe_unavail, open = open_ok},
	}
	testing.expect_value(t, open(&session, cfg, providers_system), Error.None)
	testing.expect_value(t, session.backend, Backend.AVCodec)
	testing.expect_value(t, close(&session), Error.None)

	// Require_Hardware must not accept a software System codec.
	cfg.preference = .Require_Hardware
	testing.expect_value(t, open(&session, cfg, providers_no_hw), Error.Unavailable)

	// Native preference skips Hardware and System.
	cfg.preference = .Native
	testing.expect_value(t, open(&session, cfg, providers_all), Error.None)
	testing.expect_value(t, session.backend, Backend.Native)
	testing.expect_value(t, close(&session), Error.None)
}

// A decoder whose every packet completes one 2x2 monochrome picture, its
// pts the packet's, and whose drain completes one more.
@(private)
Fake_Decoder :: struct {
	ready:     [dynamic]i64, // pts of pictures completed, not yet received
	draining:  bool,
	nexts:     int, // next_impl calls
	fail_take: bool,
}

@(test)
test_send_receive_contract :: proc(t: ^testing.T) {
	format :: Video_Format{width = 2, height = 2, bit_depth = 8, storage_bits = 8, chroma = .Monochrome}
	probe :: proc(config: Config, user: rawptr) -> Error {return .None}
	open_fake :: proc(session: ^Session, config: Config, user: rawptr) -> Error {
		decode_fake :: proc(session: ^Session, packet: Packet) -> Error {
			if !packet.discard do append(&(^Fake_Decoder)(session.state).ready, packet.pts)
			return .None
		}
		drain_fake :: proc(session: ^Session) -> Error {
			append(&(^Fake_Decoder)(session.state).ready, -1)
			return .None
		}
		reset_fake :: proc(session: ^Session) -> Error {
			clear(&(^Fake_Decoder)(session.state).ready)
			return .None
		}
		next_fake :: proc(session: ^Session) -> (Output, bool, Error) {
			f := (^Fake_Decoder)(session.state)
			f.nexts += 1
			if len(f.ready) == 0 do return nil, false, .None
			layout := tight_layout(format, false)
			layout.pts = f.ready[0]
			return layout, true, .None
		}
		take_fake :: proc(session: ^Session, dst: []u8) -> Error {
			f := (^Fake_Decoder)(session.state)
			if f.fail_take do return .Driver_Error
			for &b, i in dst do b = u8(f.ready[0]) + u8(i)
			ordered_remove(&f.ready, 0)
			return .None
		}
		close_fake :: proc(session: ^Session) {
			f := (^Fake_Decoder)(session.state)
			delete(f.ready)
			free(f)
		}
		session.state = new(Fake_Decoder)
		session.decode_impl, session.drain_impl, session.reset_impl = decode_fake, drain_fake, reset_fake
		session.next_impl, session.take_impl, session.close_impl = next_fake, take_fake, close_fake
		return .None
	}
	providers := []Provider{{backend = .Native, name = "fake", probe = probe, open = open_fake}}
	session: Session
	testing.expect_value(t, open(&session, default_config(.H264, .Decode), providers), Error.None)
	defer close(&session)
	byte := [1]u8{1}
	testing.expect_value(t, decode(&session, {data = byte[:], framing = .NAL, pts = 10}), Error.None)
	// The ready picture refuses the next send, which takes nothing.
	testing.expect_value(t, decode(&session, {data = byte[:], framing = .NAL, pts = 20}), Error.Output_Pending)
	testing.expect_value(t, drain(&session), Error.Output_Pending)
	testing.expect(t, !session.failed && !session.ended)
	// Too small: the layout comes back and the picture stays.
	small: [3]u8
	frame, ready, err := receive_video(&session, small[:])
	testing.expect(t, !ready && err == .Output_Too_Small && frame.size == 4 && frame.pts == 10 && !session.failed)
	into: [dynamic]u8
	defer delete(into)
	frame, ready, err = receive_video(&session, &into)
	testing.expect(t, ready && err == .None && frame.pts == 10 && len(into) == 4 && into[0] == 10 && into[3] == 13)
	_, ready, err = receive_video(&session, &into)
	testing.expect(t, !ready && err == .None)
	// A discarded packet shows nothing.
	testing.expect_value(t, decode(&session, {data = byte[:], framing = .NAL, pts = 30, discard = true}), Error.None)
	_, ready, _ = receive_video(&session, &into)
	testing.expect(t, !ready)
	// After drain, receives give the rest, then none; sends are refused.
	testing.expect_value(t, decode(&session, {data = byte[:], framing = .NAL, pts = 40}), Error.None)
	frame, _, _ = receive_video(&session, &into)
	testing.expect_value(t, frame.pts, 40)
	// A cleared buffer is written up to its capacity: one look at the
	// picture, no too-small round trip.
	fake := (^Fake_Decoder)(session.state)
	clear(&into)
	testing.expect_value(t, decode(&session, {data = byte[:], framing = .NAL, pts = 45}), Error.None)
	nexts := fake.nexts
	frame, ready, err = receive_video(&session, &into)
	testing.expect(t, ready && err == .None && frame.pts == 45 && len(into) == 4 && fake.nexts == nexts + 1)
	testing.expect_value(t, drain(&session), Error.None)
	testing.expect(t, session.ended)
	testing.expect_value(t, decode(&session, {data = byte[:], framing = .NAL, pts = 50}), Error.Ended)
	frame, ready, err = receive_video(&session, &into)
	testing.expect(t, ready && err == .None && frame.pts == -1)
	_, ready, err = receive_video(&session, &into)
	testing.expect(t, !ready && err == .None)
	// Reset undoes drain and drops what was not received.
	testing.expect_value(t, decode(&session, {data = byte[:], framing = .NAL}), Error.Ended)
	testing.expect_value(t, reset(&session), Error.None)
	testing.expect_value(t, decode(&session, {data = byte[:], framing = .NAL, pts = 60}), Error.None)
	testing.expect_value(t, reset(&session), Error.None)
	_, ready, err = receive_video(&session, &into)
	testing.expect(t, !ready && err == .None && !session.ended)
	// The wrong kind of receive is refused.
	packet: [dynamic]u8
	_, _, err = receive_packet(&session, &packet)
	testing.expect_value(t, err, Error.Wrong_Operation)
	delete(packet)
	// A failed receive leaves the buffer as it was, though it grew for it.
	short := make([dynamic]u8, 1, 1)
	defer delete(short)
	testing.expect_value(t, decode(&session, {data = byte[:], framing = .NAL, pts = 70}), Error.None)
	fake.fail_take = true
	_, ready, err = receive_video(&session, &short)
	testing.expect(t, !ready && err == .Driver_Error && len(short) == 1 && session.failed)
}

@(test)
test_tight_layout_and_copy :: proc(t: ^testing.T) {
	// A 3x3 4:2:0 picture in padded planes, its chroma interleaved (NV12),
	// with alpha.
	format := Video_Format{width = 3, height = 3, bit_depth = 8, storage_bits = 8, chroma = .YUV420}
	layout := tight_layout(format, true)
	testing.expect(t, layout.offsets == {0, 9, 13} && layout.strides == {3, 2, 2} && layout.alpha_offset == 17 && layout.alpha_stride == 3 && layout.size == 26)
	luma := [3 * 4]u8{1, 2, 3, 0, 4, 5, 6, 0, 7, 8, 9, 0}
	pairs := [2 * 4]u8{11, 21, 12, 22, 13, 23, 14, 24}
	alpha := [3 * 3]u8{31, 32, 33, 34, 35, 36, 37, 38, 39}
	src := Video_Frame {
		format             = format,
		planes             = {{luma[:], 4}, {pairs[:], 4}, {}},
		chroma_interleaved = true,
		alpha              = {alpha[:], 3},
	}
	dst: [26]u8
	copy_tight(src, layout, dst[:])
	want := [26]u8{1, 2, 3, 4, 5, 6, 7, 8, 9, 11, 12, 13, 14, 21, 22, 23, 24, 31, 32, 33, 34, 35, 36, 37, 38, 39}
	testing.expect_value(t, dst, want)
}
