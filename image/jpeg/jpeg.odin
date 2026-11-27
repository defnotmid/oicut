// JPEG (baseline and progressive, 8-bit, 1, 3 or 4 components) to RGBA8,
// exactly as libjpeg-turbo decodes it with its defaults (and at its scaling
// factors 1/2, 1/4 and 1/8, with reduce): its integer IDCT,
// "fancy" (triangle) upsampling with its rounding, its YCbCr constants, and
// its reading of JFIF, Adobe and component IDs for the colour space. CMYK
// (and YCCK, through CMYK) becomes RGB as Adobe files store it, inverted:
// R = C * K / 255. decode_components_into gives the components instead (gray,
// RGB or CMYK, the YCbCr or YCCK transform undone or not), for callers with
// their own colour handling.
//
// The data: the markers are read once into a Decoder (quantisation and
// Huffman tables, the components). Samples live only as long as their rows
// are needed: each component keeps a ring of three bands of one MCU row's
// height (the band being output and its neighbours above and below, which
// fancy upsampling reads). An image in one scan streams: a band is decoded
// (entropy decoding, then each block's IDCT into the ring) and the band
// before it is converted to RGBA. An image in several scans (progressive, or
// one component per scan) keeps every block's coefficients until the last
// scan, then makes its bands by IDCT into the same ring.
package jpeg

import "core:mem"
import "core:slice"

Error :: enum {
	None,
	Unsupported, // not a JPEG, or a kind oicut does not decode (lossless, 12-bit, arithmetic)
	Invalid,     // malformed or truncated, or `pixels` too small for decode_into
	Out_Of_Memory,
}

Features :: struct {
	width, height: int,
	components:    int, // 1 gray, 3 YCbCr or RGB, 4 CMYK or YCCK
	progressive:   bool,
	// The Adobe marker's colour transform (0 none, 1 YCbCr, 2 YCCK), -1: no
	// Adobe marker. Adobe writes CMYK inverted (0 is full ink); decode turns
	// it into RGB as such, decode_components_into gives it as stored.
	adobe:         int,
}

// Whether decode_components_into undoes the YCbCr transform of 3 components
// (to RGB) or the YCCK transform of 4 (to CMYK): as decode does, from JFIF,
// the Adobe marker and the component IDs, or as the caller says (a PDF's
// /ColorTransform). One component is gray either way.
Colour_Transform :: enum {
	Auto,
	None,  // the samples as stored
	Apply, // YCbCr to RGB, YCCK to CMYK
}

// A decoded picture: width * height RGBA8 pixels, alpha 255, rows top-down.
Image :: struct {
	width, height: int,
	pixels:        []u8,
}

@(private)
MAX_SIDE :: 1 << 24

@(private)
Component :: struct {
	id:                 u8,
	h, v:               int, // sampling factors
	tq:                 int, // quantisation table
	dc, ac:             int, // Huffman tables, set by each scan
	width, height:      int, // samples covering the output: ceil(image * h * size / (h_max * 8))
	size:               int, // its IDCT's output: 8, or reduced as libjpeg-turbo reduces it
	hs, vs:             int, // its upsampling to the output, across and down
	row_blocks:         int, // blocks in a band's block row: whole MCUs
	blocks_x, blocks_y: int, // blocks covering it at full size (a lone component's scan)
	stride:             int, // samples in a band row: row_blocks * size
	band:               int, // rows in a band: one MCU row, v * size
	plane:              int, // where its ring of three bands starts in Decoder.planes
	coeffs:             int, // where its blocks start in Decoder.coeffs (several scans)
	dc_pred:            int,
}

@(private)
Decoder :: struct {
	data:         []u8,
	at:           int, // the marker parser's position
	features:     Features,
	quant:        [4][8]#simd[8]u16, // natural order
	dc_tables:    [4]Huffman,
	ac_tables:    [4]Huffman,
	defined:      [2]bit_set[0 ..< 4], // the tables a DHT (or standard_tables) gave, DC then AC
	comps:        [4]Component,
	h_max, v_max: int,
	mcu_x, mcu_y: int, // MCUs across and down
	restart:      int, // MCUs between restart markers, 0: none
	jfif:         bool,
	size:         int, // the reduced IDCT size: 8 >> reduce
	out_w, out_h: int, // the output: the image divided by 8 / size, rounded up
	// The current scan.
	order:        [4]int,
	scan_n:       int,
	spec_start:   int,
	spec_end:     int,
	succ_high:    int,
	succ_low:     int,
	eob_run:      int,
	bits:         Bits,
	todo:         int, // MCUs left in the restart interval
	stopped:      bool, // the scan's data ended early: its remaining blocks stay as they are
	// Storage and the output's choices.
	planes:       []u8,
	coeffs:       [][8]#simd[8]i16,
	lines:        []u8, // a row buffer per component for upsampling
	colour:       Colour,
	components:   bool, // out: the components (decode_components_into), not RGBA
	converted:    [][4]u8, // a row of YCbCr or YCCK converted, for components
	resample:     [4]Resample,
	allocator:    mem.Allocator,
}

get_features :: proc(data: []u8) -> (ft: Features, err: Error) {
	d := Decoder{data = data}
	read_header(&d) or_return
	return d.features, .None
}

decode :: proc(data: []u8, allocator := context.allocator) -> (img: Image, err: Error) {
	ft := get_features(data) or_return
	pixels, aerr := make([]u8, ft.width * ft.height * 4, allocator)
	if aerr != nil do return img, .Out_Of_Memory
	if err = decode_into(data, pixels, allocator); err != .None {
		delete(pixels, allocator)
		return img, err
	}
	return {ft.width, ft.height, pixels}, .None
}

// The reduction for drawing at a target size: the most halvings (up to 3,
// an eighth) that keep the image at least target_width by target_height,
// and the size it then has. A target of 0 on an axis asks nothing of it.
reduce_for :: proc(ft: Features, target_width, target_height: int) -> (reduce, width, height: int) {
	reduce, width, height = 0, ft.width, ft.height
	for r in 1 ..= 3 {
		w, h := (ft.width + (1 << uint(r)) - 1) >> uint(r), (ft.height + (1 << uint(r)) - 1) >> uint(r)
		if w < target_width || h < target_height do break
		reduce, width, height = r, w, h
	}
	return
}

// Decodes into `pixels`, width * height * 4 bytes (from get_features).
// Scratch (the decoder with its tables, the bands, a multi-scan image's
// coefficients) comes from `allocator` and is freed before returning. With
// `reduce` (reduce_for gives it), the image is decoded at 1 / 2^reduce of
// its size, rounded up, by reduced IDCTs, as libjpeg-turbo scales it.
decode_into :: proc(data: []u8, pixels: []u8, allocator := context.allocator, reduce := 0) -> Error {
	return decode_image(data, pixels, false, .Auto, allocator, reduce)
}

// Decodes the components into `samples`, width * height * components bytes
// (from get_features, or reduce_for with `reduce`), interleaved, rows
// top-down, each component at the image's size (upsampled as decode
// upsamples it): gray, RGB or CMYK, as libjpeg-turbo outputs them in
// JCS_GRAYSCALE, JCS_RGB and JCS_CMYK. Whether YCbCr becomes RGB and YCCK
// CMYK is `transform`'s; CMYK is as stored, so inverted where get_features
// gives an Adobe marker. Scratch and `reduce` as decode_into.
decode_components_into :: proc(data: []u8, samples: []u8, transform := Colour_Transform.Auto, allocator := context.allocator, reduce := 0) -> Error {
	return decode_image(data, samples, true, transform, allocator, reduce)
}

@(private)
decode_image :: proc(data: []u8, pixels: []u8, components: bool, transform: Colour_Transform, allocator: mem.Allocator, reduce: int) -> Error {
	if reduce < 0 || reduce > 3 do return .Invalid
	d := new(Decoder, allocator)
	if d == nil do return .Out_Of_Memory
	d^ = {data = data, components = components, allocator = allocator}
	defer {
		delete(d.planes, allocator)
		delete(d.coeffs, allocator)
		delete(d.lines, allocator)
		delete(d.converted, allocator)
		free(d, allocator)
	}
	read_header(d) or_return
	prepare(d, transform, reduce) or_return
	if len(pixels) < d.out_w * d.out_h * (components ? d.features.components : 4) do return .Invalid
	// The segments up to the first scan.
	m := next_marker(d)
	for m != 0xDA {
		if m == 0xD9 do return .Invalid
		read_segment(d, m) or_return
		m = next_marker(d)
	}
	if !d.features.progressive do standard_tables(d)
	read_scan_header(d) or_return
	if !d.features.progressive && d.scan_n == d.features.components {
		// One scan holds every component: band m is decoded, then band m - 1
		// output, while its rows are still in cache.
		begin_scan(d)
		for band in 0 ..= d.mcu_y {
			if band < d.mcu_y do decode_band(d, band) or_return
			if band > 0 do output_band(d, band - 1, pixels)
		}
		return .None
	}
	blocks := 0
	for &c in d.comps[:d.features.components] {
		c.coeffs = blocks
		blocks += c.row_blocks * d.mcu_y * c.v
	}
	if blocks > 4 * MAX_SIDE do return .Invalid
	err: mem.Allocator_Error
	d.coeffs, err = make([][8]#simd[8]i16, blocks, allocator)
	if err != nil do return .Out_Of_Memory
	read_scans(d) or_return
	for band in 0 ..= d.mcu_y {
		if band < d.mcu_y do transform_band(d, band)
		if band > 0 do output_band(d, band - 1, pixels)
	}
	return .None
}

destroy_image :: proc(img: ^Image, allocator := context.allocator) {
	delete(img.pixels, allocator)
	img^ = {}
}

@(private)
MARKER_NONE :: 0xFF

@(private)
byte_at :: #force_inline proc(d: ^Decoder) -> int {
	if d.at >= len(d.data) {
		d.at += 1
		return 0 // past the end reads as zeros
	}
	d.at += 1
	return int(d.data[d.at - 1])
}

@(private)
u16_at :: #force_inline proc(d: ^Decoder) -> int {
	hi := byte_at(d)
	return hi << 8 | byte_at(d)
}

// The next marker: 0xFF, any fill bytes, the code. MARKER_NONE where
// something else stands.
@(private)
next_marker :: proc(d: ^Decoder) -> int {
	if byte_at(d) != 0xFF do return MARKER_NONE
	m := 0xFF
	for m == 0xFF {
		if d.at >= len(d.data) do return MARKER_NONE
		m = byte_at(d)
	}
	return m
}

// SOI, then the tables and segments up to and including the frame header.
@(private)
read_header :: proc(d: ^Decoder) -> Error {
	d.features.adobe = -1
	if len(d.data) < 3 || d.data[0] != 0xFF || d.data[1] != 0xD8 do return .Unsupported
	d.at = 2
	m := next_marker(d)
	for m != 0xC0 && m != 0xC1 && m != 0xC2 {
		switch m {
		case 0xC3, 0xC5 ..= 0xC7, 0xC9 ..= 0xCB, 0xCD ..= 0xCF:
			return .Unsupported // lossless, hierarchical, arithmetic
		}
		read_segment(d, m) or_return
		m = next_marker(d)
		// Some files pad between segments.
		for m == MARKER_NONE {
			if d.at >= len(d.data) do return .Invalid
			m = next_marker(d)
		}
	}
	d.features.progressive = m == 0xC2
	return read_frame_header(d)
}

// DQT, DHT, DRI, APPn and COM; anything else is an error.
@(private)
read_segment :: proc(d: ^Decoder, m: int) -> Error {
	switch m {
	case MARKER_NONE:
		return .Invalid
	case 0xDD: // restart interval
		if u16_at(d) != 4 do return .Invalid
		d.restart = u16_at(d)
		return .None
	case 0xDB: // quantisation tables
		left := u16_at(d) - 2
		for left > 0 {
			q := byte_at(d)
			precision, t := q >> 4, q & 15
			if precision > 1 || t > 3 do return .Invalid
			qtable := slice.reinterpret([]u16, d.quant[t][:])
			for i in 0 ..< 64 do qtable[DEZIGZAG[i]] = u16(precision == 1 ? u16_at(d) : byte_at(d))
			left -= precision == 1 ? 129 : 65
		}
		return left == 0 ? .None : .Invalid
	case 0xC4: // Huffman tables
		left := u16_at(d) - 2
		for left > 0 {
			q := byte_at(d)
			class, t := q >> 4, q & 15
			if class > 1 || t > 3 do return .Invalid
			counts: [16]int
			n := 0
			for &c in counts {
				c = byte_at(d)
				n += c
			}
			if n > 256 do return .Invalid
			left -= 17
			h := class == 0 ? &d.dc_tables[t] : &d.ac_tables[t]
			build_huffman(h, counts) or_return
			for i in 0 ..< n do h.values[i] = u8(byte_at(d))
			if class == 1 do build_fast_ac(h)
			d.defined[class] += {t}
			left -= n
		}
		return left == 0 ? .None : .Invalid
	}
	if m >= 0xE0 && m <= 0xEF || m == 0xFE {
		length := u16_at(d)
		if length < 2 do return .Invalid
		start := d.at
		left := length - 2
		tag :: proc(d: ^Decoder, at, left: int, s: string) -> bool {
			return left >= len(s) && at + len(s) <= len(d.data) && string(d.data[at:][:len(s)]) == s
		}
		// As libjpeg recognises them: JFIF with its 14 bytes, Adobe with 12.
		if m == 0xE0 && left >= 14 && tag(d, start, left, "JFIF\x00") {
			d.jfif = true
		} else if m == 0xEE && left >= 12 && tag(d, start, left, "Adobe") {
			d.at = start + 11
			d.features.adobe = byte_at(d)
		}
		d.at = start + left
		return .None
	}
	return .Invalid
}

@(private)
read_frame_header :: proc(d: ^Decoder) -> Error {
	length := u16_at(d)
	if length < 11 do return .Invalid
	if byte_at(d) != 8 do return .Unsupported // 12-bit
	ft := &d.features
	ft.height = u16_at(d)
	ft.width = u16_at(d)
	if ft.height == 0 do return .Unsupported // the height from a DNL marker
	if ft.width == 0 do return .Invalid
	n := byte_at(d)
	if n != 1 && n != 3 && n != 4 do return .Invalid
	ft.components = n
	if length != 8 + 3 * n do return .Invalid
	d.h_max, d.v_max = 1, 1
	for &c in d.comps[:n] {
		c.id = u8(byte_at(d))
		q := byte_at(d)
		c.h, c.v = q >> 4, q & 15
		c.tq = byte_at(d)
		if c.h == 0 || c.h > 4 || c.v == 0 || c.v > 4 || c.tq > 3 do return .Invalid
		d.h_max, d.v_max = max(d.h_max, c.h), max(d.v_max, c.v)
	}
	// Whole ratios only, as libjpeg requires.
	for c in d.comps[:n] do if d.h_max % c.h != 0 || d.v_max % c.v != 0 do return .Invalid
	d.mcu_x = (ft.width + d.h_max * 8 - 1) / (d.h_max * 8)
	d.mcu_y = (ft.height + d.v_max * 8 - 1) / (d.v_max * 8)
	for &c in d.comps[:n] {
		c.blocks_x = ((ft.width * c.h + d.h_max - 1) / d.h_max + 7) / 8
		c.blocks_y = ((ft.height * c.v + d.v_max - 1) / d.v_max + 7) / 8
		c.row_blocks = d.mcu_x * c.h
	}
	return .None
}

// The rings of bands, the row buffers, and the output's choices.
@(private)
prepare :: proc(d: ^Decoder, transform: Colour_Transform, reduce: int) -> Error {
	n := d.features.components
	// The output at 1 / 2^reduce, and each component's IDCT size as
	// libjpeg-turbo picks it: the reduced size, doubled (to 8) while the
	// sampling factors let the component's samples cover whole output
	// pixels, so that a subsampled component is upsampled less or not at all.
	s := 8 >> uint(reduce)
	d.size = s
	d.out_w = (d.features.width + (1 << uint(reduce)) - 1) >> uint(reduce)
	d.out_h = (d.features.height + (1 << uint(reduce)) - 1) >> uint(reduce)
	samples := 0
	for &c in d.comps[:n] {
		c.size = s
		for c.size < 8 && (d.h_max * s) % (c.h * c.size * 2) == 0 && (d.v_max * s) % (c.v * c.size * 2) == 0 do c.size *= 2
		c.width = (d.features.width * c.h * c.size + d.h_max * 8 - 1) / (d.h_max * 8)
		c.height = (d.features.height * c.v * c.size + d.v_max * 8 - 1) / (d.v_max * 8)
		c.hs, c.vs = d.h_max * s / (c.h * c.size), d.v_max * s / (c.v * c.size)
		c.stride = c.row_blocks * c.size
		c.band = c.v * c.size
		c.plane = samples
		samples += 3 * c.band * c.stride
	}
	// Room for a 4x ratio's overshoot in each row buffer.
	line := d.out_w + 3
	err: mem.Allocator_Error
	d.planes, err = make([]u8, samples, d.allocator)
	if err != nil do return .Out_Of_Memory
	d.lines, err = make([]u8, n * line, d.allocator)
	if err != nil do return .Out_Of_Memory
	d.colour = colour_of(d, transform)
	if d.components && (d.colour == .YCbCr || d.colour == .YCCK) {
		d.converted, err = make([][4]u8, d.out_w, d.allocator)
		if err != nil do return .Out_Of_Memory
	}
	for c, k in d.comps[:n] do d.resample[k] = resample_of(d, c)
	return .None
}

// Where row r of a component's samples lies in its ring of bands.
@(private)
plane_row :: #force_inline proc "contextless" (c: ^Component, r: int) -> int {
	return c.plane + ((r / c.band) % 3 * c.band + r % c.band) * c.stride
}

// The scans after the first, to the end of the image, with the tables and
// restart intervals between them; every scan's coefficients are kept.
@(private)
read_scans :: proc(d: ^Decoder) -> Error {
	for {
		begin_scan(d)
		decode_rows(d, 0, scan_rows(d)) or_return
		d.at = d.bits.at
		m := d.bits.marker
		if m == MARKER_NONE {
			// The scan stopped short of a marker (trailing zeros, as some
			// cameras write): the next 0xFF starts one.
			for d.at < len(d.data) {
				if byte_at(d) == 0xFF {
					m = byte_at(d)
					for m == 0xFF && d.at < len(d.data) do m = byte_at(d)
					if m != 0 do break
				}
			}
		}
		for m != 0xDA {
			switch m {
			case 0xD9, MARKER_NONE:
				// The data may end without EOI: the image is what its scans
				// gave, as libjpeg-turbo decodes it.
				return .None
			case 0xDC: // number of lines
				if u16_at(d) != 4 || u16_at(d) != d.features.height do return .Invalid
			case:
				read_segment(d, m) or_return
			}
			m = next_marker(d)
		}
		read_scan_header(d) or_return
	}
}

@(private)
read_scan_header :: proc(d: ^Decoder) -> Error {
	length := u16_at(d)
	d.scan_n = byte_at(d)
	if d.scan_n < 1 || d.scan_n > d.features.components || length != 6 + 2 * d.scan_n do return .Invalid
	for i in 0 ..< d.scan_n {
		id := u8(byte_at(d))
		q := byte_at(d)
		which := -1
		for c, k in d.comps[:d.features.components] do if c.id == id {which = k; break}
		if which < 0 do return .Invalid
		c := &d.comps[which]
		c.dc, c.ac = q >> 4, q & 15
		if c.dc > 3 || c.ac > 3 do return .Invalid
		d.order[i] = which
	}
	d.spec_start = byte_at(d)
	d.spec_end = byte_at(d)
	a := byte_at(d)
	d.succ_high, d.succ_low = a >> 4, a & 15
	if d.features.progressive {
		if d.spec_start > 63 || d.spec_end > 63 || d.spec_start > d.spec_end || d.succ_high > 13 || d.succ_low > 13 do return .Invalid
	} else {
		if d.spec_start != 0 || d.succ_high != 0 || d.succ_low != 0 do return .Invalid
		d.spec_end = 63
	}
	// Each table the scan decodes with must be defined, as libjpeg-turbo
	// requires: DC and AC in a sequential scan, DC in a first DC scan, AC
	// in an AC scan.
	dc := !d.features.progressive || d.spec_start == 0 && d.succ_high == 0
	ac := !d.features.progressive || d.spec_start > 0
	for k in d.order[:d.scan_n] {
		c := d.comps[k]
		if dc && c.dc not_in d.defined[0] || ac && c.ac not_in d.defined[1] do return .Invalid
	}
	return .None
}

// Zigzag order to natural order; corrupt runs past the end land on 63.
@(private, rodata)
DEZIGZAG := [64 + 15]u8 {
	0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5,
	12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
	35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
	58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
	63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63,
}
