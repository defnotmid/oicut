package media_vulkan

// A picture from submission until the caller receives it: on the GPU in the
// backend's slot for submission `number`, or read back into host buffer
// `host`. Its frame holds the layout it is received in, fixed at submission.
@(private)
Output_Picture :: struct {
	frame:  Decoder_Frame,
	id:     i64,
	number: int, // backend submission while its samples are on the GPU, else -1
	host:   int, // its buffer in Output_Queue.buffers once read back, else -1
}

// A picture due for display, with the pts of the packet that shows it.
@(private)
Display :: struct {
	id, pts: i64,
}

// Every frontend's pictures from submission until the caller receives them,
// and the order they are shown in. The frontend decides display order (ids
// in `display`) and which pictures it still awaits; this owns the samples.
// Host buffers belong to the frontend, not the session, so pictures read
// back outlive a new session; each keeps the largest frame's capacity and is
// reused.
@(private)
Output_Queue :: struct {
	pictures: [dynamic]Output_Picture,
	display:  [dynamic]Display, // due for display, in display order
	buffers:  [dynamic][dynamic]u8,
	free:     [dynamic]int, // buffers no picture holds
	// Submissions before the last flush: their pictures come out without
	// waiting for later ones.
	flushed:  int,
}

@(private)
output_find :: proc(q: ^Output_Queue, id: i64) -> int {
	for p, i in q.pictures do if p.id == id do return i
	return -1
}

@(private)
output_due :: proc(q: ^Output_Queue, id: i64) -> bool {
	for e in q.display do if e.id == id do return true
	return false
}

// A picture the backend has just accepted as submission `number`, which
// will be received in frame_layout's layout.
@(private)
output_add :: proc(q: ^Output_Queue, id: i64, number: int, frame: Decoder_Frame) {
	frame := frame
	frame_layout(&frame)
	append(&q.pictures, Output_Picture{frame = frame, id = id, number = number, host = -1})
}

// Moves picture i's samples from its GPU slot into a host buffer.
@(private)
output_read_back :: proc(q: ^Output_Queue, b: ^Decoder, i: int) -> Error {
	p := &q.pictures[i]
	if p.number < 0 do return .None
	host := -1
	if n := len(q.free); n > 0 {
		host = q.free[n - 1]
		resize(&q.free, n - 1)
	} else {
		host = len(q.buffers)
		if _, e := append(&q.buffers, [dynamic]u8{}); e != nil do return .Out_Of_Memory
	}
	// Every byte is written by the read.
	err: Error = .Out_Of_Memory
	if non_zero_resize(&q.buffers[host], p.frame.size) == nil do err = read_picture(b, p.number, p.frame, q.buffers[host][:])
	if err != .None {
		append(&q.free, host)
		return err
	}
	p.number, p.host = -1, host
	return .None
}

// Frees the GPU slot the next submission takes: its picture, still awaited,
// moves to a host buffer.
@(private)
output_make_room :: proc(q: ^Output_Queue, b: ^Decoder) -> Error {
	number, occupied := next_slot(b)
	if !occupied do return .None
	for p, i in q.pictures do if p.number == number do return output_read_back(q, b, i)
	release_picture(b, number)
	return .None
}

// Reads back every picture still on the GPU, before its session goes: the
// next session numbers its submissions from 0 again.
@(private)
output_end_session :: proc(q: ^Output_Queue, b: ^Decoder) -> Error {
	for _, i in q.pictures do output_read_back(q, b, i) or_return
	q.flushed = 0
	return .None
}

// The stream ends here: every picture submitted so far may be waited for.
@(private)
output_flush :: proc(q: ^Output_Queue, b: ^Decoder) {
	q.flushed = b.submitted
}

// Forgets picture i, freeing its GPU slot or host buffer.
@(private)
output_drop :: proc(q: ^Output_Queue, b: ^Decoder, i: int) {
	p := q.pictures[i]
	if p.number >= 0 do release_picture(b, p.number)
	if p.host >= 0 do append(&q.free, p.host)
	ordered_remove(&q.pictures, i)
}

// Forgets every picture and what was due, for a seek. Their GPU slots are
// free for the next submissions, which wait for the work still writing them.
@(private)
output_reset :: proc(q: ^Output_Queue, b: ^Decoder) {
	for len(q.pictures) > 0 do output_drop(q, b, len(q.pictures) - 1)
	clear(&q.display)
	q.flushed = b.submitted
}

// Writes the next picture due for display into dst, which must hold its
// size: frame describes it (in the layout fixed at submission, with the pts
// that shows it). A picture still on the GPU is written straight from its
// readback buffer once DECODE_DEPTH-1 later pictures follow it (its slot is
// the next one needed) or after a flush, so decoding and readback stay
// DECODE_DEPTH deep, as before; until then nothing is ready. A dst too small
// returns Output_Too_Small with the frame and takes nothing, so an empty dst
// asks what comes next. `keep` says the frontend will show the same picture
// again (AV1's show_existing_frame), so it stays, read back to the host.
@(private)
output_receive :: proc(
	q: ^Output_Queue,
	b: ^Decoder,
	dst: []u8,
	keep: bool,
) -> (
	frame: Decoder_Frame,
	ready: bool,
	err: Error,
) {
	for len(q.display) > 0 {
		due := q.display[0]
		i := output_find(q, due.id)
		if i < 0 {
			ordered_remove(&q.display, 0) // never decoded: nothing to show
			continue
		}
		if n := q.pictures[i].number; n >= 0 && n >= q.flushed && b.submitted - n < DECODE_DEPTH do return {}, false, .None
		frame = q.pictures[i].frame
		frame.pts = due.pts
		if len(dst) < frame.size do return frame, false, .Output_Too_Small
		// Shown again later in this list (AV1 shows a kept frame as often as
		// the stream says): it stays too.
		keep := keep
		for e in q.display[1:] do keep ||= e.id == due.id
		if keep do output_read_back(q, b, i) or_return
		p := &q.pictures[i]
		if p.number >= 0 {
			read_picture(b, p.number, p.frame, dst) or_return
			p.number = -1
		} else {
			copy(dst, q.buffers[p.host][:frame.size])
		}
		ordered_remove(&q.display, 0)
		if !keep do output_drop(q, b, i)
		return frame, true, .None
	}
	return {}, false, .None
}

@(private)
output_destroy :: proc(q: ^Output_Queue) {
	for &buffer in q.buffers do delete(buffer)
	delete(q.buffers)
	delete(q.free)
	delete(q.pictures)
	delete(q.display)
	q^ = {}
}

// The errors after which a frontend stays usable: the call took nothing.
@(private)
keeps_decoder :: proc(err: Error) -> bool {
	return err == .None || err == .Out_Of_Memory || err == .Invalid_Argument || err == .Output_Too_Small
}
