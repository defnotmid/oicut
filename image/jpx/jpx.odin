// JPEG 2000 (ITU-T T.800, Part 1): codestreams and JP2 files to samples,
// as PDF's JPXDecode filter decodes them: every component at the image's
// size, in its own precision. OpenJPEG (2.5) is the reference: the
// reversible path (5/3) is identical to it, and the irreversible one (9/7)
// does its arithmetic in its order, f32, with its step sizes.
//
// The data: the markers give the image, the tiles and each component's
// coding and quantization. A tile's parts are copied once into one buffer;
// its components, resolutions, bands, precincts and code blocks are flat
// tables referred to by index, sized from the parameters before they are
// filled. Packets are read in their progression order and give each code
// block its passes, as ranges of the tile's buffer. Each code block is
// then decoded (EBCOT tier 1 on the MQ coder) into its band of the
// component's coefficients, the wavelet transform is undone level by
// level, and the components are combined (inverse RCT or ICT), level
// shifted and written to the caller's samples.
package jpx

import "base:runtime"

Error :: enum {
	None,
	Invalid,     // malformed or truncated
	Unsupported, // a feature not decoded: HTJ2K, precisions past 16, Part 2 extensions
	Out_Of_Memory,
}

// The colour space a JP2 file declares (colr box); a bare codestream has none.
Colour_Space :: enum u8 {
	Unknown,
	Gray,
	SRGB,
	SYCC,
	CMYK,
	ICC, // `icc` holds the profile
}

MAX_COMPONENTS :: 16

Info :: struct {
	width, height: int,
	components:    int, // after a palette's expansion
	precision:     [MAX_COMPONENTS]int, // bits per sample, 1 to 16
	signed:        [MAX_COMPONENTS]bool, // as stored; decoded samples are offset to unsigned
	colour:        Colour_Space,
	icc:           []u8, // the ICC profile, a slice of the data
	alpha:         int, // the component that is opacity (cdef), -1: none
	// Where the image lies on the reference grid, and each codestream
	// component's subsampling: component sample k across is the output
	// pixel (ceil(x0 / dx) + k) * dx - x0 (upsampled to the pixels after it).
	x0, y0:        int,
	subsampling:   [MAX_COMPONENTS][2]int,
	// The fewest decomposition levels of any component: how many halvings
	// decode_into can reduce the image by (reduce_for).
	levels:        int,
}

@(private)
MAX_SIDE :: 1 << 16 // a tile's or the image's width or height

// The image's size, components and colour space.
get_info :: proc(data: []u8, allocator := context.allocator) -> (info: Info, err: Error) {
	d := Decoder{allocator = allocator}
	defer destroy(&d)
	read_headers(&d, data, false) or_return
	return info_of(&d), .None
}

// The reduction for drawing at a target size: the most halvings of the
// image (up to info.levels) that keep it at least target_width by
// target_height, and the size it then has. A target of 0 on an axis asks
// nothing of it; the full size is reduction 0.
reduce_for :: proc(info: Info, target_width, target_height: int) -> (reduce, width, height: int) {
	reduce, width, height = 0, info.width, info.height
	for r in 1 ..= info.levels {
		w, h := reduced(info.x0, info.width, r), reduced(info.y0, info.height, r)
		if w < target_width || h < target_height do break
		reduce, width, height = r, w, h
	}
	return
}

// Decodes into `samples`: width * height * components, interleaved, rows
// top-down, each component upsampled to the image's size, signed
// components offset by half their range (as PDF takes them). In u16 a
// sample keeps its component's precision; in u8 it is scaled to 0 to 255,
// rounded. With `reduce` (reduce_for gives it), the image is decoded at
// that many halvings: its size is what reduce_for gives, and the code
// blocks of the resolutions above are not decoded. A tile coded with fewer
// levels than `reduce` is .Unsupported, as OpenJPEG refuses it. Scratch
// comes from `allocator` and is freed before returning.
decode_into :: proc {
	decode_into_u16,
	decode_into_u8,
}

decode_into_u16 :: proc(data: []u8, samples: []u16, reduce := 0, allocator := context.allocator) -> Error {
	return decode(data, samples, reduce, allocator)
}

decode_into_u8 :: proc(data: []u8, samples: []u8, reduce := 0, allocator := context.allocator) -> Error {
	return decode(data, samples, reduce, allocator)
}

@(private)
decode :: proc(data: []u8, samples: []$T, reduce: int, allocator: runtime.Allocator) -> Error {
	d := new(Decoder, allocator)
	if d == nil do return .Out_Of_Memory
	defer free(d, allocator)
	d.allocator = allocator
	defer destroy(d)
	read_headers(d, data, true) or_return
	if reduce < 0 || reduce > info_of(d).levels do return .Invalid
	d.reduce = reduce
	info := info_of(d)
	if len(samples) < info.width * info.height * info.components do return .Invalid
	for t in 0 ..< len(d.tiles) do decode_tile(d, t, samples, info) or_return
	return .None
}

// An axis of the image at `r` halvings: its first and end coordinates on
// the reference grid each divided by 2^r, rounded up, as T.800 reduces them.
@(private)
reduced :: proc(origin, size, r: int) -> int {
	return ceil_pow2(origin + size, r) - ceil_pow2(origin, r)
}

@(private)
Component :: struct {
	precision: int,
	signed:    bool,
	dx, dy:    int,
}

// A component's coding style (COD or COC).
@(private)
Coding :: struct {
	levels:     int, // decomposition levels
	xcb, ycb:   int, // code-block size, log2
	style:      u8, // code-block style flags
	reversible: bool, // 5/3; else 9/7
	precincts:  [33][2]u8, // PPx, PPy per resolution
}

// A component's quantization (QCD or QCC).
@(private)
Quantization :: struct {
	style: u8, // 0 none, 1 scalar derived, 2 scalar expounded
	guard: int,
	steps: [97][2]u16, // exponent, mantissa per subband
}

@(private)
Progression :: struct {
	r0, c0, l1, r1, c1: int,
	order:              u8,
}

@(private)
Tile_Part :: struct {
	at, size: int, // the data after SOD
	z:        int, // a PPT segment's index, for its order
}

// The coding parameters, for the image or overridden by one tile.
@(private)
Parameters :: struct {
	order:       u8,
	layers:      int,
	mct:         bool,
	sop, eph:    bool,
	coding:      [MAX_COMPONENTS]Coding,
	quant:       [MAX_COMPONENTS]Quantization,
	roi:         [MAX_COMPONENTS]int,
	progression: [dynamic]Progression,
}

@(private)
Tile :: struct {
	parts:  [dynamic]Tile_Part,
	headers: [dynamic]Tile_Part, // packed packet headers (PPM or PPT), in order; empty: in the packets
	headers_in_ppm: bool, // the ranges are of Decoder.ppm; else of the codestream (PPT)
	params: Parameters,
	has_params: bool,
}

@(private)
Decoder :: struct {
	allocator:   runtime.Allocator,
	data:        []u8, // the codestream
	x0, y0, x1, y1: int, // the image area on the reference grid
	tx0, ty0, tw, th: int, // the tile grid
	tiles_x, tiles_y: int,
	comps:       [MAX_COMPONENTS]Component,
	n:           int, // components in the codestream
	params:      Parameters,
	tiles:       []Tile,
	// From a JP2 file.
	colour:      Colour_Space,
	icc:         []u8,
	palette:     Palette,
	ppm:         [dynamic]u8, // the main header's packed packet headers, joined
	order:       [MAX_COMPONENTS]int, // output channel k is channel order[k] (cdef)
	reordered:   bool,
	ppm_at:      int,
	reduce:      int, // resolutions left out from the top (decode_into)
	alpha:       int,
}

// A JP2 palette (pclr) and its component mapping (cmap).
@(private)
Palette :: struct {
	entries:   int,
	columns:   int,
	precision: [MAX_COMPONENTS]int,
	values:    []u32, // entries * columns
	// Output channel i: component map[i].component, through palette column
	// map[i].column (-1: directly).
	map_:      [MAX_COMPONENTS]struct {component, column: int},
	channels:  int, // 0: no palette
}

@(private)
destroy :: proc(d: ^Decoder) {
	for &t in d.tiles {
		delete(t.parts)
		delete(t.params.progression)
	}
	for &t in d.tiles do delete(t.headers)
	delete(d.tiles, d.allocator)
	delete(d.ppm)
	delete(d.params.progression)
	delete(d.palette.values, d.allocator)
}

@(private)
info_of :: proc(d: ^Decoder) -> (info: Info) {
	// At d.reduce halvings: the reference grid's coordinates divided by
	// 2^reduce, rounded up.
	r := d.reduce
	info.width, info.height = reduced(d.x0, d.x1 - d.x0, r), reduced(d.y0, d.y1 - d.y0, r)
	info.colour, info.icc, info.alpha = d.colour, d.icc, d.alpha
	info.x0, info.y0 = ceil_pow2(d.x0, r), ceil_pow2(d.y0, r)
	info.levels = d.n > 0 ? d.params.coding[0].levels : 0
	for c, i in d.comps[:d.n] {
		info.subsampling[i] = {c.dx, c.dy}
		info.levels = min(info.levels, d.params.coding[i].levels)
	}
	if d.palette.channels > 0 {
		info.components = d.palette.channels
		for m, i in d.palette.map_[:d.palette.channels] {
			if m.column < 0 {
				info.precision[i], info.signed[i] = d.comps[m.component].precision, d.comps[m.component].signed
			} else {
				info.precision[i] = d.palette.precision[m.column]
			}
		}
		return
	}
	info.components = d.n
	for c, i in d.comps[:d.n] do info.precision[i], info.signed[i] = c.precision, c.signed
	return
}

@(private)
be16 :: #force_inline proc "contextless" (b: []u8, at: int) -> int {
	return int(b[at]) << 8 | int(b[at + 1])
}

@(private)
be32 :: #force_inline proc "contextless" (b: []u8, at: int) -> int {
	return int(b[at]) << 24 | int(b[at + 1]) << 16 | int(b[at + 2]) << 8 | int(b[at + 3])
}

// The codestream from a JP2 file's boxes (or the data itself), then its
// main header, and with `tiles` every tile-part's place.
@(private)
read_headers :: proc(d: ^Decoder, data: []u8, tiles: bool) -> Error {
	d.alpha = -1
	if len(data) >= 12 && be32(data, 0) == 12 && be32(data, 4) == 0x6A502020 {
		read_boxes(d, data) or_return
		if d.data == nil do return .Invalid // no codestream box
	} else {
		d.data = data
	}
	return read_codestream(d, tiles)
}

@(private)
read_boxes :: proc(d: ^Decoder, data: []u8, depth := 0) -> Error {
	if depth > 8 do return .Invalid
	at := 0
	for at + 8 <= len(data) {
		length, kind, head := be32(data, at), u32(be32(data, at + 4)), 8
		switch length {
		case 0:
			length = len(data) - at
		case 1:
			if at + 16 > len(data) || be32(data, at + 8) != 0 do return .Invalid
			length, head = be32(data, at + 12), 16
		}
		if length < head || length > len(data) - at do return .Invalid
		body := data[at + head:at + length]
		switch kind {
		case 0x6A703268: // jp2h: a superbox
			read_boxes(d, body, depth + 1) or_return
		case 0x636F6C72: // colr
			if len(body) < 3 do return .Invalid
			if d.colour != .Unknown do break // the first one counts
			switch body[0] {
			case 1:
				if len(body) < 7 do return .Invalid
				switch be32(body, 3) {
				case 16:
					d.colour = .SRGB
				case 17:
					d.colour = .Gray
				case 18:
					d.colour = .SYCC
				case 12:
					d.colour = .CMYK
				}
			case 2, 3:
				d.colour, d.icc = .ICC, body[3:]
			}
		case 0x70636C72: // pclr
			p := &d.palette
			// One palette, as OpenJPEG takes it: a second would leak the first.
			if len(body) < 3 || p.values != nil do return .Invalid
			p.entries, p.columns = be16(body, 0), int(body[2])
			if p.entries < 1 || p.entries > 1024 || p.columns < 1 || p.columns > MAX_COMPONENTS || len(body) < 3 + p.columns do return .Invalid
			size := 0
			for i in 0 ..< p.columns {
				p.precision[i] = int(body[3 + i] & 0x7F) + 1
				if p.precision[i] > 16 do return .Unsupported
				size += (p.precision[i] + 7) / 8
			}
			if len(body) < 3 + p.columns + p.entries * size do return .Invalid
			e: runtime.Allocator_Error
			p.values, e = make([]u32, p.entries * p.columns, d.allocator)
			if e != nil do return .Out_Of_Memory
			q := 3 + p.columns
			for i in 0 ..< p.entries do for c in 0 ..< p.columns {
				if p.precision[c] > 8 {
					p.values[i * p.columns + c] = u32(be16(body, q))
					q += 2
				} else {
					p.values[i * p.columns + c] = u32(body[q])
					q += 1
				}
			}
		case 0x636D6170: // cmap
			p := &d.palette
			p.channels = len(body) / 4
			if p.channels < 1 || p.channels > MAX_COMPONENTS do return .Invalid
			for i in 0 ..< p.channels {
				p.map_[i] = {be16(body, 4 * i), body[4 * i + 2] == 1 ? int(body[4 * i + 3]) : -1}
			}
		case 0x63646566: // cdef
			// Channel definitions: each colour channel goes to its colour's place
			// by swaps, carried into the later entries, as OpenJPEG applies them.
			if len(body) < 2 do return .Invalid
			n := be16(body, 0)
			if n > MAX_COMPONENTS || len(body) < 2 + 6 * n do return .Invalid
			entries: [MAX_COMPONENTS][3]int
			for i in 0 ..< n do entries[i] = {be16(body, 2 + 6 * i), be16(body, 4 + 6 * i), be16(body, 6 + 6 * i)}
			for &o, i in d.order do o = i
			d.reordered = true
			for i in 0 ..< n {
				cn, kind, asoc := entries[i][0], entries[i][1], entries[i][2]
				if cn >= MAX_COMPONENTS do continue
				if asoc == 0 || asoc == 65535 {
					if kind == 1 || kind == 2 do d.alpha = cn
					continue
				}
				acn := asoc - 1
				if acn >= MAX_COMPONENTS do continue
				if cn != acn && kind == 0 {
					d.order[cn], d.order[acn] = d.order[acn], d.order[cn]
					for j in i + 1 ..< n {
						if entries[j][0] == cn {
							entries[j][0] = acn
						} else if entries[j][0] == acn {
							entries[j][0] = cn
						}
					}
				}
				if kind == 1 || kind == 2 do d.alpha = cn
			}
		case 0x6A703263: // jp2c: the codestream
			d.data = body
		}
		at += length
	}
	return .None
}
