package vp9_encoder

import work "deps:oplat/work"
import "core:testing"
import "core:fmt"
import "core:mem"
import vp9 ".."
import decoder "../decoder"

@(test)
roundtrip :: proc(t: ^testing.T) {
	for size in ([][2]int{{1,1}, {7,5}, {8,8}, {17,19}, {64,64}, {65,67}, {257,73}, {513,65}}) {
		for q in ([]int{0,1,4,32,100,200,255}) {
			for block_log2 in 3 ..= 6 do if !roundtrip_case(t, size, q, block_log2) do return
		}
	}
}

@(private = "file")
roundtrip_case :: proc(t: ^testing.T, size: [2]int, q, block_log2: int) -> bool {
	e: Encoder
	if !testing.expect_value(t, init_encoder(&e, {width = size[0], height = size[1], base_q_idx = q, keyframe_interval = 3, block_log2 = block_log2, tile_cols_log2 = 2}), .None) do return false
	defer destroy_encoder(&e)
	d: decoder.Decoder
	decoder.init_decoder(&d)
	defer decoder.destroy_decoder(&d)
	input: [3][]u8
	strides: [3]int
	for p in 0 ..< 3 {
		shift := p > 0 ? uint(1) : 0
		strides[p] = (size[0] + int(shift)) >> shift
		input[p] = make([]u8, strides[p] * ((size[1] + int(shift)) >> shift))
	}
	defer for v in input do delete(v)
	for f in 0 ..< 5 {
		for p in 0 ..< 3 do for &v, i in input[p] do v = u8((i * 17 + i / strides[p] * 23 + f * 19 + p * 31) & 255)
		// On four lanes, as the lanes of a lane program make the calls.
		packet, key, err := encode_on(4, &e, input, strides)
		if !testing.expect_value(t, err, .None) || !testing.expect_value(t, key, f % 3 == 0) do return false
		pic, shown, de := decode_on(4, &d, packet)
		if !testing.expect_value(t, de, .None) || !testing.expect(t, shown) do return false
		rec, rs := reconstruction(&e)
		for p in 0 ..< 3 {
			shift := p > 0 ? uint(1) : 0
			h := (size[1] + int(shift)) >> shift
			for y in 0 ..< h do for x in 0 ..< strides[p] {
				case_name := fmt.tprintf("size=%v q=%d block_log2=%d frame=%d plane=%d xy=%d,%d", size, q, block_log2, f, p, x, y)
				if rec[p][y * rs[p] + x] != pic.planes8[p][y * pic.strides[p] + x] {testing.expect(t, false, case_name); return false}
				if q == 0 && rec[p][y * rs[p] + x] != input[p][y * strides[p] + x] {testing.expect(t, false, case_name); return false}
			}
		}
	}
	return true
}

@(test)
segmentation_and_delta_q_roundtrip :: proc(t: ^testing.T) {
	e: Encoder
	cfg := Encoder_Config{
		width = 65, height = 49, base_q_idx = 80,
		delta_q_y_dc = -5, delta_q_uv_dc = -8, delta_q_uv_ac = 6,
		keyframe_interval = 4, block_log2 = 5,
	}
	if !testing.expect_value(t, init_encoder(&e, cfg), .None) do return
	defer destroy_encoder(&e)
	e.segmentation.enabled = true
	e.segmentation.update_map = true
	e.segmentation.temporal_update = true
	e.segmentation.feature_enabled[1][vp9.SEG_LVL_ALT_Q] = true
	e.segmentation.feature_data[1][vp9.SEG_LVL_ALT_Q] = -20
	e.segmentation.feature_enabled[2][vp9.SEG_LVL_ALT_L] = true
	e.segmentation.feature_data[2][vp9.SEG_LVL_ALT_L] = 8
	e.segmentation.feature_enabled[3][vp9.SEG_LVL_SKIP] = true
	e.segmentation.feature_enabled[4][vp9.SEG_LVL_REF_FRAME] = true
	e.segmentation.feature_data[4][vp9.SEG_LVL_REF_FRAME] = vp9.INTRA_FRAME
	e.segmentation.feature_enabled[5][vp9.SEG_LVL_REF_FRAME] = true
	e.segmentation.feature_data[5][vp9.SEG_LVL_REF_FRAME] = vp9.LAST_FRAME

	d: decoder.Decoder
	decoder.init_decoder(&d)
	defer decoder.destroy_decoder(&d)
	input: [3][]u8
	strides := [3]int{65, 33, 33}
	for p in 0 ..< 3 do input[p] = make([]u8, strides[p] * (p == 0 ? 49 : 25))
	defer for v in input do delete(v)
	for f in 0 ..< 6 {
		e.segmentation.update_map = f != 2
		for &sid, idx in e.segment_ids do sid = u8((idx + f) % 6)
		for p in 0 ..< 3 do for &v, i in input[p] do v = u8((i * 19 + f * 23 + p * 37) & 255)
		packet, _, err := encode_frame(&e, input, strides)
		if !testing.expect_value(t, err, .None) do return
		pic, shown, de := decoder.decode_packet(&d, packet)
		if !testing.expect_value(t, de, .None) || !testing.expect(t, shown) do return
		rec, rs := reconstruction(&e)
		for p in 0 ..< 3 {
			h := p == 0 ? 49 : 25
			for y in 0 ..< h do for x in 0 ..< strides[p] {
				if rec[p][y * rs[p] + x] != pic.planes8[p][y * pic.strides[p] + x] {
					testing.expect(t, false, fmt.tprintf("seg frame=%d plane=%d xy=%d,%d", f, p, x, y))
					return
				}
			}
		}
	}
}

@(test)
altref_and_contexts_roundtrip :: proc(t: ^testing.T) {
	e: Encoder
	if !testing.expect_value(t, init_encoder(&e, {width = 64, height = 48, base_q_idx = 60, keyframe_interval = 8, block_log2 = 5}), .None) do return
	defer destroy_encoder(&e)
	d: decoder.Decoder
	decoder.init_decoder(&d)
	defer decoder.destroy_decoder(&d)
	input, arf_input: [3][]u8
	strides := [3]int{64, 32, 32}
	for p in 0 ..< 3 {
		h := p == 0 ? 48 : 24
		input[p] = make([]u8, strides[p] * h)
		arf_input[p] = make([]u8, strides[p] * h)
		for &v, i in arf_input[p] do v = u8((i * 29 + p * 43 + 99) & 255)
	}
	defer for p in 0 ..< 3 {delete(input[p]); delete(arf_input[p])}

	// 1. Keyframe (frame 0).
	for p in 0 ..< 3 do for &v, i in input[p] do v = u8((i * 17 + p * 31) & 255)
	pkt0, key0, err0 := encode_frame(&e, input, strides)
	if !testing.expect_value(t, err0, .None) || !testing.expect(t, key0) do return
	_, shown0, de0 := decoder.decode_packet(&d, pkt0)
	if !testing.expect_value(t, de0, .None) || !testing.expect(t, shown0) do return

	// 2. Unshown altref frame into slot 2 on context 2.
	e.frame_context_idx = 2
	pkt_arf, err_arf := encode_altref_frame(&e, arf_input, strides)
	if !testing.expect_value(t, err_arf, .None) do return
	_, shown_arf, de_arf := decoder.decode_packet(&d, pkt_arf)
	if !testing.expect_value(t, de_arf, .None) || !testing.expect(t, !shown_arf) do return

	// 3. Shown inter frames cycling contexts 0..3 and predicting from LAST/GOLDEN/ALTREF.
	for f in 1 ..= 3 {
		e.frame_context_idx = f & 3
		for p in 0 ..< 3 do for &v, i in input[p] do v = f == 2 ? arf_input[p][i] : u8((int(arf_input[p][i]) + f * 7) & 255)
		pkt, key, err := encode_frame(&e, input, strides)
		if !testing.expect_value(t, err, .None) || !testing.expect(t, !key) do return
		pic, shown, de := decoder.decode_packet(&d, pkt)
		if !testing.expect_value(t, de, .None) || !testing.expect(t, shown) do return
		rec, rs := reconstruction(&e)
		for p in 0 ..< 3 {
			h := p == 0 ? 48 : 24
			for y in 0 ..< h do for x in 0 ..< strides[p] {
				if rec[p][y * rs[p] + x] != pic.planes8[p][y * pic.strides[p] + x] {
					testing.expect(t, false, fmt.tprintf("arf inter frame=%d plane=%d xy=%d,%d", f, p, x, y))
					return
				}
			}
		}
	}

	// 4. Display the buffered altref frame via 1-byte show_existing_frame = 1 packet.
	pkt_show, err_show := encode_existing_frame(&e, 2)
	if !testing.expect_value(t, err_show, .None) || !testing.expect_value(t, len(pkt_show), 1) do return
	pic_show, shown_show, de_show := decoder.decode_packet(&d, pkt_show)
	if !testing.expect_value(t, de_show, .None) || !testing.expect(t, shown_show) do return
	rec_show, rs_show := reconstruction(&e)
	for p in 0 ..< 3 {
		h := p == 0 ? 48 : 24
		for y in 0 ..< h do for x in 0 ..< strides[p] {
			if rec_show[p][y * rs_show[p] + x] != pic_show.planes8[p][y * pic_show.strides[p] + x] {
				testing.expect(t, false, fmt.tprintf("show_existing plane=%d xy=%d,%d", p, x, y))
				return
			}
		}
	}
}

@(test)
profiles_1_to_3_roundtrip :: proc(t: ^testing.T) {
	Case :: struct {
		bit_depth:   int,
		subsampling: Chroma_Subsampling,
		q:           int,
	}
	cases := []Case{
		// Profile 1: 8-bit 4:2:2, 4:4:0, 4:4:4 (lossy + lossless)
		{8, .YUV422, 80},
		{8, .YUV440, 80},
		{8, .YUV444, 80},
		{8, .YUV444, 0},
		// Profile 2: 10-bit and 12-bit 4:2:0 (lossy + lossless)
		{10, .YUV420, 80},
		{10, .YUV420, 0},
		{12, .YUV420, 80},
		{12, .YUV420, 0},
		// Profile 3: 10-bit and 12-bit 4:2:2, 4:4:4 (lossy + lossless)
		{10, .YUV422, 80},
		{10, .YUV444, 80},
		{12, .YUV444, 80},
		{12, .YUV444, 0},
	}
	w, h := 33, 25
	for tc in cases {
		e: Encoder
		cfg := Encoder_Config{
			width = w, height = h,
			bit_depth = tc.bit_depth,
			subsampling = tc.subsampling,
			base_q_idx = tc.q,
			keyframe_interval = 2,
			block_log2 = 4,
		}
		if !testing.expect_value(t, init_encoder(&e, cfg), .None) do return
		defer destroy_encoder(&e)
		d: decoder.Decoder
		decoder.init_decoder(&d)
		defer decoder.destroy_decoder(&d)
		strides: [3]int
		heights: [3]int
		for p in 0 ..< 3 {
			sx := p > 0 ? uint(e.ss_x) : 0
			sy := p > 0 ? uint(e.ss_y) : 0
			strides[p] = (w + int(sx)) >> sx
			heights[p] = (h + int(sy)) >> sy
		}
		mask := (1 << uint(tc.bit_depth)) - 1
		if tc.bit_depth == 8 {
			input: [3][]u8
			for p in 0 ..< 3 do input[p] = make([]u8, strides[p] * heights[p])
			defer for v in input do delete(v)
			for f in 0 ..< 3 {
				for p in 0 ..< 3 do for &v, i in input[p] do v = u8((i * 19 + f * 29 + p * 41) & mask)
				pkt, _, err := encode_frame(&e, input, strides)
				if !testing.expect_value(t, err, .None) do return
				pic, shown, de := decoder.decode_packet(&d, pkt)
				if !testing.expect_value(t, de, .None) || !testing.expect(t, shown) do return
				rec, rs := reconstruction(&e)
				for p in 0 ..< 3 do for y in 0 ..< heights[p] do for x in 0 ..< strides[p] {
					msg := fmt.tprintf("tc=%v f=%d p=%d xy=%d,%d", tc, f, p, x, y)
					if rec[p][y * rs[p] + x] != pic.planes8[p][y * pic.strides[p] + x] {testing.expect(t, false, msg); return}
					if tc.q == 0 && rec[p][y * rs[p] + x] != input[p][y * strides[p] + x] {testing.expect(t, false, msg); return}
				}
			}
		} else {
			input: [3][]u16
			for p in 0 ..< 3 do input[p] = make([]u16, strides[p] * heights[p])
			defer for v in input do delete(v)
			for f in 0 ..< 3 {
				for p in 0 ..< 3 do for &v, i in input[p] do v = u16((i * 73 + f * 131 + p * 257) & mask)
				pkt, _, err := encode_frame16(&e, input, strides)
				if !testing.expect_value(t, err, .None) do return
				pic, shown, de := decoder.decode_packet(&d, pkt)
				if !testing.expect_value(t, de, .None) || !testing.expect(t, shown) do return
				rec, rs := reconstruction16(&e)
				for p in 0 ..< 3 do for y in 0 ..< heights[p] do for x in 0 ..< strides[p] {
					msg := fmt.tprintf("tc=%v f=%d p=%d xy=%d,%d", tc, f, p, x, y)
					if rec[p][y * rs[p] + x] != pic.planes16[p][y * pic.strides[p] + x] {testing.expect(t, false, msg); return}
					if tc.q == 0 && rec[p][y * rs[p] + x] != input[p][y * strides[p] + x] {testing.expect(t, false, msg); return}
				}
			}
		}
	}
}

@(test)
invalid_input :: proc(t: ^testing.T) {
	e: Encoder
	testing.expect_value(t, init_encoder(&e, {width = 0, height = 10}), .Invalid_Argument)
	testing.expect_value(t, init_encoder(&e, {width = 16, height = 16}), .None)
	defer destroy_encoder(&e)
	_, _, err := encode_frame(&e, {}, {})
	testing.expect_value(t, err, .Invalid_Argument)
	plane: [256]u8
	planes := [3][]u8{plane[:], plane[:64], plane[:64]}
	// Extents whose products would wrap a 64-bit int must still be rejected.
	for strides in ([][3]int{{max(int), 8, 8}, {16, max(int), 8}, {16, 8, min(int)}, {15, 8, 8}}) {
		_, _, err = encode_frame(&e, planes, strides)
		testing.expect_value(t, err, .Invalid_Argument)
	}
	testing.expect_value(t, e.frames, u64(0))
	_, key, ok := encode_frame(&e, planes, {16, 8, 8})
	testing.expect_value(t, ok, .None)
	testing.expect(t, key)
}

@(private = "file")
Failing_Allocator :: struct {backing: mem.Allocator, fail: bool}

@(private = "file")
failing_allocator_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Failing_Allocator)data
	if f.fail && mode != .Free && mode != .Free_All && mode != .Query_Features && mode != .Query_Info do return nil, .Out_Of_Memory
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// A failed packet append reports Out_Of_Memory without advancing the encoder;
// the same frame then encodes to the bytes a fresh encoder produces.
@(test)
encode_allocation_failure :: proc(t: ^testing.T) {
	failing := Failing_Allocator{backing = context.allocator}
	config := Encoder_Config{width = 64, height = 48, base_q_idx = 60, keyframe_interval = 4}
	e, fresh: Encoder
	{
		context.allocator = {failing_allocator_proc, &failing}
		testing.expect_value(t, init_encoder(&e, config), .None)
	}
	defer destroy_encoder(&e)
	testing.expect_value(t, init_encoder(&fresh, config), .None)
	defer destroy_encoder(&fresh)
	input: [3][]u8
	strides := [3]int{64, 32, 32}
	for p in 0 ..< 3 do input[p] = make([]u8, strides[p] * (p == 0 ? 48 : 24))
	defer for v in input do delete(v)
	for p in 0 ..< 3 do for &v, i in input[p] do v = u8((i * 13 + i / strides[p] * 5) & 255)
	for stage in 0 ..< 2 {
		// Drop the pre-reserved capacity so the next append must allocate.
		if stage == 0 {
			shrink(&e.tiles[0].b.data, 0)
		} else {
			testing.expect_value(t, reserve(&e.tiles[0].b.data, 1 << 16), nil)
			shrink(&e.packet, 0)
		}
		failing.fail = true
		_, _, err := encode_frame(&e, input, strides)
		failing.fail = false
		testing.expect_value(t, err, .Out_Of_Memory)
		testing.expect_value(t, e.frames, u64(0))
	}
	x, kx, ex := encode_frame(&e, input, strides)
	y, ky, ey := encode_frame(&fresh, input, strides)
	testing.expect_value(t, ex, .None); testing.expect_value(t, ey, .None)
	testing.expect(t, kx && ky)
	testing.expect_value(t, string(x), string(y))
}

@(test)
lanes_packet_identity :: proc(t: ^testing.T) {
	a, b: Encoder
	config := Encoder_Config{width = 1025, height = 73, base_q_idx = 100, tile_cols_log2 = 2, block_log2 = 5}
	testing.expect_value(t, init_encoder(&a, config), .None)
	defer destroy_encoder(&a)
	testing.expect_value(t, init_encoder(&b, config), .None)
	defer destroy_encoder(&b)
	input: [3][]u8
	strides := [3]int{1031, 521, 521}
	for p in 0 ..< 3 do input[p] = make([]u8, strides[p] * (p == 0 ? 73 : 37))
	defer for v in input do delete(v)
	for f in 0 ..< 5 {
		for p in 0 ..< 3 do for &v, i in input[p] do v = u8((i * 7 + f * 17) & 255)
		x, kx, ex := encode_frame(&a, input, strides)
		y, ky, ey := encode_frame(&b, input, strides)
		testing.expect_value(t, ex, .None); testing.expect_value(t, ey, .None)
		testing.expect_value(t, kx, ky)
		testing.expect_value(t, string(x), string(y))
	}
}

@(test)
bool_range_subdivision :: proc(t: ^testing.T) {
	b: Bool_Writer
	defer delete(b.data)
	start_bool(&b)
	seed: u32 = 12345
	probs: [20000]u8
	bits: [20000]int
	for i in 0 ..< len(bits) {
		seed ~= seed << 13; seed ~= seed >> 17; seed ~= seed << 5
		probs[i], bits[i] = u8(seed % 255 + 1), int(seed >> 16 & 1)
		put_bool(&b, bits[i], probs[i])
	}
	finish_bool(&b)
	// Direct section 9.2 bit-at-a-time decoder, independent of the byte writer.
	value, interval := int(b.data[0]), 255
	at := 8
	for i in -1 ..< len(bits) {
		prob := i < 0 ? 128 : int(probs[i])
		split := 1 + ((interval - 1) * prob >> 8)
		bit := int(value >= split)
		if bit != 0 {value -= split; interval -= split} else {interval = split}
		testing.expect_value(t, bit, i < 0 ? 0 : bits[i])
		for interval < 128 {
			value = value << 1 | int(b.data[at >> 3] >> uint(7 - (at & 7)) & 1)
			interval *= 2
			at += 1
		}
	}
}

// 12-bit content at full amplitude needs the wide inverse transform in the
// encoder's reconstruction too, or it drifts from what the decoder shows.
@(test)
high_depth_extremes_match_the_decoder :: proc(t: ^testing.T) {
	w, h := 64, 64
	e: Encoder
	cfg := Encoder_Config{width = w, height = h, bit_depth = 12, subsampling = .YUV420, base_q_idx = 64, keyframe_interval = 4, block_log2 = 5}
	if !testing.expect_value(t, init_encoder(&e, cfg), .None) do return
	defer destroy_encoder(&e)
	d: decoder.Decoder
	decoder.init_decoder(&d)
	defer decoder.destroy_decoder(&d)
	strides := [3]int{w, w / 2, w / 2}
	heights := [3]int{h, h / 2, h / 2}
	input: [3][]u16
	for p in 0 ..< 3 do input[p] = make([]u16, strides[p] * heights[p])
	defer for v in input do delete(v)
	for f in 0 ..< 4 {
		for p in 0 ..< 3 do for &v, i in input[p] do v = (i / strides[p] + i % strides[p] + f) & 1 != 0 ? 4095 : 0
		pkt, _, err := encode_frame16(&e, input, strides)
		if !testing.expect_value(t, err, .None) do return
		pic, shown, de := decoder.decode_packet(&d, pkt)
		if !testing.expect_value(t, de, .None) || !testing.expect(t, shown) do return
		rec, rs := reconstruction16(&e)
		for p in 0 ..< 3 do for y in 0 ..< heights[p] do for x in 0 ..< strides[p] {
			if rec[p][y * rs[p] + x] != pic.planes16[p][y * pic.strides[p] + x] {
				testing.expectf(t, false, "frame %d plane %d at %d,%d", f, p, x, y)
				return
			}
		}
	}
}

// A stop (oplat:work) drops the frame it cut short, in the encoder and the
// decoder alike: each returns Stopped with its references untouched, and the
// next call goes on as if the stopped one had never come.
@(test)
stop_drops_the_frame :: proc(t: ^testing.T) {
	Call :: struct {
		e:       ^Encoder,
		d:       ^decoder.Decoder,
		input:   [3][]u8,
		strides: [3]int,
		packet:  []u8,
		err:     Error,
		derr:    decoder.Error,
	}
	// As a stopped job runs it: nothing inside claims a unit.
	stopped :: proc(lanes: int, c: ^Call, call: proc(data: rawptr)) {
		stop := true
		work.run_lanes(lanes, call, c, &stop)
	}
	input: [3][]u8
	strides := [3]int{1031, 521, 521}
	for p in 0 ..< 3 do input[p] = make([]u8, strides[p] * (p == 0 ? 73 : 37))
	defer for v in input do delete(v)
	for threads in ([?]int{1, 2, 4, 8}) {
		a, b: Encoder
		config := Encoder_Config{width = 1025, height = 73, base_q_idx = 100, keyframe_interval = 3, tile_cols_log2 = 2, block_log2 = 5}
		testing.expect_value(t, init_encoder(&a, config), .None)
		defer destroy_encoder(&a)
		testing.expect_value(t, init_encoder(&b, config), .None)
		defer destroy_encoder(&b)
		plain, cut: decoder.Decoder
		decoder.init_decoder(&plain)
		defer decoder.destroy_decoder(&plain)
		decoder.init_decoder(&cut)
		defer decoder.destroy_decoder(&cut)
		for f in 0 ..< 6 {
			for p in 0 ..< 3 do for &v, i in input[p] do v = u8((i * 7 + f * 17) & 255)
			want, kw, ew := encode_frame(&a, input, strides)
			testing.expect_value(t, ew, .None)
			c := Call{e = &b, d = &cut, input = input, strides = strides}
			if f == 0 || f == 4 {
				stopped(threads, &c, proc(data: rawptr) {
					c := (^Call)(data)
					_, _, err := encode_frame(c.e, c.input, c.strides)
					if lane, _ := work.lane_here(); lane == 0 do c.err = err
				})
				testing.expect_value(t, c.err, Error.Stopped)
			}
			got, kg, eg := encode_frame(&b, input, strides)
			testing.expect_value(t, eg, .None)
			testing.expect_value(t, kg, kw)
			if !testing.expect_value(t, string(got), string(want)) do return

			if f == 1 || f == 5 {
				c.packet = want
				stopped(threads, &c, proc(data: rawptr) {
					c := (^Call)(data)
					_, _, derr := decoder.decode_packet(c.d, c.packet)
					if lane, _ := work.lane_here(); lane == 0 do c.derr = derr
				})
				testing.expect_value(t, c.derr, decoder.Error.Stopped)
			}
			p, ps, pe := decoder.decode_packet(&plain, want)
			q, qs, qe := decoder.decode_packet(&cut, want)
			testing.expect(t, pe == .None && qe == .None && ps && qs)
			for i in 0 ..< 3 do if !testing.expect(t, string(p.planes8[i]) == string(q.planes8[i]), "a stopped decode changed later pictures") do return
		}
		if threads == 1 {
			// Also cover a single tile.
			s_enc: Encoder
			testing.expect_value(t, init_encoder(&s_enc, {width = 128, height = 73, base_q_idx = 100, keyframe_interval = 3, tile_cols_log2 = 0, block_log2 = 5}), Error.None)
			defer destroy_encoder(&s_enc)
			s_dec: decoder.Decoder
			decoder.init_decoder(&s_dec)
			defer decoder.destroy_decoder(&s_dec)
			s_in: [3][]u8
			s_strides := [3]int{128, 64, 64}
			for p in 0 ..< 3 do s_in[p] = make([]u8, s_strides[p] * (p == 0 ? 73 : 37))
			defer for v in s_in do delete(v)
			for p in 0 ..< 3 do for &v, i in s_in[p] do v = u8((i * 11 + 5) & 255)
			pkt, _, se := encode_frame(&s_enc, s_in, s_strides)
			testing.expect_value(t, se, Error.None)
			sc := Call{e = &s_enc, d = &s_dec, input = s_in, strides = s_strides, packet = pkt}
			stopped(threads, &sc, proc(data: rawptr) {
				c := (^Call)(data)
				_, _, err := encode_frame(c.e, c.input, c.strides)
				_, _, derr := decoder.decode_packet(c.d, c.packet)
				if lane, _ := work.lane_here(); lane == 0 do c.err, c.derr = err, derr
			})
			testing.expect_value(t, sc.err, Error.Stopped)
			testing.expect_value(t, sc.derr, decoder.Error.Stopped)
		}
	}
}

// Makes the call on every lane of `lanes`, as a lane program does, and
// returns lane 0's results.
@(private = "file")
encode_on :: proc(lanes: int, e: ^Encoder, planes: [3][]u8, strides: [3]int) -> (packet: []u8, keyframe: bool, err: Error) {
	Call :: struct {
		e:        ^Encoder,
		planes:   [3][]u8,
		strides:  [3]int,
		packet:   []u8,
		keyframe: bool,
		err:      Error,
	}
	c := Call{e = e, planes = planes, strides = strides}
	work.run_lanes(lanes, proc(data: rawptr) {
		c := (^Call)(data)
		packet, keyframe, err := encode_frame(c.e, c.planes, c.strides)
		if lane, _ := work.lane_here(); lane == 0 do c.packet, c.keyframe, c.err = packet, keyframe, err
	}, &c)
	return c.packet, c.keyframe, c.err
}

@(private = "file")
decode_on :: proc(lanes: int, d: ^decoder.Decoder, packet: []u8) -> (picture: decoder.Picture, shown: bool, err: decoder.Error) {
	Call :: struct {
		d:       ^decoder.Decoder,
		packet:  []u8,
		picture: decoder.Picture,
		shown:   bool,
		err:     decoder.Error,
	}
	c := Call{d = d, packet = packet}
	work.run_lanes(lanes, proc(data: rawptr) {
		c := (^Call)(data)
		picture, shown, err := decoder.decode_packet(c.d, c.packet)
		if lane, _ := work.lane_here(); lane == 0 do c.picture, c.shown, c.err = picture, shown, err
	}, &c)
	return c.picture, c.shown, c.err
}

// A refused call leaves no lane waiting, and the encoder and decoder go on
// after it: planes too short, no planes, a truncated packet, and none.
@(test)
refused_calls_on_lanes :: proc(t: ^testing.T) {
	for lanes in ([?]int{1, 2, 4, 8}) {
		e: Encoder
		if !testing.expect_value(t, init_encoder(&e, {width = 257, height = 73, base_q_idx = 100, keyframe_interval = 3, tile_cols_log2 = 2, block_log2 = 5}), Error.None) do return
		defer destroy_encoder(&e)
		d: decoder.Decoder
		decoder.init_decoder(&d)
		defer decoder.destroy_decoder(&d)
		input: [3][]u8
		strides := [3]int{257, 129, 129}
		for p in 0 ..< 3 do input[p] = make([]u8, strides[p] * (p == 0 ? 73 : 37))
		defer for v in input do delete(v)
		for p in 0 ..< 3 do for &v, i in input[p] do v = u8((i * 13 + p) & 255)

		_, _, err := encode_on(lanes, &e, {input[0][:100], input[1], input[2]}, strides)
		testing.expect_value(t, err, Error.Invalid_Argument)
		_, _, err = encode_on(lanes, &e, {}, {})
		testing.expect_value(t, err, Error.Invalid_Argument)
		_, _, err = encode_on(lanes, nil, input, strides)
		testing.expect_value(t, err, Error.Closed)
		packet, key, eerr := encode_on(lanes, &e, input, strides)
		testing.expect(t, eerr == .None && key)

		_, _, derr := decode_on(lanes, &d, nil)
		testing.expect_value(t, derr, decoder.Error.Invalid_Data)
		_, _, derr = decode_on(lanes, &d, packet[:len(packet) / 2])
		testing.expect(t, derr != .None)
		pic, shown, ok := decode_on(lanes, &d, packet)
		testing.expect(t, ok == .None && shown)
		rec, rs := reconstruction(&e)
		same := true
		for y in 0 ..< 73 do for x in 0 ..< 257 do same &&= rec[0][y * rs[0] + x] == pic.planes8[0][y * pic.strides[0] + x]
		testing.expect(t, same, "the picture after refused calls differs from the encoder's")
	}
}
