package icc

import "core:math"

// pow and exp in Odin itself, so that the tables a transform is built from
// are the same bits on every target: core:math's pow and exp are libm's
// (llvm.pow, llvm.exp), which platforms round differently in the last bit,
// while its ln and cbrt are Odin's own (FreeBSD's msun), as this exp is.

// x^y for x >= 0, as exp(y ln x).
@(private)
pow :: proc(x, y: f64) -> f64 {
	if x <= 0 do return y == 0 ? 1 : 0
	if y == 0 || x == 1 do return 1
	return exp(y * math.ln(x))
}

// e^x: FreeBSD's e_exp.c (SunPro, freely distributable): x = k ln2 + r,
// |r| <= ln2 / 2, then e^r by a minimax polynomial, scaled by 2^k.
@(private)
exp :: proc(x: f64) -> f64 {
	LN2_HI :: 6.93147180369123816490e-01
	LN2_LO :: 1.90821492927058770002e-10
	INV_LN2 :: 1.44269504088896338700e+00
	P1 :: 1.66666666666666019037e-01
	P2 :: -2.77777777770155933842e-03
	P3 :: 6.61375632143793436117e-05
	P4 :: -1.65339022054652515390e-06
	P5 :: 4.13813679705723846039e-08
	if x != x do return x
	if x > 7.09782712893383973096e+02 do return math.inf_f64(1)
	if x < -7.45133219101941108420e+02 do return 0
	k := 0
	hi, lo, r := x, 0.0, x
	if abs(x) > 0.5 * 0.6931471805599453 {
		k = int(INV_LN2 * x + (x < 0 ? -0.5 : 0.5))
		hi = x - f64(k) * LN2_HI
		lo = f64(k) * LN2_LO
		r = hi - lo
	} else if abs(x) < (1.0 / 268435456) {
		return 1 + x
	}
	t := r * r
	c := r - t * (P1 + t * (P2 + t * (P3 + t * (P4 + t * P5))))
	if k == 0 do return 1 - ((r * c) / (c - 2) - r)
	y := 1 - ((lo - (r * c) / (2 - c)) - hi)
	// y 2^k, in two steps where 2^k is below the normal range.
	if k < -1021 {
		y *= transmute(f64)(u64(k + 1000 + 1023) << 52)
		return y * transmute(f64)(u64(23) << 52)
	}
	return y * transmute(f64)(u64(k + 1023) << 52)
}
