package media_native

import media ".."
import av1e "../../video/av1/encoder"
import "core:math"
import "core:mem"
import "core:slice"
import "core:testing"

Packet_Range :: struct {
	offset, length: int,
}
Packet_Sink :: struct {
	data:   [dynamic]u8,
	ranges: [dynamic]Packet_Range,
}
Video_Sink :: struct {
	t:      ^testing.T,
	config: media.Config,
	frames: int,
	bytes:  [dynamic]u8,
	frame:  [dynamic]u8, // the last received
	pts:    [dynamic]i64,
}
Audio_Sink :: struct {
	frames:  int,
	samples: [dynamic]f32,
}

// Receives every ready packet (VP9's alpha packet left out).
take_packets :: proc(t: ^testing.T, session: ^media.Session, s: ^Packet_Sink) {
	buffer: [dynamic]u8
	defer delete(buffer)
	for {
		packet, ready, err := media.receive_packet(session, &buffer)
		testing.expect_value(t, err, media.Error.None)
		if !ready || err != .None do return
		append(&s.ranges, Packet_Range{len(s.data), packet.size})
		append(&s.data, ..buffer[:packet.size])
	}
}

// Receives every ready picture, checking its format, and appends its samples
// (the tight layout is the visible rows of each plane in turn).
take_video :: proc(s: ^Video_Sink, session: ^media.Session) {
	for {
		frame, ready, err := media.receive_video(session, &s.frame)
		testing.expect_value(s.t, err, media.Error.None)
		if !ready || err != .None do return
		testing.expect_value(s.t, frame.width, s.config.width)
		testing.expect_value(s.t, frame.height, s.config.height)
		testing.expect_value(s.t, frame.chroma, s.config.chroma)
		testing.expect_value(s.t, frame.bit_depth, s.config.bit_depth)
		testing.expect_value(s.t, len(s.frame), frame.size)
		append(&s.pts, frame.pts)
		append(&s.bytes, ..s.frame[:])
		s.frames += 1
	}
}

take_audio :: proc(t: ^testing.T, session: ^media.Session, s: ^Audio_Sink) {
	buffer: [dynamic]f32
	defer delete(buffer)
	for {
		_, ready, err := media.receive_audio(session, &buffer)
		testing.expect_value(t, err, media.Error.None)
		if !ready || err != .None do return
		append(&s.samples, ..buffer[:])
		s.frames += 1
	}
}

delete_video_sink :: proc(s: ^Video_Sink) {
	delete(s.bytes)
	delete(s.frame)
	delete(s.pts)
}

test_video_input :: proc(
	config: media.Config,
	index: int,
	buffers: ^[3][1024]u8,
) -> media.Video_Frame {
	f := media.Video_Frame {
		width        = config.width,
		height       = config.height,
		bit_depth    = config.bit_depth,
		storage_bits = config.bit_depth == 8 ? 8 : 16,
		chroma       = config.chroma,
	}
	sw, sh := media.chroma_subsampling(config.chroma)
	for c in 0 ..< 3 {
		if c > 0 && config.chroma == .Monochrome do break
		w := c == 0 ? config.width : config.width / sw
		h := c == 0 ? config.height : config.height / sh
		stride := w * (f.storage_bits / 8) + 4
		f.planes[c] = {buffers[c][:stride * h], stride}
		for y in 0 ..< h do for x in 0 ..< w {
			value := u16((x * 13 + y * 7 + index * 11 + c * 23) & ((1 << uint(config.bit_depth)) - 1))
			at := y * stride + x * (f.storage_bits / 8)
			buffers[c][at] = u8(value)
			if f.storage_bits == 16 do buffers[c][at + 1] = u8(value >> 8)
		}
	}
	return f
}

// Compare public decoded planes to the native encoder's independent
// reconstruction, including padding removal and HEVC's u16 storage at 8-bit.
append_reconstruction :: proc(session: ^media.Session, out: ^[dynamic]u8) {
	s := (^State)(session.state)
	cfg := session.config
	sw, sh := media.chroma_subsampling(cfg.chroma)
	for c in 0 ..< 3 {
		if c > 0 && cfg.chroma == .Monochrome do break
		w := c == 0 ? cfg.width : cfg.width / sw
		h := c == 0 ? cfg.height : cfg.height / sh
		if s.avc_encoder != nil {
			b := s.avc_encoder.curr.buf
			p := c == 0 ? b.y : (c == 1 ? b.u : b.v)
			stride := c == 0 ? b.y_stride : b.uv_stride
			for y in 0 ..< h do append(out, ..p[y * stride:y * stride + w])
		} else if s.av1_encoder != nil {
			if cfg.bit_depth == 8 {
				rec, rs := av1e.reconstruction(s.av1_encoder)
				for y in 0 ..< h do append(out, ..rec[c][y * rs[c]:][:w])
			} else {
				rec, rs := av1e.reconstruction16(s.av1_encoder)
				for y in 0 ..< h do for x in 0 ..< w {
					v := rec[c][y * rs[c] + x]
					append(out, u8(v), u8(v >> 8))
				}
			}
		} else {
			// Decoded HEVC uses one byte per sample for 8-bit pictures, two
			// little-endian bytes otherwise.
			r := s.hevc_encoder.rec
			p := c == 0 ? r.y : (c == 1 ? r.u : r.v)
			for y in 0 ..< h do for x in 0 ..< w {
				value := p.data[p.offset + y * p.stride + x]
				append(out, u8(value))
				if cfg.bit_depth > 8 do append(out, u8(value >> 8))
			}
		}
	}
}

@(test)
test_video_round_trip_matches_reconstruction :: proc(t: ^testing.T) {
	configs := []media.Config {
		{
			codec = .H264,
			operation = .Encode,
			width = 16,
			height = 16,
			bit_depth = 8,
			qp = 26,
			gop_size = 3,
		},
		{codec = .H265, operation = .Encode, width = 16, height = 16, bit_depth = 8, qp = 26},
		{
			codec = .H265,
			operation = .Encode,
			width = 16,
			height = 16,
			bit_depth = 8,
			qp = 26,
			gop_size = 3,
		},
		{
			codec = .H265,
			operation = .Encode,
			width = 16,
			height = 16,
			bit_depth = 10,
			qp = 26,
			gop_size = 4,
		},
		{
			codec = .H265,
			operation = .Encode,
			width = 16,
			height = 16,
			bit_depth = 10,
			chroma = .YUV444,
			qp = 26,
		},
		{
			codec = .H265,
			operation = .Encode,
			width = 17,
			height = 19,
			bit_depth = 10,
			chroma = .Monochrome,
			qp = 26,
		},
		{
			codec = .AV1,
			operation = .Encode,
			width = 16,
			height = 16,
			bit_depth = 8,
			qp = 26,
			gop_size = 3,
		},
		{
			codec = .AV1,
			operation = .Encode,
			width = 16,
			height = 16,
			bit_depth = 10,
			qp = 26,
			gop_size = 4,
		},
		{
			codec = .AV1,
			operation = .Encode,
			width = 16,
			height = 16,
			bit_depth = 10,
			chroma = .YUV444,
			qp = 26,
		},
		{
			codec = .AV1,
			operation = .Encode,
			width = 17,
			height = 19,
			bit_depth = 12,
			chroma = .Monochrome,
			qp = 26,
		},
	}
	for config in configs {
		cfg := config
		cfg.preference = .Native
		packets: Packet_Sink
		reconstructed: [dynamic]u8
		defer {delete(packets.data); delete(packets.ranges); delete(reconstructed)}
		encoder: media.Session
		enabled := cfg.codec == .AV1 || (cfg.codec == .H264 && OICUT_NATIVE_H264) || (cfg.codec == .H265 && OICUT_NATIVE_H265)
		testing.expect_value(
			t,
			media.open(&encoder, cfg, []media.Provider{provider()}),
			enabled ? media.Error.None : media.Error.Unavailable,
		)
		if !enabled do continue
		if encoder.state == nil do continue
		for i in 0 ..< 12 {
			buffers: [3][1024]u8
			frame := test_video_input(cfg, i, &buffers)
			testing.expect_value(t, media.encode_video(&encoder, frame), media.Error.None)
			take_packets(t, &encoder, &packets)
			append_reconstruction(&encoder, &reconstructed)
		}
		testing.expect_value(t, media.drain(&encoder), media.Error.None)
		take_packets(t, &encoder, &packets)
		bytes, calls := len(packets.data), len(packets.ranges)
		testing.expect_value(t, media.drain(&encoder), media.Error.None)
		take_packets(t, &encoder, &packets)
		testing.expect_value(t, len(packets.data), bytes)
		testing.expect_value(t, len(packets.ranges), calls)
		testing.expect_value(t, media.close(&encoder), media.Error.None)

		cfg.operation = .Decode
		decoder: media.Session
		testing.expect_value(
			t,
			media.open(&decoder, cfg, []media.Provider{provider()}),
			media.Error.None,
		)
		decoded := Video_Sink {
			t      = t,
			config = cfg,
		}
		defer delete_video_sink(&decoded)
		framing := cfg.codec == .AV1 ? media.Framing.Frame : media.Framing.Annex_B
		for r, i in packets.ranges {
			packet := media.Packet{data = packets.data[r.offset:][:r.length], framing = framing, pts = i64(100 + i)}
			testing.expect_value(t, media.decode(&decoder, packet), media.Error.None)
			take_video(&decoded, &decoder)
		}
		testing.expect_value(t, media.drain(&decoder), media.Error.None)
		take_video(&decoded, &decoder)
		testing.expect_value(t, decoded.frames, 12)
		testing.expect(t, slice.equal(decoded.bytes[:], reconstructed[:]))
		// One packet a frame, none reordered: each frame has its packet's pts.
		for pts, i in decoded.pts do testing.expect_value(t, pts, i64(100 + i))
		testing.expect_value(t, media.drain(&decoder), media.Error.None)
		take_video(&decoded, &decoder)
		testing.expect_value(t, decoded.frames, 12)
		testing.expect_value(t, media.close(&decoder), media.Error.None)
		testing.expect_value(t, media.close(&decoder), media.Error.None)
	}
}

@(test)
test_aac_round_trip_and_drain_once :: proc(t: ^testing.T) {
	for channels in 1 ..= 2 {
		cfg := media.Config {
			codec       = .AAC,
			operation   = .Encode,
			preference  = .Native,
			sample_rate = 48000,
			channels    = channels,
			bit_rate    = 64000 * channels,
		}
		encoder: media.Session
		testing.expect_value(
			t,
			media.open(&encoder, cfg, []media.Provider{provider()}),
			media.Error.None,
		)
		packets: Packet_Sink
		defer {delete(packets.data); delete(packets.ranges)}
		input: [5 * 2048]f32
		for &v, i in input[:5 * 1024 * channels] do v = f32(0.4 * math.sin(2 * math.PI * f64(997 + 320 * (i % channels)) * f64(i / channels) / 48000))
		for i in 0 ..< 5 {
			testing.expect_value(
				t,
				media.encode_audio(
					&encoder,
					{
						samples = input[i * 1024 * channels:(i + 1) * 1024 * channels],
						sample_rate = 48000,
						channels = channels,
						samples_per_channel = 1024,
					},
				),
				media.Error.None,
			)
			take_packets(t, &encoder, &packets)
		}
		testing.expect_value(t, media.drain(&encoder), media.Error.None)
		take_packets(t, &encoder, &packets)
		testing.expect_value(t, len(packets.ranges), 6)
		testing.expect_value(t, media.drain(&encoder), media.Error.None)
		take_packets(t, &encoder, &packets)
		testing.expect_value(t, len(packets.ranges), 6)
		testing.expect_value(t, media.close(&encoder), media.Error.None)
		cfg.operation = .Decode
		decoder: media.Session
		testing.expect_value(
			t,
			media.open(&decoder, cfg, []media.Provider{provider()}),
			media.Error.None,
		)
		decoded: Audio_Sink
		defer delete(decoded.samples)
		for r in packets.ranges {
			testing.expect_value(t, media.decode(&decoder, {data = packets.data[r.offset:][:r.length], framing = .ADTS}), media.Error.None)
			take_audio(t, &decoder, &decoded)
		}
		testing.expect_value(t, media.drain(&decoder), media.Error.None)
		take_audio(t, &decoder, &decoded)
		testing.expect_value(t, decoded.frames, 6)
		power, error: f64
		for v, i in input[:5 * 1024 * channels] {
			delta := f64(v - decoded.samples[1024 * channels + i])
			power += f64(v) * f64(v)
			error += delta * delta
		}
		testing.expect(t, error / power < 0.002)
		testing.expect_value(t, media.close(&decoder), media.Error.None)
	}
}

unavailable_probe :: proc(config: media.Config, user: rawptr) -> media.Error {return .Unavailable}
unavailable_open :: proc(
	session: ^media.Session,
	config: media.Config,
	user: rawptr,
) -> media.Error {return .Unavailable}
unsupported_probe :: proc(config: media.Config, user: rawptr) -> media.Error {return .Unsupported}
must_not_probe :: proc(config: media.Config, user: rawptr) -> media.Error {panic(
		"Native preference probed hardware",
	)}

@(test)
test_selection_fallback_and_owned_allocator :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	providers := []media.Provider {
		provider(),
		{
			backend = .Vulkan,
			name = "unavailable hardware",
			probe = unavailable_probe,
			open = unavailable_open,
		},
	}
	cfg := media.default_config(OICUT_NATIVE_H265 ? .H265 : .VP9, .Decode)
	session: media.Session
	cfg.preference = .Require_Hardware
	testing.expect_value(
		t,
		media.open(&session, cfg, providers, mem.tracking_allocator(&track)),
		media.Error.Unavailable,
	)
	testing.expect_value(t, session.state, rawptr(nil))
	cfg.preference = .Automatic
	providers[1].probe = unsupported_probe
	testing.expect_value(
		t,
		media.open(&session, cfg, providers, mem.tracking_allocator(&track)),
		media.Error.None,
	)
	testing.expect_value(t, session.backend, media.Backend.Native)
	testing.expect_value(t, session.hardware_error, media.Error.Unsupported)
	testing.expect(t, track.current_memory_allocated > 0)
	testing.expect_value(t, media.close(&session), media.Error.None)
	testing.expect_value(t, track.current_memory_allocated, i64(0))
	cfg.preference = .Native
	providers[1].probe = must_not_probe
	testing.expect_value(
		t,
		media.open(&session, cfg, providers, mem.tracking_allocator(&track)),
		media.Error.None,
	)
	testing.expect_value(t, session.backend, media.Backend.Native)
	testing.expect_value(t, media.close(&session), media.Error.None)
	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
test_streaming_decode_is_bounded_and_malformed_input_stops :: proc(t: ^testing.T) {
	for codec in ([]media.Codec{.H264, .H265}) {
		if (codec == .H264 && !OICUT_NATIVE_H264) || (codec == .H265 && !OICUT_NATIVE_H265) do continue
		cfg := media.default_config(codec, .Encode)
		cfg.preference, cfg.width, cfg.height = .Native, 16, 16
		encoder: media.Session
		testing.expect_value(
			t,
			media.open(&encoder, cfg, []media.Provider{provider()}),
			media.Error.None,
		)
		packets: Packet_Sink
		defer {delete(packets.data); delete(packets.ranges)}
		for i in 0 ..< 96 {
			buffers: [3][1024]u8
			testing.expect_value(
				t,
				media.encode_video(&encoder, test_video_input(cfg, i, &buffers)),
				media.Error.None,
			)
			take_packets(t, &encoder, &packets)
		}
		testing.expect_value(t, media.drain(&encoder), media.Error.None)
		take_packets(t, &encoder, &packets)
		testing.expect_value(t, media.close(&encoder), media.Error.None)
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		cfg.operation = .Decode
		decoder: media.Session
		testing.expect_value(
			t,
			media.open(
				&decoder,
				cfg,
				[]media.Provider{provider()},
				mem.tracking_allocator(&track),
			),
			media.Error.None,
		)
		frames := 0
		warm_peak: i64
		frame: [dynamic]u8
		for r, i in packets.ranges {
			testing.expect_value(
				t,
				media.decode(&decoder, {data = packets.data[r.offset:][:r.length], framing = .Annex_B}),
				media.Error.None,
			)
			for {_, ready, _ := media.receive_video(&decoder, &frame); if !ready do break; frames += 1}
			if i < 32 {warm_peak = max(warm_peak, track.current_memory_allocated)} else {
				testing.expect(t, track.current_memory_allocated <= warm_peak + 32 * 1024)
			}
		}
		testing.expect_value(t, media.drain(&decoder), media.Error.None)
		for {_, ready, _ := media.receive_video(&decoder, &frame); if !ready do break; frames += 1}
		testing.expect_value(t, frames, 96)
		testing.expect_value(t, media.close(&decoder), media.Error.None)
		delete(frame) // the context allocator's, not the tracked session's
		testing.expect_value(t, track.current_memory_allocated, i64(0))

		testing.expect_value(
			t,
			media.open(
				&decoder,
				cfg,
				[]media.Provider{provider()},
				mem.tracking_allocator(&track),
			),
			media.Error.None,
		)
		bad := []u8{0xFF, 0}
		testing.expect_value(
			t,
			media.decode(&decoder, {data = bad, framing = .NAL}),
			media.Error.Invalid_Input,
		)
		testing.expect_value(
			t,
			media.decode(&decoder, {data = packets.data[:], framing = .Annex_B}),
			media.Error.Failed,
		)
		testing.expect_value(t, media.drain(&decoder), media.Error.Failed)
		testing.expect_value(t, media.close(&decoder), media.Error.None)
		testing.expect_value(t, track.current_memory_allocated, i64(0))
	}
	// Audio uses the same fail-stop contract after a malformed ADTS packet.
	audio: media.Session
	testing.expect_value(
		t,
		media.open(
			&audio,
			{
				codec = .AAC,
				operation = .Decode,
				preference = .Native,
				sample_rate = 48000,
				channels = 1,
			},
			[]media.Provider{provider()},
		),
		media.Error.None,
	)
	testing.expect_value(
		t,
		media.decode(&audio, {data = []u8{0xFF, 0xF1}, framing = .ADTS}),
		media.Error.Invalid_Input,
	)
	testing.expect_value(
		t,
		media.decode(&audio, {data = []u8{0xFF, 0xF1}, framing = .ADTS}),
		media.Error.Failed,
	)
	testing.expect_value(t, media.drain(&audio), media.Error.Failed)
	testing.expect_value(t, media.close(&audio), media.Error.None)
}

@(test)
test_a_ready_packet_refuses_the_next_frame :: proc(t: ^testing.T) {
	session: media.Session
	cfg := media.default_config(.AAC, .Encode)
	cfg.preference, cfg.sample_rate, cfg.channels = .Native, 48000, 1
	testing.expect_value(t, media.open(&session, cfg, []media.Provider{provider()}), media.Error.None)
	defer media.close(&session)
	input: [1024]f32
	frame := media.Audio_Frame{samples = input[:], sample_rate = 48000, channels = 1, samples_per_channel = 1024}
	// AAC's first frame is all delay: nothing is ready until the second.
	testing.expect_value(t, media.encode_audio(&session, frame), media.Error.None)
	testing.expect_value(t, media.encode_audio(&session, frame), media.Error.None)
	testing.expect_value(t, media.encode_audio(&session, frame), media.Error.Output_Pending)
	testing.expect_value(t, media.drain(&session), media.Error.Output_Pending)
	testing.expect(t, !session.failed && !session.ended)
	small: [1]u8
	packet, ready, err := media.receive_packet(&session, small[:])
	testing.expect(t, !ready && err == .Output_Too_Small && packet.size > 1 && packet.sample_index == -1024)
	out: [dynamic]u8
	defer delete(out)
	packet, ready, err = media.receive_packet(&session, &out)
	testing.expect(t, ready && err == .None && len(out) == packet.size && packet.duration_samples == 1024)
	testing.expect_value(t, media.encode_audio(&session, frame), media.Error.None)
	// The flush gives its packets one receive at a time.
	testing.expect_value(t, media.drain(&session), media.Error.Output_Pending)
	_, ready, _ = media.receive_packet(&session, &out)
	testing.expect(t, ready)
	testing.expect_value(t, media.drain(&session), media.Error.None)
	flushed := 0
	for {
		_, ready, err = media.receive_packet(&session, &out)
		testing.expect_value(t, err, media.Error.None)
		if !ready do break
		flushed += 1
	}
	testing.expect(t, flushed >= 1)
	testing.expect_value(t, media.encode_audio(&session, frame), media.Error.Ended)
}

// A seek: packets before the target decode with discard, showing nothing;
// reset drops the stream, and decoding restarts at a keyframe.
@(test)
test_discard_and_reset_seek :: proc(t: ^testing.T) {
	codecs := []media.Codec{.H264, .H265, .AV1, .VP9}
	for codec in codecs {
		if (codec == .H264 && !OICUT_NATIVE_H264) || (codec == .H265 && !OICUT_NATIVE_H265) do continue
		cfg := media.default_config(codec, .Encode)
		cfg.preference, cfg.width, cfg.height, cfg.gop_size = .Native, 16, 16, 5
		encoder: media.Session
		testing.expect_value(t, media.open(&encoder, cfg, []media.Provider{provider()}), media.Error.None)
		packets: Packet_Sink
		defer {delete(packets.data); delete(packets.ranges)}
		for i in 0 ..< 15 {
			buffers: [3][1024]u8
			testing.expect_value(t, media.encode_video(&encoder, test_video_input(cfg, i, &buffers)), media.Error.None)
			take_packets(t, &encoder, &packets)
		}
		testing.expect_value(t, media.drain(&encoder), media.Error.None)
		take_packets(t, &encoder, &packets)
		testing.expect_value(t, media.close(&encoder), media.Error.None)
		testing.expect_value(t, len(packets.ranges), 15)

		cfg.operation = .Decode
		decoder: media.Session
		testing.expect_value(t, media.open(&decoder, cfg, []media.Provider{provider()}), media.Error.None)
		framing := codec == .H264 || codec == .H265 ? media.Framing.Annex_B : media.Framing.Frame
		send :: proc(t: ^testing.T, s: ^media.Session, sink: ^Video_Sink, packets: ^Packet_Sink, i: int, framing: media.Framing, discard: bool) {
			r := packets.ranges[i]
			packet := media.Packet{data = packets.data[r.offset:][:r.length], framing = framing, pts = i64(i), discard = discard}
			testing.expect_value(t, media.decode(s, packet), media.Error.None)
			take_video(sink, s)
		}
		// Whole stream, for the reference pictures.
		full := Video_Sink{t = t, config = cfg}
		defer delete_video_sink(&full)
		for i in 0 ..< 15 do send(t, &decoder, &full, &packets, i, framing, false)
		testing.expect_value(t, media.drain(&decoder), media.Error.None)
		take_video(&full, &decoder)
		testing.expect_value(t, full.frames, 15)
		size := len(full.bytes) / 15
		// Seek to 7: from keyframe 5, with 5 and 6 discarded, after a reset
		// that also undoes the drain.
		testing.expect_value(t, media.reset(&decoder), media.Error.None)
		seek := Video_Sink{t = t, config = cfg}
		defer delete_video_sink(&seek)
		for i in 5 ..< 15 do send(t, &decoder, &seek, &packets, i, framing, i < 7)
		testing.expect_value(t, media.drain(&decoder), media.Error.None)
		take_video(&seek, &decoder)
		testing.expect_value(t, seek.frames, 8)
		for pts, i in seek.pts do testing.expect_value(t, pts, i64(7 + i))
		testing.expect(t, slice.equal(seek.bytes[:], full.bytes[7 * size:]))
		// A reset mid-stream drops pictures not yet received.
		testing.expect_value(t, media.reset(&decoder), media.Error.None)
		dropped := Video_Sink{t = t, config = cfg}
		defer delete_video_sink(&dropped)
		r := packets.ranges[10]
		testing.expect_value(t, media.decode(&decoder, {data = packets.data[r.offset:][:r.length], framing = framing}), media.Error.None)
		testing.expect_value(t, media.reset(&decoder), media.Error.None)
		take_video(&dropped, &decoder)
		testing.expect_value(t, dropped.frames, 0)
		send(t, &decoder, &dropped, &packets, 10, framing, false)
		testing.expect_value(t, media.drain(&decoder), media.Error.None)
		take_video(&dropped, &decoder)
		testing.expect_value(t, dropped.frames, 1)
		testing.expect(t, slice.equal(dropped.bytes[:], full.bytes[10 * size:][:size]))
		testing.expect_value(t, media.close(&decoder), media.Error.None)
	}
}
