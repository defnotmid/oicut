package h264_encoder

import work "deps:oplat/work"
import h264 ".."
import decoder "../decoder"
import "core:mem"
import "core:slice"
import "core:testing"

@(private)
lane_test_fill :: proc(source: ^h264.YUV_Buffer, index: int) {
	for row in 0 ..< source.height do for col in 0 ..< source.width do source.y[row * source.y_stride + col] = u8((col * 7 + row * 11 + index * 19 + ((col + index) % 13) * 5) & 255)
	for row in 0 ..< source.height / 2 do for col in 0 ..< source.width / 2 {
		source.u[row * source.uv_stride + col] = u8((col * 13 + row * 3 + index * 17) & 255)
		source.v[row * source.uv_stride + col] = u8((col * 5 + row * 17 + index * 23) & 255)
	}
}

@(private)
lane_test_same_picture :: proc(t: ^testing.T, a, b: ^h264.YUV_Buffer, width, height: int) {
	for row in 0 ..< height do for col in 0 ..< width do testing.expect_value(t, a.y[row * a.y_stride + col], b.y[row * b.y_stride + col])
	for row in 0 ..< height / 2 do for col in 0 ..< width / 2 {
		testing.expect_value(t, a.u[row * a.uv_stride + col], b.u[row * b.uv_stride + col])
		testing.expect_value(t, a.v[row * a.uv_stride + col], b.v[row * b.uv_stride + col])
	}
}

@(private)
lane_test_same_history :: proc(t: ^testing.T, a, b: ^Encoder_State) {
	testing.expect_value(t, a.frames_coded, b.frames_coded)
	testing.expect_value(t, a.frame_num, b.frame_num)
	testing.expect_value(t, a.idr_pic_id, b.idr_pic_id)
	testing.expect_value(t, a.next_pic_id, b.next_pic_id)
	testing.expect_value(t, a.rate, b.rate)
	testing.expect_value(t, a.num_refs, b.num_refs)
	for r in 0 ..< a.num_refs {
		testing.expect_value(t, a.refs[r].pic_id, b.refs[r].pic_id)
		testing.expect_value(t, a.refs[r].frame_num, b.refs[r].frame_num)
		lane_test_same_picture(t, &a.refs[r].buf, &b.refs[r].buf, a.config.width, a.config.height)
	}
}

@(test)
test_borrowed_lanes_match_contiguous_stream_and_decode :: proc(t: ^testing.T) {
	// Uneven row bands and periodic IDR exercise both ordered parameter lanes
	// and references. Worker count changes scheduling, never bitstream layout.
	// On one lane and on several: the lane count changes scheduling, never the output.
	for workers in ([2]int{0, 3}) {
		lanes := workers + 1
		config := Encoder_Config {
			width          = 48,
			height         = 80,
			qp             = 26,
			num_ref_frames = 2,
			slice_count    = 3,
			bitrate_kbps   = 80,
			fps            = 30,
			gop_size       = 3,
		}
		stream_encoder, lane_encoder: Encoder_State
		testing.expect_value(t, init_encoder(&stream_encoder, config), Error.None)
		testing.expect_value(t, init_encoder(&lane_encoder, config), Error.None)
		defer destroy_encoder(&stream_encoder)
		defer destroy_encoder(&lane_encoder)
		source := h264.alloc_yuv_buffer(config.width, config.height)
		defer h264.free_yuv_buffer(&source)
		stream, gathered: [dynamic]u8
		defer delete(stream)
		defer delete(gathered)
		decoded: decoder.Decoder_State
		decoder.init_decoder(&decoded)
		defer decoder.destroy_decoder(&decoded)
		for frame in 0 ..< 6 {
			lane_test_fill(&source, frame)
			idr := frame % 3 == 0
			testing.expect_value(
				t,
				encode_frame_on(lanes, 
					&stream_encoder,
					source.y,
					source.u,
					source.v,
					source.y_stride,
					source.uv_stride,
					idr,
					&stream,
				),
				Error.None,
			)
			lanes, err := encode_frame_lanes_on(lanes, 
				&lane_encoder,
				source.y,
				source.u,
				source.v,
				source.y_stride,
				source.uv_stride,
				idr,
			)
			testing.expect_value(t, err, Error.None)
			testing.expect(t, raw_data(lanes) == raw_data(lane_encoder.nal_lanes))
			testing.expect_value(t, len(lanes), lane_encoder.frame.num_slices + (idr ? 2 : 0))
			for nal, index in lanes {
				testing.expect(
					t,
					len(nal) >= 5 && nal[0] == 0 && nal[1] == 0 && nal[2] == 0 && nal[3] == 1,
				)
				if idr && index < 2 {
					testing.expect(
						t,
						raw_data(nal) == raw_data(lane_encoder.parameter_nals[index]),
					)
				} else {
					testing.expect(
						t,
						raw_data(nal) == raw_data(lane_encoder.slices[index - (idr ? 2 : 0)].nal),
					)
				}
				append(&gathered, ..nal)
				ready, decode_error := decoder.decode_nal(&decoded, nal[4:])
				testing.expect_value(t, decode_error, decoder.Error.None)
				if ready {
					lane_test_same_picture(
						t,
						&lane_encoder.curr.buf,
						&decoded.output.buf,
						config.width,
						config.height,
					)
					testing.expect(t, decoder.next_output_frame(&decoded) == nil)
				}
			}
			testing.expect(t, slice.equal(stream[:], gathered[:]))
			lane_test_same_history(t, &stream_encoder, &lane_encoder)
			// Flush one completed native frame before its borrowed encoder lanes
			// and decoder output storage can be reused by the next frame.
			if decoder.flush_decoder(&decoded) {
				lane_test_same_picture(
					t,
					&lane_encoder.curr.buf,
					&decoded.output.buf,
					config.width,
					config.height,
				)
				testing.expect(t, decoder.next_output_frame(&decoded) == nil)
			}
		}
	}
}

@(test)
test_lane_cancellation_and_output_ownership_refusals :: proc(t: ^testing.T) {
	config := Encoder_Config {
		width          = 32,
		height         = 48,
		qp             = 26,
		slice_count    = 2,
		num_ref_frames = 2,
	}
	state, control: Encoder_State
	testing.expect_value(t, init_encoder(&state, config), Error.None)
	testing.expect_value(t, init_encoder(&control, config), Error.None)
	defer destroy_encoder(&state)
	defer destroy_encoder(&control)
	source := h264.alloc_yuv_buffer(config.width, config.height)
	defer h264.free_yuv_buffer(&source)
	lane_test_fill(&source, 0)
	stream, gathered: [dynamic]u8
	defer delete(stream)
	defer delete(gathered)
	testing.expect_value(
		t,
		begin_encode_frame(
			&state,
			source.y,
			source.u,
			source.v,
			source.y_stride,
			source.uv_stride,
			true,
		),
		Error.None,
	)
	ready, err := advance_encode_frame(&state, 1)
	testing.expect_value(t, err, Error.None)
	testing.expect(t, !ready)
	testing.expect_value(t, cancel_encode_frame(&state), Error.None)
	testing.expect_value(t, state.frames_coded, 0)
	testing.expect_value(t, state.num_refs, 0)
	testing.expect_value(t, state.frame.phase, Encoder_Phase.Idle)
	testing.expect_value(
		t,
		begin_encode_frame(
			&state,
			source.y,
			source.u,
			source.v,
			source.y_stride,
			source.uv_stride,
			true,
		),
		Error.None,
	)
	testing.expect_value(t, complete_encode_frame_work(&state, .None), Error.None)
	lanes, commit_error := commit_frame_lanes(&state)
	testing.expect_value(t, commit_error, Error.None)
	for lane in lanes do append(&gathered, ..lane)
	testing.expect_value(
		t,
		encode_frame(
			&control,
			source.y,
			source.u,
			source.v,
			source.y_stride,
			source.uv_stride,
			true,
			&stream,
		),
		Error.None,
	)
	testing.expect(t, slice.equal(gathered[:], stream[:]))
	lane_test_same_history(t, &state, &control)
	before := state.frames_coded
	testing.expect_value(
		t,
		encode_frame(
			&state,
			source.y,
			source.u,
			source.v,
			source.y_stride,
			source.uv_stride,
			false,
			&stream,
		),
		Error.Output_Owner_Mismatch,
	)
	testing.expect_value(t, state.frames_coded, before)
	_, checkpoint_error := capture_encoder_checkpoint(&state, &stream)
	testing.expect_value(t, checkpoint_error, Error.Borrowed_Output_Checkpoints)
	_, lane_error := encode_frame_lanes(
		&control,
		source.y,
		source.u,
		source.v,
		source.y_stride,
		source.uv_stride,
		false,
	)
	testing.expect_value(t, lane_error, Error.Output_Owner_Mismatch)
	testing.expect_value(t, control.frames_coded, before)

	retained: Encoder_State
	config.checkpoint_capacity = 1
	testing.expect_value(t, init_encoder(&retained, config), Error.None)
	defer destroy_encoder(&retained)
	_, lane_error = encode_frame_lanes(
		&retained,
		source.y,
		source.u,
		source.v,
		source.y_stride,
		source.uv_stride,
		true,
	)
	testing.expect_value(t, lane_error, Error.Borrowed_Output_Checkpoints)
	testing.expect_value(t, retained.frame.phase, Encoder_Phase.Idle)
	testing.expect_value(
		t,
		begin_encode_frame(
			&retained,
			source.y,
			source.u,
			source.v,
			source.y_stride,
			source.uv_stride,
			true,
		),
		Error.None,
	)
	testing.expect_value(t, complete_encode_frame_work(&retained, .None), Error.None)
	_, lane_error = commit_frame_lanes(&retained)
	testing.expect_value(t, lane_error, Error.Borrowed_Output_Checkpoints)
	testing.expect_value(t, retained.frame.phase, Encoder_Phase.Ready)
	other_stream: [dynamic]u8
	defer delete(other_stream)
	testing.expect_value(t, commit_encode_frame(&retained, &other_stream), Error.None)
	testing.expect(t, slice.equal(other_stream[:], stream[:]))
}

@(test)
test_encoder_typed_admission_preserves_existing_state :: proc(t: ^testing.T) {
	state: Encoder_State
	for config in ([]Encoder_Config{{width = 0, height = 16}, {width = 15, height = 16}, {width = 16, height = 17}, {width = 16, height = 16, qp = -1}, {width = 16, height = 16, qp = 52}, {width = max(int) - 1, height = 16}}) {
		testing.expect_value(t, init_encoder(&state, config), Error.Invalid_Config)
		testing.expect(t, state.macroblocks == nil && state.pictures == nil)
	}
	testing.expect_value(
		t,
		begin_encode_frame(&state, nil, nil, nil, 16, 8, true),
		Error.Invalid_State,
	)
	testing.expect_value(t, init_encoder(&state, {width = 16, height = 16, qp = 26}), Error.None)
	defer destroy_encoder(&state)
	pictures := raw_data(state.pictures)
	testing.expect_value(t, init_encoder(&state, {width = 32, height = 32, qp = 26}), Error.Busy)
	testing.expect(t, raw_data(state.pictures) == pictures && state.config.width == 16)
	testing.expect_value(
		t,
		begin_encode_frame(&state, nil, nil, nil, 16, 8, false),
		Error.First_Frame_Must_Be_IDR,
	)
	testing.expect_value(
		t,
		begin_encode_frame(&state, nil, nil, nil, 16, 8, true),
		Error.Invalid_Input,
	)
	ready, err := advance_encode_frame(&state, 1)
	testing.expect(t, !ready)
	testing.expect_value(t, err, Error.Invalid_State)
	_, err = commit_frame_lanes(&state)
	testing.expect_value(t, err, Error.Invalid_State)
	testing.expect_value(t, release_encoder_checkpoint(&state, {}), Error.Invalid_Checkpoint)
	testing.expect(t, error_description(.None) == "" && error_description(.Invalid_Input) != "")
}

@(test)
test_stop_resumes_advance_encode_frame :: proc(t: ^testing.T) {
	Call :: struct {
		state: ^Encoder_State,
		ready: bool,
		err:   Error,
	}
	stopped_advance :: proc(lanes: int, state: ^Encoder_State) -> (bool, Error) {
		stop := true
		c := Call{state = state}
		work.run_lanes(lanes, proc(data: rawptr) {
				c := (^Call)(data)
				ready, err := advance_encode_frame(c.state, 2)
				if lane, _ := work.lane_here(); lane == 0 do c.ready, c.err = ready, err
			}, &c, &stop)
		return c.ready, c.err
	}
	config := Encoder_Config {
		width          = 64,
		height         = 64,
		qp             = 26,
		num_ref_frames = 2,
		slice_count    = 4,
		bitrate_kbps   = 80,
		fps            = 30,
		gop_size       = 4,
	}
	source := h264.alloc_yuv_buffer(config.width, config.height)
	defer h264.free_yuv_buffer(&source)
	lane_test_fill(&source, 3)

	for threads in ([?]int{1, 2, 4, 8}) {
		ref_enc, cut_enc: Encoder_State
		testing.expect_value(t, init_encoder(&ref_enc, config), Error.None)
		testing.expect_value(t, init_encoder(&cut_enc, config), Error.None)
		defer destroy_encoder(&ref_enc)
		defer destroy_encoder(&cut_enc)
		ref_stream, cut_stream: [dynamic]u8
		defer delete(ref_stream)
		defer delete(cut_stream)

		testing.expect_value(t, encode_frame(&ref_enc, source.y, source.u, source.v, source.y_stride, source.uv_stride, true, &ref_stream), Error.None)
		testing.expect_value(t, begin_encode_frame(&cut_enc, source.y, source.u, source.v, source.y_stride, source.uv_stride, true), Error.None)

		// Advance one coding batch, then stop during Coding and verify resume.
		r0, e0 := advance_encode_frame(&cut_enc, 2)
		testing.expect(t, !r0 && e0 == .None && cut_enc.frame.phase == .Coding)
		rs, es := stopped_advance(threads, &cut_enc)
		testing.expect(t, !rs && es == .Stopped && cut_enc.frame.phase == .Coding)
		for cut_enc.frame.phase == .Coding {
			r1, e1 := advance_encode_frame(&cut_enc, 2)
			testing.expect(t, !r1 && e1 == .None)
		}
		testing.expect_value(t, cut_enc.frame.phase, Encoder_Phase.Filtering)

		// Stop during Interpolating after filtering runs; rerun finishes identically.
		ri, ei := stopped_advance(threads, &cut_enc)
		testing.expect(t, !ri && ei == .Stopped && cut_enc.frame.phase == .Interpolating)
		rd, ed := advance_encode_frame(&cut_enc, 2)
		testing.expect(t, rd && ed == .None)
		testing.expect_value(t, commit_encode_frame(&cut_enc, &cut_stream), Error.None)
		testing.expect(t, slice.equal(cut_stream[:], ref_stream[:]))
	}
}

// Makes the call on every lane of `lanes`, as a lane program does, and
// returns lane 0's result.
encode_frame_on :: proc(lanes: int, state: ^Encoder_State, src_y, src_u, src_v: [^]u8, y_stride, uv_stride: int, is_idr: bool, out: ^[dynamic]u8) -> Error {
	Call :: struct {
		state:               ^Encoder_State,
		y, u, v:             [^]u8,
		y_stride, uv_stride: int,
		is_idr:              bool,
		out:                 ^[dynamic]u8,
		allocator:           mem.Allocator,
		err:                 Error,
	}
	c := Call{state, src_y, src_u, src_v, y_stride, uv_stride, is_idr, out, context.allocator, .None}
	work.run_lanes(lanes, proc(data: rawptr) {
		c := (^Call)(data)
		context.allocator = c.allocator
		err := encode_frame(c.state, c.y, c.u, c.v, c.y_stride, c.uv_stride, c.is_idr, c.out)
		if lane, _ := work.lane_here(); lane == 0 do c.err = err
	}, &c)
	return c.err
}

encode_frame_lanes_on :: proc(lanes: int, state: ^Encoder_State, src_y, src_u, src_v: [^]u8, y_stride, uv_stride: int, is_idr: bool) -> ([][]u8, Error) {
	Call :: struct {
		state:               ^Encoder_State,
		y, u, v:             [^]u8,
		y_stride, uv_stride: int,
		is_idr:              bool,
		allocator:           mem.Allocator,
		lanes:               [][]u8,
		err:                 Error,
	}
	c := Call{state, src_y, src_u, src_v, y_stride, uv_stride, is_idr, context.allocator, nil, .None}
	work.run_lanes(lanes, proc(data: rawptr) {
		c := (^Call)(data)
		context.allocator = c.allocator
		lanes, err := encode_frame_lanes(c.state, c.y, c.u, c.v, c.y_stride, c.uv_stride, c.is_idr)
		if lane, _ := work.lane_here(); lane == 0 do c.lanes, c.err = lanes, err
	}, &c)
	return c.lanes, c.err
}

// A refused frame leaves no lane waiting, and the encoder takes the next.
@(test)
test_refused_frames_on_lanes :: proc(t: ^testing.T) {
	source := h264.alloc_yuv_buffer(64, 64)
	defer h264.free_yuv_buffer(&source)
	lane_test_fill(&source, 1)
	for lanes in ([?]int{1, 2, 4, 8}) {
		state: Encoder_State
		testing.expect_value(t, init_encoder(&state, {width = 64, height = 64, qp = 26, slice_count = 4}), Error.None)
		defer destroy_encoder(&state)
		stream: [dynamic]u8
		defer delete(stream)
		testing.expect_value(t, encode_frame_on(lanes, &state, nil, nil, nil, 64, 32, true, &stream), Error.Invalid_Input)
		testing.expect_value(t, encode_frame_on(lanes, &state, source.y, source.u, source.v, source.y_stride, source.uv_stride, false, &stream), Error.First_Frame_Must_Be_IDR)
		testing.expect_value(t, encode_frame_on(lanes, &state, source.y, source.u, source.v, source.y_stride, source.uv_stride, true, nil), Error.Output_Required)
		testing.expect_value(t, encode_frame_on(lanes, &state, source.y, source.u, source.v, source.y_stride, source.uv_stride, true, &stream), Error.None)
		testing.expect(t, len(stream) > 0)
	}
}
