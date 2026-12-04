package media_vulkan

import avc "../../video/h264"
import avcd "../../video/h264/decoder"
import vk "vendor:vulkan"

H264_Decoder_Config :: struct {
	shared_context:           ^Context, // optional shared device, held until this frontend is destroyed
	device_index:             int,
	width, height, bit_depth: int, // zero accepts the stream's value
	profile_idc:              int, // zero accepts the stream's profile
	max_packet_bytes:         int, // zero admits up to 128 MiB per coded picture
	no_reordering:            bool, // the caller asserts the stream has no reordered pictures
}
// Parsing, POC, MMCO, reference lists and display order use the native AVC
// owners. Only picture assembly and the association with Vulkan slots live here.
// decode_h264_nal takes the stream; receive_h264_frame takes the pictures, in
// display order, into the caller's buffer.
H264_Decoder :: struct {
	config:                                       H264_Decoder_Config,
	backend:                                      Decoder,
	syntax:                                       avcd.Decoder_State,
	parameters:                                   H264_Parameter_Storage,
	parameters_dirty:                             bool,
	active_pps:                                   u32,
	packet:                                       [dynamic]u8,
	slice_offsets:                                [dynamic]u32,
	gpu_slots:                                    [avcd.MAX_PICTURES]int,
	gpu_pic_ids:                                  [avcd.MAX_PICTURES]i32,
	output:                                       Output_Queue, // pictures by pic_id
	seen_picture, all_intra, initialized, failed: bool,
	// The access unit being sent: the picture it starts takes its pts and,
	// with discard, is decoded for reference only and never shown.
	pts:                                          i64,
	discard:                                      bool,
}

init_h264_decoder :: proc(d: ^H264_Decoder, config: H264_Decoder_Config) -> Error {
	if d == nil || d.initialized || config.device_index < -1 || config.width < 0 || config.height < 0 || config.profile_idc < 0 || config.max_packet_bytes < 0 || config.max_packet_bytes > 1 << 30 do return .Invalid_Argument
	if config.bit_depth != 0 && config.bit_depth != 8 do return .Unsupported
	if config.shared_context != nil {
		if err := retain_context(config.shared_context); err != .None do return err
	}
	d^ = {
		config           = config,
		initialized      = true,
		parameters_dirty = true,
	}
	for &slot in d.gpu_slots do slot = -1
	avcd.init_decoder(&d.syntax)
	d.syntax.no_reordering = config.no_reordering
	return .None
}

destroy_h264_decoder :: proc(d: ^H264_Decoder) {
	if d == nil do return
	output_destroy(&d.output)
	delete(d.packet)
	delete(d.slice_offsets)
	avcd.destroy_decoder(&d.syntax)
	destroy_decoder(&d.backend)
	if d.initialized && d.config.shared_context != nil do release_context(d.config.shared_context)
	d^ = {}
}

@(private)
h264_picture_index :: proc(d: ^H264_Decoder, pic: ^avcd.Picture) -> int {
	for &entry, i in d.syntax.pics do if &entry == pic do return i
	return -1
}

// Takes the pictures the native decoder has released for output, in order,
// each with its display POC and pts. The native picture holds no samples
// here, so it goes straight back.
@(private)
h264_take_display :: proc(d: ^H264_Decoder) {
	for {
		pic := avcd.next_output_frame(&d.syntax)
		if pic == nil do return
		if i := output_find(&d.output, i64(pic.pic_id)); i >= 0 {
			d.output.pictures[i].frame.poc = int(pic.poc)
			append(&d.output.display, Display{i64(pic.pic_id), pic.pts})
		}
	}
}

// Whether a picture will still be shown: due for display, or held by the
// native decoder for output (an IDR can discard pictures unshown).
@(private)
h264_awaited :: proc(d: ^H264_Decoder, pic_id: i64) -> bool {
	if output_due(&d.output, pic_id) do return true
	for &pic in d.syntax.pics do if pic.in_use && i64(pic.pic_id) == pic_id && pic.needed_for_output do return true
	return false
}

// Drops the pictures that will never be shown.
@(private)
h264_prune :: proc(d: ^H264_Decoder) {
	for i := 0; i < len(d.output.pictures); {
		if h264_awaited(d, d.output.pictures[i].id) {i += 1; continue}
		output_drop(&d.output, &d.backend, i)
	}
}

// Writes the next picture in display order into dst; `ready` is false when
// none is due yet. Call it after each decode_h264_nal and
// flush_h264_decoder until it is. A dst smaller than the picture (frame.size)
// returns Output_Too_Small with frame and takes nothing.
receive_h264_frame :: proc(d: ^H264_Decoder, dst: []u8) -> (frame: Decoder_Frame, ready: bool, err: Error) {
	if d == nil || !d.initialized || d.failed do return {}, false, .Invalid_Argument
	defer if !keeps_decoder(err) do d.failed = true
	return output_receive(&d.output, &d.backend, dst, false)
}

// Forgets the stream for a seek: every picture not yet received, the
// picture in progress, references and POC state. Parameter sets, the
// session and its buffers stay; decoding restarts at the next IDR picture.
reset_h264_decoder :: proc(d: ^H264_Decoder) -> Error {
	if d == nil || !d.initialized || d.failed do return .Invalid_Argument
	output_reset(&d.output, &d.backend)
	avcd.reset_decoder(&d.syntax)
	for &slot in d.gpu_slots do slot = -1
	d.gpu_pic_ids = {}
	clear(&d.packet)
	clear(&d.slice_offsets)
	d.seen_picture, d.pts, d.discard = false, 0, false
	return .None
}

@(private)
h264_ensure_backend :: proc(
	d: ^H264_Decoder,
	s: ^avc.Sequence_Parameter_Set,
	p: ^avc.Picture_Parameter_Set,
	reset: bool,
) -> Error {
	w, h := s.macroblock_columns * 16, s.macroblock_rows * 16
	slots := d.syntax.dpb_size + 1
	if slots < 2 ||
	   slots > 17 ||
	   (d.config.width != 0 && d.config.width != s.width) ||
	   (d.config.height != 0 && d.config.height != s.height) ||
	   (d.config.profile_idc != 0 && d.config.profile_idc != int(s.profile)) {return .Unsupported}
	if d.backend.initialized &&
	   (d.backend.config.width != w ||
			   d.backend.config.height != h ||
			   d.backend.config.profile_idc != int(s.profile) ||
			   d.backend.config.dpb_slots != slots) {
		if !reset do return .Unsupported
		// Pictures still awaited outlive the session in host buffers.
		if err := output_end_session(&d.output, &d.backend); err != .None do return err
		destroy_decoder(&d.backend)
		d.parameters_dirty = true
	}
	if !d.backend.initialized {
		limit := d.config.max_packet_bytes
		if limit == 0 do limit = 128 * 1024 * 1024
		config := Decoder_Config {
			codec            = .H264,
			width            = w,
			height           = h,
			bit_depth        = 8,
			profile_idc      = int(s.profile),
			dpb_slots        = slots,
			max_references   = slots - 1,
			device_index     = d.config.device_index,
			max_packet_bytes = limit,
			shared_context   = d.config.shared_context,
		}
		if err := init_decoder(&d.backend, config); err != .None do return err
	}
	if d.parameters_dirty || d.active_pps != p.pic_parameter_set_id {
		if err := map_h264_parameters(&d.parameters, s, p); err != .None do return err
		sps := [1]vk.VideoH264SequenceParameterSet{d.parameters.sps}
		pps := [1]vk.VideoH264PictureParameterSet{d.parameters.pps}
		params := Decode_Parameters {
			h264_sps = sps[:],
			h264_pps = pps[:],
		}
		if err := set_decoder_parameters(&d.backend, &params); err != .None do return err
		d.parameters_dirty = false
		d.active_pps = p.pic_parameter_set_id
	}
	return .None
}

@(private)
h264_finish_picture :: proc(d: ^H264_Decoder) -> Error {
	state := &d.syntax
	if state.curr == nil do return .None
	s := &state.sequence_parameters[state.current_sequence_parameter_set_id]
	p := &state.picture_parameters[state.current_picture_parameter_set_id]
	header := &state.prev_slice
	if err := h264_ensure_backend(d, s, p, header.is_idr); err != .None do return err
	refs: [16]Decode_Reference
	used: [17]bool
	count := 0
	if !header.is_idr {
		for &pic, i in state.pics {
			if &pic == state.curr || !pic.in_use || (!pic.is_short_ref && !pic.is_long_ref) do continue
			if pic.non_existing || d.gpu_slots[i] < 0 || d.gpu_pic_ids[i] != pic.pic_id || count >= len(refs) do return .Unsupported
			slot := d.gpu_slots[i]
			if slot >= d.backend.config.dpb_slots || used[slot] do return .Unsupported
			used[slot] = true
			frame_num := pic.is_long_ref ? pic.long_term_frame_idx : pic.frame_num
			if frame_num < 0 || frame_num > i32(max(u16)) do return .Unsupported
			refs[count] = {
				slot = slot,
				h264 = {FrameNum = u16(frame_num), PicOrderCnt = pic.field_order_counts},
			}
			if pic.is_long_ref do refs[count].h264.flags += {.used_for_long_term_reference}
			count += 1
		}
	}
	setup := -1
	for taken, i in used[:d.backend.config.dpb_slots] do if !taken {setup = i; break}
	if setup < 0 do return .Unsupported
	picture := Decode_Picture {
		setup_slot    = setup,
		slice_offsets = d.slice_offsets[:],
		references    = refs[:count],
		reset         = header.is_idr,
	}
	picture.h264 = {
		seq_parameter_set_id = u8(s.sequence_parameter_set_id),
		pic_parameter_set_id = u8(p.pic_parameter_set_id),
		frame_num            = u16(header.frame_num),
		idr_pic_id           = u16(header.idr_pic_id),
		PicOrderCnt          = state.curr.field_order_counts,
	}
	if header.is_idr do picture.h264.flags += {.IdrPicFlag}
	if header.nal_ref_idc != 0 do picture.h264.flags += {.is_reference}
	if d.all_intra do picture.h264.flags += {.is_intra}
	// The decode picture uses its original syntax counts. The reconstructed
	// reference uses the shared marking result (including MMCO5/6).
	avcd.finish_picture_marking(state, s, header)
	stored_frame_num :=
		state.curr.is_long_ref ? state.curr.long_term_frame_idx : state.curr.frame_num
	if stored_frame_num < 0 || stored_frame_num > i32(max(u16)) do return .Unsupported
	picture.h264_setup = {
		FrameNum    = u16(stored_frame_num),
		PicOrderCnt = state.curr.field_order_counts,
	}
	if state.curr.is_long_ref do picture.h264_setup.flags += {.used_for_long_term_reference}
	if err := output_make_room(&d.output, &d.backend); err != .None do return err
	number, err := decode_picture(&d.backend, d.packet[:], picture)
	if err != .None do return err
	i := h264_picture_index(d, state.curr)
	if i < 0 do return .Invalid_Argument
	d.gpu_slots[i], d.gpu_pic_ids[i] = setup, state.curr.pic_id
	coded_width, coded_height := d.backend.config.width, d.backend.config.height
	output_add(
		&d.output,
		i64(state.curr.pic_id),
		number,
		{
			width = s.width,
			height = s.height,
			bit_depth = 8,
			coded_width = coded_width,
			coded_height = coded_height,
			crop_x = int(s.crop_left) * 2,
			crop_y = int(s.crop_top) * 2,
		},
	)
	h264_take_display(d)
	state.curr = nil
	state.have_prev_slice = false
	clear(&d.packet)
	clear(&d.slice_offsets)
	h264_prune(d)
	return .None
}

// Takes one NAL unit (without start code). Pictures it completes become due
// in display order: take them with receive_h264_frame.
decode_h264_nal :: proc(d: ^H264_Decoder, data: []u8) -> (err: Error) {
	if d == nil || !d.initialized || d.failed do return .Invalid_Argument
	defer if err != .None && err != .Busy do d.failed = true
	if len(data) < 1 || data[0] & 0x80 != 0 do return .Invalid_Argument
	nal_type := avc.Nal_Unit_Type(data[0] & 31)
	nal_ref := (data[0] >> 5) & 3
	state := &d.syntax
	rbsp := avc.unescape_rbsp_into_buffer(data[1:], &state.rbsp_buffer)
	reader := avc.init_bit_reader(rbsp)
	#partial switch nal_type {
	case .Sequence_Parameter_Set, .Picture_Parameter_Set:
		if err = h264_finish_picture(d); err != .None do return
		if nal_type == .Sequence_Parameter_Set {
			value, ok := avcd.parse_sequence_parameter_set(&reader)
			if !ok do return .Invalid_Argument
			if avcd.sequence_parameter_set_error(&value) != .None ||
			   (value.profile != .Baseline &&
					   value.profile != .Main &&
					   value.profile != .High) {return .Unsupported}
			state.sequence_parameters[value.sequence_parameter_set_id] = value
			state.sequence_parameter_set_valid[value.sequence_parameter_set_id] = true
		} else {
			value, ok := avcd.parse_picture_parameter_set(&reader, state)
			if !ok do return .Invalid_Argument
			if avcd.picture_parameter_set_error(&value) != .None do return .Unsupported
			state.picture_parameters[value.pic_parameter_set_id] = value
			state.picture_parameter_set_valid[value.pic_parameter_set_id] = true
		}
		d.parameters_dirty = true
		return .None
	case .End_Of_Seq, .End_Of_Stream:
		return flush_h264_decoder(d)
	case .Slice_IDR, .Slice_Non_IDR:
	case .Slice_DPA, .Slice_DPB, .Slice_DPC:
		return .Unsupported
	case:
		return .None
	}
	header, ok := avcd.parse_slice_header(&reader, nal_type, nal_ref, state)
	if !ok do return .Invalid_Argument
	if header.is_idr && header.idr_pic_id > u32(max(u16)) do return .Invalid_Argument
	s := &state.sequence_parameters[state.active_sequence_parameter_set_id]
	p := &state.picture_parameters[state.active_picture_parameter_set_id]
	if avcd.sequence_parameter_set_error(s) != .None ||
	   avcd.picture_parameter_set_error(p) != .None ||
	   header.slice_type == .SP ||
	   header.slice_type == .SI {return .Unsupported}
	if header.redundant_pic_cnt > 0 do return .None
	if avcd.starts_new_picture(state, &header, s) {
		if err = h264_finish_picture(d); err != .None do return
		if !d.seen_picture && !header.is_idr do return .Unsupported
		d.seen_picture = true
		avcd.release_unused_pictures(state)
		avcd.activate_sequence_parameter_set_metadata(state, s)
		if s.max_reference_frames > 16 || state.dpb_size > 16 do return .Unsupported
		if header.slice_type == .B && state.max_reorder == 0 && !state.no_reordering do state.max_reorder = state.dpb_size
		state.pts, state.discard = d.pts, d.discard
		if _, reason := avcd.start_picture_metadata(state, s, &header); reason != .None do return .Unsupported
		state.current_sequence_parameter_set_id = state.active_sequence_parameter_set_id
		state.current_picture_parameter_set_id = state.active_picture_parameter_set_id
		d.all_intra = true
	}
	state.slice, state.prev_slice, state.have_prev_slice = header, header, true
	d.all_intra = d.all_intra && header.slice_type == .I
	if !avcd.build_ref_lists(state, s, &header) do return .Unsupported
	for l in 0 ..< 2 do for pic in state.ref_list[l][:state.ref_count[l]] do if pic == nil || pic.non_existing do return .Unsupported
	limit := d.config.max_packet_bytes
	if limit == 0 do limit = 128 * 1024 * 1024
	if len(data) + 3 > limit - len(d.packet) do return .Output_Overflow
	append(&d.slice_offsets, u32(len(d.packet)))
	append(&d.packet, u8(0), u8(0), u8(1))
	append(&d.packet, ..data)
	return .None
}

// Ends the stream: every picture still waiting becomes due.
flush_h264_decoder :: proc(d: ^H264_Decoder) -> (err: Error) {
	if d == nil || !d.initialized || d.failed do return .Invalid_Argument
	defer if err != .None && err != .Busy do d.failed = true
	if err = h264_finish_picture(d); err != .None do return
	avcd.flush_output(&d.syntax)
	h264_take_display(d)
	h264_prune(d)
	output_flush(&d.output, &d.backend)
	return .None
}
