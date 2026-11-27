package icc

import "core:math"

// A profile's pipeline evaluated in f64, which transforms are built from:
// this runs once per table entry, never per pixel.

// A curve at x in [0, 1].
@(private)
eval_curve :: proc(c: ^Curve, x: f64) -> f64 {
	switch c.kind {
	case .Identity:
		return x
	case .Gamma:
		return pow(max(x, 0), c.params[0])
	case .Parametric:
		g, a, b, cc, d, e, f := c.params[0], c.params[1], c.params[2], c.params[3], c.params[4], c.params[5], c.params[6]
		if x >= d {
			v := a * x + b
			return (v > 0 ? pow(v, g) : 0) + e
		}
		return cc * x + f
	case .Table:
		n := len(c.table)
		p := clamp(x, 0, 1) * f64(n - 1)
		i := min(int(p), n - 2)
		t := p - f64(i)
		return f64(c.table[i]) * (1 - t) + f64(c.table[i + 1]) * t
	}
	return x
}

// The CLUT at `x` (inputs in [0, 1]): tetrahedral in three dimensions, as
// Little CMS interpolates, and for more inputs linear in the first between
// the two grids below; one and two inputs linear and bilinear.
@(private)
eval_clut :: proc(l: ^Lut, x: []f64, out: []f64) {
	strides: [16]int
	s := l.outputs
	for i := l.inputs - 1; i >= 0; i -= 1 {
		strides[i] = s
		s *= l.grid[i]
	}
	clut_at(l, x, 0, 0, strides[:l.inputs], out)
}

@(private)
clut_at :: proc(l: ^Lut, x: []f64, dim, base: int, strides: []int, out: []f64) {
	n := len(strides) - dim
	if n == 3 {
		tetrahedral(l, x[dim:], base, strides[dim:], out)
		return
	}
	g := l.grid[dim]
	p := clamp(x[dim], 0, 1) * f64(g - 1)
	i := min(int(p), g - 2)
	t := p - f64(i)
	if n == 1 {
		for k in 0 ..< l.outputs {
			a, b := f64(l.clut[base + i * strides[dim] + k]), f64(l.clut[base + (i + 1) * strides[dim] + k])
			out[k] = a + (b - a) * t
		}
		return
	}
	lo, hi: [16]f64
	clut_at(l, x, dim + 1, base + i * strides[dim], strides, lo[:])
	clut_at(l, x, dim + 1, base + (i + 1) * strides[dim], strides, hi[:])
	for k in 0 ..< l.outputs do out[k] = lo[k] + (hi[k] - lo[k]) * t
}

@(private)
tetrahedral :: proc(l: ^Lut, x: []f64, base: int, strides: []int, out: []f64) {
	idx: [3]int
	f: [3]f64
	dims := l.inputs - 3
	for d in 0 ..< 3 {
		g := l.grid[dims + d]
		p := clamp(x[d], 0, 1) * f64(g - 1)
		idx[d] = min(int(p), g - 2)
		f[d] = p - f64(idx[d])
	}
	at := base + idx[0] * strides[0] + idx[1] * strides[1] + idx[2] * strides[2]
	s0, s1, s2 := strides[0], strides[1], strides[2]
	v :: proc(l: ^Lut, at, k: int) -> f64 {return f64(l.clut[at + k])}
	rx, ry, rz := f[0], f[1], f[2]
	for k in 0 ..< l.outputs {
		c0 := v(l, at, k)
		c1, c2, c3: f64
		switch {
		case rx >= ry && ry >= rz:
			c1 = v(l, at + s0, k) - c0
			c2 = v(l, at + s0 + s1, k) - v(l, at + s0, k)
			c3 = v(l, at + s0 + s1 + s2, k) - v(l, at + s0 + s1, k)
		case rx >= rz && rz >= ry:
			c1 = v(l, at + s0, k) - c0
			c2 = v(l, at + s0 + s1 + s2, k) - v(l, at + s0 + s2, k)
			c3 = v(l, at + s0 + s2, k) - v(l, at + s0, k)
		case rz >= rx && rx >= ry:
			c1 = v(l, at + s0 + s2, k) - v(l, at + s2, k)
			c2 = v(l, at + s0 + s1 + s2, k) - v(l, at + s0 + s2, k)
			c3 = v(l, at + s2, k) - c0
		case ry >= rx && rx >= rz:
			c1 = v(l, at + s0 + s1, k) - v(l, at + s1, k)
			c2 = v(l, at + s1, k) - c0
			c3 = v(l, at + s0 + s1 + s2, k) - v(l, at + s0 + s1, k)
		case ry >= rz && rz >= rx:
			c1 = v(l, at + s0 + s1 + s2, k) - v(l, at + s1 + s2, k)
			c2 = v(l, at + s1, k) - c0
			c3 = v(l, at + s1 + s2, k) - v(l, at + s1, k)
		case:
			c1 = v(l, at + s0 + s1 + s2, k) - v(l, at + s1 + s2, k)
			c2 = v(l, at + s1 + s2, k) - v(l, at + s2, k)
			c3 = v(l, at + s2, k) - c0
		}
		out[k] = c0 + c1 * rx + c2 * ry + c3 * rz
	}
}

// A LUT's pipeline, inputs and outputs normalized to [0, 1] as its tables
// hold them.
@(private)
eval_lut :: proc(l: ^Lut, x: []f64, out: []f64) {
	v: [16]f64
	copy(v[:], x[:l.inputs])
	curves :: proc(c: ^[16]Curve, v: []f64) {for &e, i in v do e = clamp(eval_curve(&c[i], e), 0, 1)}
	matrix3 :: proc(l: ^Lut, v: []f64) {
		r: [3]f64
		for i in 0 ..< 3 do r[i] = l.mat[i][0] * v[0] + l.mat[i][1] * v[1] + l.mat[i][2] * v[2] + l.mat[i][3]
		for i in 0 ..< 3 do v[i] = clamp(r[i], 0, 1)
	}
	clut :: proc(l: ^Lut, v: ^[16]f64) {
		if l.clut == nil do return
		o: [16]f64
		eval_clut(l, v[:l.inputs], o[:])
		v^ = o
	}
	switch l.kind {
	case .Lut8, .Lut16:
		if l.has_matrix && l.inputs == 3 do matrix3(l, v[:3])
		curves(&l.a, v[:l.inputs])
		clut(l, &v)
		curves(&l.b, v[:l.outputs])
	case .A_To_B:
		if l.has_a do curves(&l.a, v[:l.inputs])
		clut(l, &v)
		if l.has_m do curves(&l.m, v[:3])
		if l.has_matrix do matrix3(l, v[:3])
		curves(&l.b, v[:l.outputs])
	case .B_To_A:
		curves(&l.b, v[:l.inputs])
		if l.has_matrix do matrix3(l, v[:3])
		if l.has_m do curves(&l.m, v[:3])
		clut(l, &v)
		if l.has_a do curves(&l.a, v[:l.outputs])
	}
	copy(out[:l.outputs], v[:l.outputs])
}

// A LUT's PCS outputs (normalized) as XYZ, D50 relative.
@(private)
pcs_to_xyz :: proc(l: ^Lut, pcs: Space, v: [3]f64) -> [3]f64 {
	if pcs == .XYZ do return v * (65535.0 / 32768) // u1Fixed15
	lab: [3]f64
	if l.legacy_lab {
		lab = {v[0] * 65535 / 65280 * 100, v[1] * 65535 / 256 - 128, v[2] * 65535 / 256 - 128}
	} else {
		lab = {v[0] * 100, v[1] * 255 - 128, v[2] * 255 - 128}
	}
	return lab_to_xyz(lab)
}

// CIE L*a*b* to XYZ, both relative to D50.
lab_to_xyz :: proc(lab: [3]f64) -> [3]f64 {
	fy := (lab[0] + 16) / 116
	fx, fz := fy + lab[1] / 500, fy - lab[2] / 200
	f :: proc(t: f64) -> f64 {return t > 6.0 / 29 ? t * t * t : 3 * (6.0 / 29) * (6.0 / 29) * (t - 4.0 / 29)}
	return {f(fx) * D50[0], f(fy) * D50[1], f(fz) * D50[2]}
}

xyz_to_lab :: proc(xyz: [3]f64) -> [3]f64 {
	f :: proc(t: f64) -> f64 {return t > (6.0 / 29) * (6.0 / 29) * (6.0 / 29) ? math.cbrt(t) : t / (3 * (6.0 / 29) * (6.0 / 29)) + 4.0 / 29}
	fx, fy, fz := f(xyz[0] / D50[0]), f(xyz[1] / D50[1]), f(xyz[2] / D50[2])
	return {116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz)}
}

// sRGB as Little CMS builds it: Rec. 709 primaries and D65 white, adapted
// to D50 by Bradford, and IEC 61966-2-1's curve.
@(private)
srgb_matrix :: proc() -> (m: [3][3]f64) {
	white := [3]f64{0.3127, 0.3290, 1}
	primaries := [3][2]f64{{0.64, 0.33}, {0.30, 0.60}, {0.15, 0.06}}
	// The primaries' XYZ scaled so that they sum to the white.
	p: [3][3]f64
	for c in 0 ..< 3 {
		x, y := primaries[c][0], primaries[c][1]
		p[0][c], p[1][c], p[2][c] = x / y, 1, (1 - x - y) / y
	}
	w := [3]f64{white[0] / white[1], 1, (1 - white[0] - white[1]) / white[1]}
	s := mul_vec(invert(p), w)
	for r in 0 ..< 3 do for c in 0 ..< 3 do p[r][c] *= s[c]
	return mul(bradford(w, D50), p)
}

// Bradford adaptation from white `from` to white `to`.
@(private)
bradford :: proc(from, to: [3]f64) -> [3][3]f64 {
	b := [3][3]f64{{0.8951, 0.2664, -0.1614}, {-0.7502, 1.7135, 0.0367}, {0.0389, -0.0685, 1.0296}}
	cf, ct := mul_vec(b, from), mul_vec(b, to)
	d: [3][3]f64
	for i in 0 ..< 3 do d[i][i] = ct[i] / cf[i]
	return mul(invert(b), mul(d, b))
}

// The sRGB curve's inverse: linear light to the encoded value.
@(private)
srgb_encode :: proc(v: f64) -> f64 {
	if v <= 0.0031308 do return 12.92 * max(v, 0)
	// v^(1 / 2.4) as the fourth root of cbrt(v)^5: cbrt is Odin's own and sqrt
	// is exact, so this is the same bits everywhere, at a fraction of pow.
	c := math.cbrt(min(v, 1))
	return 1.055 * math.sqrt(math.sqrt(c * c * c * c * c)) - 0.055
}

@(private)
mul :: proc(a, b: [3][3]f64) -> (m: [3][3]f64) {
	for r in 0 ..< 3 do for c in 0 ..< 3 do m[r][c] = a[r][0] * b[0][c] + a[r][1] * b[1][c] + a[r][2] * b[2][c]
	return
}

@(private)
mul_vec :: proc(a: [3][3]f64, v: [3]f64) -> [3]f64 {
	return {a[0][0] * v[0] + a[0][1] * v[1] + a[0][2] * v[2], a[1][0] * v[0] + a[1][1] * v[1] + a[1][2] * v[2], a[2][0] * v[0] + a[2][1] * v[1] + a[2][2] * v[2]}
}

@(private)
invert :: proc(a: [3][3]f64) -> (m: [3][3]f64) {
	det := a[0][0] * (a[1][1] * a[2][2] - a[1][2] * a[2][1]) - a[0][1] * (a[1][0] * a[2][2] - a[1][2] * a[2][0]) + a[0][2] * (a[1][0] * a[2][1] - a[1][1] * a[2][0])
	if det == 0 do return
	m[0][0] = (a[1][1] * a[2][2] - a[1][2] * a[2][1]) / det
	m[0][1] = (a[0][2] * a[2][1] - a[0][1] * a[2][2]) / det
	m[0][2] = (a[0][1] * a[1][2] - a[0][2] * a[1][1]) / det
	m[1][0] = (a[1][2] * a[2][0] - a[1][0] * a[2][2]) / det
	m[1][1] = (a[0][0] * a[2][2] - a[0][2] * a[2][0]) / det
	m[1][2] = (a[0][2] * a[1][0] - a[0][0] * a[1][2]) / det
	m[2][0] = (a[1][0] * a[2][1] - a[1][1] * a[2][0]) / det
	m[2][1] = (a[0][1] * a[2][0] - a[0][0] * a[2][1]) / det
	m[2][2] = (a[0][0] * a[1][1] - a[0][1] * a[1][0]) / det
	return
}

// A PCS value (from XYZ, D50 relative) encoded as a LUT's PCS inputs take
// it, normalized.
@(private)
xyz_to_pcs :: proc(l: ^Lut, pcs: Space, xyz: [3]f64) -> [3]f64 {
	if pcs == .XYZ do return xyz * (32768.0 / 65535)
	lab := xyz_to_lab(xyz)
	if l.legacy_lab do return {lab[0] / 100 * 65280 / 65535, (lab[1] + 128) * 256 / 65535, (lab[2] + 128) * 256 / 65535}
	return {lab[0] / 100, (lab[1] + 128) / 255, (lab[2] + 128) / 255}
}
