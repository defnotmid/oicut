package media_vulkan

import "core:mem"
import "core:slice"
import "core:testing"

// These test the packet append, without Vulkan handles or fabricated driver
// results. Hardware tests separately cover the encoded body producer.
@(test)
packet_append_keeps_earlier_bytes_and_reads_exact_spans :: proc(t: ^testing.T) {
	headers := [6]u8{0xC1, 0, 0, 1, 0x67, 0xC2}
	body := [7]u8{0xD1, 0, 0, 1, 0x65, 0xA7, 0xD2}
	want_headers, want_body := headers, body
	out: [dynamic]u8
	defer delete(out)
	append(&out, 0x11, 0x22)
	testing.expect_value(t, append_packet(&out, headers[1:5], body[1:6]), Error.None)
	testing.expect(t, slice.equal(out[:], []u8{0x11, 0x22, 0, 0, 1, 0x67, 0, 0, 1, 0x65, 0xA7}))
	// Only the given spans are read; neither source nor its guards changes.
	testing.expect(t, headers == want_headers && body == want_body)
	testing.expect_value(t, append_packet(&out, nil, []u8{0x31, 0x32}), Error.None)
	testing.expect(t, slice.equal(out[10:], []u8{0xA7, 0x31, 0x32}))
}

@(test)
packet_append_grows_geometrically_and_reuses_a_cleared_buffer :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	{
		context.allocator = mem.tracking_allocator(&track)
		headers := [4]u8{0, 0, 1, 0x67}
		body: [64]u8
		for &b, i in body do b = u8(i + 1)
		// A stream kept in one buffer: growth doubles, so 200 packets take
		// a handful of allocations rather than one each.
		stream: [dynamic]u8
		for frame in 0 ..< 200 {
			prefix: []u8
			if frame % 15 == 0 do prefix = headers[:]
			testing.expect_value(t, append_packet(&stream, prefix, body[:1 + frame % len(body)]), Error.None)
		}
		testing.expect(t, track.total_allocation_count <= 12)
		delete(stream)
		// A buffer cleared per packet, as the media adapter keeps it: no
		// allocation once warm.
		out: [dynamic]u8
		testing.expect_value(t, append_packet(&out, headers[:], body[:]), Error.None)
		warm := track.total_allocation_count
		for frame in 0 ..< 37 {
			span := 1 + frame % len(body)
			prefix: []u8
			if frame % 15 == 0 do prefix = headers[:]
			clear(&out)
			testing.expect_value(t, append_packet(&out, prefix, body[:span]), Error.None)
			testing.expect(t, slice.equal(out[:len(prefix)], prefix) && slice.equal(out[len(prefix):], body[:span]))
		}
		testing.expect_value(t, track.total_allocation_count, warm)
		delete(out)
		testing.expect_value(t, track.current_memory_allocated, i64(0))
	}
}

@(test)
encode_rejects_invalid_input_without_touching_out :: proc(t: ^testing.T) {
	e: Encoder
	out: [dynamic]u8
	defer delete(out)
	append(&out, 0x7F)
	testing.expect_value(t, encode_frame(&e, Plane{}, Plane{}, Plane{}, &out), Error.Invalid_Argument)
	testing.expect_value(t, encode_frame16(&e, {}, {}, {}, &out), Error.Invalid_Argument)
	testing.expect_value(t, flush_encoder(&e, &out), Error.Invalid_Argument)
	testing.expect_value(t, flush_encoder(&e, nil), Error.Invalid_Argument)
	testing.expect(t, slice.equal(out[:], []u8{0x7F}) && !e.initialized && !e.failed)
}

@(test)
packet_append_reports_allocation_failure_and_leaves_out_as_it_was :: proc(t: ^testing.T) {
	body := [4]u8{0, 0, 1, 0x65}
	out := make([dynamic]u8, mem.nil_allocator())
	testing.expect_value(t, append_packet(&out, nil, body[:]), Error.Out_Of_Memory)
	testing.expect(t, len(out) == 0 && cap(out) == 0)
}
