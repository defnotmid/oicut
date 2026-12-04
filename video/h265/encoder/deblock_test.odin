package h265_encoder

import work "deps:oplat/work"
import "core:testing"

// Preserve the original CTU raster/band schedule independently of the new
// orientation/row traversal. The unchanged edge kernels own filter maths;
// this oracle isolates the dependency and publication-order change.
@(private)
deblock_test_raster_oracle :: proc(enc: ^Encoder, frame: ^Frame) {
	for cty in 0 ..< enc.ctu_rows do for ctx in 0 ..< enc.ctu_cols {
		x0, y0 := ctx * CTU_WIDTH, cty * CTU_WIDTH
		x_end := min(x0 + CTU_WIDTH, enc.coded_width)
		y_end := min(y0 + CTU_WIDTH, enc.coded_height)
		x_end2 := x_end == enc.coded_width ? x_end : x_end - 8
		for y := y0; y < y_end; y += 8 {
			for x := x0 > 0 ? x0 : 8; x < x_end; x += 8 {
				b0, b1 := deblock_strength(enc, x, y, true), deblock_strength(enc, x, y + 4, true)
				if b0 != 0 || b1 != 0 do deblock_edge_luma(frame.y, x, y, true, b0, b1, enc.qp, enc.bit_depth)
			}
			if y == 0 do continue
			for x := x0 > 0 ? x0 - 8 : 0; x < x_end2; x += 8 {
				b0, b1 := deblock_strength(enc, x, y, false), deblock_strength(enc, x + 4, y, false)
				if b0 != 0 || b1 != 0 do deblock_edge_luma(frame.y, x, y, false, b0, b1, enc.qp, enc.bit_depth)
			}
		}
		if !has_chroma(enc) do continue
		sw, sh := chroma_sub(enc.config.chroma_format)
		tc := deblock_chroma_tc_for(enc.qp, enc.config.chroma_format) * (i32(1) << uint(enc.bit_depth - 8))
		max_v := (i32(1) << uint(enc.bit_depth)) - 1
		for plane in ([2]Plane(Sample){frame.u, frame.v}) {
			seg := 4 * sh
			for y := y0; y < y_end; y += 2 * seg {
				for x := x0 > 0 ? x0 : 8 * sw; x < x_end; x += 8 * sw {
					b0 := deblock_strength(enc, x, y, true)
					b1 := y + seg < enc.coded_height ? deblock_strength(enc, x, y + seg, true) : 0
					if b0 == 2 || b1 == 2 do deblock_edge_chroma(plane, x / sw, y / sh, true, b0 == 2 ? tc : 0, b1 == 2 ? tc : 0, max_v)
				}
				if y == 0 do continue
				cx_end := x_end == enc.coded_width ? x_end : x_end - 8 * sw
				for x := x0 > 0 ? x0 - 8 * sw : 0; x < cx_end; x += 8 * sw {
					b0 := deblock_strength(enc, x, y, false)
					b1 := x + 4 * sw < enc.coded_width ? deblock_strength(enc, x + 4 * sw, y, false) : 0
					if b0 == 2 || b1 == 2 do deblock_edge_chroma(plane, x / sw, y / sh, false, b0 == 2 ? tc : 0, b1 == 2 ? tc : 0, max_v)
				}
			}
		}
	}
}

// deblock_frame_on's two maps under adversarial schedules the lanes may use:
// schedule 1 runs every single-row range in reverse, schedule 2 unequal
// contiguous ranges from right to left.
@(private)
deblock_test_schedule :: proc(enc: ^Encoder, frame: ^Frame, schedule: int) {
	rows := Deblock_Rows {
		enc   = enc,
		frame = frame,
	}
	for vertical in ([2]bool{true, false}) {
		count := enc.ctu_rows
		run_pass :: proc(rows: ^Deblock_Rows, first, end: int, vertical: bool) {
			if vertical do deblock_rows(rows, first, end, true)
			else do deblock_rows(rows, first, end, false)
		}
		if schedule == 1 {
			// The horizontal lane can write above its nominal CTU rectangle;
			// the edge support proof must still hold.
			for row := count - 1; row >= 0; row -= 1 do run_pass(&rows, row, row + 1, vertical)
		} else {
			mid := count / 2
			if mid < count do run_pass(&rows, mid, count, vertical)
			if mid > 0 do run_pass(&rows, 0, mid, vertical)
		}
	}
}

DEBLOCK_TEST_SAMPLES :: 148 * 136 + 31

@(private)
Deblock_Test_Storage :: struct {
	initial, expected, actual: [3][DEBLOCK_TEST_SAMPLES]Sample,
	cells, cells_before:       [34 * 34]Cu_Info,
}

@(private)
deblock_test_frame :: proc(storage: ^[3][DEBLOCK_TEST_SAMPLES]Sample, enc: ^Encoder) -> Frame {
	w, h := enc.coded_width, enc.coded_height
	sw, _ := chroma_sub(enc.config.chroma_format)
	planes: [3]Plane(Sample)
	for component in 0 ..< 3 {
		width := component == 0 ? w : w / sw
		planes[component] = {
			data   = storage[component][:],
			stride = width + 7 + component,
			offset = 13 + component,
		}
	}
	if !has_chroma(enc) do planes[1], planes[2] = {}, {}
	return Frame {
		y = planes[0],
		u = planes[1],
		v = planes[2],
		width = enc.width,
		height = enc.height,
		coded_width = w,
		coded_height = h,
	}
}

@(private)
deblock_test_guards :: proc(
	t: ^testing.T,
	enc: ^Encoder,
	storage: ^Deblock_Test_Storage,
	frame: ^Frame,
) -> bool {
	planes := [3]Plane(Sample){frame.y, frame.u, frame.v}
	sw, sh := chroma_sub(enc.config.chroma_format)
	for plane, component in planes {
		w := component == 0 ? enc.coded_width : enc.coded_width / sw
		h := component == 0 ? enc.coded_height : enc.coded_height / sh
		for value, index in storage.expected[component] {
			r := index - plane.offset
			visible :=
				len(plane.data) != 0 && r >= 0 && r / plane.stride < h && r % plane.stride < w
			if !visible && value != storage.initial[component][index] {
				testing.expectf(
					t,
					false,
					"raster oracle changed deblock guard layout=%v plane=%d index=%d",
					enc.config.chroma_format,
					component,
					index,
				)
				return false
			}
		}
	}
	return true
}

@(private)
deblock_test_prepare :: proc(
	enc: ^Encoder,
	storage: ^Deblock_Test_Storage,
	shape: [2]int,
	layout: Chroma_Layout,
	depth, scenario, pattern: int,
) {
	enc.width, enc.height = shape[0], shape[1]
	enc.coded_width, enc.coded_height = (shape[0] + 7) / 8 * 8, (shape[1] + 7) / 8 * 8
	enc.ctu_cols, enc.ctu_rows = (enc.coded_width + 63) / 64, (enc.coded_height + 63) / 64
	enc.bit_depth = depth
	enc.config = {
		chroma_format = layout,
		rqt           = scenario == 1,
		intra_rqt     = scenario == 2,
		amp           = scenario == 3,
		pcm           = true,
		tiles_cols    = 2,
		tiles_rows    = 2,
	}
	// Filtering currently crosses tiles, and PCM loop-filter disabling is
	// signalled false. Do not invent no-filter semantics for these fixtures.
	enc.tiles_on = true
	enc.ref_poc[0][0], enc.ref_poc[0][1] = -3, -5
	enc.ref_poc[1][0], enc.ref_poc[1][1] = -5, -3
	cols, rows := enc.coded_width / 4, enc.coded_height / 4
	enc.cu = {
		cells = storage.cells[:cols * rows],
		cols  = cols,
	}
	for y in 0 ..< rows do for x in 0 ..< cols {
		i := y * cols + x
		intra := scenario == 0 || (x / 2 + y / 2) % 5 == 0
		enc.cu.cells[i] = {
			type    = intra ? .Intra : .Inter,
			depth   = 3,
			pcm     = intra && (x + y) % 7 == 0,
			cbf_y   = (x / 2 + 3 * (y / 2)) % 4 == 0,
			tu_v    = x % 2 == 0 && (x / 2 + y / 2) % 3 != 0,
			tu_h    = y % 2 == 0 && (x / 2 + y / 2) % 3 != 1,
			pu_v    = x % 2 == 0,
			pu_h    = y % 2 == 0,
			pred    = {true, (x / 2 + y / 2) % 3 != 0},
			ref_idx = {i8((x / 2) % 2), i8((y / 2) % 2)},
			mv      = {{i16((x / 2) % 3 * 4), i16((y / 2) % 3 * 4)}, {i16((y / 2) % 2 * 8), i16((x / 2) % 2 * 8)}},
		}
	}
	storage.cells_before = storage.cells
	for &plane, component in storage.initial do for &value, index in plane do value = Sample((index * 73 + component * 191 + 0xDA79) & 0xffff)
	frame := deblock_test_frame(&storage.initial, enc)
	planes := [3]Plane(Sample){frame.y, frame.u, frame.v}
	sw, sh := chroma_sub(layout)
	scale := 1 << uint(depth - 8)
	for plane, component in planes {
		if len(plane.data) == 0 do continue
		w := component == 0 ? enc.coded_width : enc.coded_width / sw
		h := component == 0 ? enc.coded_height : enc.coded_height / sh
		for y in 0 ..< h do for x in 0 ..< w {
			// Smooth steps exercise strong filtering. Alternating ramps keep
			// curvature low but defeat its p3/q3 condition at middle QPs.
			v := 64 + component * 11 + 2 * ((x / 8 + y / 8) % 7)
			if pattern == 1 do v = 64 + component * 11 + x % 8 + y % 8 + 16 * ((x / 8 + y / 8) % 2)
			plane.data[plane.offset + y * plane.stride + x] = Sample(v * scale)
		}
	}
}

@(test)
test_deblock_orientation_row_schedule_and_guards :: proc(t: ^testing.T) {
	enc := new(Encoder)
	storage := new(Deblock_Test_Storage)
	defer free(enc)
	defer free(storage)
	shapes := [8][2]int {
		{1, 1},
		{7, 9},
		{9, 7},
		{15, 17},
		{63, 65},
		{65, 63},
		{130, 70},
		{129, 131},
	}
	layouts := [4]Chroma_Layout{.Monochrome, .YUV_420, .YUV_422, .YUV_444}
	changed: [2]bool
	for shape in shapes do for layout in layouts do for depth in ([2]int{8, 10}) do for scenario in 0 ..< 4 do for pattern in 0 ..< 2 {
		deblock_test_prepare(enc, storage, shape, layout, depth, scenario, pattern)
		for qp in ([3]i32{0, 26, 51}) {
			enc.qp = qp
			storage.expected = storage.initial
			want := deblock_test_frame(&storage.expected, enc)
			deblock_test_raster_oracle(enc, &want)
			if !deblock_test_guards(t, enc, storage, &want) do return
			for mode in 0 ..< 3 {
				storage.actual = storage.initial
				got := deblock_test_frame(&storage.actual, enc)
				if mode == 0 do deblock_frame_on(enc, &got)
				else do deblock_test_schedule(enc, &got, mode)
				for plane, component in storage.actual do for value, index in plane {
					if value != storage.expected[component][index] {
						testing.expectf(t, false, "deblock shape=%v layout=%v depth=%d scenario=%d pattern=%d qp=%d schedule=%d plane=%d index=%d", shape, layout, depth, scenario, pattern, qp, mode, component, index)
						return
					}
					if value != storage.initial[component][index] do changed[pattern] = true
				}
			}
			for value, index in storage.cells do testing.expect_value(t, value, storage.cells_before[index])
		}
	}
	testing.expectf(
		t,
		changed[0] && changed[1],
		"fixtures must exercise filtering rather than only zero-strength/threshold returns",
	)
}

@(test)
test_deblock_on_lanes_matches_raster :: proc(t: ^testing.T) {
	enc := new(Encoder)
	storage := new(Deblock_Test_Storage)
	defer free(enc)
	defer free(storage)
	for layout in ([4]Chroma_Layout{.Monochrome, .YUV_420, .YUV_422, .YUV_444}) do for depth in ([2]int{8, 10}) do for scenario in 0 ..< 4 do for pattern in 0 ..< 2 {
		deblock_test_prepare(enc, storage, {129, 131}, layout, depth, scenario, pattern)
		enc.qp = 26
		storage.expected, storage.actual = storage.initial, storage.initial
		want, got := deblock_test_frame(&storage.expected, enc), deblock_test_frame(&storage.actual, enc)
		deblock_test_raster_oracle(enc, &want)
		On :: struct {
			enc:   ^Encoder,
			frame: ^Frame,
		}
		on := On{enc, &got}
		work.run_lanes(3, proc(data: rawptr) {
			on := (^On)(data)
			if lane, _ := work.lane_here(); lane != 0 {
				follow_sections()
				return
			}
			deblock_frame_on(on.enc, on.frame)
			end_sections()
		}, &on)
		for plane, component in storage.actual do for value, index in plane {
			if value != storage.expected[component][index] {
				testing.expectf(t, false, "deblock on lanes layout=%v depth=%d scenario=%d pattern=%d plane=%d index=%d", layout, depth, scenario, pattern, component, index)
				return
			}
		}
		for value, index in storage.cells do testing.expect_value(t, value, storage.cells_before[index])
	}
}

@(test)
test_stop_marks_encoder_stopped :: proc(t: ^testing.T) {
	Call :: struct {
		enc:              ^Encoder,
		y, u, v:          [^]Sample,
		y_stride, c_stride: int,
		out:              ^[dynamic]u8,
		err:              Error,
	}
	W, H :: 128, 128
	y := make([]Sample, W * H)
	u := make([]Sample, (W / 2) * (H / 2))
	v := make([]Sample, (W / 2) * (H / 2))
	defer {delete(y); delete(u); delete(v)}
	for &p, i in y do p = Sample((i * 7 + 13) & 255)
	for &p, i in u do p = Sample((i * 5 + 120) & 255)
	for &p, i in v do p = Sample((i * 3 + 130) & 255)

	enc := new(Encoder)
	defer free(enc)
	for threads in ([?]int{1, 2, 4, 8}) {
		tiles := threads == 1 ? 1 : 2
		enc^ = {}
		init_encoder(enc, Config{width = W, height = H, bit_depth = 8, qp = 26, deblock = true, tiles_cols = tiles, tiles_rows = tiles})
		defer destroy_encoder(enc)
		out: [dynamic]u8
		defer delete(out)
		testing.expect_value(t, encode_frame(enc, raw_data(y), raw_data(u), raw_data(v), W, W / 2, &out), Error.None)
		before_len := len(out)
		stop := true
		c := Call{enc = enc, y = raw_data(y), u = raw_data(u), v = raw_data(v), y_stride = W, c_stride = W / 2, out = &out}
		work.run_lanes(threads, proc(data: rawptr) {
				c := (^Call)(data)
				err := encode_frame(c.enc, c.y, c.u, c.v, c.y_stride, c.c_stride, c.out)
				if lane, _ := work.lane_here(); lane == 0 do c.err = err
			}, &c, &stop)
		testing.expect_value(t, c.err, Error.Stopped)
		testing.expect_value(t, len(out), before_len)
		testing.expect_value(t, encode_frame(enc, raw_data(y), raw_data(u), raw_data(v), W, W / 2, &out), Error.Stopped)
		testing.expect_value(t, flush_encoder(enc, &out), Error.Stopped)
		testing.expect_value(t, len(out), before_len)

		if threads == 1 {
			dc := Call{enc = enc}
			work.run_lanes(threads, proc(data: rawptr) {
					c := (^Call)(data)
					if deblock_frame_on(c.enc, &c.enc.rec) do c.err = .Stopped
				}, &dc, &stop)
			testing.expect_value(t, dc.err, Error.Stopped)
		}
	}
}

// A hierarchical group codes several pictures in one call, or none, and a
// flush the rest: the lanes follow each, and the stream is the one-lane one.
// Lane 0 with no encoder or no luma leaves no lane waiting.
@(test)
test_hierarchical_on_lanes :: proc(t: ^testing.T) {
	Call :: struct {
		enc:     ^Encoder,
		y, u, v: [^]Sample,
		out:     ^[dynamic]u8,
		flush:   bool,
		err:     Error,
	}
	W, H :: 128, 128
	on :: proc(lanes: int, c: ^Call) -> Error {
		work.run_lanes(lanes, proc(data: rawptr) {
			c := (^Call)(data)
			err: Error
			if c.flush {
				err = flush_encoder(c.enc, c.out)
			} else {
				err = encode_frame(c.enc, c.y, c.u, c.v, W, W / 2, c.out)
			}
			if lane, _ := work.lane_here(); lane == 0 do c.err = err
		}, c)
		return c.err
	}
	y := make([]Sample, W * H)
	u := make([]Sample, (W / 2) * (H / 2))
	v := make([]Sample, (W / 2) * (H / 2))
	defer {delete(y); delete(u); delete(v)}
	want: [dynamic]u8
	defer delete(want)
	enc := new(Encoder)
	defer free(enc)
	for lanes in ([?]int{1, 2, 4, 8}) {
		enc^ = {}
		init_encoder(enc, Config{width = W, height = H, bit_depth = 8, qp = 26, deblock = true, sao = true, tiles_cols = 2, tiles_rows = 2, hierarchical = true})
		defer destroy_encoder(enc)
		out: [dynamic]u8
		defer delete(out)
		c := Call{enc = enc, y = raw_data(y), u = raw_data(u), v = raw_data(v), out = &out}
		for f in 0 ..< 7 {
			for &p, i in y do p = Sample((i * 7 + i / W * 3 + f * 11) & 255)
			for &p, i in u do p = Sample((i * 5 + f * 3 + 120) & 255)
			for &p, i in v do p = Sample((i * 3 + f * 5 + 130) & 255)
			testing.expect_value(t, on(lanes, &c), Error.None)
			if f == 2 {
				refused := Call{out = &out}
				testing.expect_value(t, on(lanes, &refused), Error.None)
				refused = {enc = enc, out = &out}
				testing.expect_value(t, on(lanes, &refused), Error.None)
			}
		}
		c.flush = true
		testing.expect_value(t, on(lanes, &c), Error.None)
		testing.expect(t, len(out) > 0)
		if lanes == 1 {
			append(&want, ..out[:])
		} else {
			testing.expect(t, string(out[:]) == string(want[:]), "the stream differs from the one-lane stream")
		}
	}
}
