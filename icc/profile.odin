// ICC colour profiles (ICC.1, versions 2 and 4): parsed into plain data,
// and transforms from a profile's colours (or from PCS values) to sRGB,
// built once and applied to the caller's buffers.
//
// The data: a profile is its header and the tags a transform needs, each
// read and bounds-checked once at parse: tone curves, the matrix and white
// point, and the LUTs of each rendering intent, their tables converted to
// f32. A transform is a table its builder evaluates through the profile's
// pipeline and sRGB's: per-channel curves and a fixed-point matrix for
// matrix/TRC profiles, a grid for LUT profiles. Applying it is integer
// lookups and interpolation over the caller's spans, the same bits on every
// target, with no allocation, callbacks or shared state.
package icc

import "base:runtime"

Error :: enum {
	None,
	Invalid,     // malformed: a bad signature, size, offset or count
	Unsupported, // a profile class, colour space or tag type not handled
	Out_Of_Memory,
}

Class :: enum u8 {
	Input,
	Display,
	Output,
	Color_Space,
}

Space :: enum u8 {
	Gray,
	RGB,
	CMYK,
	Lab,
	XYZ,
}

Intent :: enum u8 {
	Perceptual,
	Relative_Colorimetric,
	Saturation,
	Absolute_Colorimetric,
}

// A tone curve: identity, a power, a parametric function (ICC's five
// types, as parameters g a b c d e f), or a table over [0, 1].
Curve :: struct {
	kind:   Curve_Kind,
	params: [7]f64,
	table:  []f32,
}

Curve_Kind :: enum u8 {
	Identity,
	Gamma,
	Parametric, // type 0 to 4, in params as g, a, b, c, d, e, f with the missing ones filled in
	Table,
}

// A LUT tag (lut8, lut16, lutAtoB or lutBtoA) as one pipeline, in the order
// it applies: A curves, CLUT, M curves, matrix, B curves for lutAtoB;
// B curves, matrix, M curves, CLUT, A curves for lutBtoA; lut8 and lut16 as
// matrix (3 inputs), input curves, CLUT, output curves.
Lut :: struct {
	kind:              Lut_Kind,
	inputs, outputs:   int,
	a, m, b:           [16]Curve, // per channel, as present
	has_a, has_m, has_b: bool,
	mat:               [3][4]f64, // 3x3 and an offset column
	has_matrix:        bool,
	grid:              [16]int, // CLUT points per input
	clut:              []f32, // normalized, outputs per point, the first input slowest
	legacy_lab:        bool, // lut16 and the PCS is Lab: v2's encoding (0xFF00 = 100)
}

Lut_Kind :: enum u8 {
	Lut8,
	Lut16,
	A_To_B,
	B_To_A,
}

Profile :: struct {
	version:      u32, // major << 8 | minor << 4 | bug fix
	class:        Class,
	space:        Space, // the data's colour space
	pcs:          Space, // XYZ or Lab
	intent:       Intent, // the header's
	white:        [3]f64, // media white point (wtpt), XYZ
	has_white:    bool,
	chad:         [3][3]f64, // chromatic adaptation to D50
	has_chad:     bool,
	// Matrix/TRC: rXYZ gXYZ bXYZ as columns, rTRC gTRC bTRC, or kTRC.
	mat:          [3][3]f64,
	has_matrix:   bool,
	trc:          [3]Curve,
	has_trc:      bool,
	// LUTs by intent (0 perceptual, 1 colorimetric, 2 saturation).
	a2b, b2a:     [3]Lut,
	has_a2b:      [3]bool,
	has_b2a:      [3]bool,
}

// The PCS illuminant, D50, as ICC encodes it.
@(rodata)
D50 := [3]f64{0.9642, 1.0, 0.8249}

// The most CLUT values one LUT may hold: a hostile profile's grid^inputs
// is refused past this.
MAX_CLUT :: 1 << 22

@(private)
be_u16 :: #force_inline proc "contextless" (b: []u8, at: int) -> u32 {
	return u32(b[at]) << 8 | u32(b[at + 1])
}

@(private)
be_u32 :: #force_inline proc "contextless" (b: []u8, at: int) -> u32 {
	return u32(b[at]) << 24 | u32(b[at + 1]) << 16 | u32(b[at + 2]) << 8 | u32(b[at + 3])
}

// s15Fixed16Number.
@(private)
s15 :: #force_inline proc "contextless" (b: []u8, at: int) -> f64 {
	return f64(i32(be_u32(b, at))) / 65536
}

@(private)
sig :: #force_inline proc "contextless" (s: string) -> u32 {
	return u32(s[0]) << 24 | u32(s[1]) << 16 | u32(s[2]) << 8 | u32(s[3])
}

// Parses a profile. Curves and CLUTs are copied (converted to f32) into
// `allocator`; destroy_profile frees them. The bytes are not kept.
parse :: proc(data: []u8, allocator := context.allocator) -> (p: Profile, err: Error) {
	if len(data) < 132 || be_u32(data, 36) != sig("acsp") do return {}, .Invalid
	size := int(be_u32(data, 0))
	if size < 132 || size > len(data) do return {}, .Invalid
	bytes := data[:size]
	p.version = be_u32(bytes, 8) >> 16
	switch be_u32(bytes, 12) {
	case sig("scnr"):
		p.class = .Input
	case sig("mntr"):
		p.class = .Display
	case sig("prtr"):
		p.class = .Output
	case sig("spac"):
		p.class = .Color_Space
	case:
		return {}, .Unsupported // device links, abstract and named colour profiles
	}
	p.space = space_of(be_u32(bytes, 16)) or_return
	p.pcs = space_of(be_u32(bytes, 20)) or_return
	if p.pcs != .XYZ && p.pcs != .Lab do return {}, .Invalid
	p.intent = Intent(min(be_u32(bytes, 64), 3))

	defer if err != .None do destroy_profile(&p, allocator)
	count := int(be_u32(bytes, 128))
	if count > (size - 132) / 12 do return {}, .Invalid
	for i in 0 ..< count {
		at := 132 + 12 * i
		tag, offset, length := be_u32(bytes, at), int(be_u32(bytes, at + 4)), int(be_u32(bytes, at + 8))
		if offset < 128 || length < 8 || offset > size || length > size - offset do return p, .Invalid
		t := bytes[offset:][:length]
		switch tag {
		case sig("wtpt"):
			p.white = read_xyz(t) or_return
			p.has_white = true
		case sig("chad"):
			if be_u32(t, 0) != sig("sf32") || len(t) < 8 + 36 do return p, .Invalid
			for r in 0 ..< 3 do for c in 0 ..< 3 do p.chad[r][c] = s15(t, 8 + 4 * (3 * r + c))
			p.has_chad = true
		case sig("rXYZ"), sig("gXYZ"), sig("bXYZ"):
			col := tag == sig("rXYZ") ? 0 : tag == sig("gXYZ") ? 1 : 2
			xyz := read_xyz(t) or_return
			for r in 0 ..< 3 do p.mat[r][col] = xyz[r]
		case sig("rTRC"), sig("gTRC"), sig("bTRC"), sig("kTRC"):
			ch := tag == sig("gTRC") ? 1 : tag == sig("bTRC") ? 2 : 0
			if p.trc[ch].table != nil do delete(p.trc[ch].table, allocator)
			p.trc[ch] = read_curve(t, allocator) or_return
		case sig("A2B0"), sig("A2B1"), sig("A2B2"):
			k := int(tag & 0xFF - '0')
			destroy_lut(&p.a2b[k], allocator)
			p.a2b[k] = read_lut(t, p.pcs == .Lab, allocator) or_return
			p.has_a2b[k] = true
		case sig("B2A0"), sig("B2A1"), sig("B2A2"):
			k := int(tag & 0xFF - '0')
			destroy_lut(&p.b2a[k], allocator)
			p.b2a[k] = read_lut(t, p.pcs == .Lab, allocator) or_return
			p.has_b2a[k] = true
		}
	}
	// The matrix/TRC model needs all of its tags: three of each for RGB, a
	// gray curve for gray.
	if p.space == .Gray {
		p.has_trc = has_tag(bytes, count, "kTRC")
	} else if p.space == .RGB {
		p.has_trc = has_tag(bytes, count, "rTRC") && has_tag(bytes, count, "gTRC") && has_tag(bytes, count, "bTRC")
		p.has_matrix = p.has_trc && has_tag(bytes, count, "rXYZ") && has_tag(bytes, count, "gXYZ") && has_tag(bytes, count, "bXYZ")
	}
	if !p.has_trc && !p.has_a2b[0] && !p.has_a2b[1] && !p.has_a2b[2] do return p, .Unsupported
	return p, .None
}

destroy_profile :: proc(p: ^Profile, allocator := context.allocator) {
	for &c in p.trc do delete(c.table, allocator)
	for &l in p.a2b do destroy_lut(&l, allocator)
	for &l in p.b2a do destroy_lut(&l, allocator)
	p^ = {}
}

@(private)
destroy_lut :: proc(l: ^Lut, allocator: runtime.Allocator) {
	for &c in l.a do delete(c.table, allocator)
	for &c in l.m do delete(c.table, allocator)
	for &c in l.b do delete(c.table, allocator)
	delete(l.clut, allocator)
	l^ = {}
}

@(private)
has_tag :: proc(data: []u8, count: int, name: string) -> bool {
	for i in 0 ..< count do if be_u32(data, 132 + 12 * i) == sig(name) do return true
	return false
}

@(private)
space_of :: proc(s: u32) -> (Space, Error) {
	switch s {
	case sig("GRAY"):
		return .Gray, .None
	case sig("RGB "):
		return .RGB, .None
	case sig("CMYK"):
		return .CMYK, .None
	case sig("Lab "):
		return .Lab, .None
	case sig("XYZ "):
		return .XYZ, .None
	}
	return .Gray, .Unsupported
}

@(private)
read_xyz :: proc(t: []u8) -> (xyz: [3]f64, err: Error) {
	if be_u32(t, 0) != sig("XYZ ") || len(t) < 20 do return {}, .Invalid
	return {s15(t, 8), s15(t, 12), s15(t, 16)}, .None
}

// A curv or para tag, its curve's length in `used`.
@(private)
read_curve_used :: proc(t: []u8, allocator: runtime.Allocator) -> (c: Curve, used: int, err: Error) {
	if len(t) < 12 do return {}, 0, .Invalid
	switch be_u32(t, 0) {
	case sig("curv"):
		n := int(be_u32(t, 8))
		if n > (len(t) - 12) / 2 do return {}, 0, .Invalid
		used = 12 + 2 * n
		switch n {
		case 0:
			return {kind = .Identity}, used, .None
		case 1:
			return {kind = .Gamma, params = {f64(be_u16(t, 12)) / 256, 0, 0, 0, 0, 0, 0}}, used, .None
		}
		table, e := make([]f32, n, allocator)
		if e != nil do return {}, 0, .Out_Of_Memory
		for &v, i in table do v = f32(be_u16(t, 12 + 2 * i)) / 65535
		return {kind = .Table, table = table}, used, .None
	case sig("para"):
		function := be_u16(t, 8)
		counts := [5]int{1, 3, 4, 5, 7}
		if function > 4 || len(t) < 12 + 4 * counts[function] do return {}, 0, .Invalid
		used = 12 + 4 * counts[function]
		q: [7]f64
		for i in 0 ..< counts[function] do q[i] = s15(t, 12 + 4 * i)
		// As g a b c d e f: Y = (aX + b)^g + e for X >= d, else cX + f.
		g, a, b, cc, d, e, f := q[0], 1.0, 0.0, 0.0, 0.0, 0.0, 0.0
		switch function {
		case 1: // (aX + b)^g for X >= -b/a, else 0
			a, b = q[1], q[2]
			d = a != 0 ? -b / a : 0
		case 2: // (aX + b)^g + c for X >= -b/a, else c
			a, b = q[1], q[2]
			d = a != 0 ? -b / a : 0
			e, f = q[3], q[3]
		case 3: // (aX + b)^g for X >= d, else cX
			a, b, cc, d = q[1], q[2], q[3], q[4]
		case 4:
			a, b, cc, d, e, f = q[1], q[2], q[3], q[4], q[5], q[6]
		}
		return {kind = .Parametric, params = {g, a, b, cc, d, e, f}}, used, .None
	}
	return {}, 0, .Unsupported
}

@(private)
read_curve :: proc(t: []u8, allocator: runtime.Allocator) -> (c: Curve, err: Error) {
	c, _ = read_curve_used(t, allocator) or_return
	return
}
