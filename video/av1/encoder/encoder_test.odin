package av1_encoder

import work "deps:oplat/work"
import av1 ".."
import decoder "../decoder"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:sync"
import "core:testing"

@(test)
roundtrip :: proc(t: ^testing.T) {
	for size in ([][2]int{{1, 1}, {7, 5}, {8, 8}, {17, 19}, {64, 64}, {65, 67}, {257, 73}, {513, 65}}) {
		for q in ([]int{0, 1, 4, 32, 100, 200, 255}) {
			for block_log2 in 2 ..= 6 {
				if !roundtrip_case(t, size, q, block_log2) do return
			}
		}
	}
}

@(private = "file")
roundtrip_case :: proc(t: ^testing.T, size: [2]int, q, block_log2: int) -> bool {
	e: Encoder
	cfg := Encoder_Config{
		width             = size[0],
		height            = size[1],
		base_q_idx        = q,
		keyframe_interval = 3,
		block_log2        = block_log2,
		tile_cols_log2    = 2,
	}
	if !testing.expect_value(t, init_encoder(&e, cfg), .None) do return false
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
		for p in 0 ..< 3 {
			for &v, i in input[p] {
				v = u8((i * 17 + i / strides[p] * 23 + f * 19 + p * 31) & 255)
			}
		}
		// On four lanes, as the lanes of a lane program make the calls.
		packet, key, err := encode_on(4, &e, input, strides)
		if !testing.expect_value(t, err, .None) || !testing.expect_value(t, key, f % 3 == 0) do return false
		pic, shown, de := decode_on(4, &d, packet)
		if !testing.expect_value(t, de, .None) || !testing.expect(t, shown) do return false
		rec, rs := reconstruction(&e)
		for p in 0 ..< 3 {
			shift := p > 0 ? uint(1) : 0
			h := (size[1] + int(shift)) >> shift
			for y in 0 ..< h {
				for x in 0 ..< strides[p] {
					case_name := fmt.tprintf("size=%v q=%d block_log2=%d frame=%d plane=%d xy=%d,%d", size, q, block_log2, f, p, x, y)
					if rec[p][y * rs[p] + x] != pic.planes8[p][y * pic.strides[p] + x] {
						testing.expect(t, false, case_name)
						return false
					}
					if q == 0 && rec[p][y * rs[p] + x] != input[p][y * strides[p] + x] {
						testing.expect(t, false, case_name)
						return false
					}
				}
			}
		}
	}
	return true
}

@(test)
segmentation_and_delta_q_roundtrip :: proc(t: ^testing.T) {
	e: Encoder
	cfg := Encoder_Config{
		width             = 65,
		height            = 49,
		base_q_idx        = 80,
		delta_q_y_dc      = -5,
		delta_q_u_dc      = -8,
		delta_q_u_ac      = 6,
		delta_q_v_dc      = -4,
		delta_q_v_ac      = 3,
		keyframe_interval = 4,
		block_log2        = 5,
	}
	if !testing.expect_value(t, init_encoder(&e, cfg), .None) do return
	defer destroy_encoder(&e)

	e.segmentation_enabled = true
	e.segmentation_update_map = true
	e.segmentation_temporal_update = true
	e.feature_enabled[1] |= 1 << av1.SEG_LVL_ALT_Q
	e.feature_data[1][av1.SEG_LVL_ALT_Q] = -20
	e.feature_enabled[2] |= 1 << av1.SEG_LVL_ALT_LF_Y_V
	e.feature_data[2][av1.SEG_LVL_ALT_LF_Y_V] = 8
	e.feature_enabled[3] |= 1 << av1.SEG_LVL_SKIP
	e.feature_enabled[4] |= 1 << av1.SEG_LVL_REF_FRAME
	e.feature_data[4][av1.SEG_LVL_REF_FRAME] = av1.INTRA_FRAME
	e.feature_enabled[5] |= 1 << av1.SEG_LVL_REF_FRAME
	e.feature_data[5][av1.SEG_LVL_REF_FRAME] = av1.LAST_FRAME

	d: decoder.Decoder
	decoder.init_decoder(&d)
	defer decoder.destroy_decoder(&d)

	input: [3][]u8
	strides := [3]int{65, 33, 33}
	for p in 0 ..< 3 do input[p] = make([]u8, strides[p] * (p == 0 ? 49 : 25))
	defer for v in input do delete(v)

	for f in 0 ..< 6 {
		e.segmentation_update_map = f != 2
		for &sid, idx in e.segment_ids do sid = u8((idx + f) % 6)
		for p in 0 ..< 3 {
			for &v, i in input[p] {
				v = u8((i * 19 + f * 23 + p * 37) & 255)
			}
		}
		packet, _, err := encode_frame(&e, input, strides)
		if !testing.expect_value(t, err, .None) do return
		pic, shown, de := decoder.decode_packet(&d, packet)
		if !testing.expect_value(t, de, .None) || !testing.expect(t, shown) do return
		rec, rs := reconstruction(&e)
		for p in 0 ..< 3 {
			h := p == 0 ? 49 : 25
			for y in 0 ..< h {
				for x in 0 ..< strides[p] {
					if rec[p][y * rs[p] + x] != pic.planes8[p][y * pic.strides[p] + x] {
						testing.expect(t, false, fmt.tprintf("seg frame=%d plane=%d xy=%d,%d", f, p, x, y))
						return
					}
				}
			}
		}
	}
}

@(test)
altref_and_show_existing_roundtrip :: proc(t: ^testing.T) {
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
	defer for p in 0 ..< 3 {
		delete(input[p])
		delete(arf_input[p])
	}

	// 1. Keyframe (frame 0).
	for p in 0 ..< 3 do for &v, i in input[p] do v = u8((i * 17 + p * 31) & 255)
	pkt0, key0, err0 := encode_frame(&e, input, strides)
	if !testing.expect_value(t, err0, .None) || !testing.expect(t, key0) do return
	_, shown0, de0 := decoder.decode_packet(&d, pkt0)
	if !testing.expect_value(t, de0, .None) || !testing.expect(t, shown0) do return

	// 2. Unshown altref frame into slot 2 (ALTREF_FRAME).
	pkt_arf, err_arf := encode_altref_frame(&e, arf_input, strides)
	if !testing.expect_value(t, err_arf, .None) do return
	_, shown_arf, de_arf := decoder.decode_packet(&d, pkt_arf)
	if !testing.expect_value(t, de_arf, .None) || !testing.expect(t, !shown_arf) do return

	// 3. Shown inter frames predicting from LAST / GOLDEN / ALTREF.
	for f in 1 ..= 3 {
		for p in 0 ..< 3 {
			for &v, i in input[p] {
				v = f == 2 ? arf_input[p][i] : u8((int(arf_input[p][i]) + f * 7) & 255)
			}
		}
		pkt, key, err := encode_frame(&e, input, strides)
		if !testing.expect_value(t, err, .None) || !testing.expect(t, !key) do return
		pic, shown, de := decoder.decode_packet(&d, pkt)
		if !testing.expect_value(t, de, .None) || !testing.expect(t, shown) do return
		rec, rs := reconstruction(&e)
		for p in 0 ..< 3 {
			h := p == 0 ? 48 : 24
			for y in 0 ..< h {
				for x in 0 ..< strides[p] {
					if rec[p][y * rs[p] + x] != pic.planes8[p][y * pic.strides[p] + x] {
						testing.expect(t, false, fmt.tprintf("arf inter frame=%d plane=%d xy=%d,%d", f, p, x, y))
						return
					}
				}
			}
		}
	}

	// 4. Display the buffered altref frame via show_existing_frame = 1 OBU.
	pkt_show, err_show := encode_existing_frame(&e, 2)
	if !testing.expect_value(t, err_show, .None) do return
	pic_show, shown_show, de_show := decoder.decode_packet(&d, pkt_show)
	if !testing.expect_value(t, de_show, .None) || !testing.expect(t, shown_show) do return
	rec_show, rs_show := reconstruction(&e)
	for p in 0 ..< 3 {
		h := p == 0 ? 48 : 24
		for y in 0 ..< h {
			for x in 0 ..< strides[p] {
				if rec_show[p][y * rs_show[p] + x] != pic_show.planes8[p][y * pic_show.strides[p] + x] {
					testing.expect(t, false, fmt.tprintf("show_existing plane=%d xy=%d,%d", p, x, y))
					return
				}
			}
		}
	}
}

@(test)
profiles_0_to_2_roundtrip :: proc(t: ^testing.T) {
	Case :: struct {
		bit_depth:   int,
		subsampling: Chroma_Subsampling,
		q:           int,
	}
	cases := []Case{
		// Profile 0: 8/10-bit 4:2:0 and Monochrome (lossy + lossless)
		{8, .Monochrome, 80},
		{8, .Monochrome, 0},
		{10, .YUV420, 80},
		{10, .YUV420, 0},
		{10, .Monochrome, 80},
		// Profile 1: 8/10-bit 4:4:4 (lossy + lossless)
		{8, .YUV444, 80},
		{8, .YUV444, 0},
		{10, .YUV444, 80},
		{10, .YUV444, 0},
		// Profile 2: 8/10/12-bit 4:2:2 and 12-bit 4:2:0 / 4:4:4 (lossy + lossless)
		{8, .YUV422, 80},
		{8, .YUV422, 0},
		{10, .YUV422, 80},
		{12, .YUV420, 80},
		{12, .YUV420, 0},
		{12, .YUV422, 80},
		{12, .YUV444, 80},
		{12, .YUV444, 0},
	}
	w, h := 33, 25
	for tc in cases {
		e: Encoder
		cfg := Encoder_Config{
			width             = w,
			height            = h,
			bit_depth         = tc.bit_depth,
			subsampling       = tc.subsampling,
			base_q_idx        = tc.q,
			keyframe_interval = 2,
			block_log2        = 4,
		}
		if !testing.expect_value(t, init_encoder(&e, cfg), .None) do return
		defer destroy_encoder(&e)

		d: decoder.Decoder
		decoder.init_decoder(&d)
		defer decoder.destroy_decoder(&d)

		num_planes := tc.subsampling == .Monochrome ? 1 : 3
		strides: [3]int
		heights: [3]int
		for p in 0 ..< num_planes {
			sx := p > 0 ? uint(e.ss_x) : 0
			sy := p > 0 ? uint(e.ss_y) : 0
			strides[p] = (w + int(sx)) >> sx
			heights[p] = (h + int(sy)) >> sy
		}
		mask := (1 << uint(tc.bit_depth)) - 1
		if tc.bit_depth == 8 {
			input: [3][]u8
			for p in 0 ..< num_planes do input[p] = make([]u8, strides[p] * heights[p])
			defer for v in input do delete(v)
			for f in 0 ..< 3 {
				for p in 0 ..< num_planes {
					for &v, i in input[p] {
						v = u8((i * 19 + f * 29 + p * 41) & mask)
					}
				}
				pkt, _, err := encode_frame(&e, input, strides)
				if !testing.expect_value(t, err, .None) do return
				pic, shown, de := decoder.decode_packet(&d, pkt)
				if !testing.expect_value(t, de, .None) || !testing.expect(t, shown) do return
				rec, rs := reconstruction(&e)
				for p in 0 ..< num_planes {
					for y in 0 ..< heights[p] {
						for x in 0 ..< strides[p] {
							msg := fmt.tprintf("tc=%v f=%d p=%d xy=%d,%d", tc, f, p, x, y)
							if rec[p][y * rs[p] + x] != pic.planes8[p][y * pic.strides[p] + x] {
								testing.expect(t, false, msg)
								return
							}
							if tc.q == 0 && rec[p][y * rs[p] + x] != input[p][y * strides[p] + x] {
								testing.expect(t, false, msg)
								return
							}
						}
					}
				}
			}
		} else {
			input: [3][]u16
			for p in 0 ..< num_planes do input[p] = make([]u16, strides[p] * heights[p])
			defer for v in input do delete(v)
			for f in 0 ..< 3 {
				for p in 0 ..< num_planes {
					for &v, i in input[p] {
						v = u16((i * 73 + f * 131 + p * 257) & mask)
					}
				}
				pkt, _, err := encode_frame16(&e, input, strides)
				if !testing.expect_value(t, err, .None) do return
				pic, shown, de := decoder.decode_packet(&d, pkt)
				if !testing.expect_value(t, de, .None) || !testing.expect(t, shown) do return
				rec, rs := reconstruction16(&e)
				for p in 0 ..< num_planes {
					for y in 0 ..< heights[p] {
						for x in 0 ..< strides[p] {
							msg := fmt.tprintf("tc=%v f=%d p=%d xy=%d,%d", tc, f, p, x, y)
							if rec[p][y * rs[p] + x] != pic.planes16[p][y * pic.strides[p] + x] {
								testing.expect(t, false, msg)
								return
							}
							if tc.q == 0 && rec[p][y * rs[p] + x] != input[p][y * strides[p] + x] {
								testing.expect(t, false, msg)
								return
							}
						}
					}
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
Failing_Allocator :: struct {
	backing: mem.Allocator,
	fail:    bool,
}

@(private = "file")
failing_allocator_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Failing_Allocator)data
	if f.fail && mode != .Free && mode != .Free_All && mode != .Query_Features && mode != .Query_Info {
		return nil, .Out_Of_Memory
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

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
		if stage == 0 {
			shrink(&e.tiles[0].sym.data, 0)
		} else {
			testing.expect_value(t, reserve(&e.tiles[0].sym.data, 1 << 16), nil)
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
	testing.expect_value(t, ex, .None)
	testing.expect_value(t, ey, .None)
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
		testing.expect_value(t, ex, .None)
		testing.expect_value(t, ey, .None)
		testing.expect_value(t, kx, ky)
		testing.expect_value(t, string(x), string(y))
	}
}

@(test)
stop_with_nil_pool :: proc(t: ^testing.T) {
	Call :: struct {
		e:       ^Encoder,
		d:       ^decoder.Decoder,
		input:   [3][]u8,
		strides: [3]int,
		packet:  []u8,
		err:     Error,
		derr:    decoder.Error,
	}
	stopped :: proc(lanes: int, c: ^Call, call: proc(data: rawptr)) {
		stop := true
		work.run_lanes(lanes, call, c, &stop)
	}

	input: [3][]u8
	strides := [3]int{256, 128, 128}
	for p in 0 ..< 3 do input[p] = make([]u8, strides[p] * (p == 0 ? 73 : 37))
	defer for v in input do delete(v)

	for tile_log2 in ([?]int{0, 2}) {
		a, b: Encoder
		cfg := Encoder_Config{width = 256, height = 73, base_q_idx = 100, keyframe_interval = 3, tile_cols_log2 = tile_log2, block_log2 = 5}
		testing.expect_value(t, init_encoder(&a, cfg), .None)
		defer destroy_encoder(&a)
		testing.expect_value(t, init_encoder(&b, cfg), .None)
		defer destroy_encoder(&b)

		plain, cut: decoder.Decoder
		decoder.init_decoder(&plain)
		defer decoder.destroy_decoder(&plain)
		decoder.init_decoder(&cut)
		defer decoder.destroy_decoder(&cut)

		for f in 0 ..< 4 {
			for p in 0 ..< 3 do for &v, i in input[p] do v = u8((i * 7 + f * 17) & 255)
			want, kw, ew := encode_frame(&a, input, strides)
			testing.expect_value(t, ew, .None)

			c := Call{e = &b, d = &cut, input = input, strides = strides}
			if f == 0 || f == 2 {
				stopped(1 + f, &c, proc(data: rawptr) {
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

			if f == 1 || f == 3 {
				c.packet = want
				stopped(1 + f, &c, proc(data: rawptr) {
					c := (^Call)(data)
					_, _, derr := decoder.decode_packet(c.d, c.packet)
					if lane, _ := work.lane_here(); lane == 0 do c.derr = derr
				})
				testing.expect_value(t, c.derr, decoder.Error.Stopped)
			}
			p, ps, pe := decoder.decode_packet(&plain, want)
			q, qs, qe := decoder.decode_packet(&cut, want)
			testing.expect_value(t, pe, decoder.Error.None)
			testing.expect_value(t, qe, decoder.Error.None)
			testing.expect(t, ps && qs)
			for i in 0 ..< 3 do if !testing.expect(t, string(p.planes8[i]) == string(q.planes8[i]), "a stopped decode changed later pictures") do return
		}
	}
}

@(test)
multiframe_tu_rollback :: proc(t: ^testing.T) {
	Hook :: struct {
		backing:   mem.Allocator,
		d:         ^decoder.Decoder,
		start_all: int,
		stop:      ^bool,
	}
	hook_proc :: proc(
		allocator_data: rawptr,
		mode: mem.Allocator_Mode,
		size, alignment: int,
		old_memory: rawptr,
		old_size: int,
		loc := #caller_location,
	) -> ([]byte, mem.Allocator_Error) {
		h := (^Hook)(allocator_data)
		if mode == .Alloc && size == size_of(decoder.Frame_Buffer) && len(h.d.all_buffers) == h.start_all + 1 {
			sync.atomic_store_explicit(h.stop, true, .Relaxed)
		}
		return h.backing.procedure(h.backing.data, mode, size, alignment, old_memory, old_size, loc)
	}
	Call :: struct {
		d:         ^decoder.Decoder,
		hook:      ^Hook,
		tu:        []u8,
		shown:     bool,
		err:       decoder.Error,
		start_all: int,
		stop:      ^bool,
	}

	hook: Hook
	e: Encoder
	cfg := Encoder_Config{width = 128, height = 64, base_q_idx = 90, keyframe_interval = 20, tile_cols_log2 = 1, block_log2 = 5}
	testing.expect_value(t, init_encoder(&e, cfg), Error.None)
	defer destroy_encoder(&e)

	input, arf_input: [3][]u8
	strides := [3]int{128, 64, 64}
	for p in 0 ..< 3 {
		h := p == 0 ? 64 : 32
		input[p] = make([]u8, strides[p] * h)
		arf_input[p] = make([]u8, strides[p] * h)
		for &v, i in arf_input[p] do v = u8((i * 29 + p * 43 + 99) & 255)
	}
	defer for p in 0 ..< 3 {
		delete(input[p])
		delete(arf_input[p])
	}

	fill :: proc(input: [3][]u8, seed: int) {
		for p in 0 ..< 3 do for &v, i in input[p] do v = u8((i * 17 + seed * 23 + p * 31) & 255)
	}

	fill(input, 0)
	p0, _, e0 := encode_frame(&e, input, strides)
	testing.expect_value(t, e0, Error.None)
	pkt0 := slice.clone(p0)
	defer delete(pkt0)

	pa, ea := encode_altref_frame(&e, arf_input, strides)
	testing.expect_value(t, ea, Error.None)
	pkt_arf := slice.clone(pa)
	defer delete(pkt_arf)

	fill(input, 1)
	p1, _, e1 := encode_frame(&e, input, strides)
	testing.expect_value(t, e1, Error.None)
	pkt1 := slice.clone(p1)
	defer delete(pkt1)

	fill(input, 2)
	p2, _, e2 := encode_frame(&e, input, strides)
	testing.expect_value(t, e2, Error.None)
	pkt2 := slice.clone(p2)
	defer delete(pkt2)

	ps, es := encode_existing_frame(&e, 2)
	testing.expect_value(t, es, Error.None)
	pkt_show := slice.clone(ps)
	defer delete(pkt_show)

	// 2-frame TU: hidden altref (updates slot 2) followed by shown inter frame.
	tu := make([]u8, len(pkt_arf) + len(pkt1))
	defer delete(tu)
	copy(tu, pkt_arf)
	copy(tu[len(pkt_arf):], pkt1)

	bad_tu := slice.clone(tu)
	defer delete(bad_tu)
	for i in 1 ..= 3 do bad_tu[len(bad_tu) - i] ~= 0xFF

	plain := new(decoder.Decoder)
	defer free(plain)
	decoder.init_decoder(plain)
	defer decoder.destroy_decoder(plain)
	cut := new(decoder.Decoder)
	defer free(cut)
	decoder.init_decoder(cut)
	defer decoder.destroy_decoder(cut)

	_, s0p, d0p := decoder.decode_packet(plain, pkt0)
	_, s0c, d0c := decoder.decode_packet(cut, pkt0)
	testing.expect(t, d0p == .None && d0c == .None && s0p && s0c)

	pre_slot2_buf := cut.ref_slots[2].buf
	pre_slot2_rc := pre_slot2_buf != nil ? pre_slot2_buf.ref_count : 0

	// Error in frame 1 must roll back frame 0's update to slot 2.
	_, bad_shown, bad_err := decoder.decode_packet(cut, bad_tu)
	testing.expect_value(t, bad_err, decoder.Error.Invalid_Data)
	testing.expect(t, !bad_shown)
	testing.expect_value(t, cut.ref_slots[2].buf, pre_slot2_buf)
	if pre_slot2_buf != nil do testing.expect_value(t, pre_slot2_buf.ref_count, pre_slot2_rc)
	if len(cut.rollback_slots) > 0 do testing.expect_value(t, cut.rollback_slots[2].buf, (^decoder.Frame_Buffer)(nil))

	// Stop in frame 1 must also roll back frame 0's update to slot 2.
	saved_free := cut.free_buffers
	cut.free_buffers = nil
	stop := false
	c := Call{d = cut, hook = &hook, tu = tu, start_all = len(cut.all_buffers), stop = &stop}
	work.run_lanes(4, proc(ctx: rawptr) {
			c := (^Call)(ctx)
			lane, _ := work.lane_here()
			// Lane 0 allocates the frames' buffers, through the hook.
			allocator := context.allocator
			if lane == 0 {
				c.hook^ = {backing = allocator, d = c.d, start_all = c.start_all, stop = c.stop}
				allocator = mem.Allocator{procedure = hook_proc, data = c.hook}
			}
			context.allocator = allocator
			_, shown, err := decoder.decode_packet(c.d, c.tu)
			if lane == 0 do c.shown, c.err = shown, err
		}, &c, &stop)
	if len(saved_free) > 0 do append(&cut.free_buffers, ..saved_free[:])
	delete(saved_free)

	testing.expect_value(t, c.err, decoder.Error.Stopped)
	testing.expect(t, !c.shown)
	testing.expect_value(t, cut.ref_slots[2].buf, pre_slot2_buf)
	if pre_slot2_buf != nil do testing.expect_value(t, pre_slot2_buf.ref_count, pre_slot2_rc)
	if len(cut.rollback_slots) > 0 do testing.expect_value(t, cut.rollback_slots[2].buf, (^decoder.Frame_Buffer)(nil))

	// Retrying the TU and decoding subsequent packets matches the unstopped run.
	for pkt in ([][]u8{tu, pkt2, pkt_show}) {
		p, ps_ok, pe := decoder.decode_packet(plain, pkt)
		q, qs_ok, qe := decoder.decode_packet(cut, pkt)
		testing.expect_value(t, pe, decoder.Error.None)
		testing.expect_value(t, qe, decoder.Error.None)
		testing.expect(t, ps_ok && qs_ok)
		for i in 0 ..< 3 do if !testing.expect(t, string(p.planes8[i]) == string(q.planes8[i]), "rollback corrupted later pictures") do return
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
		d := new(decoder.Decoder)
		defer free(d)
		decoder.init_decoder(d)
		defer decoder.destroy_decoder(d)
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

		_, _, derr := decode_on(lanes, d, nil)
		testing.expect_value(t, derr, decoder.Error.Invalid_Data)
		_, _, derr = decode_on(lanes, d, packet[:len(packet) / 2])
		testing.expect(t, derr != .None)
		pic, shown, ok := decode_on(lanes, d, packet)
		testing.expect(t, ok == .None && shown)
		rec, rs := reconstruction(&e)
		same := true
		for y in 0 ..< 73 do for x in 0 ..< 257 do same &&= rec[0][y * rs[0] + x] == pic.planes8[0][y * pic.strides[0] + x]
		testing.expect(t, same, "the picture after refused calls differs from the encoder's")
	}
}
