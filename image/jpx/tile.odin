package jpx

import "base:runtime"
import "core:slice"

// A tile's structure (T.800 annex B) as flat tables, and its packets (tier
// 2): which code blocks each holds, their passes and their data.

@(private)
Tile_Component :: struct {
	x0, y0, x1, y1: int,
	res:            [2]int, // [first, end) in Tile_State.res
	levels:         int, // the levels decoded: the coding's, less the reduction
}

@(private)
Resolution :: struct {
	x0, y0, x1, y1: int,
	ppx, ppy:       int, // precinct size, log2
	pw, ph:         int, // precincts across and down
	bands:          [2]int, // [first, end) in Tile_State.bands
}

@(private)
Band :: struct {
	x0, y0, x1, y1: int,
	orient:         int, // 0 LL, 1 HL, 2 LH, 3 HH
	numbps:         int, // Mb - 1 + 1: magnitude bit-planes, guard bits included
	stepsize:       f32,
	cbw, cbh:       int, // code-block size, log2
	precincts:      int, // first in Tile_State.prec (one per precinct of the resolution)
}

// A precinct's share of a band: its code blocks and their two tag trees.
@(private)
Precinct_Band :: struct {
	blocks:     int, // first in Tile_State.blocks
	cw, ch:     int, // code blocks across and down
	inclusion:  int, // tag tree roots' first node (leaves first)
	zeros:      int,
}

@(private)
Block :: struct {
	x0, y0, x1, y1: int,
	numbps:         int,
	lenbits:        int,
	included:       bool,
	first, last:    i32, // segments, -1: none
}

// A codeword segment: passes ended by one termination.
@(private)
Segment :: struct {
	max_passes, passes: int,
	length:             int,
	pieces:             [2]i32, // first and last Piece, -1: none
	next:               i32,
	new_passes, new_length: int, // from the packet being read
}

@(private)
Piece :: struct {
	at, size: int, // in the tile's data
	next:     i32,
}

@(private)
Tag_Node :: struct {
	parent:     i32,
	value, low: i32,
}

@(private)
Tile_State :: struct {
	x0, y0, x1, y1: int,
	params:         ^Parameters,
	data:           []u8, // the tile-parts' data, joined
	headers:        []u8, // packed packet headers (PPM, PPT), joined; nil: in the packets
	header_at:      int,
	comps:          [MAX_COMPONENTS]Tile_Component,
	res:            []Resolution,
	bands:          []Band,
	prec:           []Precinct_Band,
	blocks:         []Block,
	nodes:          []Tag_Node,
	segments:       [dynamic]Segment,
	pieces:         [dynamic]Piece,
	included:       []bool, // packets read, by (component, resolution, precinct, layer)
	packet_base:    [MAX_COMPONENTS][34]int, // where each (component, resolution)'s packets start in included
}

@(private)
ceil_div :: #force_inline proc "contextless" (a, b: int) -> int {
	return (a + b - 1) / b
}

// Floor and ceiling of a / 2^n, for a >= 0.
@(private)
ceil_pow2 :: #force_inline proc "contextless" (a, n: int) -> int {
	return (a + (1 << uint(n)) - 1) >> uint(n)
}

// The tile's tables: sized from the parameters, then filled.
@(private)
build_tile :: proc(d: ^Decoder, t: int, s: ^Tile_State, a: runtime.Allocator) -> Error {
	tile := &d.tiles[t]
	s.params = tile.has_params ? &tile.params : &d.params
	p, q := t % d.tiles_x, t / d.tiles_x
	s.x0, s.x1 = max(d.tx0 + p * d.tw, d.x0), min(d.tx0 + (p + 1) * d.tw, d.x1)
	s.y0, s.y1 = max(d.ty0 + q * d.th, d.y0), min(d.ty0 + (q + 1) * d.th, d.y1)
	// The tile's data, its parts joined.
	size := 0
	for part in tile.parts do size += part.size
	e: runtime.Allocator_Error
	s.data, e = make([]u8, size, a)
	if e != nil do return .Out_Of_Memory
	at := 0
	for part in tile.parts {
		copy(s.data[at:], d.data[part.at:][:part.size])
		at += part.size
	}
	// Packed packet headers, joined likewise.
	if len(tile.headers) > 0 {
		source := tile.headers_in_ppm ? d.ppm[:] : d.data
		slice.stable_sort_by(tile.headers[:], proc(a, b: Tile_Part) -> bool {return a.z < b.z})
		n := 0
		for h in tile.headers do n += h.size
		s.headers, e = make([]u8, n, a)
		if e != nil do return .Out_Of_Memory
		n = 0
		for h in tile.headers {
			copy(s.headers[n:], source[h.at:][:h.size])
			n += h.size
		}
	}
	// Count, then allocate, then fill.
	n_res, n_bands, n_prec, n_blocks, n_nodes, n_packets := 0, 0, 0, 0, 0, 0
	for c in 0 ..< d.n {
		cs := &s.params.coding[c]
		comp := d.comps[c]
		tc := &s.comps[c]
		tc^ = {ceil_div(s.x0, comp.dx), ceil_div(s.y0, comp.dy), ceil_div(s.x1, comp.dx), ceil_div(s.y1, comp.dy), {}, s.params.coding[c].levels}
		for r in 0 ..= cs.levels {
			rx0, ry0, rx1, ry1 := res_rect(tc, cs.levels - r)
			ppx, ppy := int(cs.precincts[r][0]), int(cs.precincts[r][1])
			pw := rx1 > rx0 ? ceil_pow2(rx1, ppx) - rx0 >> uint(ppx) : 0
			ph := ry1 > ry0 ? ceil_pow2(ry1, ppy) - ry0 >> uint(ppy) : 0
			if pw * ph > 1 << 20 do return .Invalid
			nb := r == 0 ? 1 : 3
			n_res += 1
			n_bands += nb
			n_prec += nb * pw * ph
			n_packets += pw * ph * s.params.layers
			for b in 0 ..< nb {
				orient := r == 0 ? 0 : b + 1
				bx0, by0, bx1, by1 := band_rect(tc, cs.levels, r, orient)
				cbw, cbh := min(cs.xcb, r == 0 ? ppx : ppx - 1), min(cs.ycb, r == 0 ? ppy : ppy - 1)
				for k in 0 ..< pw * ph {
					px, py := k % pw, k / pw
					x0, y0, x1, y1 := precinct_band_rect(rx0, ry0, px, py, ppx, ppy, r, bx0, by0, bx1, by1)
					cw := x1 > x0 ? ceil_pow2(x1, cbw) - x0 >> uint(cbw) : 0
					ch := y1 > y0 ? ceil_pow2(y1, cbh) - y0 >> uint(cbh) : 0
					n_blocks += cw * ch
					n_nodes += 2 * tree_size(cw, ch)
				}
			}
		}
	}
	if n_blocks > 1 << 24 || n_packets > 1 << 26 do return .Invalid
	s.res = make([]Resolution, n_res, a)
	s.bands = make([]Band, n_bands, a)
	s.prec = make([]Precinct_Band, n_prec, a)
	s.blocks = make([]Block, n_blocks, a)
	s.nodes = make([]Tag_Node, n_nodes, a)
	s.included = make([]bool, n_packets, a)
	if (n_res > 0 && s.res == nil) || (n_bands > 0 && s.bands == nil) || (n_prec > 0 && s.prec == nil) || (n_blocks > 0 && s.blocks == nil) || (n_nodes > 0 && s.nodes == nil) || (n_packets > 0 && s.included == nil) do return .Out_Of_Memory
	s.segments.allocator, s.pieces.allocator = a, a
	ri, bi, pi, ki, ni, pk := 0, 0, 0, 0, 0, 0
	for c in 0 ..< d.n {
		cs := &s.params.coding[c]
		tc := &s.comps[c]
		tc.res[0] = ri
		for r in 0 ..= cs.levels {
			res := &s.res[ri]
			res.x0, res.y0, res.x1, res.y1 = res_rect(tc, cs.levels - r)
			res.ppx, res.ppy = int(cs.precincts[r][0]), int(cs.precincts[r][1])
			res.pw = res.x1 > res.x0 ? ceil_pow2(res.x1, res.ppx) - res.x0 >> uint(res.ppx) : 0
			res.ph = res.y1 > res.y0 ? ceil_pow2(res.y1, res.ppy) - res.y0 >> uint(res.ppy) : 0
			s.packet_base[c][r] = pk
			pk += res.pw * res.ph * s.params.layers
			nb := r == 0 ? 1 : 3
			res.bands = {bi, bi + nb}
			for b in 0 ..< nb {
				band := &s.bands[bi]
				band.orient = r == 0 ? 0 : b + 1
				band.x0, band.y0, band.x1, band.y1 = band_rect(tc, cs.levels, r, band.orient)
				band.cbw, band.cbh = min(cs.xcb, r == 0 ? res.ppx : res.ppx - 1), min(cs.ycb, r == 0 ? res.ppy : res.ppy - 1)
				// Quantization (E.1): the band's exponent and mantissa.
				qz := &s.params.quant[c]
				index := r == 0 ? 0 : 3 * (r - 1) + b + 1
				expn, mant: int
				if qz.style == 1 {
					expn, mant = int(qz.steps[0][0]) - (r == 0 ? 0 : r - 1), int(qz.steps[0][1])
				} else {
					expn, mant = int(qz.steps[index][0]), int(qz.steps[index][1])
				}
				band.numbps = expn + qz.guard - 1
				// OpenJPEG's: the gain is left out for 9/7 (BUG_WEIRD_TWO_INVK).
				gain := cs.reversible ? (band.orient == 0 ? 0 : band.orient == 3 ? 2 : 1) : 0
				band.stepsize = f32((1 + f64(mant) / 2048) * ldexp(1, d.comps[c].precision + gain - expn))
				band.precincts = pi
				for k in 0 ..< res.pw * res.ph {
					px, py := k % res.pw, k / res.pw
					x0, y0, x1, y1 := precinct_band_rect(res.x0, res.y0, px, py, res.ppx, res.ppy, r, band.x0, band.y0, band.x1, band.y1)
					pb := &s.prec[pi]
					pb.cw = x1 > x0 ? ceil_pow2(x1, band.cbw) - x0 >> uint(band.cbw) : 0
					pb.ch = y1 > y0 ? ceil_pow2(y1, band.cbh) - y0 >> uint(band.cbh) : 0
					pb.blocks = ki
					for j in 0 ..< pb.cw * pb.ch {
						gx := (x0 >> uint(band.cbw)) + j % pb.cw
						gy := (y0 >> uint(band.cbh)) + j / pb.cw
						s.blocks[ki] = {
							x0 = max(gx << uint(band.cbw), x0),
							y0 = max(gy << uint(band.cbh), y0),
							x1 = min((gx + 1) << uint(band.cbw), x1),
							y1 = min((gy + 1) << uint(band.cbh), y1),
							first = -1,
							last = -1,
						}
						ki += 1
					}
					pb.inclusion = ni
					ni += init_tree(s.nodes[ni:], pb.cw, pb.ch)
					pb.zeros = ni
					ni += init_tree(s.nodes[ni:], pb.cw, pb.ch)
					pi += 1
				}
				bi += 1
			}
			ri += 1
		}
		tc.res[1] = ri
	}
	return .None
}

@(private)
ldexp :: proc(x: f64, e: int) -> f64 {
	v := x
	e := e
	for e > 0 {v *= 2; e -= 1}
	for e < 0 {v /= 2; e += 1}
	return v
}

// A resolution's rectangle, `level` decompositions below the component.
@(private)
res_rect :: proc(tc: ^Tile_Component, level: int) -> (x0, y0, x1, y1: int) {
	return ceil_pow2(tc.x0, level), ceil_pow2(tc.y0, level), ceil_pow2(tc.x1, level), ceil_pow2(tc.y1, level)
}

// A band's rectangle (B-15).
@(private)
band_rect :: proc(tc: ^Tile_Component, levels, r, orient: int) -> (x0, y0, x1, y1: int) {
	if r == 0 && levels == 0 do return tc.x0, tc.y0, tc.x1, tc.y1
	nb := r == 0 ? levels : levels - r + 1
	xo, yo := orient & 1, orient >> 1
	ox, oy := xo << uint(nb - 1), yo << uint(nb - 1)
	return ceil_pow2(tc.x0 - ox, nb), ceil_pow2(tc.y0 - oy, nb), ceil_pow2(tc.x1 - ox, nb), ceil_pow2(tc.y1 - oy, nb)
}

// Precinct (px, py) of a resolution, in its band's coordinates, clipped to
// the band.
@(private)
precinct_band_rect :: proc(rx0, ry0, px, py, ppx, ppy, r, bx0, by0, bx1, by1: int) -> (x0, y0, x1, y1: int) {
	// The precinct grid is anchored at 0 in resolution coordinates; in a
	// band of resolution r > 0, at half the size.
	gx, gy := (rx0 >> uint(ppx)) + px, (ry0 >> uint(ppy)) + py
	sx, sy := r == 0 ? ppx : ppx - 1, r == 0 ? ppy : ppy - 1
	x0, y0 = max(gx << uint(sx), bx0), max(gy << uint(sy), by0)
	x1, y1 = min((gx + 1) << uint(sx), bx1), min((gy + 1) << uint(sy), by1)
	return x0, y0, max(x1, x0), max(y1, y0)
}

// A tag tree's nodes over w x h leaves: the leaves, then each coarser
// level, to one root.
@(private)
tree_size :: proc(w, h: int) -> (n: int) {
	if w * h == 0 do return 0
	w, h := w, h
	for {
		n += w * h
		if w == 1 && h == 1 do break
		w, h = (w + 1) / 2, (h + 1) / 2
	}
	return
}

@(private)
init_tree :: proc(nodes: []Tag_Node, w, h: int) -> int {
	n := tree_size(w, h)
	if n == 0 do return 0
	level_start, w, h := 0, w, h
	for {
		next_start := level_start + w * h
		pw, ph := (w + 1) / 2, (h + 1) / 2
		for y in 0 ..< h do for x in 0 ..< w {
			node := &nodes[level_start + y * w + x]
			node^ = {parent = -1, value = 999, low = 0}
			if w > 1 || h > 1 do node.parent = i32(next_start + (y / 2) * pw + x / 2)
		}
		if w == 1 && h == 1 do break
		level_start, w, h = next_start, pw, ph
	}
	return n
}

// B.10.2: whether the leaf's value is below `threshold`, reading as needed.
@(private)
tag_decode :: proc(b: ^Bits, nodes: []Tag_Node, leaf: int, threshold: i32) -> bool {
	stack: [32]i32
	depth := 0
	node := i32(leaf)
	for nodes[node].parent >= 0 {
		stack[depth] = node
		depth += 1
		node = nodes[node].parent
	}
	low: i32 = 0
	for {
		n := &nodes[node]
		if low > n.low {
			n.low = low
		} else {
			low = n.low
		}
		for low < threshold && low < n.value {
			if read_bit(b) == 1 {
				n.value = low
			} else {
				low += 1
			}
		}
		n.low = low
		if depth == 0 do break
		depth -= 1
		node = stack[depth]
	}
	return nodes[node].value < threshold
}

// Packet header bits (B.10.1): MSB first, a 0xFF byte followed by only seven.
@(private)
Bits :: struct {
	data:    []u8,
	at:      int,
	buf:     u32,
	ct:      int,
}

@(private)
read_bit :: #force_inline proc(b: ^Bits) -> u32 {
	if b.ct == 0 do byte_in(b)
	b.ct -= 1
	return (b.buf >> uint(b.ct)) & 1
}

@(private)
read_bits :: proc(b: ^Bits, n: int) -> (v: u32) {
	for _ in 0 ..< n do v = v << 1 | read_bit(b)
	return
}

@(private)
byte_in :: proc(b: ^Bits) {
	b.buf = (b.buf << 8) & 0xFFFF
	b.ct = b.buf == 0xFF00 ? 7 : 8
	if b.at < len(b.data) {
		b.buf |= u32(b.data[b.at])
		b.at += 1
	}
}

@(private)
align_bits :: proc(b: ^Bits) {
	if b.buf & 0xFF == 0xFF do byte_in(b)
	b.ct = 0
}

// A code block's passes per segment (OpenJPEG's opj_t2_init_seg): one with
// TERMALL; with BYPASS, 10 for the first, then 2 raw and 1 coded in turn.
@(private)
new_segment :: proc(s: ^Tile_State, blk: ^Block, style: u8) -> i32 {
	max_passes := 109
	if style & 0x04 != 0 {
		max_passes = 1
	} else if style & 0x01 != 0 {
		if blk.last < 0 {
			max_passes = 10
		} else {
			prev := s.segments[blk.last].max_passes
			max_passes = prev == 1 || prev == 10 ? 2 : 1
		}
	}
	append(&s.segments, Segment{max_passes = max_passes, pieces = {-1, -1}, next = -1})
	i := i32(len(s.segments) - 1)
	if blk.last >= 0 do s.segments[blk.last].next = i
	if blk.first < 0 do blk.first = i
	blk.last = i
	return i
}

// One packet at `at` in the tile's data: its header, then its data as
// pieces of the code blocks' segments. The position after it.
@(private)
read_packet :: proc(s: ^Tile_State, c, r, precinct, layer: int, at: int) -> (next: int, err: Error) {
	data := s.data
	at := at
	if at >= len(data) do return at, .None
	if s.params.sop && at + 6 <= len(data) && data[at] == 0xFF && data[at + 1] == 0x91 do at += 6
	// The header: here, or in the packed headers.
	packed := s.headers != nil
	b := packed ? Bits{data = s.headers, at = s.header_at} : Bits{data = data, at = at}
	style := s.params.coding[c].style
	res := &s.res[s.comps[c].res[0] + r]
	if read_bit(&b) == 1 {
		for bi in res.bands[0] ..< res.bands[1] {
			band := &s.bands[bi]
			pb := &s.prec[band.precincts + precinct]
			for j in 0 ..< pb.cw * pb.ch {
				blk := &s.blocks[pb.blocks + j]
				included: bool
				if !blk.included && blk.first < 0 {
					included = tag_decode(&b, s.nodes[pb.inclusion:], j, i32(layer + 1))
				} else {
					included = read_bit(&b) == 1
				}
				if !included do continue
				if blk.first < 0 && !blk.included {
					// The leading zero bit-planes.
					z: i32 = 0
					for !tag_decode(&b, s.nodes[pb.zeros:], j, z) {
						z += 1
						if z > 64 do return at, .Invalid
					}
					blk.numbps = band.numbps + 1 - int(z)
					blk.lenbits = 3
					blk.included = true
				}
				passes := passes_count(&b)
				for read_bit(&b) == 1 do blk.lenbits += 1
				if blk.lenbits > 32 do return at, .Invalid
				// The passes fill the open segment, then new ones.
				seg := blk.last
				if seg < 0 || s.segments[seg].passes + s.segments[seg].new_passes >= s.segments[seg].max_passes do seg = new_segment(s, blk, style)
				n := passes
				for {
					sg := &s.segments[seg]
					sg.new_passes = min(sg.max_passes - sg.passes, n)
					bits := blk.lenbits + floor_log2(sg.new_passes)
					if bits > 32 do return at, .Invalid
					sg.new_length = int(read_bits(&b, bits))
					n -= sg.new_passes
					if n <= 0 do break
					seg = new_segment(s, blk, style)
				}
			}
		}
	}
	align_bits(&b)
	if packed {
		s.header_at = b.at
		if s.params.eph && s.header_at + 2 <= len(s.headers) && s.headers[s.header_at] == 0xFF && s.headers[s.header_at + 1] == 0x92 do s.header_at += 2
	} else {
		at = b.at
		if s.params.eph && at + 2 <= len(data) && data[at] == 0xFF && data[at + 1] == 0x92 do at += 2
	}
	// The data, in the same order.
	for bi in res.bands[0] ..< res.bands[1] {
		band := &s.bands[bi]
		pb := &s.prec[band.precincts + precinct]
		for j in 0 ..< pb.cw * pb.ch {
			blk := &s.blocks[pb.blocks + j]
			for seg := blk.first; seg >= 0; seg = s.segments[seg].next {
				sg := &s.segments[seg]
				if sg.new_passes == 0 && sg.new_length == 0 do continue
				// Data past the tile's end (a stream cut short) is empty.
				start := min(at, len(data))
				size := min(sg.new_length, len(data) - start)
				append(&s.pieces, Piece{start, size, -1})
				pc := i32(len(s.pieces) - 1)
				if sg.pieces[1] >= 0 do s.pieces[sg.pieces[1]].next = pc
				if sg.pieces[0] < 0 do sg.pieces[0] = pc
				sg.pieces[1] = pc
				sg.passes += sg.new_passes
				sg.length += size
				at += sg.new_length
				sg.new_passes, sg.new_length = 0, 0
			}
		}
	}
	return at, .None
}

@(private)
floor_log2 :: proc(n: int) -> (l: int) {
	for n > 1 << uint(l + 1) - 1 do l += 1
	return
}

// B.10.6: the number of new coding passes.
@(private)
passes_count :: proc(b: ^Bits) -> int {
	if read_bit(b) == 0 do return 1
	if read_bit(b) == 0 do return 2
	if n := int(read_bits(b, 2)); n != 3 do return 3 + n
	if n := int(read_bits(b, 5)); n != 31 do return 6 + n
	return 37 + int(read_bits(b, 7))
}

// Every packet of the tile in its progression order (B.12), each once.
@(private)
read_packets :: proc(d: ^Decoder, s: ^Tile_State) -> Error {
	p := s.params
	at := 0
	changes := p.progression[:]
	default := [1]Progression{{0, 0, p.layers, 34, d.n, p.order}}
	if len(changes) == 0 do changes = default[:]
	for pg in changes {
		l1 := min(pg.l1, p.layers)
		c0, c1 := pg.c0, min(pg.c1, d.n)
		r0, r1 := pg.r0, pg.r1
		packet :: proc(d: ^Decoder, s: ^Tile_State, c, r, k, l: int, at: ^int) -> Error {
			index := s.packet_base[c][r] + k * s.params.layers + l
			if s.included[index] do return .None
			s.included[index] = true
			next := read_packet(s, c, r, k, l, at^) or_return
			at^ = next
			return .None
		}
		levels :: proc(s: ^Tile_State, c: int) -> int {return s.comps[c].res[1] - s.comps[c].res[0] - 1}
		precincts :: proc(s: ^Tile_State, c, r: int) -> int {res := &s.res[s.comps[c].res[0] + r]; return res.pw * res.ph}
		switch pg.order {
		case 0: // LRCP
			for l in 0 ..< l1 do for r in r0 ..< r1 do for c in c0 ..< c1 {
				if r > levels(s, c) do continue
				for k in 0 ..< precincts(s, c, r) do packet(d, s, c, r, k, l, &at) or_return
			}
		case 1: // RLCP
			for r in r0 ..< r1 do for l in 0 ..< l1 do for c in c0 ..< c1 {
				if r > levels(s, c) do continue
				for k in 0 ..< precincts(s, c, r) do packet(d, s, c, r, k, l, &at) or_return
			}
		case 2, 3, 4: // RPCL, PCRL, CPRL: by position on the reference grid
			step_x, step_y := 1 << 30, 1 << 30
			for c in c0 ..< c1 do for r in 0 ..= levels(s, c) {
				res := &s.res[s.comps[c].res[0] + r]
				lv := levels(s, c) - r
				step_x = min(step_x, d.comps[c].dx << uint(res.ppx + lv))
				step_y = min(step_y, d.comps[c].dy << uint(res.ppy + lv))
			}
			at_position :: proc(d: ^Decoder, s: ^Tile_State, c, r, x, y: int) -> (k: int, ok: bool) {
				if r > s.comps[c].res[1] - s.comps[c].res[0] - 1 do return
				res := &s.res[s.comps[c].res[0] + r]
				lv := s.comps[c].res[1] - s.comps[c].res[0] - 1 - r
				dx, dy := d.comps[c].dx, d.comps[c].dy
				rpx, rpy := res.ppx + lv, res.ppy + lv
				if !(y % (dy << uint(rpy)) == 0 || (y == s.y0 && (res.y0 << uint(lv)) % (1 << uint(rpy)) != 0)) do return
				if !(x % (dx << uint(rpx)) == 0 || (x == s.x0 && (res.x0 << uint(lv)) % (1 << uint(rpx)) != 0)) do return
				if res.pw == 0 || res.ph == 0 || res.x0 == res.x1 || res.y0 == res.y1 do return
				pi := (ceil_div(x, dx << uint(lv)) >> uint(res.ppx)) - (res.x0 >> uint(res.ppx))
				pj := (ceil_div(y, dy << uint(lv)) >> uint(res.ppy)) - (res.y0 >> uint(res.ppy))
				if pi < 0 || pj < 0 || pi >= res.pw || pj >= res.ph do return
				return pi + pj * res.pw, true
			}
			next_y :: proc(y, step: int) -> int {return y + step - y % step}
			switch pg.order {
			case 2:
				for r in r0 ..< r1 do for y := s.y0; y < s.y1; y = next_y(y, step_y) do for x := s.x0; x < s.x1; x = next_y(x, step_x) do for c in c0 ..< c1 {
					k := at_position(d, s, c, r, x, y) or_continue
					for l in 0 ..< l1 do packet(d, s, c, r, k, l, &at) or_return
				}
			case 3:
				for y := s.y0; y < s.y1; y = next_y(y, step_y) do for x := s.x0; x < s.x1; x = next_y(x, step_x) do for c in c0 ..< c1 do for r in r0 ..< r1 {
					k := at_position(d, s, c, r, x, y) or_continue
					for l in 0 ..< l1 do packet(d, s, c, r, k, l, &at) or_return
				}
			case 4:
				for c in c0 ..< c1 do for y := s.y0; y < s.y1; y = next_y(y, step_y) do for x := s.x0; x < s.x1; x = next_y(x, step_x) do for r in r0 ..< r1 {
					k := at_position(d, s, c, r, x, y) or_continue
					for l in 0 ..< l1 do packet(d, s, c, r, k, l, &at) or_return
				}
			}
		}
	}
	return .None
}
