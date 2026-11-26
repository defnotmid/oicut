package jbig2

import common "../../common"

// Pattern dictionaries (T.88 6.7, 7.4.4) and halftone regions (6.6, 7.4.5).

// A pattern dictionary segment: GRAYMAX + 1 patterns side by side in one
// bitmap.
@(private)
pattern_dictionary :: proc(d: ^Decoder, s: ^Segment) -> Error {
	data := s.data
	if len(data) < 7 do return .Invalid
	flags := data[0]
	mmr := flags & 1 != 0
	w, h := int(data[1]), int(data[2])
	count := int(be_u32(data[3:])) + 1
	if w == 0 || h == 0 || count > 1 << 16 do return .Invalid
	all := new_bitmap(d, count * w, h) or_return
	if mmr {
		decode_mmr(data[7:], &all) or_return
	} else {
		g := Generic{template = int(flags >> 1 & 3)}
		g.at = {{-w, 0}, {-3, -1}, {2, -2}, {-2, -2}}
		cx := make([]u8, GENERIC_CONTEXTS[g.template], d.arena)
		if cx == nil do return .Out_Of_Memory
		m: common.MQ_Decoder
		common.mq_start(&m, data[7:])
		decode_generic(&m, cx, &all, &g)
	}
	patterns := make([]Bitmap, count, d.arena)
	for &p, i in patterns {
		p = new_bitmap(d, w, h) or_return
		compose(&p, &all, -i * w, 0, .Replace)
	}
	s.symbols = patterns
	return .None
}

// A halftone region segment: a grid of patterns, chosen by a gray-scale
// image decoded as bit planes.
@(private)
halftone_segment :: proc(d: ^Decoder, s: ^Segment) -> Error {
	r := read_region_info(s.data) or_return
	data := s.data
	if len(data) < 17 + 21 do return .Invalid
	flags := data[17]
	mmr := flags & 1 != 0
	template := int(flags >> 1 & 3)
	skip_enabled := flags & 8 != 0
	op := Combination(min(flags >> 4 & 7, 4))
	default_pixel := int(flags >> 7)
	gw, gh := int(be_u32(data[18:])), int(be_u32(data[22:]))
	gx, gy := int(be_i32(data[26:])), int(be_i32(data[30:]))
	rx, ry := int(be_u16(data[34:])), int(be_u16(data[36:]))
	at := 38
	patterns: []Bitmap
	for n in d.refs[s.refs[0]:s.refs[1]] do if t := find(d, n); t != nil && t.type == PATTERN_DICTIONARY do patterns = t.symbols
	if len(patterns) == 0 do return .Invalid
	pw, ph := patterns[0].width, patterns[0].height
	region := new_bitmap(d, r.width, r.height, default_pixel) or_return
	if gw * gh > MAX_PIXELS / 4 || gw < 0 || gh < 0 do return .Invalid

	// 6.6.5.1: the cells whose pattern would lie wholly outside are skipped.
	skip: ^Bitmap
	skip_map: Bitmap
	if skip_enabled {
		skip_map = new_bitmap(d, gw, gh) or_return
		for m in 0 ..< gh do for n in 0 ..< gw {
			x := (gx + m * ry + n * rx) >> 8
			y := (gy + m * rx - n * ry) >> 8
			if x + pw <= 0 || x >= r.width || y + ph <= 0 || y >= r.height do set_pixel(&skip_map, n, m, 1)
		}
		skip = &skip_map
	}

	// C.5: the gray-scale image, its most significant plane first; each
	// plane past the first is Gray-coded against the one before.
	bpp := 0
	for 1 << uint(bpp) < len(patterns) do bpp += 1
	gray, e := make([]u32, gw * gh, d.arena)
	if e != nil do return .Out_Of_Memory
	plane := new_bitmap(d, gw, gh) or_return
	previous := new_bitmap(d, gw, gh) or_return
	g := Generic{template = template, skip = skip}
	g.at = {{template <= 1 ? 3 : 2, -1}, {-3, -1}, {2, -2}, {-2, -2}}
	cx := make([]u8, GENERIC_CONTEXTS[template], d.arena)
	m: common.MQ_Decoder
	if !mmr do common.mq_start(&m, data[at:])
	for j := bpp - 1; j >= 0; j -= 1 {
		for &v in plane.bits do v = 0
		if mmr {
			used := decode_mmr(data[at:], &plane) or_return
			at += used
		} else {
			decode_generic(&m, cx, &plane, &g)
		}
		if j < bpp - 1 do for &v, i in plane.bits do v ~= previous.bits[i]
		copy(previous.bits, plane.bits)
		for y in 0 ..< gh do for x in 0 ..< gw do gray[y * gw + x] |= pixel(&plane, x, y) << uint(j)
	}

	// 6.6.5.2: each cell's pattern at its grid position.
	for m in 0 ..< gh do for n in 0 ..< gw {
		if skip != nil && pixel(skip, n, m) == 1 do continue
		x := (gx + m * ry + n * rx) >> 8
		y := (gy + m * rx - n * ry) >> 8
		v := min(int(gray[m * gw + n]), len(patterns) - 1)
		spend(d, pw * ph) or_return
		compose(&region, &patterns[v], x, y, op)
	}
	place(d, s, region, r)
	return .None
}
