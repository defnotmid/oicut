// VP9 decoding (VP9 Bitstream & Decoding Process Specification v0.7):
// profiles 0-3 (8/10/12-bit, 4:2:0/4:2:2/4:4:0/4:4:4), key, intra-only and
// inter frames, compound prediction, scaled references, segmentation,
// show_existing_frame and superframes. Tile columns of a tile row decode
// in parallel on the caller's lanes; each tile owns its contexts,
// counts and scratch, and tile results are combined in tile order.
package vp9_decoder

import work "deps:oplat/work"
import vp9 ".."
import common "../../../common"
import "base:intrinsics"
import "core:slice"

Error :: enum {
	None,
	Invalid_Data,  // malformed, truncated, or refers to missing references
	Unsupported,   // valid but outside the implemented scope
	Out_Of_Memory,
	Stopped,       // the stop flag of the job it ran in cut its work short
}

// A decoded picture, valid until the next decode call. Samples are bytes
// for 8-bit streams (planes8) and u16 otherwise (planes16); strides count
// samples. Chroma planes are ((width + ss_x) >> ss_x) wide.
Picture :: struct {
	width, height:   int,
	bit_depth:       int,
	ss_x, ss_y:      int,
	color_space:     int, // VP9 color_space: 1 BT.601, 2 BT.709, ..., 7 sRGB
	full_range:      bool,
	planes8:         [3][]u8,
	planes16:        [3][]u16,
	strides:         [3]int,
}

// One decoder per stream; an alpha stream uses a second decoder.
Decoder :: struct {
	// State carried between frames.
	contexts:          [4]vp9.Probabilities,
	probs:             vp9.Probabilities,
	loop_filter:       vp9.Loop_Filter,
	segmentation:      vp9.Segmentation,
	refs:              [vp9.NUM_REF_FRAMES]^Frame,
	frames:            [dynamic]^Frame, // buffer pool
	bit_depth:         int,
	ss_x, ss_y:        int,
	color_space:       int,
	full_range:        bool,
	sized:             bool,
	last_width:        int,
	last_height:       int,
	last_show_frame:   bool,
	last_frame_type:   int,
	clear_segment_map: bool,
	// Current frame.
	h:                 Header,
	cur:               ^Frame,
	// Per 8x8 cell, mi_rows x mi_cols, each grid holding what one reader needs.
	motion:            [dynamic]Motion, // for motion vector prediction
	prev_motion:       [dynamic]Motion, // the previous decoded frame's
	sub_mvs:           [dynamic][2][4]vp9.Mv, // written by blocks below 8x8 only (Motion.sub8x8)
	segment_ids:       [dynamic]u8,
	filter_cells:      [dynamic]vp9.Filter_Cell, // for the loop filter
	filter_levels:     vp9.Filter_Levels, // the current frame's, for filter_cells
	dequant:           [vp9.MAX_SEGMENTS][2][2]i32, // [segment][plane_type]{dc, ac}
	ref_scales:        [3]Ref_Scale, // LAST, GOLDEN and ALTREF against the current frame
	prev_segment_ids:  [dynamic]u8,
	above_context:     [dynamic]Edge_Context, // per 8x8 column: the block above's bottom edge
	above_partition:   [dynamic]u8,
	above_nonzero:     [3][dynamic]u8,
	above_seg_pred:    [dynamic]u8,
	counts:            vp9.Counts,
	tiles:             [dynamic]^Tile,
	shown:             ^Frame, // output of the last decode call
}

// A frame buffer: planes sized to whole superblocks so blocks can be
// predicted and reconstructed without edge checks.
@(private)
Frame :: struct {
	storage:     []u8,
	offsets:     [3]int, // bytes
	strides:     [3]int, // samples
	rows:        [3]int,
	width:       int,
	height:      int,
	ss_x, ss_y:  int,
	bit_depth:   int,
	color_space: int,
	full_range:  bool,
	refs:        int, // reference slots holding it
}

init_decoder :: proc(d: ^Decoder) {
	d^ = {
	}
}

destroy_decoder :: proc(d: ^Decoder) {
	for f in d.frames {
		delete(f.storage)
		free(f)
	}
	for t in d.tiles do free(t)
	delete(d.frames)
	delete(d.tiles)
	delete(d.motion)
	delete(d.prev_motion)
	delete(d.sub_mvs)
	delete(d.segment_ids)
	delete(d.above_context)
	delete(d.filter_cells)
	delete(d.prev_segment_ids)
	delete(d.above_partition)
	for &a in d.above_nonzero do delete(a)
	delete(d.above_seg_pred)
	d^ = {}
}

// Decodes one container packet: a frame or a superframe. Returns the shown
// picture, if the packet shows one (hidden alt-ref frames show none).
//
// Every lane of a lane program may make the call, on the same decoder: lane
// 0 parses and returns the picture, and all decode the tiles and filter.
// What the other lanes pass as `data` is not read, and they get no picture.
// Lane 0 with no data only passes the sync points.
decode_packet :: proc(d: ^Decoder, data: []u8) -> (picture: Picture, shown: bool, err: Error) {
	picture, shown, _, err = decode_packet_telling(d, data, false)
	return
}

// As decode_packet, and hands every lane `tell` as lane 0 passed it: for a
// caller whose lanes must agree on what follows the packet, at no further
// sync point.
decode_packet_telling :: proc(d: ^Decoder, data: []u8, tell: bool) -> (picture: Picture, shown, told: bool, err: Error) {
	// The packet's frames: one, or a superframe's.
	split :: proc(data: []u8, frames: ^[8][]u8) -> (count: int, err: Error) {
		if len(data) == 0 do return 0, .Invalid_Data
		last := data[len(data) - 1]
		if last & 0xE0 == 0xC0 {
			bytes := int(last >> 3 & 3) + 1
			n := int(last & 7) + 1
			index_size := 2 + bytes * n
			if index_size <= len(data) && data[len(data) - index_size] == last {
				at := len(data) - index_size + 1
				offset := 0
				for _ in 0 ..< n {
					size := 0
					for k in 0 ..< bytes do size |= int(data[at + k]) << uint(8 * k)
					at += bytes
					if size > len(data) - index_size - offset do return 0, .Invalid_Data
					frames[count] = data[offset:][:size]
					count += 1
					offset += size
				}
			}
		}
		if count == 0 {
			frames[0] = data
			count = 1
		}
		return
	}
	lane, _ := work.lane_here()
	frames: [8][]u8
	count, at := 0, 0
	if lane == 0 {
		count, err = split(data, &frames)
		if err == .None do d.shown = nil
	}
	// Each frame in turn: lane 0 hands decode_frame the next, or none, and
	// tells the lanes with it whether it is the last.
	for {
		frame: []u8
		if lane == 0 && err == .None {
			for at < count && len(frames[at]) == 0 do at += 1
			if at < count {
				frame = frames[at]
				at += 1
			}
			for at < count && len(frames[at]) == 0 do at += 1
		}
		ferr, last, frame_told := decode_frame(d, frame, at >= count, tell)
		told = frame_told
		if lane == 0 && err == .None do err = ferr
		if last do break
	}
	if lane != 0 || err != .None do return {}, false, told, err
	if d.shown == nil do return {}, false, told, .None
	return picture_of(d.shown), true, told, .None
}

@(private)
picture_of :: proc(f: ^Frame) -> (p: Picture) {
	p = {
		width       = f.width,
		height      = f.height,
		bit_depth   = f.bit_depth,
		ss_x        = f.ss_x,
		ss_y        = f.ss_y,
		color_space = f.color_space,
		full_range  = f.full_range,
		strides     = f.strides,
	}
	for i in 0 ..< 3 {
		if f.bit_depth == 8 {
			p.planes8[i] = plane(f, i, u8)
		} else {
			p.planes16[i] = plane(f, i, u16)
		}
	}
	return
}

@(private)
plane :: #force_inline proc(f: ^Frame, i: int, $T: typeid) -> []T #no_bounds_check {
	bytes := f.strides[i] * f.rows[i] * size_of(T)
	return slice.reinterpret([]T, f.storage[f.offsets[i]:][:bytes])
}

// What lane 0 found in a frame's headers, for every lane.
@(private)
Frame_Plan :: struct {
	tiles:  ^Tile_Job, // nil: no tiles (no frame, a shown existing one, or an error)
	rows:   int, // tile rows
	shared: bool, // the lanes claim each row's tiles; else lane 0 has decoded them
	high:   bool, // u16 samples
	last:   bool, // the packet's last frame
	tell:   bool, // decode_packet_telling's
	// The frame's vp9.Filter_Wavefront, of u8 or u16, when lane 0 has
	// decoded the tiles and has one.
	filter: rawptr,
}

// One frame, every lane: lane 0 does the headers and the frame's end, and
// all the tile rows and the loop filter. `data`, `last` and `tell` are lane
// 0's: with no data it has no frame, and the lanes only pass the sync point.
// `last` and `tell` come back to every lane.
//
// A frame with one tile column has nothing for the other lanes before the
// loop filter, so lane 0 decodes its tiles before the frame's one broadcast,
// and the lanes meet only for the filter.
@(private)
decode_frame :: proc(d: ^Decoder, data: []u8, last, tell: bool) -> (err: Error, was_last, told: bool) {
	lane, _ := work.lane_here()
	job: Tile_Job
	wave8: vp9.Filter_Wavefront(u8) = ---
	wave16: vp9.Filter_Wavefront(u16) = ---
	plan := Frame_Plan{last = last, tell = tell}
	if lane == 0 && len(data) > 0 {
		tiles: []u8
		has_tiles: bool
		tiles, has_tiles, err = begin_frame(d, data)
		if err == .None && has_tiles {
			job = {d = d, rest = tiles}
			err = set_tile_row(&job, 0)
			if err == .None {
				plan.tiles, plan.rows = &job, 1 << uint(d.h.tile_rows_log2)
				plan.shared, plan.high = d.h.tile_cols_log2 > 0, d.bit_depth != 8
				if !plan.shared {
					err = decode_tile_rows(&job, plan)
					plan.filter = frame_filter(d, err, &wave8, &wave16)
				}
			}
		}
	}
	work.lane_broadcast(&plan)
	j := plan.tiles
	if j == nil do return err, plan.last, plan.tell
	// Each lane keeps the filter's address by value: with none, lane 0 has
	// left the frame when the others look.
	filter := plan.filter
	if plan.shared {
		rows_err := decode_tile_rows(j, plan)
		if lane == 0 {
			err = rows_err
			filter = frame_filter(d, err, &wave8, &wave16)
		}
		work.lane_broadcast(&filter)
	}
	if filter != nil {
		if plan.high {
			vp9.filter_wavefront_rows((^vp9.Filter_Wavefront(u16))(filter))
		} else {
			vp9.filter_wavefront_rows((^vp9.Filter_Wavefront(u8))(filter))
		}
		work.lane_sync()
		if lane == 0 && work.stopped() do err = .Stopped
	}
	if lane != 0 || err != .None do return err, plan.last, plan.tell
	end_frame(d)
	return .None, plan.last, plan.tell
}

// The frame's tile rows from the first, which lane 0 has set: by every lane
// when the plan shares them, with a sync point between lane 0's parts, and
// else by lane 0 alone. The error is lane 0's.
@(private)
decode_tile_rows :: proc(j: ^Tile_Job, plan: Frame_Plan) -> (err: Error) {
	lane, _ := work.lane_here()
	for row in 0 ..< plan.rows {
		if row > 0 {
			// Lane 0 sets the row's tiles, or none after an error.
			if lane == 0 {
				j.count = 0
				if err == .None do err = set_tile_row(j, row)
			}
			if plan.shared do work.lane_sync()
		}
		if j.count == 0 do break
		for !work.stopped() {
			i := intrinsics.atomic_add_explicit(&j.next, 1, .Relaxed)
			if i >= j.count do break
			if plan.high {
				decode_tile(j.tiles[i], u16)
			} else {
				decode_tile(j.tiles[i], u8)
			}
		}
		if plan.shared do work.lane_sync()
		if lane == 0 do err = end_tile_row(j)
	}
	return
}

// Lane 0's part of a frame before its tiles: the headers, the frame's
// buffers and probabilities. A shown existing frame has no tiles.
@(private)
begin_frame :: proc(d: ^Decoder, data: []u8) -> (tiles: []u8, has_tiles: bool, err: Error) {
	uncompressed_header(d, data) or_return
	h := &d.h
	if h.show_existing_frame {
		f := d.refs[h.frame_to_show]
		if f == nil do return nil, false, .Invalid_Data
		d.shown = f
		return nil, false, .None
	}
	if h.compressed_size == 0 || h.uncompressed_size + h.compressed_size > len(data) do return nil, false, .Invalid_Data
	if h.width > 16384 || h.height > 16384 do return nil, false, .Unsupported
	allocate_frame(d) or_return
	allocate_grids(d) or_return
	d.filter_levels = vp9.filter_levels(&d.loop_filter, &d.segmentation)
	for seg in 0 ..< vp9.MAX_SEGMENTS {
		q := vp9.segment_qindex(&d.segmentation, h.base_q_idx, seg)
		d.dequant[seg][0] = {vp9.dc_q(d.bit_depth, q + h.delta_q_y_dc), vp9.ac_q(d.bit_depth, q)}
		d.dequant[seg][1] = {vp9.dc_q(d.bit_depth, q + h.delta_q_uv_dc), vp9.ac_q(d.bit_depth, q + h.delta_q_uv_ac)}
	}
	if !h.frame_is_intra do for i in 0 ..< 3 {
		if ref := d.refs[h.ref_frame_idx[i]]; ref != nil do d.ref_scales[i] = ref_scale(ref, h)
	}

	// Probabilities: the frame context, then the compressed header's updates.
	d.probs = d.contexts[h.frame_context_idx]
	d.counts = {}
	b: common.Bool_Decoder
	if !init_bool(&b, data[h.uncompressed_size:][:h.compressed_size]) do return nil, false, .Invalid_Data
	compressed_header(d, &b)
	if common.bool_overrun(&b) do return nil, false, .Invalid_Data
	return data[h.uncompressed_size + h.compressed_size:], true, .None
}

// Lane 0's part after them: adaptation, and the references for the next frame.
@(private)
end_frame :: proc(d: ^Decoder) {
	h := &d.h
	// Backward adaptation (6.1.2) from the context loaded before this frame.
	if !h.error_resilient && !h.frame_parallel {
		saved := &d.contexts[h.frame_context_idx]
		vp9.load_probs(&d.probs, saved)
		vp9.adapt_coef_probs(&d.probs, &d.counts, h.frame_is_intra, d.last_frame_type == 0)
		if !h.frame_is_intra {
			vp9.load_probs2(&d.probs, saved)
			vp9.adapt_noncoef_probs(&d.probs, &d.counts, h.interp_filter == vp9.SWITCHABLE, h.tx_mode == vp9.TX_MODE_SELECT, h.allow_high_precision_mv)
		}
	}
	if h.refresh_frame_context do d.contexts[h.frame_context_idx] = d.probs

	// Segmentation map, references and motion vectors for the next frame.
	seg := &d.segmentation
	if seg.enabled && seg.update_map {
		d.segment_ids, d.prev_segment_ids = d.prev_segment_ids, d.segment_ids
	}
	for i in 0 ..< vp9.NUM_REF_FRAMES {
		if h.refresh_frame_flags >> uint(i) & 1 == 0 do continue
		if d.refs[i] != nil do d.refs[i].refs -= 1
		d.refs[i] = d.cur
		d.cur.refs += 1
	}
	d.motion, d.prev_motion = d.prev_motion, d.motion
	d.last_show_frame = h.show_frame
	d.last_frame_type = h.frame_type
	d.sized = true
	d.last_width, d.last_height = h.width, h.height
	if h.show_frame do d.shown = d.cur
}

// Takes a buffer no reference slot holds and that is not the picture the
// caller may still be reading, and shapes it for the current frame.
@(private)
allocate_frame :: proc(d: ^Decoder) -> Error {
	h := &d.h
	f: ^Frame
	for candidate in d.frames {
		if candidate.refs == 0 && candidate != d.shown {f = candidate; break}
	}
	if f == nil {
		f = new(Frame)
		if f == nil do return .Out_Of_Memory
		append(&d.frames, f)
	}
	luma_w, luma_h := h.sb64_cols * 64, h.sb64_rows * 64
	bytes_per := d.bit_depth == 8 ? 1 : 2
	total := 0
	for i in 0 ..< 3 {
		w := i == 0 ? luma_w : luma_w >> uint(d.ss_x)
		rows := i == 0 ? luma_h : luma_h >> uint(d.ss_y)
		f.offsets[i] = total
		f.strides[i] = w
		f.rows[i] = rows
		total += w * rows * bytes_per
	}
	if len(f.storage) < total {
		delete(f.storage)
		f.storage = make([]u8, total)
		if f.storage == nil do return .Out_Of_Memory
	}
	f.width, f.height = h.width, h.height
	f.ss_x, f.ss_y, f.bit_depth = d.ss_x, d.ss_y, d.bit_depth
	f.color_space, f.full_range = d.color_space, d.full_range
	d.cur = f
	return .None
}

@(private)
allocate_grids :: proc(d: ^Decoder) -> Error {
	h := &d.h
	cells := h.mi_rows * h.mi_cols
	if len(d.motion) != cells {
		// A new size: previous motion vectors are not used (compute_image_size).
		if resize(&d.motion, cells) != nil || resize(&d.prev_motion, cells) != nil || resize(&d.sub_mvs, cells) != nil || resize(&d.segment_ids, cells) != nil || resize(&d.filter_cells, cells) != nil || resize(&d.prev_segment_ids, cells) != nil do return .Out_Of_Memory
	}
	if d.clear_segment_map {
		for &s in d.prev_segment_ids do s = 0
		d.clear_segment_map = false
	}
	cols8 := h.sb64_cols * 8
	if resize(&d.above_context, cols8) != nil do return .Out_Of_Memory
	if resize(&d.above_partition, cols8) != nil || resize(&d.above_seg_pred, cols8) != nil do return .Out_Of_Memory
	for &a in d.above_nonzero do if resize(&a, cols8 * 2) != nil do return .Out_Of_Memory
	return .None
}

// Lane 0, after the tiles: the frame's loop filter for the lanes, in the
// wavefront of its sample type, or none after an error and for level 0.
@(private)
frame_filter :: proc(d: ^Decoder, err: Error, wave8: ^vp9.Filter_Wavefront(u8), wave16: ^vp9.Filter_Wavefront(u16)) -> rawptr {
	wavefront :: proc(d: ^Decoder, w: ^vp9.Filter_Wavefront($T)) -> rawptr {
		h := &d.h
		f := vp9.Loop_Filter_Frame(T) {
			cells     = d.filter_cells[:],
			mi_rows   = h.mi_rows,
			mi_cols   = h.mi_cols,
			ss_x      = d.ss_x,
			ss_y      = d.ss_y,
			bit_depth = d.bit_depth,
			limits    = vp9.filter_limits(d.loop_filter.sharpness),
		}
		for i in 0 ..< 3 {
			f.planes[i] = plane(d.cur, i, T)
			f.strides[i] = d.cur.strides[i]
		}
		return vp9.filter_wavefront(w, f, h.sb64_rows, h.sb64_cols) ? w : nil
	}
	if err != .None || d.loop_filter.level == 0 do return nil
	return d.bit_depth != 8 ? wavefront(d, wave16) : wavefront(d, wave8)
}

// ---- Tiles --------------------------------------------------------------------------

// A frame's tiles, a tile row at a time: lane 0 sets a row's tiles and every
// lane claims them.
@(private)
Tile_Job :: struct {
	d:     ^Decoder,
	rest:  []u8, // the tile data not yet given to a row
	tiles: []^Tile, // this row's
	count: int, // of this row's tiles; 0 when there is no row to decode
	next:  int, // atomic: the next tile to claim
}

// Lane 0's part before a tile row: the row's tiles, and before the first
// the contexts above.
@(private)
set_tile_row :: proc(job: ^Tile_Job, row: int) -> Error {
	d := job.d
	h := &d.h
	cols, rows := 1 << uint(h.tile_cols_log2), 1 << uint(h.tile_rows_log2)
	if row == 0 {
		for &a in d.above_nonzero do for &v in a do v = 0
		for &v in d.above_partition do v = 0
		for &v in d.above_seg_pred do v = 0
		for len(d.tiles) < cols {
			t := new(Tile)
			if t == nil do return .Out_Of_Memory
			append(&d.tiles, t)
		}
	}
	rest := job.rest
	offset :: proc(n, mis, log2: int) -> int {
		sbs := (mis + 7) >> 3
		return min(((n * sbs) >> uint(log2)) << 3, mis)
	}
	for col in 0 ..< cols {
		t := d.tiles[col]
		size := len(rest)
		if row != rows - 1 || col != cols - 1 {
			if len(rest) < 4 do return .Invalid_Data
			size = int(rest[0]) << 24 | int(rest[1]) << 16 | int(rest[2]) << 8 | int(rest[3])
			rest = rest[4:]
			if size > len(rest) do return .Invalid_Data
		}
		t.d = d
		t.data = rest[:size]
		t.mi_row_start = offset(row, h.mi_rows, h.tile_rows_log2)
		t.mi_row_end = offset(row + 1, h.mi_rows, h.tile_rows_log2)
		t.mi_col_start = offset(col, h.mi_cols, h.tile_cols_log2)
		t.mi_col_end = offset(col + 1, h.mi_cols, h.tile_cols_log2)
		t.err = .None
		rest = rest[size:]
	}
	job.rest = rest
	job.tiles, job.count, job.next = d.tiles[:cols], cols, 0
	return .None
}

// Lane 0's part after one: the tiles' errors and counts.
@(private)
end_tile_row :: proc(job: ^Tile_Job) -> Error {
	d := job.d
	stopped := work.stopped()
	for t in job.tiles {
		if t.err != .None {
			t.coefs = {}
			return t.err
		}
		vp9.add_counts(&d.counts, &t.counts)
	}
	// Tiles a stop skipped are untouched; the frame is dropped as on an error.
	return stopped ? .Stopped : .None
}

// A reference's scale against the current frame in 1/16384 steps, and the
// reference samples one predicted sample advances in 1/16 samples (8.5.2.3).
// Fixed for the frame, so prediction does not divide per block.
@(private)
Ref_Scale :: struct {
	x, y:           int,
	step_x, step_y: int,
}

@(private)
ref_scale :: proc(ref: ^Frame, h: ^Header) -> (s: Ref_Scale) {
	s.x, s.y = (ref.width << 14) / h.width, (ref.height << 14) / h.height
	s.step_x, s.step_y = (16 * s.x) >> 14, (16 * s.y) >> 14
	return
}

// What motion vector prediction reads of an 8x8 cell (6.4.21, 6.5.1): the
// block's reference frames and motion vectors (its last sub-block's), and its
// mode for the inter mode context. Blocks below 8x8 also keep their four
// sub-block vectors in Decoder.sub_mvs.
@(private)
Motion :: struct {
	mv:        [2]vp9.Mv,
	ref_frame: [2]i8, // INTRA_FRAME (0) or LAST..ALTREF; [1] is NONE (-1) unless compound
	y_mode:    u8,
	sub8x8:    bool,
}

// What the next block's contexts read of the neighbouring block along one
// edge (the spec's AboveX / LeftX): kept per 8x8 column above the current row
// and per row of the tile's superblock row on the left, as the partition and
// nonzero contexts are.
@(private)
Edge_Context :: struct {
	ref_frame:     [2]i8,
	modes:         [2]u8, // the sub-block modes along the edge: bottom row above, right column on the left
	tx_size:       u8,
	interp_filter: u8,
	skip:          bool,
}

// A VP9 bool decoder starts with a marker bit that must be zero (9.2.1).
@(private)
init_bool :: proc(b: ^common.Bool_Decoder, data: []u8) -> bool {
	if len(data) < 1 do return false
	common.bool_start(b, data)
	return common.bool_decode(b, 128) == 0
}
