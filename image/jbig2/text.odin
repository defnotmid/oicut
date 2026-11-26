package jbig2

import common "../../common"

// Symbol dictionaries (T.88 6.5, 7.4.2) and text regions (6.4, 7.4.3).

// Symbols in a dictionary, and instances in a text region, at most.
@(private)
MAX_SYMBOLS :: 1 << 24

// A symbol dictionary's coding contexts, which it can retain for the next.
@(private)
Contexts :: struct {
	gb: [1 << 16]u8,
	gr: [1 << 13]u8,
}

// The integer decoders of a text region, shared with the symbol dictionary
// that holds it when aggregating.
@(private)
Text_Coders :: struct {
	dt, fs, ds, it, ri, rdw, rdh, rdx, rdy: IA,
	id:                                     []u8, // IAID's contexts
}

@(private)
Text :: struct {
	huffman, refine:          bool,
	width, height:            int,
	instances:                int,
	log_strips:               int,
	symbols:                  []Bitmap,
	code_len:                 int, // SBSYMCODELEN
	ids:                      ^Table, // Huffman symbol IDs; nil: code_len bits each
	default_pixel:            int,
	op:                       Combination,
	transposed:               bool,
	corner:                   int, // 0 bottom left, 1 top left, 2 bottom right, 3 top right
	ds_offset:                int,
	fs, ds, dt:               ^Table,
	rdw, rdh, rdx, rdy, rsize: ^Table,
	r_template:               int,
	r_at:                     [2][2]int,
}

@(private)
Coding :: struct {
	m:      ^common.MQ_Decoder,
	coders: ^Text_Coders,
	gr:     []u8, // refinement contexts
	b:      ^Bits, // Huffman
}

// An integer by Huffman table or IAx decoder, or OOB.
@(private)
integer :: proc(c: Coding, huffman: bool, cx: ^IA, table: ^Table) -> (v: int, oob: bool, err: Error) {
	if huffman do return decode_huffman(c.b, table)
	v, oob = decode_ia(c.m, cx)
	return v, oob, .None
}

// An integer where OOB cannot stand.
@(private)
value :: proc(c: Coding, huffman: bool, cx: ^IA, table: ^Table) -> (v: int, err: Error) {
	v, _ = integer(c, huffman, cx, table) or_return
	return
}

// 6.4.5: the region's bitmap.
@(private)
decode_text :: proc(d: ^Decoder, t: ^Text, c: Coding) -> (region: Bitmap, err: Error) {
	region = new_bitmap(d, t.width, t.height, t.default_pixel) or_return
	strips := 1 << uint(t.log_strips)
	cx := c.coders
	dt := value(c, t.huffman, &cx.dt, t.dt) or_return
	strip_t := -dt * strips
	first_s := 0
	for n := 0; n < t.instances; {
		dt = value(c, t.huffman, &cx.dt, t.dt) or_return
		strip_t += dt * strips
		cur_s := 0
		// A strip ends at an OOB, after its region's last instance too: a symbol
		// dictionary decodes on after it.
		for first := true; ; first = false {
			if first {
				fs := value(c, t.huffman, &cx.fs, t.fs) or_return
				first_s += fs
				cur_s = first_s
			} else {
				ds, oob := integer(c, t.huffman, &cx.ds, t.ds) or_return
				if oob do break
				cur_s += ds + t.ds_offset
			}
			cur_t := 0
			if strips > 1 {
				if t.huffman {
					cur_t = int(read_bits(c.b, t.log_strips))
				} else {
					cur_t, _ = decode_ia(c.m, &cx.it)
				}
			}
			tt := strip_t + cur_t
			id: int
			switch {
			case !t.huffman:
				id = decode_iaid(c.m, cx.id, t.code_len)
			case t.ids != nil:
				id, _ = decode_huffman(c.b, t.ids) or_return
			case:
				id = int(read_bits(c.b, t.code_len))
			}
			if id < 0 || id >= len(t.symbols) || n >= t.instances do return {}, .Invalid
			ri := 0
			if t.refine {
				if t.huffman {
					ri = int(read_bits(c.b, 1))
				} else {
					ri, _ = decode_ia(c.m, &cx.ri)
				}
			}
			ib := t.symbols[id]
			if ri != 0 {
				rdw := value(c, t.huffman, &cx.rdw, t.rdw) or_return
				rdh := value(c, t.huffman, &cx.rdh, t.rdh) or_return
				rdx := value(c, t.huffman, &cx.rdx, t.rdx) or_return
				rdy := value(c, t.huffman, &cx.rdy, t.rdy) or_return
				refined := new_bitmap(d, ib.width + rdw, ib.height + rdh) or_return
				rf := Refinement{template = t.r_template, at = t.r_at, reference = &ib, dx = (rdw >> 1) + rdx, dy = (rdh >> 1) + rdy}
				if t.huffman {
					// Its arithmetic-coded data: BMSIZE bytes from a byte boundary.
					size := value(c, true, nil, t.rsize) or_return
					align(c.b)
					at := c.b.bit >> 3
					if size < 0 || at + size > len(c.b.data) do return {}, .Invalid
					m: common.MQ_Decoder
					common.mq_start(&m, c.b.data[at:][:size])
					decode_refinement(&m, c.gr, &refined, &rf)
					c.b.bit = (at + size) * 8
				} else {
					decode_refinement(c.m, c.gr, &refined, &rf)
				}
				ib = refined
			}
			w, h := ib.width, ib.height
			// The symbol's reference corner at (cur_s, tt) along the strip.
			if !t.transposed && (t.corner == 2 || t.corner == 3) do cur_s += w - 1
			if t.transposed && (t.corner == 0 || t.corner == 2) do cur_s += h - 1
			x, y: int
			s := cur_s
			if !t.transposed {
				x = t.corner == 2 || t.corner == 3 ? s - w + 1 : s
				y = t.corner == 0 || t.corner == 2 ? tt - h + 1 : tt
			} else {
				x = t.corner == 2 || t.corner == 3 ? tt - w + 1 : tt
				y = t.corner == 0 || t.corner == 2 ? s - h + 1 : s
			}
			spend(d, w * h) or_return
			compose(&region, &ib, x, y, t.op)
			if !t.transposed && (t.corner == 0 || t.corner == 1) do cur_s += w - 1
			if t.transposed && (t.corner == 1 || t.corner == 3) do cur_s += h - 1
			n += 1
		}
	}
	return region, .None
}

// The symbols of the dictionaries a segment refers to, in order, and its
// custom tables.
@(private)
referred :: proc(d: ^Decoder, s: ^Segment) -> (symbols: []Bitmap, tables: [dynamic]^Table, contexts: ^Contexts, err: Error) {
	tables.allocator = d.arena
	n := 0
	for r in d.refs[s.refs[0]:s.refs[1]] do if t := find(d, r); t != nil && t.type == SYMBOL_DICTIONARY do n += len(t.symbols)
	all, e := make([]Bitmap, n, d.arena)
	if e != nil do return nil, tables, nil, .Out_Of_Memory
	n = 0
	for r in d.refs[s.refs[0]:s.refs[1]] {
		t := find(d, r)
		if t == nil do continue
		switch t.type {
		case SYMBOL_DICTIONARY:
			copy(all[n:], t.symbols)
			n += len(t.symbols)
			if t.contexts != nil do contexts = t.contexts
		case TABLES:
			if t.table != nil do append(&tables, t.table)
		}
	}
	return all, tables, contexts, .None
}

// A table choice: standard table `standard[choice]`, or (choice 3, or 1 for
// a choice of two) the next custom table.
@(private)
choose :: proc(d: ^Decoder, choice: int, standard: []int, custom: ^[dynamic]^Table, next: ^int) -> (^Table, Error) {
	if choice < len(standard) && standard[choice] > 0 do return standard_table(d, standard[choice])
	if next^ >= len(custom) do return nil, .Invalid
	next^ += 1
	return custom[next^ - 1], .None
}

// A symbol dictionary segment (7.4.2, 6.5).
@(private)
symbol_dictionary :: proc(d: ^Decoder, s: ^Segment) -> Error {
	data := s.data
	if len(data) < 2 do return .Invalid
	flags := int(be_u16(data))
	huffman, refagg := flags & 1 != 0, flags & 2 != 0
	template, r_template := flags >> 10 & 3, flags >> 12 & 1
	at := 2
	g := Generic{template = template}
	if !huffman {
		n := template == 0 ? 4 : 1
		if at + 2 * n > len(data) do return .Invalid
		for k in 0 ..< n do g.at[k] = {int(i8(data[at + 2 * k])), int(i8(data[at + 2 * k + 1]))}
		at += 2 * n
	}
	r_at: [2][2]int
	if refagg && r_template == 0 {
		if at + 4 > len(data) do return .Invalid
		r_at = {{int(i8(data[at])), int(i8(data[at + 1]))}, {int(i8(data[at + 2])), int(i8(data[at + 3]))}}
		at += 4
	}
	if at + 8 > len(data) do return .Invalid
	num_exported, num_new := int(be_u32(data[at:])), int(be_u32(data[at + 4:]))
	at += 8
	inputs, custom, retained := referred(d, s) or_return
	if num_new > MAX_SYMBOLS || num_exported > len(inputs) + num_new do return .Invalid
	symbols, e := make([]Bitmap, len(inputs) + num_new, d.arena)
	if e != nil do return .Out_Of_Memory
	copy(symbols, inputs)
	n_in := len(inputs)

	// The coding contexts: from the last referred dictionary that kept its
	// own, when this one says it uses them.
	contexts := new(Contexts, d.arena)
	if contexts == nil do return .Out_Of_Memory
	if flags & 0x100 != 0 && retained != nil do contexts^ = retained^
	coders := new(Text_Coders, d.arena)
	if coders == nil do return .Out_Of_Memory
	code_len := 0
	for 1 << uint(code_len) < len(symbols) do code_len += 1
	coders.id = make([]u8, 1 << uint(code_len), d.arena)
	dh_cx, dw_cx, ex_cx, ai_cx: IA

	// Huffman: the tables each choice names (7.4.2.1.1), and the text
	// region's when aggregating (Table 17).
	next := 0
	dh, dw, bmsize, agginst: ^Table
	if huffman {
		dh = choose(d, flags >> 2 & 3, {4, 5}, &custom, &next) or_return
		dw = choose(d, flags >> 4 & 3, {2, 3}, &custom, &next) or_return
		bmsize = choose(d, flags >> 6 & 1, {1}, &custom, &next) or_return
		agginst = choose(d, flags >> 7 & 1, {1}, &custom, &next) or_return
	}
	m: common.MQ_Decoder
	common.mq_start(&m, data[at:])
	b := Bits{data = data[at:]}
	c := Coding{&m, coders, contexts.gr[:], &b}
	text: Text
	if refagg {
		text = {
			huffman    = huffman,
			refine     = true,
			code_len   = code_len,
			op         = .Or,
			corner     = 1,
			r_template = r_template,
			r_at       = r_at,
		}
		if huffman {
			text.fs = standard_table(d, 6) or_return
			text.ds = standard_table(d, 8) or_return
			text.dt = standard_table(d, 11) or_return
			text.rdw = standard_table(d, 15) or_return
			text.rdh, text.rdx, text.rdy = text.rdw, text.rdw, text.rdw
			text.rsize = standard_table(d, 1) or_return
		}
	}

	height, decoded := 0, 0
	classes := 0
	widths: [dynamic]int // a height class's, for its collective bitmap
	widths.allocator = d.arena
	for decoded < num_new {
		// A height class may be empty, but not without end.
		classes += 1
		if classes > num_new + 64 do return .Invalid
		dhv := value(c, huffman, &dh_cx, dh) or_return
		height += dhv
		if height < 0 do return .Invalid
		width, total, first := 0, 0, decoded
		clear(&widths)
		for {
			dwv, oob := integer(c, huffman, &dw_cx, dw) or_return
			if oob do break
			if decoded >= num_new do return .Invalid
			width += dwv
			total += width
			if width < 0 do return .Invalid
			sym: Bitmap
			switch {
			case huffman && !refagg:
				append(&widths, width)
			case !refagg:
				sym = new_bitmap(d, width, height) or_return
				decode_generic(&m, contexts.gb[:GENERIC_CONTEXTS[template]], &sym, &g)
			case:
				instances := value(c, huffman, &ai_cx, agginst) or_return
				if instances > MAX_SYMBOLS do return .Invalid
				if instances > 1 {
					text.width, text.height, text.instances = width, height, instances
					text.symbols = symbols[:n_in + decoded]
					sym = decode_text(d, &text, c) or_return
				} else {
					id: int
					rdx, rdy: int
					if huffman {
						id = int(read_bits(&b, code_len))
						rdx = value(c, true, nil, text.rdx) or_return
						rdy = value(c, true, nil, text.rdy) or_return
					} else {
						id = decode_iaid(&m, coders.id, code_len)
						rdx, _ = decode_ia(&m, &coders.rdx)
						rdy, _ = decode_ia(&m, &coders.rdy)
					}
					if id < 0 || id >= n_in + decoded do return .Invalid
					sym = new_bitmap(d, width, height) or_return
					rf := Refinement{template = r_template, at = r_at, reference = &symbols[id], dx = rdx, dy = rdy}
					if huffman {
						size := value(c, true, nil, text.rsize) or_return
						align(&b)
						start := b.bit >> 3
						if size == 0 do size = sym.stride * sym.height
						if size < 0 || start + size > len(b.data) do return .Invalid
						rm: common.MQ_Decoder
						common.mq_start(&rm, b.data[start:][:size])
						decode_refinement(&rm, contexts.gr[:], &sym, &rf)
						b.bit = (start + size) * 8
					} else {
						decode_refinement(&m, contexts.gr[:], &sym, &rf)
					}
				}
			}
			symbols[n_in + decoded] = sym
			decoded += 1
		}
		if huffman && !refagg {
			// The height class's symbols side by side in one bitmap:
			// uncompressed (BMSIZE 0) or MMR.
			size := value(c, true, nil, bmsize) or_return
			align(&b)
			start := b.bit >> 3
			all := new_bitmap(d, total, height) or_return
			if size == 0 {
				size = all.stride * height
				if start + size > len(b.data) do return .Invalid
				copy(all.bits, b.data[start:][:size])
			} else {
				if size < 0 || start + size > len(b.data) do return .Invalid
				decode_mmr(b.data[start:][:size], &all) or_return
			}
			b.bit = (start + size) * 8
			x := 0
			for w, k in widths {
				sym := new_bitmap(d, w, height) or_return
				compose(&sym, &all, -x, 0, .Replace)
				symbols[n_in + first + k] = sym
				x += w
			}
		}
	}

	// The exported symbols: runs, alternately not exported and exported.
	exported := make([]Bitmap, num_exported, d.arena)
	n, flag := 0, false
	runs := 0
	for i := 0; i < len(symbols); {
		run: int
		if huffman {
			run = value(c, true, nil, standard_table(d, 1) or_return) or_return
		} else {
			run, _ = decode_ia(&m, &ex_cx)
		}
		runs += 1
		if run < 0 || i + run > len(symbols) || runs > len(symbols) + 2 do return .Invalid
		if flag {
			if n + run > num_exported do return .Invalid
			copy(exported[n:], symbols[i:][:run])
			n += run
		}
		i += run
		flag = !flag
	}
	if n != num_exported do return .Invalid
	s.symbols = exported
	if flags & 0x200 != 0 do s.contexts = contexts
	return .None
}

// A text region segment (7.4.3).
@(private)
text_segment :: proc(d: ^Decoder, s: ^Segment) -> Error {
	r := read_region_info(s.data) or_return
	data := s.data
	if len(data) < 19 do return .Invalid
	flags := int(be_u16(data[17:]))
	at := 19
	symbols, custom, _ := referred(d, s) or_return
	t := Text {
		huffman       = flags & 1 != 0,
		refine        = flags & 2 != 0,
		width         = r.width,
		height        = r.height,
		log_strips    = flags >> 2 & 3,
		corner        = flags >> 4 & 3,
		transposed    = flags & 0x40 != 0,
		op            = Combination(min(flags >> 7 & 3, 4)),
		default_pixel = flags >> 9 & 1,
		ds_offset     = flags >> 10 & 31,
		r_template    = flags >> 15 & 1,
		symbols       = symbols,
	}
	if t.ds_offset >= 16 do t.ds_offset -= 32
	hflags := 0
	if t.huffman {
		if at + 2 > len(data) do return .Invalid
		hflags = int(be_u16(data[at:]))
		at += 2
	}
	if t.refine && t.r_template == 0 {
		if at + 4 > len(data) do return .Invalid
		t.r_at = {{int(i8(data[at])), int(i8(data[at + 1]))}, {int(i8(data[at + 2])), int(i8(data[at + 3]))}}
		at += 4
	}
	if at + 4 > len(data) do return .Invalid
	t.instances = int(be_u32(data[at:]))
	if t.instances > MAX_SYMBOLS do return .Invalid
	at += 4
	for 1 << uint(t.code_len) < len(symbols) do t.code_len += 1
	coders := new(Text_Coders, d.arena)
	if coders == nil do return .Out_Of_Memory
	gr := make([]u8, t.r_template == 0 ? 1 << 13 : 1 << 10, d.arena)
	b := Bits{data = data[at:]}
	m: common.MQ_Decoder
	if t.huffman {
		next := 0
		t.fs = choose(d, hflags & 3, {6, 7}, &custom, &next) or_return
		t.ds = choose(d, hflags >> 2 & 3, {8, 9, 10}, &custom, &next) or_return
		t.dt = choose(d, hflags >> 4 & 3, {11, 12, 13}, &custom, &next) or_return
		t.rdw = choose(d, hflags >> 6 & 3, {14, 15}, &custom, &next) or_return
		t.rdh = choose(d, hflags >> 8 & 3, {14, 15}, &custom, &next) or_return
		t.rdx = choose(d, hflags >> 10 & 3, {14, 15}, &custom, &next) or_return
		t.rdy = choose(d, hflags >> 12 & 3, {14, 15}, &custom, &next) or_return
		t.rsize = choose(d, hflags >> 14 & 1, {1}, &custom, &next) or_return
		t.ids = symbol_id_table(d, &b, len(symbols)) or_return
	} else {
		coders.id = make([]u8, 1 << uint(t.code_len), d.arena)
		common.mq_start(&m, data[at:])
	}
	region := decode_text(d, &t, Coding{&m, coders, gr, &b}) or_return
	place(d, s, region, r)
	return .None
}

// 7.4.3.1.7: the symbol ID table of a Huffman text region, its code lengths
// run-length coded with a table of 35 run codes; then a byte boundary.
@(private)
symbol_id_table :: proc(d: ^Decoder, b: ^Bits, n: int) -> (t: ^Table, err: Error) {
	runs := make([]Line, 35, d.arena)
	for &l, i in runs do l = {u8(read_bits(b, 4)), 0, .Normal, i32(i)}
	run_table := build_table(d, runs) or_return
	lines := make([]Line, n, d.arena)
	for i := 0; i < n; {
		code, _ := decode_huffman(b, &run_table) or_return
		repeat, length := 1, 0
		switch {
		case code < 32:
			length = code
		case code == 32:
			if i == 0 do return nil, .Invalid
			length = int(lines[i - 1].preflen)
			repeat = 3 + int(read_bits(b, 2))
		case code == 33:
			repeat = 3 + int(read_bits(b, 3))
		case:
			repeat = 11 + int(read_bits(b, 7))
		}
		if i + repeat > n || overrun(b) do return nil, .Invalid
		for _ in 0 ..< repeat {
			lines[i] = {u8(length), 0, .Normal, i32(i)}
			i += 1
		}
	}
	align(b)
	t = new(Table, d.arena)
	t^ = build_table(d, lines) or_return
	return t, .None
}
