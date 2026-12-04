package media_vulkan

import "core:mem"
import "core:slice"
import "core:testing"

// These test the output queue's own bookkeeping without a device: pictures
// already read back to host buffers, and pictures on the GPU up to the point
// they would be read. Hardware tests cover the readback itself.

@(private = "file")
host_picture :: proc(q: ^Output_Queue, id: i64, poc: int, samples: []u8) {
	host := len(q.buffers)
	append(&q.buffers, [dynamic]u8{})
	append(&q.buffers[host], ..samples)
	frame := Decoder_Frame{width = len(samples), height = 1, poc = poc, size = len(samples)}
	append(&q.pictures, Output_Picture{frame = frame, id = id, number = -1, host = host})
}

@(test)
output_receive_shows_in_display_order_and_frees_host_buffers :: proc(t: ^testing.T) {
	q: Output_Queue
	defer output_destroy(&q)
	b: Decoder
	host_picture(&q, 10, 0, {1, 2, 3})
	host_picture(&q, 11, 2, {4, 5, 6, 7})
	// 99 was never decoded: it is skipped.
	append(&q.display, Display{99, 0}, Display{11, 500}, Display{10, 400})
	dst: [8]u8
	// An empty destination describes the next picture and takes nothing.
	frame, ready, err := output_receive(&q, &b, nil, false)
	testing.expect(t, !ready && err == .Output_Too_Small && frame.size == 4 && frame.pts == 500 && frame.poc == 2)
	testing.expect(t, len(q.pictures) == 2 && len(q.display) == 2)
	frame, ready, err = output_receive(&q, &b, dst[:], false)
	testing.expect(t, ready && err == .None && frame.poc == 2 && frame.pts == 500)
	testing.expect(t, slice.equal(dst[:4], []u8{4, 5, 6, 7}))
	testing.expect(t, len(q.pictures) == 1 && slice.equal(q.free[:], []int{1}))
	frame, ready, err = output_receive(&q, &b, dst[:3], false)
	testing.expect(t, ready && err == .None && frame.poc == 0 && frame.pts == 400)
	testing.expect(t, slice.equal(dst[:3], []u8{1, 2, 3}))
	testing.expect(t, len(q.pictures) == 0 && len(q.display) == 0 && slice.equal(q.free[:], []int{1, 0}))
	frame, ready, err = output_receive(&q, &b, dst[:], false)
	testing.expect(t, !ready && err == .None)
}

@(test)
output_receive_keeps_a_picture_shown_again :: proc(t: ^testing.T) {
	q: Output_Queue
	defer output_destroy(&q)
	b: Decoder
	host_picture(&q, 5, 4, {9, 8})
	// Shown twice (AV1's show_existing_frame of one kept frame), though no
	// slot keeps it any more: the first show must not drop it. Each show has
	// its own pts.
	append(&q.display, Display{5, 70}, Display{5, 71})
	dst: [2]u8
	for show in 0 ..< 2 {
		frame, ready, err := output_receive(&q, &b, dst[:], false)
		testing.expect(t, ready && err == .None && frame.poc == 4 && frame.pts == i64(70 + show) && dst == {9, 8})
		testing.expect_value(t, len(q.pictures), 1 - show)
	}
	testing.expect(t, len(q.display) == 0 && slice.equal(q.free[:], []int{0}))
	// keep = true: the frontend still holds it after its last show.
	append(&q.display, Display{6, 0})
	host_picture(&q, 6, 0, {1})
	_, ready, err := output_receive(&q, &b, dst[:], true)
	testing.expect(t, ready && err == .None && len(q.pictures) == 1 && q.pictures[0].id == 6 && len(q.display) == 0)
}

@(test)
output_receive_waits_for_the_pipeline_or_a_flush :: proc(t: ^testing.T) {
	q: Output_Queue
	defer output_destroy(&q)
	b: Decoder
	dst: [6]u8
	dst[0] = 0x55
	// Submission 4 on the GPU with DECODE_DEPTH-1 later ones: not yet. Its
	// layout is fixed when it is added.
	output_add(&q, 1, 4, {width = 2, height = 2, bit_depth = 8})
	testing.expect(t, q.pictures[0].frame.size == 6 && q.pictures[0].frame.offsets == {0, 4, 5} && q.pictures[0].frame.strides == {2, 1, 1})
	append(&q.display, Display{1, 9})
	b.submitted = 4 + DECODE_DEPTH - 1
	_, ready, err := output_receive(&q, &b, nil, false)
	testing.expect(t, !ready && err == .None && len(q.display) == 1)
	// Once the stream is flushed, or the pipeline is full, it is ready: an
	// empty destination gets its layout. This backend has no device, so the
	// read itself is refused before it touches anything: the picture and dst
	// stay as they were.
	output_flush(&q, &b)
	frame: Decoder_Frame
	frame, ready, err = output_receive(&q, &b, nil, false)
	testing.expect(t, !ready && err == .Output_Too_Small && frame.size == 6 && frame.pts == 9)
	_, ready, err = output_receive(&q, &b, dst[:], false)
	testing.expect(t, !ready && err == .Invalid_Argument)
	q.flushed = 0
	b.submitted = 4 + DECODE_DEPTH
	_, ready, err = output_receive(&q, &b, dst[:], false)
	testing.expect(t, !ready && err == .Invalid_Argument)
	testing.expect(t, len(q.pictures) == 1 && q.pictures[0].number == 4 && len(q.display) == 1)
	testing.expect_value(t, dst[0], 0x55)
}

@(test)
output_read_back_out_of_memory_keeps_the_picture :: proc(t: ^testing.T) {
	q: Output_Queue
	defer output_destroy(&q)
	b: Decoder
	output_add(&q, 3, 0, {width = 2, height = 2, bit_depth = 8})
	b.submitted = 1
	{
		context.allocator = mem.nil_allocator()
		testing.expect_value(t, output_read_back(&q, &b, 0), Error.Out_Of_Memory)
	}
	testing.expect(t, len(q.pictures) == 1 && q.pictures[0].number == 0 && q.pictures[0].host == -1 && len(q.buffers) == 0)
}

@(test)
output_reset_forgets_every_picture :: proc(t: ^testing.T) {
	q: Output_Queue
	defer output_destroy(&q)
	b: Decoder
	host_picture(&q, 1, 0, {1, 2})
	host_picture(&q, 2, 0, {3})
	append(&q.display, Display{2, 0})
	b.submitted = 7
	output_reset(&q, &b)
	testing.expect(t, len(q.pictures) == 0 && len(q.display) == 0 && len(q.free) == 2 && q.flushed == 7)
}
