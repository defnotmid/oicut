// CCITT fax: ITU-T T.4 Group 3 (one-dimensional, and two-dimensional with
// rows of either kind) and T.6 Group 4, to 1-bit rows, as PDF's
// CCITTFaxDecode filter decodes it, with its parameters.
//
// The data: a row is its changing elements, the columns where the colour
// changes, starting white. A one-dimensional row is runs, alternately white
// and black; a two-dimensional row is coded against the row above (the
// reference row) by modes: pass (to the reference row's next-but-one
// change), horizontal (two runs), or vertical (a change within three columns
// of the reference row's). Each decoded row's changes become its bits, and
// the row becomes the next one's reference.
package ccitt

import "base:runtime"

Error :: enum {
	None,
	Invalid,     // a code that is not one, or a row that runs past its columns
	Unsupported, // uncompressed mode (a T.4 extension)
	Out_Of_Memory,
}

// PDF's CCITTFaxDecode parameters, by their names there.
Params :: struct {
	k:                  int, // < 0: Group 4; 0: Group 3, one-dimensional; > 0: Group 3, each row's tag bit says
	columns:            int, // pixels across (PDF's default is 1728)
	rows:               int, // without end_of_block, the rows to decode; 0: until the data ends
	end_of_line:        bool, // rows are preceded by EOL codes (they are accepted either way)
	encoded_byte_align: bool, // fill bits begin each row on a byte boundary
	end_of_block:       bool, // the data ends with EOFB or RTC, which overrides rows
	black_is_1:         bool, // 1 bits are black (PDF's default: 0 is black)
}

// PDF's defaults.
DEFAULT_PARAMS :: Params{columns = 1728, end_of_block = true}

// The bytes of a row: `columns` bits, MSB first, padded to a byte.
row_bytes :: proc(p: Params) -> int {
	return (p.columns + 7) / 8
}

// Decodes rows into `out` (row_bytes each, padding bits white) until the
// data ends (EOFB or RTC, or the data itself; with end_of_block false,
// p.rows), or `out` is full. Rows after the last decoded are not written.
// On an error the rows before it are kept: `rows` counts them. Scratch (two
// rows of changes) comes from `allocator`. `used`, when given, is set to the
// bytes the rows took, a final EOFB included.
decode_into :: proc(data: []u8, p: Params, out: []u8, allocator := context.allocator, used: ^int = nil) -> (rows: int, err: Error) {
	d := Decoder{}
	open(&d, data, p, allocator) or_return
	defer delete(d.changes, allocator)
	stride := row_bytes(p)
	for rows < len(out) / stride {
		if !p.end_of_block && p.rows > 0 && rows == p.rows do break
		more := next_row(&d) or_return
		if !more do break
		render(&d, out[rows * stride:][:stride])
		rows += 1
	}
	if used != nil do used^ = used_bytes(&d)
	return
}

// Decodes as decode_into does, scaled down to `width` by `height` grey
// bytes: each the exact area mean of the 1-bit samples under it (after
// black_is_1, as the rows are), scaled to 255. The image is p.columns
// samples by `rows`; rows the data does not reach count as white. In units
// where sample i spans [i * width, (i + 1) * width) and output column j
// spans [j * columns, (j + 1) * columns) (rows likewise), every weight is a
// whole number and each output's weights total columns * rows, so the sums
// are exact; a byte is u8(f64(255 * ones) * (1 / f64(columns * rows)) +
// 0.5). Each row is summed from its runs, never as bits. `decoded` counts
// the rows decoded; on an error the rows before it are kept and the image
// is still written. Larger than the image on either side is .Invalid.
decode_grey_into :: proc(data: []u8, p: Params, rows: int, out: []u8, width, height: int, allocator := context.allocator) -> (decoded: int, err: Error) {
	sw, sh, ow, oh := p.columns, rows, width, height
	if ow < 1 || oh < 1 || ow > sw || oh > sh || len(out) < ow * oh do return 0, .Invalid
	d := Decoder{}
	open(&d, data, p, allocator) or_return
	defer delete(d.changes, allocator)
	// A row's black weight in each output column, and the black weight of
	// the output row it is in and of the next (a row spans at most two).
	sums := make([]u64, 3 * ow, allocator)
	defer delete(sums, allocator)
	if sums == nil do return 0, .Out_Of_Memory
	row, here, next := sums[:ow], sums[ow:2 * ow], sums[2 * ow:]
	k := 0 // the output row source row y starts in
	for decoded < sh {
		more, rerr := next_row(&d)
		if rerr != .None do err = rerr
		if rerr != .None || !more do break
		y := decoded
		decoded += 1
		black_weights(&d, row, sw, ow)
		// Row y spans [y * oh, (y + 1) * oh); output row k ends at (k + 1) * sh.
		end := (k + 1) * sh
		into := u64(min((y + 1) * oh, end) - y * oh)
		spill := u64(max((y + 1) * oh - end, 0))
		for &b, j in row {
			here[j] += b * into
			next[j] += b * spill
			b = 0
		}
		if (y + 1) * oh >= end {
			grey_row(here, out[k * ow:][:ow], p, sw * sh)
			k += 1
			here, next = next, here
		}
	}
	// The rows the data did not reach are white: their black weight is 0.
	for ; k < oh; k += 1 {
		grey_row(here, out[k * ow:][:ow], p, sw * sh)
		here, next = next, here
	}
	return
}

// The reference row's black runs, as their weights in the output columns
// they cross: run [a, b) spans [a * ow, b * ow), column j [j * sw, (j + 1) * sw).
@(private)
black_weights :: proc(d: ^Decoder, row: []u64, sw, ow: int) #no_bounds_check {
	columns := i32(sw)
	for i := 0; d.ref[i] < columns; i += 2 {
		a, b := int(d.ref[i]) * ow, int(min(d.ref[i + 1], columns)) * ow
		if a >= b do continue
		j0, j1 := a / sw, (b - 1) / sw
		if j0 == j1 {
			row[j0] += u64(b - a)
			continue
		}
		row[j0] += u64((j0 + 1) * sw - a)
		for j in j0 + 1 ..< j1 do row[j] += u64(sw)
		row[j1] += u64(b - j1 * sw)
	}
}

// An output row from its black weights, each of `area`; the weights cleared.
@(private)
grey_row :: proc(black: []u64, out: []u8, p: Params, area: int) #no_bounds_check {
	per_area := 1 / f64(area)
	for &b, j in black {
		ones := p.black_is_1 ? b : u64(area) - b
		out[j] = u8(f64(255 * ones) * per_area + 0.5)
		b = 0
	}
}

// The decoder over `data`, its rows of changes allocated, at its first row.
@(private)
open :: proc(d: ^Decoder, data: []u8, p: Params, allocator: runtime.Allocator) -> Error {
	if p.columns <= 0 || p.columns > MAX_COLUMNS do return .Invalid
	d.data, d.p = data, p
	// Room for a row's changes (at most columns + 1 in valid data, capped at
	// columns + 3), and three sentinels.
	e: runtime.Allocator_Error
	d.changes, e = make([]i32, 2 * (p.columns + 8), allocator)
	if e != nil do return .Out_Of_Memory
	d.ref, d.cur = d.changes[:p.columns + 8], d.changes[p.columns + 8:]
	// The row above the first is white.
	d.ref[0], d.ref[1], d.ref[2] = i32(p.columns), i32(p.columns), i32(p.columns)
	start(d)
	return .None
}

// The bytes the rows took, an EOFB after the last row included (its first
// EOL was taken with that row).
@(private)
used_bytes :: proc(d: ^Decoder) -> int {
	if peek(d, 12) == EOL do d.bit += 12
	return min((d.bit + 7) / 8, len(d.data))
}

@(private)
MAX_COLUMNS :: 1 << 24 // a JBIG2 height class's collective bitmap can be millions wide

@(private)
EOL :: 1 // 000000000001, its 12 bits

@(private)
Decoder :: struct {
	data:       []u8,
	bit:        int, // bits read
	p:          Params,
	two_d:      bool, // the next row is two-dimensional
	twos:       int, // two-dimensional rows since the last one-dimensional one
	changes:    []i32, // the storage of ref and cur
	ref, cur:   []i32, // the changes of the row above and of this row, then columns, three times
	n:          int, // this row's changes
}

@(private)
Mode :: enum u8 {
	None,
	Pass,
	Horizontal,
	V0,
	VR1,
	VR2,
	VR3,
	VL1,
	VL2,
	VL3,
	Extension,
}

// The next n bits (n <= 24), zeros past the end.
@(private)
peek :: #force_inline proc(d: ^Decoder, n: int) -> u32 {
	at := d.bit >> 3
	v: u32
	if at + 4 <= len(d.data) {
		v = u32(d.data[at]) << 24 | u32(d.data[at + 1]) << 16 | u32(d.data[at + 2]) << 8 | u32(d.data[at + 3])
	} else {
		for i in 0 ..< 4 do v = v << 8 | (at + i < len(d.data) ? u32(d.data[at + i]) : 0)
	}
	return v << uint(d.bit & 7) >> uint(32 - n)
}

@(private)
exhausted :: #force_inline proc(d: ^Decoder) -> bool {
	return d.bit >= len(d.data) * 8
}

// Past fill bits (zeros) to an EOL, which is consumed: whether there is one.
@(private)
skip_eol :: proc(d: ^Decoder) -> bool {
	for peek(d, 12) == 0 && !exhausted(d) do d.bit += 1
	if peek(d, 12) != EOL do return false
	d.bit += 12
	return true
}

// The data's first row, which an EOL may precede.
@(private)
start :: proc(d: ^Decoder) {
	d.twos = d.p.k
	next_kind(d, skip_eol(d))
}

// Whether the next row is two-dimensional. In mixed Group 3 an EOL is
// followed by a tag bit, 1 for one-dimensional; without EOLs there are no
// tags, as Ghostscript writes and reads them, and the rows follow K: one
// one-dimensional, then K - 1 two-dimensional. (xpdf, poppler and pdf.js
// read a tag after every row.)
@(private)
next_kind :: proc(d: ^Decoder, eol: bool) {
	switch {
	case d.p.k <= 0:
		d.two_d = d.p.k < 0
		return
	case eol:
		d.two_d = peek(d, 1) == 0
		d.bit += 1
	case:
		d.two_d = d.twos < d.p.k - 1
	}
	d.twos = d.two_d ? d.twos + 1 : 0
}

// Decodes a row into d.cur and makes it the reference: false at the end of
// the data.
@(private)
next_row :: proc(d: ^Decoder) -> (more: bool, err: Error) {
	// EOFB (two EOLs) or RTC (six) ends the data; the first EOL was taken
	// after the row before.
	if exhausted(d) || peek(d, 12) == EOL do return false, .None
	(d.two_d ? decode_2d(d) : decode_1d(d)) or_return
	columns := i32(d.p.columns)
	d.cur[d.n], d.cur[d.n + 1], d.cur[d.n + 2] = columns, columns, columns
	d.ref, d.cur = d.cur, d.ref
	// The next row starts at an EOL, or after fill to a byte boundary. With
	// end_of_line an EOL's fill precedes it (so that it ends on a boundary),
	// and a row may end inside its zeros, so the EOL is found first; without,
	// the fill comes first, and with the next row's first zeros it can look
	// like an EOL.
	at := d.bit
	eol := d.p.end_of_line && skip_eol(d)
	if !eol {
		if d.p.encoded_byte_align do d.bit = (at + 7) &~ 7
		eol = skip_eol(d)
	}
	next_kind(d, eol)
	return true, .None
}

// A run of `table`'s colour: makeup codes (multiples of 64), then a
// terminating code (0 to 63).
@(private)
read_run :: #force_inline proc(d: ^Decoder, table: ^[1 << 13]u16) -> (run: i32, ok: bool) {
	for {
		e := table[peek(d, 13)]
		if e == 0 do return 0, false
		d.bit += int(e & 15)
		r := i32(e >> 4)
		run += r
		if r < 64 do return run, true
	}
}

@(private)
decode_1d :: proc(d: ^Decoder) -> Error {
	columns := i32(d.p.columns)
	at: i32 = 0
	d.n = 0
	for colour := 0; at < columns; colour ~= 1 {
		run, ok := read_run(d, colour == 0 ? &WHITE : &BLACK)
		if !ok || d.bit > len(d.data) * 8 do return .Invalid
		at += run
		if at > columns || d.n > d.p.columns + 1 do return .Invalid
		d.cur[d.n] = at
		d.n += 1
	}
	return .None
}

@(private)
decode_2d :: proc(d: ^Decoder) -> Error {
	columns := i32(d.p.columns)
	ref, cur := d.ref, d.cur
	n := 0
	a0: i32 = -1 // an imaginary white column before the first
	colour := 0
	b := 0 // where b1 is looked for
	for a0 < columns {
		// b1: the reference row's first change after a0 to the colour
		// opposite a0's (changes at even indices begin black runs); b2 the
		// change after it. The sentinels end the search.
		b = max(b - 1, 0)
		for ref[b] <= a0 || b & 1 != colour do b += 1
		b1, b2 := ref[b], ref[b + 1]
		e := MODES[peek(d, 7)]
		d.bit += int(e & 15)
		switch Mode(e >> 4) {
		case .Pass:
			a0 = b2
		case .Horizontal:
			first, ok1 := read_run(d, colour == 0 ? &WHITE : &BLACK)
			second, ok2 := read_run(d, colour == 0 ? &BLACK : &WHITE)
			a1 := max(a0, 0) + first
			a2 := a1 + second
			if !ok1 || !ok2 || a2 > columns || n > d.p.columns + 1 do return .Invalid
			cur[n], cur[n + 1] = a1, a2
			n += 2
			a0 = a2
		case .V0, .VR1, .VR2, .VR3, .VL1, .VL2, .VL3:
			@(static, rodata) offset := [Mode]i32 {
				.V0 = 0, .VR1 = 1, .VR2 = 2, .VR3 = 3, .VL1 = -1, .VL2 = -2, .VL3 = -3,
				.None = 0, .Pass = 0, .Horizontal = 0, .Extension = 0,
			}
			a1 := b1 + offset[Mode(e >> 4)]
			if a1 < max(a0, 0) || a1 > columns || n > d.p.columns + 1 do return .Invalid
			cur[n] = a1
			n += 1
			a0 = a1
			colour ~= 1
		case .Extension:
			return .Unsupported
		case .None:
			return .Invalid
		}
		if d.bit > len(d.data) * 8 do return .Invalid
	}
	d.n = n
	return .None
}

// The reference row (just decoded) to bits: white, then each black run.
@(private)
render :: proc(d: ^Decoder, row: []u8) {
	white: u8 = d.p.black_is_1 ? 0x00 : 0xFF
	for &v in row do v = white
	columns := i32(d.p.columns)
	for i := 0; d.ref[i] < columns; i += 2 do fill(row, int(d.ref[i]), int(min(d.ref[i + 1], columns)), ~white)
}

// Bits [from, to) of a row set to `value`'s.
@(private)
fill :: #force_inline proc(row: []u8, from, to: int, value: u8) {
	if from >= to do return
	first, last := from >> 3, (to - 1) >> 3
	head := u8(0xFF) >> uint(from & 7)
	tail := u8(0xFF) << uint(7 - (to - 1) & 7)
	if first == last {
		m := head & tail
		row[first] = row[first] &~ m | value & m
		return
	}
	row[first] = row[first] &~ head | value & head
	for i in first + 1 ..< last do row[i] = value
	row[last] = row[last] &~ tail | value & tail
}
