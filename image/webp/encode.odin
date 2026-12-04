package webp

import work "deps:oplat/work"
import "base:intrinsics"
import "core:os"

// Writing WebP: lossless and lossy stills and animations from RGBA8 pixels
// with straight alpha, rows top to bottom. Lossless decodes to the exact bytes
// given, also the colour of fully transparent pixels; lossy codes YUV 4:2:0 in
// VP8 (quality 0 to 100) plus a lossless ALPH plane when any pixel is not
// opaque.
//
//	data, err := webp.encode(pixels, width, height) // lossless; delete when done
//	data, err  = webp.encode_lossy(pixels, width, height, 75)
//	err = webp.write_file("frame.webp", pixels, width, height)
//	err = webp.write_lossy_file("photo.webp", pixels, width, height, 75)
//
//	w: webp.Animation_Writer
//	webp.init_animation_writer(&w, width, height) or_return
//	defer webp.destroy_animation_writer(&w)
//	for frame in frames do webp.write_frame(&w, frame.pixels, frame.duration) or_return
//	data := webp.finish_animation(&w) or_return
//
// `pixels` holds at least width * height * 4 bytes; lossless sizes are 1 to
// 16384, lossy sizes 1 to 16383 (VP8's 14-bit header), and quality 0 to 100;
// anything else is .Invalid.

MAX_ENCODE_SIZE :: 16384

encode :: proc(pixels: []u8, width, height: int, allocator := context.allocator) -> (data: []u8, err: Error) {
	lane, _ := work.lane_here()
	e: Lossless_Encoder
	defer if lane == 0 do destroy_lossless_encoder(&e)
	if lane == 0 {
		if !encodable(pixels, width, height) do err = .Invalid
		if err == .None do err = init_lossless_encoder(&e, allocator)
		if err == .None {
			if _, oom := append(&e.w.out, "RIFF\x00\x00\x00\x00WEBP"); oom != nil do err = .Out_Of_Memory
		}
	}
	err = write_vp8l_chunk(&e, pixels, width * 4, width, height, err)
	if lane != 0 || err != .None do return nil, err
	put_u32(e.w.out[4:], u32(len(e.w.out) - 8))
	return take_output(&e)
}

write_file :: proc(path: string, pixels: []u8, width, height: int) -> Error {
	lane, _ := work.lane_here()
	data := encode(pixels, width, height) or_return
	if lane != 0 do return .None
	defer delete(data)
	return os.write_entire_file(path, data) == nil ? .None : .Invalid
}

encode_lossy :: proc(pixels: []u8, width, height: int, quality := 75, allocator := context.allocator) -> (data: []u8, err: Error) {
	lane, _ := work.lane_here()
	e: Lossy_Encoder
	defer if lane == 0 do destroy_lossy_encoder(&e)
	if lane == 0 {
		if !lossy_encodable(pixels, width, height, quality) do err = .Invalid
		if err == .None do err = init_lossy_encoder(&e, allocator)
	}
	err = write_lossy_still(&e, pixels, width * 4, width, height, quality, err)
	if lane != 0 || err != .None do return nil, err
	return take_lossy_output(&e)
}

write_lossy_file :: proc(path: string, pixels: []u8, width, height: int, quality := 75) -> Error {
	lane, _ := work.lane_here()
	data := encode_lossy(pixels, width, height, quality) or_return
	if lane != 0 do return .None
	defer delete(data)
	return os.write_entire_file(path, data) == nil ? .None : .Invalid
}

// An animation being written: each frame is the whole canvas, and what
// changed since the frame before is what is stored.
Animation_Writer :: struct {
	encoder:       Lossless_Encoder,
	lossy:         Lossy_Encoder,
	width, height: int,
	previous:      []u8, // the canvas as the last frame left it
	frames:        int,
	has_alpha:     bool,
	lossy_ready:   bool,
	prev_lossy:    bool,
}

// loop_count 0 repeats forever.
init_animation_writer :: proc(w: ^Animation_Writer, width, height: int, loop_count := 0, allocator := context.allocator) -> Error {
	if width < 1 || height < 1 || width > MAX_ENCODE_SIZE || height > MAX_ENCODE_SIZE || loop_count < 0 || loop_count > 0xffff do return .Invalid
	w^ = {width = width, height = height}
	init_lossless_encoder(&w.encoder, allocator) or_return
	previous, e := make([]u8, width * height * 4, allocator)
	if e != nil do return .Out_Of_Memory
	w.previous = previous
	out := &w.encoder.w.out
	// VP8X with the animation flag (alpha is set at the end), then ANIM: a
	// transparent background and the loop count.
	header := [44]u8{}
	copy(header[:], "RIFF\x00\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x02")
	put_u24(header[24:], u32(width - 1))
	put_u24(header[27:], u32(height - 1))
	copy(header[30:], "ANIM\x06\x00\x00\x00")
	header[42], header[43] = u8(loop_count), u8(loop_count >> 8)
	if _, e2 := append(out, ..header[:]); e2 != nil do return .Out_Of_Memory
	return .None
}

destroy_animation_writer :: proc(w: ^Animation_Writer) {
	delete(w.previous, w.encoder.w.out.allocator)
	destroy_lossless_encoder(&w.encoder)
	if w.lossy_ready do destroy_lossy_encoder(&w.lossy)
	w^ = {}
}

// Adds the canvas's next state, shown for `duration` milliseconds. Stored is
// the rectangle that differs from the frame before, overwriting it.
write_frame :: proc(w: ^Animation_Writer, pixels: []u8, duration: int) -> Error {
	// Lane 0's part before the chunk: the changed rectangle and its header.
	begin :: proc(w: ^Animation_Writer, pixels: []u8, duration: int) -> (x0, y0, x1, y1, start: int, err: Error) {
		if !encodable(pixels, w.width, w.height) || duration < 0 || duration > 0xffffff do return 0, 0, 0, 0, 0, .Invalid
		x0, y0, x1, y1 = 0, 0, w.width, w.height
		if w.frames > 0 && !w.prev_lossy {
			x0, y0, x1, y1 = changed_rectangle(pixels, w.previous, w.width, w.height)
			x0 &~= 1 // frame offsets are stored halved
			y0 &~= 1
		}
		out := &w.encoder.w.out
		start = len(out)
		header := anmf_header(x0, y0, x1 - x0, y1 - y0, duration)
		if _, e := append(out, ..header[:]); e != nil do return x0, y0, x1, y1, start, .Out_Of_Memory
		return
	}
	lane, _ := work.lane_here()
	x0, y0, x1, y1, start: int
	err: Error
	stride := w.width * 4
	rect: []u8
	if lane == 0 {
		x0, y0, x1, y1, start, err = begin(w, pixels, duration)
		if err == .None do rect = pixels[y0 * stride + x0 * 4:]
	}
	err = write_vp8l_chunk(&w.encoder, rect, stride, x1 - x0, y1 - y0, err)
	if lane != 0 || err != .None do return err
	out := &w.encoder.w.out
	put_u32(out[start + 4:], u32(len(out) - start - 8))
	for y in y0 ..< y1 do copy(w.previous[y * stride + x0 * 4:][:(x1 - x0) * 4], pixels[y * stride + x0 * 4:])
	w.has_alpha ||= w.encoder.has_alpha
	w.prev_lossy = false
	w.frames += 1
	return .None
}

// An ANMF chunk's header, its size left for the end: the frame's rectangle
// (offsets stored halved) and duration, not blended and not disposed.
@(private)
anmf_header :: proc(x, y, width, height, duration: int) -> (header: [24]u8) {
	copy(header[:], "ANMF")
	put_u24(header[8:], u32(x / 2))
	put_u24(header[11:], u32(y / 2))
	put_u24(header[14:], u32(width - 1))
	put_u24(header[17:], u32(height - 1))
	put_u24(header[20:], u32(duration))
	header[23] = 0x02
	return
}

// Adds a lossy VP8 (+ ALPH when non-opaque) frame for `duration` milliseconds.
write_lossy_frame :: proc(w: ^Animation_Writer, pixels: []u8, duration: int, quality := 75) -> Error {
	// Lane 0's part before the frame: the changed rectangle and its header.
	begin :: proc(w: ^Animation_Writer, pixels: []u8, duration, quality: int) -> (x0, y0, x1, y1, start: int, err: Error) {
		if !encodable(pixels, w.width, w.height) || duration < 0 || duration > 0xffffff || quality < 0 || quality > 100 do return 0, 0, 0, 0, 0, .Invalid
		x0, y0, x1, y1 = 0, 0, w.width, w.height
		if w.frames > 0 {
			x0, y0, x1, y1 = changed_rectangle(pixels, w.previous, w.width, w.height)
			x0 &~= 1
			y0 &~= 1
			x1 = min((x1 + 1) &~ 1, w.width)
			y1 = min((y1 + 1) &~ 1, w.height)
		}
		if x1 - x0 > MAX_LOSSY_SIZE || y1 - y0 > MAX_LOSSY_SIZE do return x0, y0, x1, y1, 0, .Invalid
		if !w.lossy_ready {
			if e := init_lossy_encoder(&w.lossy, w.encoder.w.out.allocator); e != .None do return x0, y0, x1, y1, 0, e
			w.lossy_ready = true
		}
		out := &w.encoder.w.out
		start = len(out)
		header := anmf_header(x0, y0, x1 - x0, y1 - y0, duration)
		if _, e := append(out, ..header[:]); e != nil do return x0, y0, x1, y1, start, .Out_Of_Memory
		return
	}
	lane, _ := work.lane_here()
	x0, y0, x1, y1, start: int
	err: Error
	stride := w.width * 4
	rect: []u8
	if lane == 0 {
		x0, y0, x1, y1, start, err = begin(w, pixels, duration, quality)
		if err == .None do rect = pixels[y0 * stride + x0 * 4:]
	}
	fw, fh := x1 - x0, y1 - y0
	out := &w.encoder.w.out
	err = write_lossy_anmf(&w.lossy, out, rect, stride, fw, fh, quality, err)
	if lane != 0 || err != .None do return err
	put_u32(out[start + 4:], u32(len(out) - start - 8))
	for y in y0 ..< y1 do copy(w.previous[y * stride + x0 * 4:][:(fw * 4)], pixels[y * stride + x0 * 4:])
	w.has_alpha ||= w.lossy.has_alpha
	w.prev_lossy = true
	w.frames += 1
	return .None
}

// The file's bytes, the caller's to delete. The writer is left empty: it
// needs destroying still, and can't take more frames.
finish_animation :: proc(w: ^Animation_Writer) -> (data: []u8, err: Error) {
	if w.frames == 0 do return nil, .Invalid
	out := &w.encoder.w.out
	if w.has_alpha do out[20] |= 0x10
	put_u32(out[4:], u32(len(out) - 8))
	w.frames = 0
	return take_output(&w.encoder)
}

@(private)
encodable :: proc(pixels: []u8, width, height: int) -> bool {
	return width >= 1 && height >= 1 && width <= MAX_ENCODE_SIZE && height <= MAX_ENCODE_SIZE && len(pixels) >= width * height * 4
}

@(private)
lossy_encodable :: proc(pixels: []u8, width, height, quality: int) -> bool {
	return width >= 1 && height >= 1 && width <= MAX_LOSSY_SIZE && height <= MAX_LOSSY_SIZE && quality >= 0 && quality <= 100 && len(pixels) >= width * height * 4
}

// The smallest rectangle outside which two canvases are equal; one pixel
// when they are equal everywhere.
@(private)
changed_rectangle :: proc(a, b: []u8, width, height: int) -> (x0, y0, x1, y1: int) #no_bounds_check {
	differ :: #force_inline proc(a, b: []u8, at: int) -> bool #no_bounds_check {
		return intrinsics.unaligned_load((^u32)(&a[at * 4])) != intrinsics.unaligned_load((^u32)(&b[at * 4]))
	}
	x0, y0, x1, y1 = width, height, 0, 0
	for y in 0 ..< height {
		row := y * width
		first := 0
		for first < width && !differ(a, b, row + first) do first += 1
		if first == width do continue
		last := width - 1
		for !differ(a, b, row + last) do last -= 1
		x0, x1 = min(x0, first), max(x1, last + 1)
		y0, y1 = min(y0, y), y + 1
	}
	if x1 == 0 do return 0, 0, 1, 1
	return
}

// Appends a VP8L chunk, padded to an even size. Every lane calls it; `prior`
// is lane 0's error so far, with which it only passes the sync point.
@(private)
write_vp8l_chunk :: proc(e: ^Lossless_Encoder, rgba: []u8, stride, width, height: int, prior: Error) -> Error {
	lane, _ := work.lane_here()
	err := prior
	start: int
	if lane == 0 && err == .None {
		if _, oom := append(&e.w.out, "VP8L\x00\x00\x00\x00"); oom != nil do err = .Out_Of_Memory
		start = len(e.w.out)
	}
	err = encode_vp8l(e, rgba, stride, width, height, err)
	if lane != 0 || err != .None do return err
	out := &e.w.out
	size := len(out) - start
	put_u32(out[start - 4:], u32(size))
	if size & 1 == 1 {
		if _, oom := append(out, 0); oom != nil do return .Out_Of_Memory
	}
	return .None
}

// Hands the output to the caller, sized to its bytes.
@(private)
take_output :: proc(e: ^Lossless_Encoder) -> (data: []u8, err: Error) {
	allocator := e.w.out.allocator
	if _, oom := shrink(&e.w.out); oom != nil do return nil, .Out_Of_Memory
	data = e.w.out[:]
	e.w.out = {}
	e.w.out.allocator = allocator
	return data, .None
}

@(private)
put_u24 :: proc(b: []u8, v: u32) {
	b[0], b[1], b[2] = u8(v), u8(v >> 8), u8(v >> 16)
}

@(private)
put_u32 :: proc(b: []u8, v: u32) {
	b[0], b[1], b[2], b[3] = u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24)
}
