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
	append(&q.pictures, Output_Picture{frame = {width = len(samples), height = 1, poc = poc}, id = id, number = -1, host = host})
}

@(test)
output_receive_shows_in_display_order_and_frees_host_buffers :: proc(t: ^testing.T) {
	q: Output_Queue
	defer output_destroy(&q)
	b: Decoder
	host_picture(&q, 10, 0, {1, 2, 3})
	host_picture(&q, 11, 2, {4, 5, 6, 7})
	// 99 was never decoded: it is skipped.
	append(&q.display, 99, 11, 10)
	into: [dynamic]u8
	defer delete(into)
	frame, ready, err := output_receive(&q, &b, &into, false)
	testing.expect(t, ready && err == .None && frame.poc == 2)
	testing.expect(t, slice.equal(into[:], []u8{4, 5, 6, 7}))
	testing.expect(t, len(q.pictures) == 1 && slice.equal(q.free[:], []int{1}))
	// A smaller frame reuses the caller's buffer: its capacity never shrinks.
	storage := raw_data(into)
	frame, ready, err = output_receive(&q, &b, &into, false)
	testing.expect(t, ready && err == .None && frame.poc == 0)
	testing.expect(t, slice.equal(into[:], []u8{1, 2, 3}) && raw_data(into) == storage)
	testing.expect(t, len(q.pictures) == 0 && len(q.display) == 0 && slice.equal(q.free[:], []int{1, 0}))
	frame, ready, err = output_receive(&q, &b, &into, false)
	testing.expect(t, !ready && err == .None)
	_, _, err = output_receive(&q, &b, nil, false)
	testing.expect_value(t, err, Error.Invalid_Argument)
}

@(test)
output_receive_keeps_a_picture_shown_again :: proc(t: ^testing.T) {
	q: Output_Queue
	defer output_destroy(&q)
	b: Decoder
	host_picture(&q, 5, 4, {9, 8})
	// Shown twice (AV1's show_existing_frame of one kept frame), though no
	// slot keeps it any more: the first show must not drop it.
	append(&q.display, 5, 5)
	into: [dynamic]u8
	defer delete(into)
	for show in 0 ..< 2 {
		frame, ready, err := output_receive(&q, &b, &into, false)
		testing.expect(t, ready && err == .None && frame.poc == 4 && slice.equal(into[:], []u8{9, 8}))
		testing.expect_value(t, len(q.pictures), 1 - show)
	}
	testing.expect(t, len(q.display) == 0 && slice.equal(q.free[:], []int{0}))
	// keep = true: the frontend still holds it after its last show.
	append(&q.display, 6)
	host_picture(&q, 6, 0, {1})
	_, ready, err := output_receive(&q, &b, &into, true)
	testing.expect(t, ready && err == .None && len(q.pictures) == 1 && q.pictures[0].id == 6 && len(q.display) == 0)
}

@(test)
output_receive_waits_for_the_pipeline_or_a_flush :: proc(t: ^testing.T) {
	q: Output_Queue
	defer output_destroy(&q)
	b: Decoder
	into: [dynamic]u8
	defer delete(into)
	append(&into, 0x55)
	// Submission 4 on the GPU with DECODE_DEPTH-1 later ones: not yet.
	append(&q.pictures, Output_Picture{frame = {width = 2, height = 2}, id = 1, number = 4, host = -1})
	append(&q.display, 1)
	b.submitted = 4 + DECODE_DEPTH - 1
	_, ready, err := output_receive(&q, &b, &into, false)
	testing.expect(t, !ready && err == .None && len(q.display) == 1 && slice.equal(into[:], []u8{0x55}))
	// Once the stream is flushed, or the pipeline is full, it is read. This
	// backend has no device, so the read is refused before it touches
	// anything: the picture and `into` stay as they were.
	output_flush(&q, &b)
	_, ready, err = output_receive(&q, &b, &into, false)
	testing.expect(t, !ready && err == .Invalid_Argument)
	q.flushed = 0
	b.submitted = 4 + DECODE_DEPTH
	_, ready, err = output_receive(&q, &b, &into, false)
	testing.expect(t, !ready && err == .Invalid_Argument)
	testing.expect(t, len(q.pictures) == 1 && q.pictures[0].number == 4 && len(q.display) == 1)
	testing.expect(t, slice.equal(into[:], []u8{0x55}))
}

@(test)
output_receive_out_of_memory_keeps_the_picture :: proc(t: ^testing.T) {
	q: Output_Queue
	defer output_destroy(&q)
	b: Decoder
	host_picture(&q, 3, 0, {7, 7, 7})
	append(&q.display, 3)
	full := make([dynamic]u8, mem.nil_allocator())
	_, ready, err := output_receive(&q, &b, &full, false)
	testing.expect(t, !ready && err == .Out_Of_Memory && len(full) == 0)
	testing.expect(t, len(q.pictures) == 1 && len(q.display) == 1)
	// The same picture comes out on the next try.
	into: [dynamic]u8
	defer delete(into)
	_, ready, err = output_receive(&q, &b, &into, false)
	testing.expect(t, ready && err == .None && slice.equal(into[:], []u8{7, 7, 7}))
}
