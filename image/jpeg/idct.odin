package jpeg

import common "../../common"
import "base:intrinsics"
import "core:simd"

// The Loeffler-Ligtenberg-Moschytz IDCT in integers, rounded as
// libjpeg-turbo's default (ISLOW) rounds: constants with 13 fractional
// bits; columns first, keeping 2 extra bits; then rows, rounded, biased by
// 128 and clamped to 0..255. Coefficients are dequantized on the way in, in
// 32 bits. The eight columns go through as the
// lanes of eight row vectors, then the rows likewise after a transpose; the
// result is libjpeg-turbo's exactly (its SIMD versions are too).
@(private)
idct_block :: proc(out: []u8, stride: int, block: ^[8]#simd[8]i16, quant: ^[8]#simd[8]u16) #no_bounds_check {
	V :: #simd[8]i32
	r: [8]V
	#unroll for i in 0 ..< 8 {
		r[i] = cast(V)block[i] * cast(V)quant[i]
	}
	// A block of only its DC coefficient comes out flat: both passes on one
	// value are a shift by 5, rounded.
	ac := simd.replace(r[0], 0, 0)
	#unroll for i in 1 ..< 8 do ac |= r[i]
	if simd.reduce_or(ac) == 0 {
		v := (simd.extract(r[0], 0) * 4 + 16) >> 5 + 128
		row := (#simd[8]u8)(u8(clamp(v, 0, 255)))
		#unroll for i in 0 ..< 8 do intrinsics.unaligned_store((^#simd[8]u8)(&out[i * stride]), row)
		return
	}
	r = common.transpose(idct_pass(r, 1 << 10, 11))
	r = common.transpose(idct_pass(r, 1 << 17 + 128 << 18, 18))
	#unroll for i in 0 ..< 8 {
		intrinsics.unaligned_store((^#simd[8]u8)(&out[i * stride]), cast(#simd[8]u8)simd.clamp(r[i], 0, 255))
	}
}

// One 1D pass over eight lines at once: s[k] holds sample k of each line.
@(private)
idct_pass :: #force_inline proc "contextless" (s: [8]#simd[8]i32, $BIAS: i32, $SHIFT: u32) -> (o: [8]#simd[8]i32) {
	// Even part.
	z1 := (s[2] + s[6]) * 4433
	t2 := z1 + s[6] * -15137
	t3 := z1 + s[2] * 6270
	t0 := simd.shl(s[0] + s[4], 13)
	t1 := simd.shl(s[0] - s[4], 13)
	by := (#simd[8]u32)(SHIFT)
	x10 := t0 + t3 + BIAS
	x13 := t0 - t3 + BIAS
	x11 := t1 + t2 + BIAS
	x12 := t1 - t2 + BIAS
	// Odd part.
	a0, a1, a2, a3 := s[7], s[5], s[3], s[1]
	q1 := a0 + a3
	q2 := a1 + a2
	q3 := a0 + a2
	q4 := a1 + a3
	z5 := (q3 + q4) * 9633
	a0 *= 2446
	a1 *= 16819
	a2 *= 25172
	a3 *= 12299
	q1 *= -7373
	q2 *= -20995
	q3 = q3 * -16069 + z5
	q4 = q4 * -3196 + z5
	a0 += q1 + q3
	a1 += q2 + q4
	a2 += q2 + q3
	a3 += q1 + q4
	o[0] = simd.shr(x10 + a3, by)
	o[7] = simd.shr(x10 - a3, by)
	o[1] = simd.shr(x11 + a2, by)
	o[6] = simd.shr(x11 - a2, by)
	o[2] = simd.shr(x12 + a1, by)
	o[5] = simd.shr(x12 - a1, by)
	o[3] = simd.shr(x13 + a0, by)
	o[4] = simd.shr(x13 - a0, by)
	return
}

// The reduced IDCTs libjpeg-turbo scales with (jidctred.c's arithmetic):
// 4x4 and 2x2 from the columns and rows of the coefficients they use, in
// two passes as the 8x8 one (the columns in the lanes of the coefficient
// rows, then the rows in lanes after a transpose), clamped as its SIMD
// versions clamp; 1x1 is the DC alone, through its range-limit table
// (which wraps past +-512, as only a broken stream reaches).
@(private)
idct_reduced :: proc(out: []u8, stride: int, block: ^[8]#simd[8]i16, quant: ^[8]#simd[8]u16, $S: int) #no_bounds_check {
	V :: #simd[8]i32
	when S == 1 {
		dc := i32(simd.extract(block[0], 0)) * i32(simd.extract(quant[0], 0))
		v := (dc + 4) >> 3
		// libjpeg's range limit, indexed by x & 1023: the sample + 128 to 127,
		// 255 to 511, 0 to 895, then the sample + 128 again from -128.
		w := v & 1023
		out[0] = w < 128 ? u8(w + 128) : w < 512 ? 255 : w < 896 ? 0 : u8(w - 896)
	} else {
		r: [8]V
		#unroll for i in 0 ..< 8 do r[i] = cast(V)block[i] * cast(V)quant[i]
		ws: [8]V
		when S == 4 {
			c := reduced_pass(r, 1 << 11, 12, 4)
		} else {
			c := reduced_pass(r, 1 << 12, 13, 2)
		}
		#unroll for i in 0 ..< S do ws[i] = c[i]
		when S == 4 {
			o := reduced_pass(common.transpose(ws), 1 << 18 + 128 << 19, 19, 4)
		} else {
			o := reduced_pass(common.transpose(ws), 1 << 19 + 128 << 20, 20, 2)
		}
		px: [8]V
		#unroll for i in 0 ..< S do px[i] = simd.clamp(o[i], 0, 255)
		rows := common.transpose(px)
		#unroll for i in 0 ..< S {
			b := cast(#simd[8]u8)rows[i]
			when S == 4 {
				intrinsics.unaligned_store((^#simd[4]u8)(&out[i * stride]), simd.shuffle(b, b, 0, 1, 2, 3))
			} else {
				intrinsics.unaligned_store((^#simd[2]u8)(&out[i * stride]), simd.shuffle(b, b, 0, 1))
			}
		}
	}
}

// One 1D reduced pass over eight lines at once (s[k] holds coefficient k of
// each line), to S outputs: rounded by BIAS (the +128 folded in for the
// rows) and shifted.
@(private)
reduced_pass :: #force_inline proc "contextless" (s: [8]#simd[8]i32, $BIAS: i32, $SHIFT: u32, $S: int) -> (o: [S]#simd[8]i32) {
	by := (#simd[8]u32)(SHIFT)
	when S == 4 {
		t0 := simd.shl(s[0], 14)
		t2 := s[2] * 15137 + s[6] * -6270
		t10, t12 := t0 + t2 + BIAS, t0 - t2 + BIAS
		o0 := s[7] * -1730 + s[5] * 11893 + s[3] * -17799 + s[1] * 8697
		o2 := s[7] * -4176 + s[5] * -4926 + s[3] * 7373 + s[1] * 20995
		o[0], o[3] = simd.shr(t10 + o2, by), simd.shr(t10 - o2, by)
		o[1], o[2] = simd.shr(t12 + o0, by), simd.shr(t12 - o0, by)
	} else {
		t10 := simd.shl(s[0], 15) + BIAS
		t0 := s[7] * -5906 + s[5] * 6967 + s[3] * -10426 + s[1] * 29692
		o[0], o[1] = simd.shr(t10 + t0, by), simd.shr(t10 - t0, by)
	}
	return
}

// A block's IDCT at its component's size.
@(private)
idct :: #force_inline proc(size: int, out: []u8, stride: int, block: ^[8]#simd[8]i16, quant: ^[8]#simd[8]u16) {
	switch size {
	case 8: idct_block(out, stride, block, quant)
	case 4: idct_reduced(out, stride, block, quant, 4)
	case 2: idct_reduced(out, stride, block, quant, 2)
	case: idct_reduced(out, stride, block, quant, 1)
	}
}
