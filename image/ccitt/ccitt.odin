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
// On an error the rows before it are kept: `rows` counts them. Scratch (the
// code tables and two rows of changes) comes from `allocator`. `used`, when
// given, is set to the bytes the rows took, a final EOFB included.
decode_into :: proc(data: []u8, p: Params, out: []u8, allocator := context.allocator, used: ^int = nil) -> (rows: int, err: Error) {
	if p.columns <= 0 || p.columns > MAX_COLUMNS do return 0, .Invalid
	d := new(Decoder, allocator)
	if d == nil do return 0, .Out_Of_Memory
	defer free(d, allocator)
	d.data, d.p = data, p
	build_tables(d)
	// Room for a row's changes (at most columns + 1 in valid data, capped at
	// columns + 3), and three sentinels.
	changes := make([]i32, 2 * (p.columns + 8), allocator)
	defer delete(changes, allocator)
	if changes == nil do return 0, .Out_Of_Memory
	d.ref, d.cur = changes[:p.columns + 8], changes[p.columns + 8:]
	// The row above the first is white.
	d.ref[0], d.ref[1], d.ref[2] = i32(p.columns), i32(p.columns), i32(p.columns)
	stride := row_bytes(p)
	start(d)
	for rows < len(out) / stride {
		if !p.end_of_block && p.rows > 0 && rows == p.rows do break
		more := next_row(d) or_return
		if !more do break
		render(d, out[rows * stride:][:stride])
		rows += 1
	}
	if used != nil {
		// An EOFB after the last row (its first EOL was taken with that row).
		if peek(d, 12) == EOL do d.bit += 12
		used^ = min((d.bit + 7) / 8, len(data))
	}
	return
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
	white:      [1 << 13]u16, // a run's code by its first 13 bits: run << 4 | length, 0: none
	black:      [1 << 13]u16,
	mode:       [1 << 7]u8, // a mode's code by its first 7 bits: Mode << 4 | length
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
		run, ok := read_run(d, colour == 0 ? &d.white : &d.black)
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
		e := d.mode[peek(d, 7)]
		d.bit += int(e & 15)
		switch Mode(e >> 4) {
		case .Pass:
			a0 = b2
		case .Horizontal:
			first, ok1 := read_run(d, colour == 0 ? &d.white : &d.black)
			second, ok2 := read_run(d, colour == 0 ? &d.black : &d.white)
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
