package media_native

import work "deps:oplat/work"
import media ".."
import avce "../../video/h264/encoder"
import "core:slice"
import "core:testing"

@(test)
test_native_options_admit_only_relevant_encode_geometry :: proc(t: ^testing.T) {
	cfg := media.Config {
		codec      = .H264,
		operation  = .Encode,
		preference = .Native,
		width      = 128,
		height     = 128,
		bit_depth  = 8,
		qp         = 26,
	}
	for &options in ([]Options{{h264_slice_count = -1}, {h264_slice_count = 9}, {h265_tile_rows = -1}}) {
		testing.expect_value(t, probe(cfg, &options), media.Error.Invalid_Config)
	}
	// The same binding can carry settings for both video encoders and audio;
	// geometry is checked only by the corresponding encode operation.
	options := Options {
		h264_slice_count = 4,
		h265_tile_cols   = 999,
		h265_tile_rows   = 999,
	}
	h264_ok: media.Error = OICUT_NATIVE_H264 ? .None : .Unavailable
	h265_ok: media.Error = OICUT_NATIVE_H265 ? .None : .Unavailable
	testing.expect_value(t, probe(cfg, &options), h264_ok)
	cfg.codec = .H265
	for &bad in ([]Options{{h265_tile_cols = 2}, {h265_tile_cols = 3, h265_tile_rows = 2}, {h265_tile_cols = 2, h265_tile_rows = 3}}) {
		testing.expect_value(t, probe(cfg, &bad), media.Error.Invalid_Config)
	}
	options = {
		h264_slice_count = 999,
		h265_tile_cols   = 2,
		h265_tile_rows   = 2,
	}
	testing.expect_value(t, probe(cfg, &options), h265_ok)
	cfg.width, cfg.height = 8192, 8192
	options.h265_tile_cols, options.h265_tile_rows = 16, 9
	testing.expect_value(t, probe(cfg, &options), media.Error.Invalid_Config)
	options.h265_tile_rows = 8
	testing.expect_value(t, probe(cfg, &options), h265_ok)
	cfg.operation, cfg.width, cfg.height = .Decode, 0, 0
	options.h265_tile_rows = 0
	testing.expect_value(t, probe(cfg, &options), h265_ok)
	cfg = {
		codec       = .AAC,
		operation   = .Encode,
		sample_rate = 48000,
		channels    = 1,
	}
	testing.expect_value(t, probe(cfg, &options), media.Error.None)
}

// Native, deterministic planar samples. Starts can deliberately be aligned or
// unaligned, and byte strides can be even, odd or unequal between chroma planes.
@(private)
bound_native_frame :: proc(
	cfg: media.Config,
	index, storage_bits: int,
	buffers: ^[3][32768]u8,
	misaligned: bool = false,
	odd_stride: bool = false,
	unequal_chroma: bool = false,
) -> media.Video_Frame {
	f := media.Video_Frame {
		width        = cfg.width,
		height       = cfg.height,
		bit_depth    = cfg.bit_depth,
		storage_bits = storage_bits,
		chroma       = cfg.chroma,
	}
	sw, sh := media.chroma_subsampling(cfg.chroma)
	for c in 0 ..< 3 {
		if c > 0 && cfg.chroma == .Monochrome do break
		w, h := c == 0 ? cfg.width : cfg.width / sw, c == 0 ? cfg.height : cfg.height / sh
		stride := w * (storage_bits / 8) + 4
		if odd_stride do stride += 1
		if c == 2 && unequal_chroma do stride += 2
		start := int(uintptr(raw_data(buffers[c][:])) % align_of(u16))
		if misaligned do start += 1
		f.planes[c] = {buffers[c][start:start + stride * h], stride}
		for row in 0 ..< h do for col in 0 ..< w {
			value := u16((col * 13 + row * 7 + index * 11 + c * 23) & ((1 << uint(cfg.bit_depth)) - 1))
			at := start + row * stride + col * (storage_bits / 8)
			buffers[c][at] = u8(value)
			if storage_bits == 16 do buffers[c][at + 1] = u8(value >> 8)
		}
	}
	return f
}

// The H.264 lanes wait in the encoder, uncopied, until received as one
// access unit: SPS and PPS ahead of an IDR's four slices.
@(private)
take_native_lanes :: proc(t: ^testing.T, session: ^media.Session, idr: bool, output: ^Packet_Sink) {
	state := (^State)(session.state)
	testing.expect(t, len(state.pending) == 1 && raw_data(state.pending[0].lanes) == raw_data(state.avc_encoder.nal_lanes) && raw_data(state.encoded) == nil)
	start := len(output.ranges)
	take_packets(t, session, output)
	testing.expect_value(t, len(output.ranges), start + 1)
	r := output.ranges[start]
	it := media.Nal_Iterator {
		packet = {data = output.data[r.offset:][:r.length], framing = .Annex_B},
	}
	kinds: [dynamic]u8
	defer delete(kinds)
	for {
		nal, done, error := media.next_nal(&it)
		testing.expect_value(t, error, media.Error.None)
		if done || error != .None do break
		append(&kinds, nal[0] & 31)
	}
	want := idr ? []u8{7, 8, 5, 5, 5, 5} : []u8{1, 1, 1, 1}
	testing.expect(t, slice.equal(kinds[:], want))
}

@(test)
test_native_provider_pool_and_ordered_lanes_preserve_bytes :: proc(t: ^testing.T) {
	for codec in ([]media.Codec{.H264, .H265}) {
		if (codec == .H264 && !OICUT_NATIVE_H264) || (codec == .H265 && !OICUT_NATIVE_H265) do continue
		cfg := media.Config {
			codec      = codec,
			operation  = .Encode,
			preference = .Native,
			width      = 128,
			height     = 128,
			bit_depth  = 8,
			qp         = 26,
			gop_size   = 3,
		}
		pool: work.Pool
		work.pool_init(&pool, 2)
		defer work.pool_destroy(&pool)
		serial_options := Options {
			h264_slice_count = 4,
			h265_tile_cols   = 2,
			h265_tile_rows   = 2,
		}
		parallel_options := serial_options
		parallel_options.pool = &pool
		serial, parallel: media.Session
		defer media.close(&serial)
		defer media.close(&parallel)
		testing.expect_value(
			t,
			media.open(&serial, cfg, []media.Provider{provider(&serial_options)}),
			media.Error.None,
		)
		testing.expect_value(
			t,
			media.open(&parallel, cfg, []media.Provider{provider(&parallel_options)}),
			media.Error.None,
		)
		if serial.state == nil || parallel.state == nil do return
		// Scalar settings are captured at open; future provider edits cannot
		// change this session's immutable bitstream/task geometry or pool.
		parallel_options = {
			h264_slice_count = 1,
			h265_tile_cols   = 1,
			h265_tile_rows   = 1,
		}
		state := (^State)(parallel.state)
		testing.expect(t, state.pool == &pool)
		if codec == .H264 {
			testing.expect_value(t, state.avc_encoder.config.slice_count, 4)
			testing.expect_value(t, state.avc_encoder.config.checkpoint_capacity, 0)
		} else {
			testing.expect(t, state.hevc_encoder.config.pool == &pool)
			testing.expect(
				t,
				state.hevc_encoder.config.tiles_cols == 2 &&
				state.hevc_encoder.config.tiles_rows == 2,
			)
		}
		serial_output, parallel_output: Packet_Sink
		defer {delete(serial_output.data); delete(serial_output.ranges)
			delete(parallel_output.data)
			delete(parallel_output.ranges)}
		oracle: avce.Encoder_State
		oracle_output: [dynamic]u8
		defer avce.destroy_encoder(&oracle)
		if codec == .H264 {
			testing.expect_value(
				t,
				avce.init_encoder(
					&oracle,
					{
						width = cfg.width,
						height = cfg.height,
						qp = cfg.qp,
						gop_size = 3,
						slice_count = 4,
					},
				),
				avce.Error.None,
			)
		}
		defer delete(oracle_output)
		for frame_index in 0 ..< 5 {
			buffers: [3][32768]u8
			frame := bound_native_frame(cfg, frame_index, 8, &buffers)
			testing.expect_value(
				t,
				media.encode_video(&serial, frame),
				media.Error.None,
			)
			take_packets(t, &serial, &serial_output)
			if codec == .H264 {
				testing.expect_value(t, media.encode_video(&parallel, frame), media.Error.None)
				take_native_lanes(t, &parallel, frame_index % 3 == 0, &parallel_output)
				testing.expect_value(
					t,
					avce.encode_frame(
						&oracle,
						raw_data(frame.planes[0].data),
						raw_data(frame.planes[1].data),
						raw_data(frame.planes[2].data),
						frame.planes[0].stride,
						frame.planes[1].stride,
						frame_index % 3 == 0,
						&oracle_output,
					),
					avce.Error.None,
				)
				testing.expect(t, slice.equal(serial_output.data[:], oracle_output[:]))
			} else {
				testing.expect_value(t, media.encode_video(&parallel, frame), media.Error.None)
				take_packets(t, &parallel, &parallel_output)
			}
			testing.expect(t, slice.equal(serial_output.data[:], parallel_output.data[:]))
		}
		testing.expect_value(t, media.drain(&serial), media.Error.None)
		testing.expect_value(t, media.drain(&parallel), media.Error.None)
	}
}

@(test)
test_native_hevc_borrowed_u16_matches_normalized_fallback :: proc(t: ^testing.T) {
	when !OICUT_NATIVE_H265 do return
	for depth in ([]int{8, 10}) do for chroma in ([]media.Chroma{.YUV420, .YUV422, .YUV444, .Monochrome}) {
		cfg := media.Config {
			codec      = .H265,
			operation  = .Encode,
			preference = .Native,
			width      = 16,
			height     = 16,
			bit_depth  = depth,
			chroma     = chroma,
			qp         = 26,
			gop_size   = 2,
		}
		if chroma == .Monochrome do cfg.width, cfg.height = 17, 19
		direct, fallback: media.Session
		defer media.close(&direct)
		defer media.close(&fallback)
		testing.expect_value(t, media.open(&direct, cfg, []media.Provider{provider()}), media.Error.None)
		testing.expect_value(t, media.open(&fallback, cfg, []media.Provider{provider()}), media.Error.None)
		if direct.state == nil || fallback.state == nil do return
		direct_output, fallback_output: Packet_Sink
		defer {delete(direct_output.data); delete(direct_output.ranges); delete(fallback_output.data); delete(fallback_output.ranges)}
		for index in 0 ..< 3 {
			direct_bytes, fallback_bytes: [3][32768]u8
			frame := bound_native_frame(cfg, index, 16, &direct_bytes)
			fallback_frame := bound_native_frame(cfg, index, 16, &fallback_bytes, misaligned = index == 0, odd_stride = index == 1 || chroma == .Monochrome, unequal_chroma = index == 2 && chroma != .Monochrome)
			// The direct input is really aligned, not a claim inferred from its
			// pixel values. Rejected samples leave history and scratch untouched.
			testing.expect(t, uintptr(raw_data(frame.planes[0].data)) % align_of(u16) == 0)
			bad := frame
			old := [2]u8{bad.planes[0].data[0], bad.planes[0].data[1]}
			limit := u16(1) << uint(depth)
			bad.planes[0].data[0], bad.planes[0].data[1] = u8(limit), u8(limit >> 8)
			testing.expect_value(t, media.encode_video(&direct, bad), media.Error.Invalid_Input)
			testing.expect(t, !direct.failed && ((^State)(direct.state)).hevc_encoder.frame_index == index)
			bad.planes[0].data[0], bad.planes[0].data[1] = old[0], old[1]
			before := direct_bytes
			testing.expect_value(t, media.encode_video(&direct, frame), media.Error.None)
			take_packets(t, &direct, &direct_output)
			testing.expect_value(t, media.encode_video(&fallback, fallback_frame), media.Error.None)
			take_packets(t, &fallback, &fallback_output)
			testing.expect(t, direct_bytes == before)
			testing.expect(t, raw_data(((^State)(direct.state)).input) == nil)
			testing.expect(t, len(((^State)(fallback.state)).input) > 0)
			testing.expect(t, slice.equal(direct_output.data[:], fallback_output.data[:]))
		}
	}
}
