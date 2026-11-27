package icc

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:simd"

// Transforms from a profile's colours to sRGB: built once (sized, then
// filled from the f64 pipeline), then applied to the caller's spans with
// integer lookups and interpolation only, the same bits on every target.
// The fixed-point forms are Little CMS's (2.19) own for 8-bit transforms, so
// that its results can be met: its matrix-shaper path (1.14 curves and
// matrix, a 16385-entry output curve) and its 16-bit grids (33 points for
// three inputs, 17 for four) with its tetrahedral interpolation.

Transform :: struct {
	kind:      Transform_Kind,
	channels:  int, // input channels: 1, 3 or 4
	// Shaper: input curves (1.14) by 8-bit value, and the matrix (1.14) and
	// its offset; the output curve is SRGB_OUT, the same for every profile.
	shaper_in: [3][256]i32,
	mat:       [3][3]i32,
	offset:    [3]i32,
	// Gray: sRGB values by 8-bit gray.
	gray:      [256]u8,
	// Grid: points per input, sRGB values (16-bit) per point, the first
	// input slowest.
	points:    int,
	grid:      []u16,
	// For single colours: the profile and the choices, to evaluate exactly.
	profile:   ^Profile,
	intent:    Intent,
	bpc:       Black_Point,
}

Transform_Kind :: enum u8 {
	Gray,
	Shaper,
	Grid,
}

// Black point compensation as Little CMS computes it: XYZ' = scale * XYZ +
// offset, mapping the source's black point to sRGB's and keeping D50.
@(private)
Black_Point :: struct {
	on:            bool,
	scale, offset: [3]f64,
}

// Builds the transform of `p` to sRGB with `intent`, and black point
// compensation when `bpc` (as Little CMS, it is always on for perceptual
// and saturation, sRGB being a version 4 profile). The transform refers to
// `p`, which must outlive it.
build :: proc(p: ^Profile, intent := Intent.Relative_Colorimetric, bpc := false, allocator := context.allocator) -> (t: Transform, err: Error) {
	t.profile, t.intent = p, intent
	switch p.space {
	case .Gray:
		t.channels = 1
	case .RGB, .Lab, .XYZ:
		t.channels = 3
	case .CMYK:
		t.channels = 4
	}
	// Never for absolute colorimetric, as Adobe's rules and Little CMS have it.
	if intent != .Absolute_Colorimetric && (bpc || intent == .Perceptual || intent == .Saturation) {
		t.bpc = black_point_compensation(p, intent)
	}
	lut := choose_a2b(p, intent)
	switch {
	case lut == nil && p.space == .Gray && p.has_trc:
		t.kind = .Gray
		for &v, i in t.gray {
			s := device_to_srgb(&t, {f64(i) / 255, 0, 0, 0})
			v = from16(saturate(s[0]))
		}
	case lut == nil && p.space == .RGB && p.has_matrix:
		t.kind = .Shaper
		m := mul(invert(srgb_matrix()), p.mat)
		off: [3]f64
		if t.bpc.on || intent == .Absolute_Colorimetric {
			// The adaptations act in XYZ: fold them into the matrix.
			s, o := xyz_adjust(&t)
			sm: [3][3]f64
			for i in 0 ..< 3 do sm[i][i] = s[i]
			m = mul(invert(srgb_matrix()), mul(sm, p.mat))
			off = mul_vec(invert(srgb_matrix()), o)
		}
		for r in 0 ..< 3 {
			for c in 0 ..< 3 do t.mat[r][c] = fixed14(m[r][c])
			t.offset[r] = fixed14(off[r])
		}
		for c in 0 ..< 3 do for &v, i in t.shaper_in[c] {
			y := eval_curve(&p.trc[c], f64(i) / 255)
			v = y < 131072 ? fixed14(y) : 0x7fff_ffff
		}
	case:
		if lut == nil do return {}, .Unsupported
		t.kind = .Grid
		t.points = t.channels == 4 ? 17 : 33
		n := t.points
		for _ in 1 ..< t.channels do n *= t.points
		e: runtime.Allocator_Error
		// One entry more, for the last point's four-lane load.
		t.grid, e = make([]u16, n * 3 + 1, allocator)
		if e != nil do return {}, .Out_Of_Memory
		x: [4]f64
		for i in 0 ..< n {
			k := i
			for d := t.channels - 1; d >= 0; d -= 1 {
				x[d] = f64(k % t.points) / f64(t.points - 1)
				k /= t.points
			}
			s := device_to_srgb(&t, x)
			for c in 0 ..< 3 do t.grid[i * 3 + c] = saturate(s[c])
		}
	}
	return t, .None
}

destroy_transform :: proc(t: ^Transform, allocator := context.allocator) {
	delete(t.grid, allocator)
	t^ = {}
}

// The A2B tag an intent uses: its own, else perceptual's, else
// colorimetric's; nil for the matrix/TRC model.
@(private)
choose_a2b :: proc(p: ^Profile, intent: Intent) -> ^Lut {
	k := intent == .Absolute_Colorimetric ? 1 : int(intent)
	if p.has_a2b[k] do return &p.a2b[k]
	if p.has_a2b[0] do return &p.a2b[0]
	if p.has_a2b[1] do return &p.a2b[1]
	return nil
}

// Device values (normalized) to XYZ, D50 relative, through the intent's
// tag or the matrix/TRC model.
@(private)
device_to_xyz :: proc(p: ^Profile, intent: Intent, x: [4]f64) -> [3]f64 {
	if lut := choose_a2b(p, intent); lut != nil {
		in_: [16]f64
		in_[0], in_[1], in_[2], in_[3] = x[0], x[1], x[2], x[3]
		out: [16]f64
		eval_lut(lut, in_[:lut.inputs], out[:])
		return pcs_to_xyz(lut, p.pcs, {out[0], out[1], out[2]})
	}
	if p.space == .Gray do return D50 * eval_curve(&p.trc[0], x[0])
	lin := [3]f64{eval_curve(&p.trc[0], x[0]), eval_curve(&p.trc[1], x[1]), eval_curve(&p.trc[2], x[2])}
	return mul_vec(p.mat, lin)
}

// The absolute intent's scaling and black point compensation, as one
// scale and offset in XYZ.
@(private)
xyz_adjust :: proc(t: ^Transform) -> (scale, offset: [3]f64) {
	scale = {1, 1, 1}
	if t.intent == .Absolute_Colorimetric {
		// sRGB's media white is D50 (version 4), so the scale is the
		// source's white over D50, as Little CMS's fully adapted observer.
		w := media_white(t.profile)
		scale = w / D50
	}
	if t.bpc.on {
		offset = t.bpc.offset
		scale *= t.bpc.scale
	}
	return
}

// Device values to sRGB (encoded, [0, 1], unclipped), exactly.
@(private)
device_to_srgb :: proc(t: ^Transform, x: [4]f64) -> [3]f64 {
	xyz := device_to_xyz(t.profile, t.intent, x)
	s, o := xyz_adjust(t)
	return xyz_to_srgb(xyz * s + o)
}

@(private)
xyz_to_srgb :: proc(xyz: [3]f64) -> [3]f64 {
	lin := mul_vec(invert(srgb_matrix()), xyz)
	return {srgb_encode(lin[0]), srgb_encode(lin[1]), srgb_encode(lin[2])}
}

// The media white point as Little CMS reads it: D50 without the tag, and
// for version 2 display profiles.
@(private)
media_white :: proc(p: ^Profile) -> [3]f64 {
	if !p.has_white || p.version < 0x400 && p.class == .Display do return D50
	return p.white
}

// Version 4's perceptual reference medium black.
@(private, rodata)
PERCEPTUAL_BLACK := [3]f64{0.00336, 0.0034731, 0.00287}

// cmsDetectBlackPoint's source black point, then the compensation that
// maps it to sRGB's black (0) and keeps D50.
@(private)
black_point_compensation :: proc(p: ^Profile, intent: Intent) -> (b: Black_Point) {
	black: [3]f64
	switch {
	case p.version >= 0x400 && (intent == .Perceptual || intent == .Saturation) && choose_a2b(p, intent) != nil:
		black = PERCEPTUAL_BLACK
	case intent == .Relative_Colorimetric && p.class == .Output && p.space == .CMYK:
		// A printer's black without its ink limit: L*a*b* 0 through the
		// perceptual B2A to ink, back through the colorimetric A2B, made
		// neutral and L* clipped to 50.
		if !p.has_b2a[0] do break
		ink: [16]f64
		// For version 4 the first link is compensated too (perceptual, so
		// forced): L*a*b* 0 lands on the perceptual reference black.
		start: [3]f64
		if p.version >= 0x400 do start = PERCEPTUAL_BLACK
		pcs := xyz_to_pcs(&p.b2a[0], p.pcs, start)
		eval_lut(&p.b2a[0], pcs[:], ink[:])
		lab := xyz_to_lab(device_to_xyz(p, .Relative_Colorimetric, {ink[0], ink[1], ink[2], ink[3]}))
		black = lab_to_xyz({min(lab[0], 50), 0, 0})
	case:
		// The darkest colorant through the intent, its L* kept in [0, 50]
		// (0 past 95, for negative profiles), its chroma kept.
		dark: [4]f64
		if p.space == .CMYK do dark = {1, 1, 1, 1}
		lab := xyz_to_lab(device_to_xyz(p, intent, dark))
		switch {
		case lab[0] > 95 || lab[0] < 0:
			lab[0] = 0
		case lab[0] > 50:
			lab[0] = 50
		}
		black = lab_to_xyz(lab)
	}
	if black == {} do return
	b.on = true
	for i in 0 ..< 3 {
		tx := black[i] - D50[i]
		b.scale[i] = (0 - D50[i]) / tx
		b.offset[i] = -D50[i] * (0 - black[i]) / tx
	}
	return
}

// Little CMS's fixed-point conversions.
@(private)
fixed14 :: proc(x: f64) -> i32 {
	return i32(math.floor(x * 16384 + 0.5))
}

@(private)
saturate :: proc(v: f64) -> u16 {
	d := v * 65535 + 0.5
	if d <= 0 do return 0
	if d >= 65535 do return 65535
	return u16(d)
}

@(private)
from16 :: #force_inline proc "contextless" (v: u16) -> u8 {
	return u8((u32(v) * 65281 + 8388608) >> 24)
}

@(private)
to_fixed_domain :: #force_inline proc "contextless" (a: i32) -> i32 {
	return a + (a + 0x7fff) / 0xffff
}

// Applies the transform to `count` pixels: `src` has `src_stride` bytes a
// pixel (the profile's channels first), `dst` gets RGB, and with
// `dst_stride` 4 the source's fourth byte (alpha after RGB or gray) or 255.
apply_8 :: proc(t: ^Transform, src: []u8, src_stride: int, dst: []u8, dst_stride: int, count: int) #no_bounds_check {
	assert(len(src) >= count * src_stride && len(dst) >= count * dst_stride && src_stride >= t.channels && dst_stride >= 3)
	switch t.kind {
	case .Gray:
		for i in 0 ..< count {
			v := t.gray[src[i * src_stride]]
			d := dst[i * dst_stride:]
			d[0], d[1], d[2] = v, v, v
		}
	case .Shaper:
		for i in 0 ..< count {
			s := src[i * src_stride:]
			d := dst[i * dst_stride:]
			r, g, b := t.shaper_in[0][s[0]], t.shaper_in[1][s[1]], t.shaper_in[2][s[2]]
			for c in 0 ..< 3 {
				l := (t.mat[c][0] * r + t.mat[c][1] * g + t.mat[c][2] * b + t.offset[c] + 0x2000) >> 14
				d[c] = SRGB_OUT[clamp(l, 0, 16384)]
			}
		}
	case .Grid:
		for i in 0 ..< count {
			s := src[i * src_stride:]
			d := dst[i * dst_stride:]
			in16: [4]u16
			for c in 0 ..< t.channels do in16[c] = u16(s[c]) << 8 | u16(s[c])
			out := grid_eval(t, in16)
			for c in 0 ..< 3 do d[c] = from16(out[c])
		}
	}
	// Alpha follows the colour channels.
	if dst_stride >= 4 {
		if src_stride > t.channels {
			for i in 0 ..< count do dst[i * dst_stride + 3] = src[i * src_stride + t.channels]
		} else {
			for i in 0 ..< count do dst[i * dst_stride + 3] = 255
		}
	}
}

// The grid at 16-bit inputs, as Little CMS's TetrahedralInterp16 (three
// inputs) and Eval4Inputs (four: linear in the first between two
// tetrahedral interpolations, which share their tetrahedron).
@(private)
grid_eval :: proc(t: ^Transform, x: [4]u16) -> (out: [3]u16) #no_bounds_check {
	n := i32(t.points)
	if t.channels == 1 {
		fx := to_fixed_domain(i32(x[0]) * (n - 1))
		x0, rx := fx >> 16, fx & 0xFFFF
		base0 := 3 * x0
		base1 := base0 + (x[0] == 0xFFFF ? 0 : 3)
		for c in 0 ..< i32(3) {
			lo, hi := i32(t.grid[base0 + c]), i32(t.grid[base1 + c])
			out[c] = u16((((hi - lo) * rx + 0x8000) >> 16) + lo)
		}
		return
	}
	stride := [4]i32{3, 3 * n, 3 * n * n, 3 * n * n * n}
	if t.channels == 3 {
		tt := tetrahedron({x[0], x[1], x[2]}, n, {stride[2], stride[1], stride[0]})
		v := transmute([4]i32)tetra_at(t.grid, &tt, tt.at)
		return {u16(v[0]), u16(v[1]), u16(v[2])}
	}
	fk := to_fixed_domain(i32(x[0]) * (n - 1))
	k0, rk := fk >> 16, fk & 0xFFFF
	base0 := stride[3] * k0
	base1 := base0 + (x[0] == 0xFFFF ? 0 : stride[3])
	tt := tetrahedron({x[1], x[2], x[3]}, n, {stride[2], stride[1], stride[0]})
	lo := tetra_at(t.grid, &tt, base0 + tt.at)
	hi := tetra_at(t.grid, &tt, base1 + tt.at)
	v := transmute([4]i32)(simd.shr((hi - lo) * I4(rk) + I4(0x8000), U4(16)) + lo)
	return {u16(v[0]), u16(v[1]), u16(v[2])}
}

// The tetrahedron of a cube of the grid that holds a point: its base
// corner, the point's fractions in the cube, and its three edges, each
// from corner q to corner p, as offsets from the base corner.
@(private)
Tetrahedron :: struct {
	at:                     i32,
	rx, ry, rz:             i32,
	p1, q1, p2, q2, p3, q3: i32,
}

@(private)
tetrahedron :: #force_inline proc "contextless" (x: [3]u16, n: i32, opta: [3]i32) -> (tt: Tetrahedron) {
	fx, fy, fz := to_fixed_domain(i32(x[0]) * (n - 1)), to_fixed_domain(i32(x[1]) * (n - 1)), to_fixed_domain(i32(x[2]) * (n - 1))
	rx, ry, rz := fx & 0xFFFF, fy & 0xFFFF, fz & 0xFFFF
	tt.rx, tt.ry, tt.rz = rx, ry, rz
	tt.at = opta[0] * (fx >> 16) + opta[1] * (fy >> 16) + opta[2] * (fz >> 16)
	X1 := x[0] == 0xFFFF ? 0 : opta[0]
	Y1 := x[1] == 0xFFFF ? 0 : opta[1]
	Z1 := x[2] == 0xFFFF ? 0 : opta[2]
	if rx >= ry {
		if ry >= rz {
			tt.p1, tt.q1, tt.p2, tt.q2, tt.p3, tt.q3 = X1, 0, X1 + Y1, X1, X1 + Y1 + Z1, X1 + Y1
		} else if rz >= rx {
			tt.p1, tt.q1, tt.p2, tt.q2, tt.p3, tt.q3 = X1 + Z1, Z1, X1 + Y1 + Z1, X1 + Z1, Z1, 0
		} else {
			tt.p1, tt.q1, tt.p2, tt.q2, tt.p3, tt.q3 = X1, 0, X1 + Y1 + Z1, X1 + Z1, X1 + Z1, X1
		}
	} else {
		if rx >= rz {
			tt.p1, tt.q1, tt.p2, tt.q2, tt.p3, tt.q3 = X1 + Y1, Y1, Y1, 0, X1 + Y1 + Z1, X1 + Y1
		} else if ry >= rz {
			tt.p1, tt.q1, tt.p2, tt.q2, tt.p3, tt.q3 = X1 + Y1 + Z1, Y1 + Z1, Y1, 0, Y1 + Z1, Y1
		} else {
			tt.p1, tt.q1, tt.p2, tt.q2, tt.p3, tt.q3 = X1 + Y1 + Z1, Y1 + Z1, Y1 + Z1, Z1, Z1, 0
		}
	}
	return
}

@(private)
I4 :: #simd[4]i32
@(private)
U4 :: #simd[4]u32

// x / 65535 truncated toward zero, in lanes, which have no division: on
// the magnitude (at most 2^31) floor(a / 65535) is (a + (a >> 16) + 1) >>
// 16, then the sign goes back. It equals the division for every i32.
@(private)
div65535 :: #force_inline proc "contextless" (x: I4) -> I4 {
	s := transmute(U4)simd.shr(x, U4(31))
	a := (transmute(U4)x ~ s) - s
	q := simd.shr(a + simd.shr(a, U4(16)) + U4(1), U4(16))
	return transmute(I4)((q ~ s) - s)
}

// The three channels interpolated in the tetrahedron, in lanes (the fourth
// is the next entry's, unused), `g` the base corner's first entry. Each
// channel is the u16 Little CMS keeps.
@(private)
tetra_at :: #force_inline proc "contextless" (grid: []u16, tt: ^Tetrahedron, g: i32) -> I4 #no_bounds_check {
	at :: #force_inline proc "contextless" (grid: []u16, g: i32) -> I4 #no_bounds_check {
		return cast(I4)intrinsics.unaligned_load((^#simd[4]u16)(&grid[g]))
	}
	c0 := at(grid, g)
	c1 := at(grid, g + tt.p1) - at(grid, g + tt.q1)
	c2 := at(grid, g + tt.p2) - at(grid, g + tt.q2)
	c3 := at(grid, g + tt.p3) - at(grid, g + tt.q3)
	rest := c1 * I4(tt.rx) + c2 * I4(tt.ry) + c3 * I4(tt.rz)
	fixed := rest + div65535(rest + I4(0x7fff)) // to_fixed_domain
	return (c0 + simd.shr(fixed + I4(0x8000), U4(16))) & I4(0xFFFF)
}

// One colour (the profile's channels, [0, 1]) to sRGB, exactly through the
// pipeline: for paints.
colour :: proc(t: ^Transform, v: []f32) -> [3]f32 {
	x: [4]f64
	for i in 0 ..< min(len(v), 4) do x[i] = f64(v[i])
	s := device_to_srgb(t, x)
	return {f32(clamp(s[0], 0, 1)), f32(clamp(s[1], 0, 1)), f32(clamp(s[2], 0, 1))}
}

// A PCS colour (XYZ or L*a*b*, D50 relative) to sRGB ([0, 1]): the output
// stage every transform ends in, for CIE-based colour spaces.
pcs_to_srgb :: proc(v: [3]f64, pcs: Space) -> [3]f32 {
	xyz := pcs == .Lab ? lab_to_xyz(v) : v
	s := xyz_to_srgb(xyz)
	return {f32(clamp(s[0], 0, 1)), f32(clamp(s[1], 0, 1)), f32(clamp(s[2], 0, 1))}
}
