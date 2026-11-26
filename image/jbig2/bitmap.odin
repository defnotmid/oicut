package jbig2

import "base:runtime"

// A 1-bit picture: rows of `stride` bytes, MSB first, 1 black.
@(private)
Bitmap :: struct {
	width, height: int,
	stride:        int,
	bits:          []u8,
}

@(private)
Combination :: enum u8 {
	Or,
	And,
	Xor,
	Xnor,
	Replace,
}

// A bitmap from the decode's arena, every pixel `fill`.
@(private)
new_bitmap :: proc(d: ^Decoder, width, height: int, fill := 0) -> (b: Bitmap, err: Error) {
	if width < 0 || height < 0 || width > MAX_SIDE || height > MAX_SIDE || width * height > MAX_PIXELS do return {}, .Invalid
	b = {width, height, (width + 7) / 8, nil}
	spend(d, width * height) or_return
	if b.stride * height > 0 {
		e: runtime.Allocator_Error
		b.bits, e = make([]u8, b.stride * height, d.arena)
		if e != nil do return {}, .Out_Of_Memory
		if fill != 0 do for &v in b.bits do v = 0xFF
	}
	return b, .None
}

// A pixel, 0 outside the bitmap.
@(private)
pixel :: #force_inline proc "contextless" (b: ^Bitmap, x, y: int) -> u32 {
	if x < 0 || y < 0 || x >= b.width || y >= b.height do return 0
	return u32(b.bits[y * b.stride + x >> 3] >> uint(7 - x & 7)) & 1
}

@(private)
set_pixel :: #force_inline proc "contextless" (b: ^Bitmap, x, y: int, v: u32) {
	m := u8(0x80) >> uint(x & 7)
	at := y * b.stride + x >> 3
	b.bits[at] = v != 0 ? b.bits[at] | m : b.bits[at] &~ m
}

// Eight pixels of a row from pixel x on (x may be negative), 0 outside.
@(private)
row_byte :: #force_inline proc "contextless" (row: []u8, x: int) -> u8 {
	at, shift := x >> 3, uint(x & 7) // floor division: x >> 3 rounds down
	hi := at >= 0 && at < len(row) ? u16(row[at]) : 0
	lo := at + 1 >= 0 && at + 1 < len(row) ? u16(row[at + 1]) : 0
	return u8((hi << 8 | lo) << shift >> 8)
}

// `src` onto `dst` with its top left at (x, y), by `op`; outside dst is
// clipped away.
@(private)
compose :: proc "contextless" (dst, src: ^Bitmap, x, y: int, op: Combination) {
	x0, x1 := max(x, 0), min(x + src.width, dst.width)
	y0, y1 := max(y, 0), min(y + src.height, dst.height)
	if x0 >= x1 || y0 >= y1 do return
	first, last := x0 >> 3, (x1 - 1) >> 3
	for row in y0 ..< y1 {
		s := src.bits[(row - y) * src.stride:][:src.stride]
		dr := dst.bits[row * dst.stride:][:dst.stride]
		for j in first ..= last {
			m: u8 = 0xFF
			if j == first do m &= 0xFF >> uint(x0 & 7)
			if j == last do m &= 0xFF << uint(7 - (x1 - 1) & 7)
			v := row_byte(s, j * 8 - x)
			old := dr[j]
			n: u8
			switch op {
			case .Or:
				n = old | v
			case .And:
				n = old & v
			case .Xor:
				n = old ~ v
			case .Xnor:
				n = ~(old ~ v)
			case .Replace:
				n = v
			}
			dr[j] = old &~ m | n & m
		}
	}
}
