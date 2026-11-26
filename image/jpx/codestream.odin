package jpx

import "base:runtime"

// The codestream's markers (T.800 annex A): the main header, then each
// tile-part's header and the place of its data.

@(private)
SOC :: 0xFF4F
@(private)
SIZ :: 0xFF51
@(private)
COD :: 0xFF52
@(private)
COC :: 0xFF53
@(private)
TLM :: 0xFF55
@(private)
PLM :: 0xFF57
@(private)
PLT :: 0xFF58
@(private)
QCD :: 0xFF5C
@(private)
QCC :: 0xFF5D
@(private)
RGN :: 0xFF5E
@(private)
POC :: 0xFF5F
@(private)
PPM :: 0xFF60
@(private)
PPT :: 0xFF61
@(private)
CRG :: 0xFF63
@(private)
COM :: 0xFF64
@(private)
CAP :: 0xFF50
@(private)
SOT :: 0xFF90
@(private)
SOD :: 0xFF93
@(private)
EOC :: 0xFFD9

// Which components a COC or QCC set, so a later COD or QCD of the same
// level leaves them.
@(private)
Overrides :: struct {
	coding, quant: [MAX_COMPONENTS]bool,
}

@(private)
read_codestream :: proc(d: ^Decoder, tiles: bool) -> Error {
	b := d.data
	if len(b) < 2 || be16(b, 0) != SOC do return .Invalid
	at := 2
	main: Overrides
	// PPM segments by Zppm: their order, whatever the file's.
	ppm: [256]Tile_Part
	has_ppm := false
	// The main header, up to the first tile-part.
	for {
		if at + 4 > len(b) do return .Invalid
		m, length := be16(b, at), be16(b, at + 2)
		if m == SOT do break
		// 0xFF30 to 0xFF3F: markers without a segment, skipped.
		if m >= 0xFF30 && m <= 0xFF3F {
			at += 2
			continue
		}
		if length < 2 || at + 2 + length > len(b) do return .Invalid
		seg := b[at + 4:][:length - 2]
		switch m {
		case SIZ:
			read_siz(d, seg) or_return
		case CAP:
			return .Unsupported // Part 15 (HTJ2K) and other capabilities
		case PPM:
			// Zppm, then headers: joined in Zppm's order below.
			if len(seg) < 1 || ppm[seg[0]].size != 0 do return .Invalid
			ppm[seg[0]] = {at + 5, length - 3, 0}
			has_ppm = true
		case:
			if d.n == 0 do return .Invalid // SIZ comes first
			read_parameter(d, &d.params, &main, m, seg) or_return
		}
		at += 2 + length
	}
	if d.n == 0 do return .Invalid
	if has_ppm {
		d.ppm.allocator = d.allocator
		for p in ppm do append(&d.ppm, ..b[p.at:][:p.size])
	}
	if !tiles do return .None

	e: runtime_error
	d.tiles, e = make([]Tile, d.tiles_x * d.tiles_y, d.allocator)
	if e != nil do return .Out_Of_Memory
	tile_overrides := make([]Overrides, len(d.tiles), d.allocator)
	defer delete(tile_overrides, d.allocator)
	for at + 2 <= len(b) {
		m := be16(b, at)
		if m == EOC do break
		if m != SOT || at + 12 > len(b) || be16(b, at + 2) != 10 do return .Invalid
		index, psot := be16(b, at + 4), be32(b, at + 6)
		if index >= len(d.tiles) do return .Invalid
		start := at
		end := psot == 0 ? len(b) : start + psot
		if psot != 0 && (psot < 14 || end > len(b)) {
			// A last tile-part cut short keeps what there is.
			if end > len(b) do end = len(b)
		}
		t := &d.tiles[index]
		if !t.has_params {
			t.params = d.params
			t.params.progression = make([dynamic]Progression, 0, len(d.params.progression), d.allocator)
			append(&t.params.progression, ..d.params.progression[:])
			t.has_params = true
		}
		at += 12
		for {
			if at + 2 > end do return .Invalid
			mm := be16(b, at)
			if mm >= 0xFF30 && mm <= 0xFF3F {
				at += 2
				continue
			}
			if mm == SOD {
				at += 2
				break
			}
			if at + 4 > end do return .Invalid
			length := be16(b, at + 2)
			if length < 2 || at + 2 + length > end do return .Invalid
			seg := b[at + 4:][:length - 2]
			switch mm {
			case PPT:
				// Zppt, then this tile's headers: joined in Zppt's order.
				if len(seg) < 1 do return .Invalid
				t.headers.allocator = d.allocator
				append(&t.headers, Tile_Part{at + 5, length - 3, int(seg[0])})
			case:
				read_parameter(d, &t.params, &tile_overrides[index], mm, seg) or_return
			}
			at += 2 + length
		}
		t.parts.allocator = d.allocator
		append(&t.parts, Tile_Part{at, end - at, 0})
		// With PPM, this tile-part's headers are the next Nppm bytes of it.
		if len(d.ppm) > 0 {
			if d.ppm_at + 4 > len(d.ppm) do return .Invalid
			n := be32(d.ppm[:], d.ppm_at)
			if n > len(d.ppm) - d.ppm_at - 4 do return .Invalid
			t.headers.allocator = d.allocator
			append(&t.headers, Tile_Part{d.ppm_at + 4, n, 0})
			t.headers_in_ppm = true
			d.ppm_at += 4 + n
		}
		at = end
	}
	return .None
}

@(private)
runtime_error :: runtime.Allocator_Error

@(private)
read_siz :: proc(d: ^Decoder, s: []u8) -> Error {
	if len(s) < 36 do return .Invalid
	d.x1, d.y1, d.x0, d.y0 = be32(s, 2), be32(s, 6), be32(s, 10), be32(s, 14)
	d.tw, d.th, d.tx0, d.ty0 = be32(s, 18), be32(s, 22), be32(s, 26), be32(s, 30)
	d.n = be16(s, 34)
	if d.n < 1 || d.n > MAX_COMPONENTS {
		if d.n > MAX_COMPONENTS do return .Unsupported
		return .Invalid
	}
	if len(s) < 36 + 3 * d.n do return .Invalid
	if d.x1 <= d.x0 || d.y1 <= d.y0 || d.tw == 0 || d.th == 0 || d.tx0 > d.x0 || d.ty0 > d.y0 || d.tx0 + d.tw <= d.x0 || d.ty0 + d.th <= d.y0 do return .Invalid
	if d.x1 - d.x0 > MAX_SIDE * 16 || d.y1 - d.y0 > MAX_SIDE * 16 do return .Unsupported
	d.tiles_x = (d.x1 - d.tx0 + d.tw - 1) / d.tw
	d.tiles_y = (d.y1 - d.ty0 + d.th - 1) / d.th
	if d.tiles_x * d.tiles_y > 65535 do return .Invalid
	for &c, i in d.comps[:d.n] {
		ssiz := s[36 + 3 * i]
		c.precision, c.signed = int(ssiz & 0x7F) + 1, ssiz & 0x80 != 0
		c.dx, c.dy = int(s[37 + 3 * i]), int(s[38 + 3 * i])
		if c.precision > 16 do return .Unsupported
		if c.dx == 0 || c.dy == 0 do return .Invalid
	}
	// Defaults until COD and QCD: precincts of 2^15.
	for &cc in d.params.coding do for &p in cc.precincts do p = {15, 15}
	return .None
}

// A component index: one byte, or two with more than 256 components.
@(private)
comp_index :: proc(d: ^Decoder, s: []u8, at: ^int) -> (c: int, err: Error) {
	if d.n > 256 {
		if at^ + 2 > len(s) do return 0, .Invalid
		c = be16(s, at^)
		at^ += 2
	} else {
		if at^ + 1 > len(s) do return 0, .Invalid
		c = int(s[at^])
		at^ += 1
	}
	if c >= d.n do return 0, .Invalid
	return c, .None
}

// A component's coding style parameters (SPcod or SPcoc), from `at`.
@(private)
read_coding :: proc(s: []u8, at: int, precincts: bool) -> (c: Coding, err: Error) {
	if at + 5 > len(s) do return {}, .Invalid
	c.levels = int(s[at])
	c.xcb, c.ycb = int(s[at + 1] & 0xF) + 2, int(s[at + 2] & 0xF) + 2
	c.style = s[at + 3]
	c.reversible = s[at + 4] == 1
	if c.levels > 32 || c.xcb > 10 || c.ycb > 10 || c.xcb + c.ycb > 12 do return {}, .Invalid
	if c.style & 0x40 != 0 do return {}, .Unsupported // HTJ2K code blocks
	if s[at + 4] > 1 do return {}, .Unsupported // Part 2 wavelets
	for &p in c.precincts do p = {15, 15}
	if precincts {
		if at + 5 + c.levels + 1 > len(s) do return {}, .Invalid
		for r in 0 ..= c.levels {
			v := s[at + 5 + r]
			c.precincts[r] = {v & 0xF, v >> 4}
			if r > 0 && (c.precincts[r][0] == 0 || c.precincts[r][1] == 0) do return {}, .Invalid
		}
	}
	return c, .None
}

@(private)
read_quantization :: proc(s: []u8, start: int) -> (q: Quantization, err: Error) {
	if start + 1 > len(s) do return {}, .Invalid
	q.style, q.guard = s[start] & 0x1F, int(s[start] >> 5)
	at := start + 1
	switch q.style {
	case 0:
		n := len(s) - at
		if n < 1 || n > 97 do return {}, .Invalid
		for i in 0 ..< n do q.steps[i] = {u16(s[at + i] >> 3), 0}
	case 1:
		if at + 2 > len(s) do return {}, .Invalid
		v := be16(s, at)
		q.steps[0] = {u16(v >> 11), u16(v & 0x7FF)}
	case 2:
		n := (len(s) - at) / 2
		if n < 1 || n > 97 do return {}, .Invalid
		for i in 0 ..< n {
			v := be16(s, at + 2 * i)
			q.steps[i] = {u16(v >> 11), u16(v & 0x7FF)}
		}
	case:
		return {}, .Invalid
	}
	return q, .None
}

// COD, COC, QCD, QCC, RGN and POC, into `p`; the others are skipped.
@(private)
read_parameter :: proc(d: ^Decoder, p: ^Parameters, o: ^Overrides, m: int, s: []u8) -> Error {
	switch m {
	case COD:
		if len(s) < 5 do return .Invalid
		scod := s[0]
		p.order, p.layers, p.mct = s[1], be16(s, 2), s[4] == 1
		p.sop, p.eph = scod & 2 != 0, scod & 4 != 0
		if p.order > 4 || p.layers == 0 do return .Invalid
		c := read_coding(s, 5, scod & 1 != 0) or_return
		for i in 0 ..< d.n do if !o.coding[i] do p.coding[i] = c
	case COC:
		at := 0
		i := comp_index(d, s, &at) or_return
		if at + 1 > len(s) do return .Invalid
		p.coding[i] = read_coding(s, at + 1, s[at] & 1 != 0) or_return
		o.coding[i] = true
	case QCD:
		q := read_quantization(s, 0) or_return
		for i in 0 ..< d.n do if !o.quant[i] do p.quant[i] = q
	case QCC:
		at := 0
		i := comp_index(d, s, &at) or_return
		p.quant[i] = read_quantization(s, at) or_return
		o.quant[i] = true
	case RGN:
		at := 0
		i := comp_index(d, s, &at) or_return
		if at + 2 > len(s) || s[at] != 0 do return .Invalid
		p.roi[i] = int(s[at + 1])
	case POC:
		size := d.n > 256 ? 9 : 7
		if len(s) % size != 0 || len(s) == 0 do return .Invalid
		p.progression.allocator = d.allocator
		for k := 0; k < len(s); k += size {
			at := k
			e: Progression
			e.r0 = int(s[at])
			at += 1
			e.c0 = d.n > 256 ? be16(s, at) : int(s[at])
			at += d.n > 256 ? 2 : 1
			e.l1 = be16(s, at)
			at += 2
			e.r1 = int(s[at])
			at += 1
			e.c1 = d.n > 256 ? be16(s, at) : int(s[at])
			if e.c1 == 0 do e.c1 = 256
			at += d.n > 256 ? 2 : 1
			e.order = s[at]
			if e.order > 4 do return .Invalid
			append(&p.progression, e)
		}
	}
	return .None
}
