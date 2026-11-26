package jbig2

import ccitt "../ccitt"
import common "../../common"

// Generic regions (T.88 6.2) and generic refinement regions (6.3), and the
// segments that hold them (7.4.6, 7.4.7).

// A region segment's information field (7.4.1).
@(private)
Region_Info :: struct {
	width, height, x, y: int,
	op:                  Combination,
}

@(private)
read_region_info :: proc(data: []u8) -> (r: Region_Info, err: Error) {
	if len(data) < 17 do return {}, .Invalid
	r = {int(be_u32(data[0:])), int(be_u32(data[4:])), int(be_i32(data[8:])), int(be_i32(data[12:])), Combination(min(data[16] & 7, 4))}
	if data[16] & 8 != 0 do return {}, .Unsupported // colour extension
	return r, .None
}

// A region's bitmap onto the page, or kept by an intermediate segment.
@(private)
place :: proc(d: ^Decoder, s: ^Segment, b: Bitmap, r: Region_Info) {
	switch s.type {
	case INTERMEDIATE_TEXT, INTERMEDIATE_HALFTONE, INTERMEDIATE_GENERIC, INTERMEDIATE_REFINEMENT:
		s.region, s.region_at, s.has_region = b, {r.x, r.y}, true
	case:
		b := b
		compose(&d.out, &b, r.x, r.y, r.op)
	}
}

@(private)
Generic :: struct {
	template: int,
	tpgdon:   bool,
	at:       [4][2]int, // the adaptive pixels' offsets (1 for templates 1 to 3)
	skip:     ^Bitmap, // pixels to leave 0 (a halftone's), nil: none
}

// The nominal adaptive pixels of each template.
@(private, rodata)
NOMINAL_AT := [4][4][2]int{{{3, -1}, {-3, -1}, {2, -2}, {-2, -2}}, {{3, -1}, {}, {}, {}}, {{2, -1}, {}, {}, {}}, {{2, -1}, {}, {}, {}}}

// Contexts by template: 16, 13, 10 and 10 bits.
@(private, rodata)
GENERIC_CONTEXTS := [4]int{1 << 16, 1 << 13, 1 << 10, 1 << 10}

// 6.2.5: arithmetic decoding into `b` (all 0). Each template's context is
// its pixels in jbig2dec's (and the standard's) order, the nearest first.
@(private)
decode_generic :: proc(m: ^common.MQ_Decoder, cx: []u8, b: ^Bitmap, g: ^Generic) {
	@(static, rodata) SLTP := [4]int{0x9B25, 0x0795, 0x00E5, 0x0195}
	sltp := SLTP[g.template]
	a := g.at
	ltp := 0
	for y in 0 ..< b.height {
		if g.tpgdon {
			ltp ~= common.mq_decode(m, &cx[sltp])
			if ltp == 1 {
				if y > 0 do copy(b.bits[y * b.stride:][:b.stride], b.bits[(y - 1) * b.stride:][:b.stride])
				continue
			}
		}
		switch g.template {
		case 0:
			for x in 0 ..< b.width {
				if g.skip != nil && pixel(g.skip, x, y) == 1 do continue
				c := pixel(b, x - 1, y) | pixel(b, x - 2, y) << 1 | pixel(b, x - 3, y) << 2 | pixel(b, x - 4, y) << 3
				c |= pixel(b, x + a[0][0], y + a[0][1]) << 4
				c |= pixel(b, x + 2, y - 1) << 5 | pixel(b, x + 1, y - 1) << 6 | pixel(b, x, y - 1) << 7 | pixel(b, x - 1, y - 1) << 8 | pixel(b, x - 2, y - 1) << 9
				c |= pixel(b, x + a[1][0], y + a[1][1]) << 10 | pixel(b, x + a[2][0], y + a[2][1]) << 11
				c |= pixel(b, x + 1, y - 2) << 12 | pixel(b, x, y - 2) << 13 | pixel(b, x - 1, y - 2) << 14
				c |= pixel(b, x + a[3][0], y + a[3][1]) << 15
				if common.mq_decode(m, &cx[c]) == 1 do set_pixel(b, x, y, 1)
			}
		case 1:
			for x in 0 ..< b.width {
				if g.skip != nil && pixel(g.skip, x, y) == 1 do continue
				c := pixel(b, x - 1, y) | pixel(b, x - 2, y) << 1 | pixel(b, x - 3, y) << 2
				c |= pixel(b, x + a[0][0], y + a[0][1]) << 3
				c |= pixel(b, x + 2, y - 1) << 4 | pixel(b, x + 1, y - 1) << 5 | pixel(b, x, y - 1) << 6 | pixel(b, x - 1, y - 1) << 7 | pixel(b, x - 2, y - 1) << 8
				c |= pixel(b, x + 2, y - 2) << 9 | pixel(b, x + 1, y - 2) << 10 | pixel(b, x, y - 2) << 11 | pixel(b, x - 1, y - 2) << 12
				if common.mq_decode(m, &cx[c]) == 1 do set_pixel(b, x, y, 1)
			}
		case 2:
			for x in 0 ..< b.width {
				if g.skip != nil && pixel(g.skip, x, y) == 1 do continue
				c := pixel(b, x - 1, y) | pixel(b, x - 2, y) << 1
				c |= pixel(b, x + a[0][0], y + a[0][1]) << 2
				c |= pixel(b, x + 1, y - 1) << 3 | pixel(b, x, y - 1) << 4 | pixel(b, x - 1, y - 1) << 5 | pixel(b, x - 2, y - 1) << 6
				c |= pixel(b, x + 1, y - 2) << 7 | pixel(b, x, y - 2) << 8 | pixel(b, x - 1, y - 2) << 9
				if common.mq_decode(m, &cx[c]) == 1 do set_pixel(b, x, y, 1)
			}
		case 3:
			for x in 0 ..< b.width {
				if g.skip != nil && pixel(g.skip, x, y) == 1 do continue
				c := pixel(b, x - 1, y) | pixel(b, x - 2, y) << 1 | pixel(b, x - 3, y) << 2 | pixel(b, x - 4, y) << 3
				c |= pixel(b, x + a[0][0], y + a[0][1]) << 4
				c |= pixel(b, x + 1, y - 1) << 5 | pixel(b, x, y - 1) << 6 | pixel(b, x - 1, y - 1) << 7 | pixel(b, x - 2, y - 1) << 8 | pixel(b, x - 3, y - 1) << 9
				if common.mq_decode(m, &cx[c]) == 1 do set_pixel(b, x, y, 1)
			}
		}
	}
}

// 6.2.6: MMR (T.6) into `b`: the bytes it took, an EOFB after it included.
@(private)
decode_mmr :: proc(data: []u8, b: ^Bitmap) -> (used: int, err: Error) {
	if b.width == 0 || b.height == 0 do return 0, .None
	p := ccitt.DEFAULT_PARAMS
	p.k, p.columns, p.black_is_1 = -1, b.width, true
	rows, e := ccitt.decode_into(data, p, b.bits, used = &used)
	if e != .None do return used, .Invalid
	// Rows the data does not reach stay white.
	_ = rows
	return used, .None
}

@(private)
Refinement :: struct {
	template:   int,
	tpgron:     bool,
	at:         [2][2]int, // template 0's adaptive pixels: one in the region, one in the reference
	reference:  ^Bitmap,
	dx, dy:     int, // where the reference's origin lies in the region
}

// 6.3.5: arithmetic decoding of `b` (all 0) against its reference.
@(private)
decode_refinement :: proc(m: ^common.MQ_Decoder, cx: []u8, b: ^Bitmap, r: ^Refinement) {
	ref := r.reference
	// Only the reference pixel under this one set: T.88 6.3.5.6's contexts in
	// this order (jbig2dec takes 0x40 for template 1, a neighbour).
	sltp := r.template == 0 ? 0x100 : 0x80
	a := r.at
	ltp := 0
	for y in 0 ..< b.height {
		if r.tpgron do ltp ~= common.mq_decode(m, &cx[sltp])
		for x in 0 ..< b.width {
			i, j := x - r.dx, y - r.dy
			if ltp == 1 {
				// The reference's 3x3 neighbourhood all one value gives it.
				v := pixel(ref, i, j)
				same := true
				for dj in -1 ..= 1 do for di in -1 ..= 1 do if pixel(ref, i + di, j + dj) != v do same = false
				if same {
					if v == 1 do set_pixel(b, x, y, 1)
					continue
				}
			}
			c: u32
			if r.template == 0 {
				c = pixel(b, x - 1, y) | pixel(b, x + 1, y - 1) << 1 | pixel(b, x, y - 1) << 2 | pixel(b, x + a[0][0], y + a[0][1]) << 3
				c |= pixel(ref, i + 1, j + 1) << 4 | pixel(ref, i, j + 1) << 5 | pixel(ref, i - 1, j + 1) << 6
				c |= pixel(ref, i + 1, j) << 7 | pixel(ref, i, j) << 8 | pixel(ref, i - 1, j) << 9
				c |= pixel(ref, i + 1, j - 1) << 10 | pixel(ref, i, j - 1) << 11 | pixel(ref, i + a[1][0], j + a[1][1]) << 12
			} else {
				c = pixel(b, x - 1, y) | pixel(b, x + 1, y - 1) << 1 | pixel(b, x, y - 1) << 2 | pixel(b, x - 1, y - 1) << 3
				c |= pixel(ref, i + 1, j + 1) << 4 | pixel(ref, i, j + 1) << 5 | pixel(ref, i + 1, j) << 6
				c |= pixel(ref, i, j) << 7 | pixel(ref, i - 1, j) << 8 | pixel(ref, i, j - 1) << 9
			}
			if common.mq_decode(m, &cx[c]) == 1 do set_pixel(b, x, y, 1)
		}
	}
}

// A generic region segment (7.4.6).
@(private)
generic_segment :: proc(d: ^Decoder, s: ^Segment) -> Error {
	r := read_region_info(s.data) or_return
	data := s.data
	if len(data) < 18 do return .Invalid
	flags := data[17]
	mmr := flags & 1 != 0
	g := Generic{template = int(flags >> 1 & 3), tpgdon = flags & 8 != 0}
	if flags & 16 != 0 do return .Unsupported // 12 adaptive pixels
	at := 18
	if !mmr {
		n := g.template == 0 ? 4 : 1
		if at + 2 * n > len(data) do return .Invalid
		for k in 0 ..< n do g.at[k] = {int(i8(data[at + 2 * k])), int(i8(data[at + 2 * k + 1]))}
		at += 2 * n
	}
	// An unknown height ends the data with the rows there are.
	if be_u32(s.data[4:]) == 0xFFFFFFFF {
		if len(data) < at + 4 do return .Invalid
		r.height = int(be_u32(data[len(data) - 4:]))
	}
	b := new_bitmap(d, r.width, r.height) or_return
	if mmr {
		decode_mmr(data[at:], &b) or_return
	} else {
		cx := make([]u8, GENERIC_CONTEXTS[g.template], d.arena)
		if cx == nil do return .Out_Of_Memory
		m: common.MQ_Decoder
		common.mq_start(&m, data[at:])
		decode_generic(&m, cx, &b, &g)
	}
	place(d, s, b, r)
	return .None
}

// A generic refinement region segment (7.4.7): it refines the intermediate
// region it refers to, or without one the page where it lies.
@(private)
refinement_segment :: proc(d: ^Decoder, s: ^Segment) -> Error {
	r := read_region_info(s.data) or_return
	data := s.data
	if len(data) < 18 do return .Invalid
	flags := data[17]
	rf := Refinement{template = int(flags & 1), tpgron = flags & 2 != 0}
	at := 18
	if rf.template == 0 {
		if at + 4 > len(data) do return .Invalid
		rf.at = {{int(i8(data[at])), int(i8(data[at + 1]))}, {int(i8(data[at + 2])), int(i8(data[at + 3]))}}
		at += 4
	}
	reference: Bitmap
	found := false
	for n in d.refs[s.refs[0]:s.refs[1]] {
		if t := find(d, n); t != nil && t.has_region {
			reference = t.region
			rf.dx, rf.dy = t.region_at.x - r.x, t.region_at.y - r.y
			found = true
		}
	}
	if !found {
		// The page's pixels under the region.
		reference = new_bitmap(d, r.width, r.height) or_return
		page := d.out
		compose(&reference, &page, -r.x, -r.y, .Replace)
	}
	rf.reference = &reference
	b := new_bitmap(d, r.width, r.height) or_return
	cx := make([]u8, rf.template == 0 ? 1 << 13 : 1 << 10, d.arena)
	if cx == nil do return .Out_Of_Memory
	m: common.MQ_Decoder
	common.mq_start(&m, data[at:])
	decode_refinement(&m, cx, &b, &rf)
	place(d, s, b, r)
	return .None
}

// The segment with this number, nil if there is none.
@(private)
find :: proc(d: ^Decoder, number: u32) -> ^Segment {
	for &s in d.segments do if s.number == number do return &s
	return nil
}
