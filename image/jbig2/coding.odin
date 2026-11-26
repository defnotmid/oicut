package jbig2

import common "../../common"

// The integer coders: arithmetic (T.88 annex A, over the MQ coder) and
// Huffman (annex B, with its standard tables B.1 to B.15).

// An IAx decoder's contexts (A.2).
@(private)
IA :: [512]u8

// A.2: an integer, or OOB.
@(private)
decode_ia :: proc(m: ^common.MQ_Decoder, cx: ^IA) -> (v: int, oob: bool) {
	prev := 1
	bit :: #force_inline proc(m: ^common.MQ_Decoder, cx: ^IA, prev: ^int) -> int {
		d := common.mq_decode(m, &cx[prev^])
		prev^ = prev^ < 256 ? prev^ << 1 | d : (prev^ << 1 | d) & 511 | 256
		return d
	}
	bits :: proc(m: ^common.MQ_Decoder, cx: ^IA, prev: ^int, n: int) -> (v: int) {
		for _ in 0 ..< n do v = v << 1 | bit(m, cx, prev)
		return
	}
	s := bit(m, cx, &prev)
	switch {
	case bit(m, cx, &prev) == 0:
		v = bits(m, cx, &prev, 2)
	case bit(m, cx, &prev) == 0:
		v = bits(m, cx, &prev, 4) + 4
	case bit(m, cx, &prev) == 0:
		v = bits(m, cx, &prev, 6) + 20
	case bit(m, cx, &prev) == 0:
		v = bits(m, cx, &prev, 8) + 84
	case bit(m, cx, &prev) == 0:
		v = bits(m, cx, &prev, 12) + 340
	case:
		v = int(u32(bits(m, cx, &prev, 32))) + 4436
	}
	if s == 1 && v == 0 do return 0, true
	return s == 1 ? -v : v, false
}

// A.3: a symbol ID of `length` bits; `cx` has 1 << length contexts.
@(private)
decode_iaid :: proc(m: ^common.MQ_Decoder, cx: []u8, length: int) -> int {
	prev := 1
	for _ in 0 ..< length do prev = prev << 1 | common.mq_decode(m, &cx[prev])
	return prev - 1 << uint(length)
}

// The bits of Huffman-coded data, MSB first; past the end, zeros.
@(private)
Bits :: struct {
	data: []u8,
	bit:  int,
}

@(private)
read_bits :: proc(b: ^Bits, n: int) -> (v: u32) {
	for _ in 0 ..< n {
		at := b.bit >> 3
		bit := at < len(b.data) ? u32(b.data[at] >> uint(7 - b.bit & 7)) & 1 : 0
		v = v << 1 | bit
		b.bit += 1
	}
	return
}

@(private)
align :: proc(b: ^Bits) {
	b.bit = (b.bit + 7) &~ 7
}

@(private)
overrun :: proc(b: ^Bits) -> bool {
	return b.bit > len(b.data) * 8
}

@(private)
Line_Kind :: enum u8 {
	Normal,
	Lower, // RANGELOW and below
	Upper, // RANGELOW and above
	OOB,
}

@(private)
Line :: struct {
	preflen:  u8,
	rangelen: u8,
	kind:     Line_Kind,
	rangelow: i32,
}

// B.3: the lines' prefix codes, canonical by length, in line order within a
// length. By length: the first code, and where its lines start in `order`.
@(private)
Table :: struct {
	lines: []Line,
	order: []u32, // line indices by prefix length, then table order
	first: [33]u32, // the first code of each length
	start: [34]int, // where each length's lines start in order
}

@(private)
build_table :: proc(d: ^Decoder, lines: []Line) -> (t: Table, err: Error) {
	t.lines = lines
	count: [33]int
	for l in lines {
		if l.preflen > 32 do return {}, .Invalid
		count[l.preflen] += 1
	}
	count[0] = 0
	for n in 1 ..= 32 do t.start[n + 1] = t.start[n] + count[n]
	t.start[0], t.start[1] = 0, 0
	order, e := make([]u32, t.start[33], d.arena)
	if e != nil do return {}, .Out_Of_Memory
	at := t.start
	for l, i in lines do if l.preflen > 0 {
		order[at[l.preflen]] = u32(i)
		at[l.preflen] += 1
	}
	t.order = order
	code: u64 = 0
	for n in 1 ..= 32 {
		code = (code + u64(count[n - 1])) << 1
		if n == 1 do code = 0
		t.first[n] = u32(code)
		if count[n] > 0 && code + u64(count[n]) > u64(1) << uint(n) do return {}, .Invalid
	}
	return t, .None
}

// B.4: a value, or OOB.
@(private)
decode_huffman :: proc(b: ^Bits, t: ^Table) -> (v: int, oob: bool, err: Error) {
	code: u32
	for n in 1 ..= 32 {
		code = code << 1 | read_bits(b, 1)
		k := t.start[n + 1] - t.start[n]
		if k == 0 || code < t.first[n] || code - t.first[n] >= u32(k) do continue
		l := t.lines[t.order[t.start[n] + int(code - t.first[n])]]
		switch l.kind {
		case .OOB:
			return 0, true, .None
		case .Lower:
			return int(l.rangelow) - int(read_bits(b, 32)), false, .None
		case .Upper:
			return int(l.rangelow) + int(read_bits(b, 32)), false, .None
		case .Normal:
			return int(l.rangelow) + int(read_bits(b, int(l.rangelen))), false, .None
		}
	}
	return 0, false, .Invalid
}

// The standard tables, as listed: their lines, the last two (or three, with
// OOB) the lower and upper range lines and OOB. Table B.12's last normal
// line takes 32 bits, and its range lines have no codes.
@(private, rodata)
STANDARD := [15][]Raw_Line {
	{{1, 4, 0}, {2, 8, 16}, {3, 16, 272}, {0, 32, -1}, {3, 32, 65808}},
	{{1, 0, 0}, {2, 0, 1}, {3, 0, 2}, {4, 3, 3}, {5, 6, 11}, {0, 32, -1}, {6, 32, 75}, {6, 0, 0}},
	{{8, 8, -256}, {1, 0, 0}, {2, 0, 1}, {3, 0, 2}, {4, 3, 3}, {5, 6, 11}, {8, 32, -257}, {7, 32, 75}, {6, 0, 0}},
	{{1, 0, 1}, {2, 0, 2}, {3, 0, 3}, {4, 3, 4}, {5, 6, 12}, {0, 32, -1}, {5, 32, 76}},
	{{7, 8, -255}, {1, 0, 1}, {2, 0, 2}, {3, 0, 3}, {4, 3, 4}, {5, 6, 12}, {7, 32, -256}, {6, 32, 76}},
	{
		{5, 10, -2048}, {4, 9, -1024}, {4, 8, -512}, {4, 7, -256}, {5, 6, -128}, {5, 5, -64}, {4, 5, -32},
		{2, 7, 0}, {3, 7, 128}, {3, 8, 256}, {4, 9, 512}, {4, 10, 1024}, {6, 32, -2049}, {6, 32, 2048},
	},
	{
		{4, 9, -1024}, {3, 8, -512}, {4, 7, -256}, {5, 6, -128}, {5, 5, -64}, {4, 5, -32}, {4, 5, 0},
		{5, 5, 32}, {5, 6, 64}, {4, 7, 128}, {3, 8, 256}, {3, 9, 512}, {3, 10, 1024}, {5, 32, -1025}, {5, 32, 2048},
	},
	{
		{8, 3, -15}, {9, 1, -7}, {8, 1, -5}, {9, 0, -3}, {7, 0, -2}, {4, 0, -1}, {2, 1, 0}, {5, 0, 2},
		{6, 0, 3}, {3, 4, 4}, {6, 1, 20}, {4, 4, 22}, {4, 5, 38}, {5, 6, 70}, {5, 7, 134}, {6, 7, 262},
		{7, 8, 390}, {6, 10, 646}, {9, 32, -16}, {9, 32, 1670}, {2, 0, 0},
	},
	{
		{8, 4, -31}, {9, 2, -15}, {8, 2, -11}, {9, 1, -7}, {7, 1, -5}, {4, 1, -3}, {3, 1, -1}, {3, 1, 1},
		{5, 1, 3}, {6, 1, 5}, {3, 5, 7}, {6, 2, 39}, {4, 5, 43}, {4, 6, 75}, {5, 7, 139}, {5, 8, 267},
		{6, 8, 523}, {7, 9, 779}, {6, 11, 1291}, {9, 32, -32}, {9, 32, 3339}, {2, 0, 0},
	},
	{
		{7, 4, -21}, {8, 0, -5}, {7, 0, -4}, {5, 0, -3}, {2, 2, -2}, {5, 0, 2}, {6, 0, 3}, {7, 0, 4},
		{8, 0, 5}, {2, 6, 6}, {5, 5, 70}, {6, 5, 102}, {6, 6, 134}, {6, 7, 198}, {6, 8, 326}, {6, 9, 582},
		{6, 10, 1094}, {7, 11, 2118}, {8, 32, -22}, {8, 32, 4166}, {2, 0, 0},
	},
	{
		{1, 0, 1}, {2, 1, 2}, {4, 0, 4}, {4, 1, 5}, {5, 1, 7}, {5, 2, 9}, {6, 2, 13}, {7, 2, 17},
		{7, 3, 21}, {7, 4, 29}, {7, 5, 45}, {7, 6, 77}, {0, 32, -1}, {7, 32, 141},
	},
	{
		{1, 0, 1}, {2, 0, 2}, {3, 1, 3}, {5, 0, 5}, {5, 1, 6}, {6, 1, 8}, {7, 0, 10}, {7, 1, 11},
		{7, 2, 13}, {7, 3, 17}, {7, 4, 25}, {8, 5, 41}, {8, 32, 73}, {0, 32, -1}, {0, 32, 0},
	},
	{
		{1, 0, 1}, {3, 0, 2}, {4, 0, 3}, {5, 0, 4}, {4, 1, 5}, {3, 3, 7}, {6, 1, 15}, {6, 2, 17},
		{6, 3, 21}, {6, 4, 29}, {6, 5, 45}, {7, 6, 77}, {0, 32, -1}, {7, 32, 141},
	},
	{{3, 0, -2}, {3, 0, -1}, {1, 0, 0}, {3, 0, 1}, {3, 0, 2}, {0, 32, -1}, {0, 32, 3}},
	{
		{7, 4, -24}, {6, 2, -8}, {5, 1, -4}, {4, 0, -2}, {3, 0, -1}, {1, 0, 0}, {3, 0, 1}, {4, 0, 2},
		{5, 1, 3}, {6, 2, 5}, {7, 4, 9}, {7, 32, -25}, {7, 32, 25},
	},
}

// Which standard tables have an OOB line: B.2, B.3, B.8, B.9 and B.10.
@(private, rodata)
STANDARD_OOB := [15]bool{false, true, true, false, false, false, false, true, true, true, false, false, false, false, false}

@(private)
Raw_Line :: struct {
	preflen, rangelen: u8,
	rangelow:          i32,
}

// Standard table B.n (1 to 15), built once per decode.
@(private)
standard_table :: proc(d: ^Decoder, n: int) -> (t: ^Table, err: Error) {
	if d.standard[n - 1] != nil do return d.standard[n - 1], .None
	raw := STANDARD[n - 1]
	lines, e := make([]Line, len(raw), d.arena)
	if e != nil do return nil, .Out_Of_Memory
	ranges := len(raw) - (STANDARD_OOB[n - 1] ? 3 : 2)
	for r, i in raw {
		kind := Line_Kind.Normal
		switch i - ranges {
		case 0:
			kind = .Lower
		case 1:
			kind = .Upper
		case 2:
			kind = .OOB
		}
		lines[i] = {r.preflen, r.rangelen, kind, r.rangelow}
	}
	t = new(Table, d.arena)
	t^ = build_table(d, lines) or_return
	d.standard[n - 1] = t
	return t, .None
}

// A table segment (B.2): its lines, then the lower and upper range lines,
// and with HTOOB the OOB line.
@(private)
read_custom_table :: proc(d: ^Decoder, data: []u8) -> (t: ^Table, err: Error) {
	if len(data) < 9 do return nil, .Invalid
	flags := data[0]
	oob := flags & 1 != 0
	ps, rs := int(flags >> 1 & 7) + 1, int(flags >> 4 & 7) + 1
	low, high := be_i32(data[1:]), be_i32(data[5:])
	if low >= high do return nil, .Invalid
	b := Bits{data = data[9:]}
	lines: [dynamic]Line
	lines.allocator = d.arena
	for at := i64(low); at < i64(high); {
		preflen, rangelen := u8(read_bits(&b, ps)), u8(read_bits(&b, rs))
		if overrun(&b) || rangelen > 32 do return nil, .Invalid
		append(&lines, Line{preflen, rangelen, .Normal, i32(at)})
		at += i64(1) << rangelen
	}
	append(&lines, Line{u8(read_bits(&b, ps)), 32, .Lower, low - 1})
	append(&lines, Line{u8(read_bits(&b, ps)), 32, .Upper, high})
	if oob do append(&lines, Line{u8(read_bits(&b, ps)), 0, .OOB, 0})
	if overrun(&b) do return nil, .Invalid
	t = new(Table, d.arena)
	t^ = build_table(d, lines[:]) or_return
	return t, .None
}
