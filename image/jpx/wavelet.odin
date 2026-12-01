package jpx

import common "../../common"
import "base:intrinsics"
import "base:runtime"
import "core:mem/virtual"
import "core:simd"

// A tile from its packets to samples: code blocks into their bands, the
// inverse wavelet transform (T.800 annex F), the inverse component
// transform (annex G), the level shift, and the caller's samples.

@(private)
decode_tile :: proc(d: ^Decoder, t: int, samples: []$T, info: Info) -> Error {
	if len(d.tiles[t].parts) == 0 do return .None
	arena := virtual.Arena{flags = {.Single_Thread}} // this tile's, on this thread
	if virtual.arena_init_growing(&arena) != nil do return .Out_Of_Memory
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	s := new(Tile_State, a)
	if s == nil do return .Out_Of_Memory
	build_tile(d, t, s, a) or_return
	read_packets(d, s) or_return
	p := s.params
	// With a reduction, each component is its highest resolution decoded,
	// and the tile its area at that scale; the packets were read whole.
	r := d.reduce
	for c in 0 ..< d.n {
		tc := &s.comps[c]
		tc.levels = p.coding[c].levels - r
		if tc.levels < 0 do return .Unsupported
		tc.x0, tc.y0, tc.x1, tc.y1 = res_rect(tc, r)
	}
	s.x0, s.y0, s.x1, s.y1 = ceil_pow2(s.x0, r), ceil_pow2(s.y0, r), ceil_pow2(s.x1, r), ceil_pow2(s.y1, r)

	// Each component's coefficients, w * h: i32 for 5/3, and for 9/7 f32
	// in the same storage, which the level shift turns into i32 in place.
	coeffs: [MAX_COMPONENTS][]i32
	scratch: [dynamic]u8
	scratch.allocator = a
	for c in 0 ..< d.n {
		tc := &s.comps[c]
		w, h := tc.x1 - tc.x0, tc.y1 - tc.y0
		if w <= 0 || h <= 0 do continue
		e: runtime.Allocator_Error
		coeffs[c], e = make([]i32, w * h, a)
		if e != nil do return .Out_Of_Memory
		decode_blocks(s, c, coeffs[c], &scratch, a) or_return
		inverse_wavelet(s, c, coeffs[c], a) or_return
	}

	// The inverse component transform: the first three components.
	if p.mct && d.n >= 3 {
		w0, h0 := s.comps[0].x1 - s.comps[0].x0, s.comps[0].y1 - s.comps[0].y0
		same := true
		for c in 1 ..< 3 do if s.comps[c].x1 - s.comps[c].x0 != w0 || s.comps[c].y1 - s.comps[c].y0 != h0 || p.coding[c].reversible != p.coding[0].reversible do same = false
		if same && p.coding[0].reversible {
			c0, c1, c2 := coeffs[0][:w0 * h0], coeffs[1][:w0 * h0], coeffs[2][:w0 * h0]
			for i in 0 ..< w0 * h0 {
				y, u, v := c0[i], c1[i], c2[i]
				g := y - ((u + v) >> 2)
				c0[i], c1[i], c2[i] = v + g, g, u + g
			}
		} else if same {
			c0, c1, c2 := transmute([]f32)coeffs[0][:w0 * h0], transmute([]f32)coeffs[1][:w0 * h0], transmute([]f32)coeffs[2][:w0 * h0]
			for i in 0 ..< w0 * h0 {
				y, u, v := c0[i], c1[i], c2[i]
				c0[i] = y + (v * 1.402)
				c1[i] = y - (u * 0.34413) - (v * 0.71414)
				c2[i] = y + (u * 1.772)
			}
		}
	}

	// The level shift and clamp, to the component's range (unsigned).
	for c in 0 ..< d.n {
		v := coeffs[c]
		if v == nil do continue
		prec := d.comps[c].precision
		half := i32(1) << uint(prec - 1)
		// Signed samples are offset to unsigned for the output.
		shift, lo, hi := half, i32(0), 2 * half - 1
		if d.comps[c].signed do shift, lo, hi = 0, -half, half - 1
		out_offset := d.comps[c].signed ? half : 0
		if p.coding[c].reversible {
			for &x in v do x = clamp(x + shift, lo, hi) + out_offset
		} else {
			f := transmute([]f32)v
			for i in 0 ..< len(v) do v[i] = clamp(round_even(f[i]) + shift, lo, hi) + out_offset
		}
	}
	return write_samples(d, s, &coeffs, samples, info, a)
}

// Each code block's values into its place in the component's band, as
// coefficients: halved for 5/3, times half the step size for 9/7.
@(private)
decode_blocks :: proc(s: ^Tile_State, c: int, coeffs: []i32, scratch: ^[dynamic]u8, a: runtime.Allocator) -> Error {
	tc := &s.comps[c]
	cs := &s.params.coding[c]
	w, h := tc.x1 - tc.x0, tc.y1 - tc.y0
	floats := transmute([]f32)coeffs
	bd: Block_Decoder
	max_w, max_h := 1 << uint(cs.xcb), 1 << uint(cs.ycb)
	values := make([]i32, max_w * max_h, a)
	flags := make([]u32, (max_w + 2) * ((max_h + 3) / 4 + 2), a)
	if values == nil || flags == nil do return .Out_Of_Memory
	for r in 0 ..= tc.levels {
		res := &s.res[tc.res[0] + r]
		for bi in res.bands[0] ..< res.bands[1] {
			band := &s.bands[bi]
			// Where the band lies in the component's coefficients: LL at the
			// top left, HL right of the resolution below, LH under it.
			ox, oy := 0, 0
			if r > 0 {
				prev := &s.res[tc.res[0] + r - 1]
				if band.orient & 1 != 0 do ox = prev.x1 - prev.x0
				if band.orient & 2 != 0 do oy = prev.y1 - prev.y0
			}
			step := 0.5 * band.stepsize
			for k in 0 ..< res.pw * res.ph {
				pb := &s.prec[band.precincts + k]
				for j in 0 ..< pb.cw * pb.ch {
					blk := &s.blocks[pb.blocks + j]
					if blk.first < 0 do continue
					bw, bh := blk.x1 - blk.x0, blk.y1 - blk.y0
					bd.w, bd.h, bd.stride, bd.orient = bw, bh, bw + 2, band.orient
					bd.values = values[:bw * bh]
					bd.flags = flags[:(bw + 2) * ((bh + 3) / 4 + 2)]
					intrinsics.mem_zero(raw_data(bd.values), len(bd.values) * size_of(i32))
					intrinsics.mem_zero(raw_data(bd.flags), len(bd.flags) * size_of(u32))
					decode_block(s, &bd, blk, cs.style, s.params.roi[c], scratch)
					x0, y0 := blk.x0 - band.x0 + ox, blk.y0 - band.y0 + oy
					assert(x0 >= 0 && y0 >= 0 && x0 + bw <= w && y0 + bh <= h)
					copy_block(bd.values, coeffs, floats, x0, y0, bw, bh, w, cs.reversible, step)
				}
			}
		}
	}
	return .None
}

@(private)
copy_block :: #force_inline proc "contextless" (#no_alias src: []i32, coeffs: []i32, floats: []f32, x0, y0, bw, bh, w: int, reversible: bool, step: f32) #no_bounds_check {
	if reversible {
		for y in 0 ..< bh {
			srow := src[y * bw:]
			drow := coeffs[(y0 + y) * w + x0:]
			for x in 0 ..< bw do drow[x] = srow[x] / 2
		}
	} else {
		for y in 0 ..< bh {
			srow := src[y * bw:]
			drow := floats[(y0 + y) * w + x0:]
			for x in 0 ..< bw do drow[x] = f32(srow[x]) * step
		}
	}
}

// The inverse transform of a component, level by level: its rows, then its
// columns, LANES lines at a time.
@(private)
inverse_wavelet :: proc(s: ^Tile_State, c: int, coeffs: []i32, a: runtime.Allocator) -> Error {
	tc := &s.comps[c]
	cs := &s.params.coding[c]
	w, h := tc.x1 - tc.x0, tc.y1 - tc.y0
	if tc.levels == 0 do return .None
	if cs.reversible {
		line := make([]I8, max(w, h) + 2, a)
		if line == nil do return .Out_Of_Memory
		for r in 1 ..= tc.levels {
			res, prev := &s.res[tc.res[0] + r], &s.res[tc.res[0] + r - 1]
			rw, rh := res.x1 - res.x0, res.y1 - res.y0
			sw, sh := prev.x1 - prev.x0, prev.y1 - prev.y0
			for y := 0; y < rh; y += LANES do idwt53(coeffs, y * w, 1, w, min(LANES, rh - y), rw, sw, res.x0 & 1, line)
			for x := 0; x < rw; x += LANES do idwt53(coeffs, x, w, 1, min(LANES, rw - x), rh, sh, res.y0 & 1, line)
		}
	} else {
		floats := transmute([]f32)coeffs
		line := make([]F8, max(w, h) + 2, a)
		if line == nil do return .Out_Of_Memory
		for r in 1 ..= tc.levels {
			res, prev := &s.res[tc.res[0] + r], &s.res[tc.res[0] + r - 1]
			rw, rh := res.x1 - res.x0, res.y1 - res.y0
			sw, sh := prev.x1 - prev.x0, prev.y1 - prev.y0
			for y := 0; y < rh; y += LANES do idwt97(floats, y * w, 1, w, min(LANES, rh - y), rw, sw, res.x0 & 1, line)
			for x := 0; x < rw; x += LANES do idwt97(floats, x, w, 1, min(LANES, rw - x), rh, sh, res.y0 & 1, line)
		}
	}
	return .None
}

// Each output channel, row by row, from its component's sample covering
// each position, or through the palette; in the channels' order (cdef).
// In u8, a sample of precision p is scaled by 255 / (2^p - 1), rounded.
@(private)
write_samples :: proc(d: ^Decoder, s: ^Tile_State, values: ^[MAX_COMPONENTS][]i32, samples: []$T, info: Info, a: runtime.Allocator) -> Error #no_bounds_check {
	tw, th := s.x1 - s.x0, s.y1 - s.y0
	if tw <= 0 || th <= 0 do return .None
	channels := info.components
	row_stride := info.width * channels
	base := ((s.y0 - info.y0) * info.width + s.x0 - info.x0) * channels
	assert(base >= 0 && base + (th - 1) * row_stride + (tw - 1) * channels + channels <= len(samples))
	xmap := make([]int, tw, a)
	if xmap == nil do return .Out_Of_Memory
	pl := &d.palette
	for k in 0 ..< channels {
		i := d.reordered && d.order[k] < channels ? d.order[k] : k
		comp, column := i, -1
		if pl.channels > 0 do comp, column = min(pl.map_[i].component, d.n - 1), pl.map_[i].column
		top := u32(1) << uint(info.precision[i]) - 1
		scale := u8_scale(top)
		dst := samples[base + k:]
		v := values[comp]
		if v == nil {
			for y in 0 ..< th do for j in 0 ..< tw do dst[y * row_stride + j * channels] = 0
			continue
		}
		tc := &s.comps[comp]
		cw, ch := tc.x1 - tc.x0, tc.y1 - tc.y0
		assert(len(v) >= cw * ch)
		dx, dy := d.comps[comp].dx, d.comps[comp].dy
		for &m, j in xmap do m = clamp((s.x0 + j) / dx - tc.x0, 0, cw - 1)
		for y in s.y0 ..< s.y1 {
			src := v[clamp(y / dy - tc.y0, 0, ch - 1) * cw:]
			out := dst[(y - s.y0) * row_stride:]
			if column >= 0 {
				col := min(column, pl.columns - 1)
				assert(pl.entries > 0 && pl.entries * pl.columns <= len(pl.values))
				for m, j in xmap do out[j * channels] = sample(T, pl.values[clamp(int(src[m]), 0, pl.entries - 1) * pl.columns + col], top, scale)
			} else if top == 255 {
				// Eight bits: scaling to 255 is the identity.
				for m, j in xmap do out[j * channels] = T(src[m])
			} else {
				for m, j in xmap do out[j * channels] = sample(T, u32(src[m]), top, scale)
			}
		}
	}
	return .None
}

// A sample of top value `top` as T: itself in u16, and in u8 scaled to 255,
// (v * 510 + top) / (2 * top), as a multiply by `scale` (u8_scale) and a
// shift, which equals the division for every v and top to 16 bits.
@(private)
sample :: #force_inline proc "contextless" ($T: typeid, v, top: u32, scale: u64) -> T {
	when T == u8 {
		return u8(u64(min(v, top) * 510 + top) * scale >> 42)
	} else {
		return u16(v)
	}
}

// 2^42 / (2 * top), rounded up: (v * 510 + top) is below 2^25 and 2 * top
// below 2^17, so the product's error stays under 2^42.
@(private)
u8_scale :: #force_inline proc "contextless" (top: u32) -> u64 {
	d := u64(2 * top)
	return ((u64(1) << 42) + d - 1) / d
}

// Round to nearest, ties to even, as lrintf in the default mode: past 2^23
// an f32 is an integer, so adding and taking away 1.5 * 2^23 rounds it.
// Beyond ±2^22 (and NaN) it is held there, past any sample's range.
@(private)
round_even :: #force_inline proc "contextless" (f: f32) -> i32 {
	LIMIT :: f32(1 << 22)
	MAGIC :: f32(12582912)
	x := f
	if !(x >= -LIMIT) do x = -LIMIT
	if !(x <= LIMIT) do x = LIMIT
	return i32((x + MAGIC) - MAGIC)
}

// The inverse transforms work on LANES lines at once, one in each lane.
@(private)
LANES :: 8
@(private)
I8 :: #simd[LANES]i32
@(private)
F8 :: #simd[LANES]f32
@(private)
U8 :: #simd[LANES]u32

// `count` lines of `n` samples from v at `base`, the samples `along`
// apart and the lines `across`: low-pass first (`sn` of them), then the
// high-pass. Into p interleaved, sample k at p[k + 1] (low i at 2i + cas,
// high i at 2i + 1 - cas; `cas` 1 where the line starts on an odd
// coordinate), with p[0] and p[n + 1] free for the mirrored edges.
// When `scaled` is true (f32 9/7), low-pass samples are scaled by K and
// high-pass samples by OpenJPEG's two_invK while loading.
@(private)
gather :: proc(#no_alias v: []$E, base, along, across, count, n, sn, cas: int, #no_alias p: []#simd[LANES]E, $scaled: bool) #no_bounds_check {
	V :: #simd[LANES]E
	assert(count >= 1 && count <= LANES && base >= 0 && base + (count - 1) * across + (n - 1) * along < len(v) && len(p) >= n + 2)
	scale_lo :: V(E(1.230174105)) when scaled else V(1)
	scale_hi :: V(E(1.625732422)) when scaled else V(1)
	dn := n - sn
	if across == 1 && count == LANES {
		for i in 0 ..< sn {
			vec := intrinsics.unaligned_load((^V)(&v[base + i * along]))
			when scaled do vec *= scale_lo
			p[2 * i + cas + 1] = vec
		}
		for i in 0 ..< dn {
			vec := intrinsics.unaligned_load((^V)(&v[base + (sn + i) * along]))
			when scaled do vec *= scale_hi
			p[2 * i + 2 - cas] = vec
		}
	} else if along == 1 && count == LANES {
		i := 0
		for ; i + LANES <= sn; i += LANES {
			tile: [LANES]V = ---
			#unroll for j in 0 ..< LANES do tile[j] = intrinsics.unaligned_load((^V)(&v[base + j * across + i]))
			tile = common.transpose(tile)
			#unroll for k in 0 ..< LANES {
				vec := tile[k]
				when scaled do vec *= scale_lo
				p[2 * (i + k) + cas + 1] = vec
			}
		}
		for ; i < sn; i += 1 {
			lanes: [LANES]E = ---
			#unroll for j in 0 ..< LANES do lanes[j] = v[base + j * across + i]
			vec := transmute(V)lanes
			when scaled do vec *= scale_lo
			p[2 * i + cas + 1] = vec
		}
		i = 0
		for ; i + LANES <= dn; i += LANES {
			tile: [LANES]V = ---
			#unroll for j in 0 ..< LANES do tile[j] = intrinsics.unaligned_load((^V)(&v[base + j * across + sn + i]))
			tile = common.transpose(tile)
			#unroll for k in 0 ..< LANES {
				vec := tile[k]
				when scaled do vec *= scale_hi
				p[2 * (i + k) + 2 - cas] = vec
			}
		}
		for ; i < dn; i += 1 {
			lanes: [LANES]E = ---
			#unroll for j in 0 ..< LANES do lanes[j] = v[base + j * across + sn + i]
			vec := transmute(V)lanes
			when scaled do vec *= scale_hi
			p[2 * i + 2 - cas] = vec
		}
	} else {
		load :: #force_inline proc(v: []$E, at, across, count: int) -> #simd[LANES]E #no_bounds_check {
			lanes: [LANES]E
			for j in 0 ..< count do lanes[j] = v[at + j * across]
			return transmute(#simd[LANES]E)lanes
		}
		for i in 0 ..< sn {
			vec := load(v, base + i * along, across, count)
			when scaled do vec *= scale_lo
			p[2 * i + cas + 1] = vec
		}
		for i in 0 ..< dn {
			vec := load(v, base + (sn + i) * along, across, count)
			when scaled do vec *= scale_hi
			p[2 * i + 2 - cas] = vec
		}
	}
}

// The reconstructed lines back, sample k from p[k + 1].
@(private)
scatter :: proc(#no_alias v: []$E, base, along, across, count, n: int, #no_alias p: []#simd[LANES]E) #no_bounds_check {
	V :: #simd[LANES]E
	if across == 1 && count == LANES {
		for k in 0 ..< n do intrinsics.unaligned_store((^V)(&v[base + k * along]), p[k + 1])
	} else if along == 1 && count == LANES {
		k := 0
		for ; k + LANES <= n; k += LANES {
			tile: [LANES]V = ---
			#unroll for m in 0 ..< LANES do tile[m] = p[k + m + 1]
			tile = common.transpose(tile)
			#unroll for j in 0 ..< LANES do intrinsics.unaligned_store((^V)(&v[base + j * across + k]), tile[j])
		}
		for ; k < n; k += 1 {
			lanes := transmute([LANES]E)p[k + 1]
			#unroll for j in 0 ..< LANES do v[base + j * across + k] = lanes[j]
		}
	} else {
		for k in 0 ..< n {
			lanes := transmute([LANES]E)p[k + 1]
			for j in 0 ..< count do v[base + k * along + j * across] = lanes[j]
		}
	}
}

// Before a lifting step, the samples past each edge, mirrored: -1 is 1 and
// n is n - 2. A step updates one parity and reads the other, so these hold
// through it.
@(private)
mirror :: #force_inline proc "contextless" (p: []$V, n: int) #no_bounds_check {
	p[0], p[n + 1] = p[2], p[n - 1]
}

// The 5/3 inverse (F.3.8.1, lifting) of `count` lines, in place.
@(private)
idwt53 :: proc(#no_alias v: []i32, base, along, across, count, n, sn, cas: int, #no_alias line: []I8) #no_bounds_check {
	if n <= 0 do return
	if n == 1 {
		if cas == 1 do for j in 0 ..< count do v[base + j * across] /= 2
		return
	}
	p := line[:n + 2]
	gather(v, base, along, across, count, n, sn, cas, p, false)
	TWO :: I8(2)
	mirror(p, n)
	for k := cas + 1; k <= n; k += 2 do p[k] -= simd.shr_masked(p[k - 1] + p[k + 1] + TWO, U8(2))
	mirror(p, n)
	for k := 2 - cas; k <= n; k += 2 do p[k] += simd.shr_masked(p[k - 1] + p[k + 1], U8(1))
	scatter(v, base, along, across, count, n, p)
}

// The 9/7 inverse of `count` lines, as OpenJPEG computes it in f32: the
// low-pass times K, the high-pass times 1.625732422 (its "two_invK"), then
// the four lifting steps, each w + (left + right) * c.
@(private)
idwt97 :: proc(#no_alias v: []f32, base, along, across, count, n, sn, cas: int, #no_alias line: []F8) #no_bounds_check {
	dn := n - sn
	if cas == 0 && !(dn > 0 || sn > 1) do return
	if cas == 1 && !(sn > 0 || dn > 1) do return
	p := line[:n + 2]
	gather(v, base, along, across, count, n, sn, cas, p, true)
	lift :: #force_inline proc "contextless" (p: []F8, n, first: int, c: f32) #no_bounds_check {
		mirror(p, n)
		cv := F8(c)
		for k := first + 1; k <= n; k += 2 do p[k] = p[k] + ((p[k - 1] + p[k + 1]) * cv)
	}
	lift(p, n, cas, -0.443506852)
	lift(p, n, 1 - cas, -0.882911075)
	lift(p, n, cas, 0.052980118)
	lift(p, n, 1 - cas, 1.586134342)
	scatter(v, base, along, across, count, n, p)
}
