// Apple ProRes decoding (SMPTE RDD 36): 4:2:2 Proxy/LT/Standard/HQ and 4:4:4
// 4444/4444 XQ with 8- or 16-bit alpha, progressive or interlaced. Slices are
// independent, so the caller's lanes decode them in parallel; each slice
// keeps its coefficients on its own stack and writes only its own samples.
package prores_decoder

import work "deps:oplat/work"
import prores ".."
import common "../../../common"
import "base:intrinsics"
import "core:slice"
import "core:simd"

// A decoded frame, valid until the next decode call on the same decoder.
// Samples are u16 at bit_depth: 10 for 4:2:2 and 12 for 4:4:4, the depths
// the format's 4:2:2 and 4:4:4 profiles are specified for. Alpha has the same
// depth as luma.
Frame :: struct {
	width, height: int,
	bit_depth:     int,
	chroma:        prores.Chroma,
	planes:        [3][]u16, // Y, Cb, Cr
	strides:       [3]int, // in samples
	alpha:         []u16, // nil without alpha
	alpha_stride:  int,
	header:        prores.Frame_Header, // colour, interlacing, encoder
}

// One decoder per stream. Planes and slice records persist across frames and
// grow only when a larger frame arrives.
Decoder :: struct {
	samples: [dynamic]u16, // Y, Cb, Cr and alpha planes, macroblock aligned
	slices:  [dynamic]Slice,
}

@(private)
Slice :: struct {
	data:     []u8,
	mb_x:     i32,
	mb_y:     i32,
	mb_count: i32,
	err:      prores.Error,
}

// Everything a slice needs from its picture: one field of an interlaced
// frame addresses every other row through doubled strides.
@(private)
Picture :: struct {
	slices:     []Slice,
	planes:     [4][^]u16,
	strides:    [4]int,
	scan:       ^[64]u8,
	luma_qmat:  ^[64]u8,
	chroma_qmat: ^[64]u8,
	chroma444:  bool,
	alpha_bits: int,
	rows:       int, // lines of this picture inside the frame
	output:     Output,
	last:       bool, // the frame's last picture
	next:       int, // atomic: the next slice to claim
}

// Sample reconstruction: round(idct * scale) + bias, clipped to [min, max].
@(private)
Output :: struct {
	scale:    f32,
	bias:     f32,
	min, max: f32,
	depth:    uint,
}

init_decoder :: proc(d: ^Decoder) {
	d^ = {
	}
}

destroy_decoder :: proc(d: ^Decoder) {
	delete(d.samples)
	delete(d.slices)
	d^ = {}
}

// A frame being decoded, as lane 0 keeps it between its pictures.
@(private)
Frame_Decode :: struct {
	h:                   prores.Frame_Header,
	mb_width, mb_height: int,
	fields, field:       int,
	luma_w, chroma_w:    int,
	plane_sizes:         [4]int,
	planes:              [4][^]u16,
	output:              Output,
	pictures:            []u8, // the pictures not yet parsed
}

// Every lane of a lane program may make the call, on the same decoder: lane
// 0 parses and returns the frame, and all decode the slices. What the other
// lanes pass as `data` is not read, and they get no frame. Lane 0 with no
// data only passes the sync point.
decode_frame :: proc(d: ^Decoder, data: []u8) -> (f: Frame, err: prores.Error) {
	lane, _ := work.lane_here()
	fd: Frame_Decode
	if lane == 0 do err = begin_frame(d, data, &fd)
	// A picture, or two fields: lane 0 hands each to the other lanes, or
	// tells them there is none.
	for {
		picture: Picture
		job: ^Picture
		if lane == 0 && err == .None {
			err = begin_picture(d, &fd, &picture)
			if err == .None do job = &picture
		}
		work.lane_broadcast(&job)
		if job == nil do break
		last := job.last // read before the sync point: lane 0 reuses the picture after it
		for !work.stopped() {
			i := intrinsics.atomic_add_explicit(&job.next, 1, .Relaxed)
			if i >= len(job.slices) do break
			job.slices[i].err = decode_slice(job, &job.slices[i])
		}
		work.lane_sync()
		if lane == 0 {
			if work.stopped() do err = .Stopped
			for s in picture.slices do if err == .None do err = s.err
		}
		if last do break
	}
	if lane != 0 || err != .None do return {}, err
	h := &fd.h
	f = {
		width        = h.width,
		height       = h.height,
		bit_depth    = int(fd.output.depth),
		chroma       = h.chroma,
		header       = h^,
		strides      = {fd.luma_w, fd.chroma_w, fd.chroma_w},
		alpha_stride = fd.luma_w,
	}
	for i in 0 ..< 3 do f.planes[i] = fd.planes[i][:fd.plane_sizes[i]]
	if h.alpha_bits != 0 do f.alpha = fd.planes[3][:fd.plane_sizes[3]]
	return f, .None
}

// Lane 0's part before the pictures: the header and the planes.
@(private)
begin_frame :: proc(d: ^Decoder, data: []u8, fd: ^Frame_Decode) -> prores.Error {
	h := prores.parse_frame_header(data) or_return
	fd.h = h
	mb_width, mb_height := prores.picture_mbs(h)
	fd.mb_width, fd.mb_height = mb_width, mb_height
	fields := h.interlace == .Progressive ? 1 : 2
	fd.fields = fields
	luma_w, coded_rows := mb_width * 16, mb_height * 16 * fields
	chroma_w := h.chroma == .YUV444 ? luma_w : luma_w / 2
	fd.luma_w, fd.chroma_w = luma_w, chroma_w
	fd.plane_sizes = {luma_w * coded_rows, chroma_w * coded_rows, chroma_w * coded_rows, h.alpha_bits != 0 ? luma_w * coded_rows : 0}
	total := fd.plane_sizes[0] + fd.plane_sizes[1] + fd.plane_sizes[2] + fd.plane_sizes[3]
	if len(d.samples) < total {
		if resize(&d.samples, total) != nil do return .Out_Of_Memory
	}
	offset := 0
	for size, i in fd.plane_sizes {
		fd.planes[i] = raw_data(d.samples[offset:])
		offset += size
	}
	depth: uint = h.chroma == .YUV444 ? 12 : 10
	// Coefficients are in 12-bit sample units around mid-grey. Samples keep
	// clear of the four codes at each end, which SDI reserves.
	fd.output = {
		scale = 1.0 / f32(u32(1) << (12 - depth)),
		bias  = f32(u32(1) << (depth - 1)),
		min   = 4,
		max   = f32(u32(1) << depth - 5),
		depth = depth,
	}
	fd.pictures = fd.h.pictures
	return .None
}

// Lane 0's part before a picture's slices: its header and slice table.
@(private)
begin_picture :: proc(d: ^Decoder, fd: ^Frame_Decode, picture: ^Picture) -> prores.Error {
	h := &fd.h
	mb_width, mb_height, fields, field := fd.mb_width, fd.mb_height, fd.fields, fd.field
	// Slice layout depends on the picture header's slice width, so parse
	// the header with a provisional count, then the actual table.
	if len(fd.pictures) < 8 do return .Invalid_Data
	log2_width := uint(fd.pictures[7] >> 4)
	if log2_width > 3 do return .Unsupported
	per_row := prores.slices_per_row(mb_width, log2_width)
	count := per_row * mb_height
	p, rest := prores.parse_picture_header(fd.pictures, count) or_return
	fd.pictures = rest
	clear(&d.slices)
	if reserve(&d.slices, count) != nil do return .Out_Of_Memory
	at := 0
	for mb_y in 0 ..< mb_height {
		mb_x := 0
		for mb_x < mb_width {
			n := prores.slice_mb_count(mb_width, mb_x, log2_width)
			size := int(prores.be16(p.slice_sizes[len(d.slices) * 2:]))
			if size > len(p.slices) - at do return .Invalid_Data
			append(&d.slices, Slice{data = p.slices[at:][:size], mb_x = i32(mb_x), mb_y = i32(mb_y), mb_count = i32(n)})
			at += size
			mb_x += n
		}
	}
	// A field starts on its parity row and steps over the other field.
	parity := fields == 1 ? 0 : field ~ (h.interlace == .Bottom_First ? 1 : 0)
	rows := fields == 1 ? h.height : (h.height + 1 - parity) / 2
	picture^ = {
		slices      = d.slices[:],
		scan        = fields == 1 ? &prores.PROGRESSIVE_SCAN : &prores.INTERLACED_SCAN,
		luma_qmat   = &h.luma_qmat,
		chroma_qmat = &h.chroma_qmat,
		chroma444   = h.chroma == .YUV444,
		alpha_bits  = h.alpha_bits,
		rows        = rows,
		output      = fd.output,
		last        = field == fields - 1,
	}
	widths := [4]int{fd.luma_w, fd.chroma_w, fd.chroma_w, fd.luma_w}
	for i in 0 ..< 4 {
		picture.strides[i] = widths[i] * fields
		picture.planes[i] = fd.planes[i][parity * widths[i]:]
	}
	fd.field += 1
	return .None
}

@(private)
decode_slice :: proc(p: ^Picture, s: ^Slice) -> prores.Error {
	d := s.data
	if len(d) < 6 do return .Invalid_Data
	header := int(d[0] >> 3)
	if header < 6 || header > len(d) || d[1] == 0 || d[1] > 224 do return .Invalid_Data
	scale := f32(prores.qscale(d[1]))
	sizes: [4]int
	sizes[0], sizes[1] = int(prores.be16(d[2:])), int(prores.be16(d[4:]))
	rest := len(d) - header - sizes[0] - sizes[1]
	if rest < 0 do return .Invalid_Data
	sizes[2] = header > 7 ? int(prores.be16(d[6:])) : rest
	sizes[3] = rest - sizes[2]
	if sizes[3] < 0 do return .Invalid_Data
	data := d[header:]

	// Up to 8 macroblocks of 4 blocks per component; one component at a time.
	coefficients: [prores.MAX_SLICE_MBS * 4 * 8]#simd[8]i32 = ---
	mbs := int(s.mb_count)
	x, y := int(s.mb_x) * 16, int(s.mb_y) * 16
	chroma_blocks := p.chroma444 ? 4 : 2
	for component in 0 ..< 3 {
		blocks := mbs * (component == 0 ? 4 : chroma_blocks)
		coeffs := slice.reinterpret([]i32, coefficients[:blocks * 8])
		intrinsics.mem_zero(raw_data(coeffs), len(coeffs) * size_of(i32))
		r := common.bit_reader(data[:sizes[component]])
		data = data[sizes[component]:]
		decode_coefficients(&r, coeffs, uint(intrinsics.count_trailing_zeros(blocks)), p.scan) or_return
		qmat := component == 0 ? p.luma_qmat : p.chroma_qmat
		weights: [8]F8 = ---
		for v in 0 ..< 8 {
			q := qmat[v * 8:]
			weights[v] = F8{f32(q[0]), f32(q[1]), f32(q[2]), f32(q[3]), f32(q[4]), f32(q[5]), f32(q[6]), f32(q[7])} * scale
		}
		stride := p.strides[component]
		if component == 0 {
			// Luma blocks: top-left, top-right, bottom-left, bottom-right.
			for mb in 0 ..< mbs {
				dst := p.planes[0][y * stride + x + mb * 16:]
				for b in 0 ..< 4 {
					idct_put(coefficients[(mb * 4 + b) * 8:][:8], &weights, dst[(b >> 1) * 8 * stride + (b & 1) * 8:], stride, p.output)
				}
			}
		} else {
			// Chroma blocks run down each 8-sample column of the macroblock.
			cx := p.chroma444 ? x : x / 2
			for column in 0 ..< blocks / 2 {
				dst := p.planes[component][y * stride + cx + column * 8:]
				idct_put(coefficients[column * 16:][:8], &weights, dst, stride, p.output)
				idct_put(coefficients[column * 16 + 8:][:8], &weights, dst[8 * stride:], stride, p.output)
			}
		}
	}
	if p.alpha_bits != 0 {
		stride := p.strides[3]
		r := common.bit_reader(data[:sizes[3]])
		visible := min(16, p.rows - y)
		decode_alpha(&r, p.planes[3][y * stride + x:], stride, mbs * 16, visible, p.alpha_bits, p.output.depth) or_return
	}
	return .None
}

// Big-endian bit cache: `cache` holds `count` unread bits MSB-first. Bytes
// past the end read as zero; `left` going negative marks an overrun.
// One adaptive codeword: a Rice code with a short unary prefix, switching
// to exp-Golomb for longer prefixes (codebook layout in prores.odin).
@(private)
read_codeword :: #force_inline proc(r: ^common.Bit_Reader, codebook: u8) -> u32 {
	common.refill_bits(r)
	switch_bits := u32(codebook & 3)
	rice := uint(codebook >> 5)
	exp_order := u32(codebook >> 2) & 7
	q := u32(intrinsics.count_leading_zeros(r.cache))
	if q > switch_bits {
		n := exp_order - switch_bits + q << 1
		if n > 32 {
			r.left = -1 // longer than any valid code: corrupt data
			return 0
		}
		v := u32(r.cache >> (64 - n)) - 1 << exp_order + (switch_bits + 1) << rice
		common.skip_bits(r, int(n))
		return v
	}
	common.skip_bits(r, int(q) + 1)
	if rice == 0 do return q
	v := q << rice + u32(r.cache >> (64 - rice))
	common.skip_bits(r, int(rice))
	return v
}

// Coefficients of one component of a slice, interleaved across its blocks:
// every block's DC, then each scan position for every block in turn.
@(private)
decode_coefficients :: proc(r: ^common.Bit_Reader, out: []i32, log2_blocks: uint, scan: ^[64]u8) -> prores.Error #no_bounds_check {
	blocks := 1 << log2_blocks
	// DC: the first absolutely, the rest as differences whose sign persists
	// until a zero difference.
	code := read_codeword(r, prores.FIRST_DC_CODEBOOK)
	dc := i32(code >> 1) ~ -i32(code & 1)
	out[0] = dc
	code = 5
	sign: i32
	for b in 1 ..< blocks {
		code = read_codeword(r, prores.DC_CODEBOOKS[min(code, 6)])
		sign = code == 0 ? 0 : sign ~ -i32(code & 1)
		dc += (i32((code + 1) >> 1) ~ sign) - sign
		out[b * 64] = dc
	}
	// AC: (run, level, sign) triples with codebooks adapted to the previous
	// run and level; trailing zero padding ends the component.
	mask := blocks - 1
	limit := 64 << log2_blocks
	pos := mask
	run, level: u32 = 4, 2
	for {
		if r.left <= 0 do break
		common.refill_bits(r)
		if r.left < 32 && r.cache >> uint(64 - r.left) == 0 do break
		run = read_codeword(r, prores.RUN_CODEBOOKS[min(run, 15)])
		pos += int(run) + 1
		if pos >= limit do return .Invalid_Data
		level = read_codeword(r, prores.LEVEL_CODEBOOKS[min(level, 9)]) + 1
		negative := -i32(common.read_bits(r, 1))
		out[(pos & mask) << 6 + int(scan[pos >> log2_blocks])] = (i32(level) ~ negative) - negative
	}
	return r.left < 0 ? .Invalid_Data : .None
}

// Alpha: raster order over the slice's 16 rows, each value a difference
// (modulo 2^bits) from the previous one, either full width or a short signed
// step, with runs of repeated values. Encoders may stop after the last row
// inside the picture (then only zero padding follows); the uncoded rows
// below it repeat the last value.
@(private)
decode_alpha :: proc(r: ^common.Bit_Reader, dst: [^]u16, stride, width, visible_rows, bits: int, depth: uint) -> prores.Error {
	mask := u32(1) << uint(bits) - 1
	short := uint(bits == 16 ? 7 : 4)
	total, visible := width * 16, width * visible_rows
	value := mask
	at := 0
	put :: #force_inline proc(dst: [^]u16, stride, width, at: int, v: u16) {
		dst[at / width * stride + at % width] = v
	}
	// Scale to the output depth by replicating the top bits.
	scaled :: #force_inline proc(v: u32, bits: int, depth: uint) -> u16 {
		return bits == 16 ? u16(v >> (16 - depth)) : u16(v << (depth - 8) | v >> (16 - depth))
	}
	ended :: #force_inline proc(r: ^common.Bit_Reader, at, total, visible: int) -> bool {
		if at >= total do return true
		if at < visible do return false
		common.refill_bits(r)
		return r.left <= 0 || r.left < 32 && r.cache >> uint(64 - r.left) == 0
	}
	outer: for !ended(r, at, total, visible) {
		for {
			step: u32
			if common.read_bits(r, 1) == 1 {
				step = common.read_bits(r, bits)
			} else {
				v := common.read_bits(r, int(short))
				step = (v + 2) >> 1
				if v & 1 != 0 do step = -step
			}
			value = (value + step) & mask
			put(dst, stride, width, at, scaled(value, bits, depth))
			at += 1
			if ended(r, at, total, visible) do break outer
			if common.read_bits(r, 1) == 0 do break
		}
		run := int(common.read_bits(r, 4))
		if run == 0 do run = int(common.read_bits(r, 11))
		v := scaled(value, bits, depth)
		end := min(at + run, total)
		for ; at < end; at += 1 do put(dst, stride, width, at, v)
		if r.left < 0 do break
	}
	if r.left < 0 || at < visible do return .Invalid_Data
	v := scaled(value, bits, depth)
	for ; at < total; at += 1 do put(dst, stride, width, at, v)
	return .None
}

@(private)
F8 :: #simd[8]f32

// Orthonormal 8-point DCT basis: BASIS[u][x] = c(u)/2 * cos((2x+1)u*pi/16).
@(private, rodata)
BASIS := [8][8]f32 {
	{0.35355339, 0.35355339, 0.35355339, 0.35355339, 0.35355339, 0.35355339, 0.35355339, 0.35355339},
	{0.49039264, 0.41573481, 0.27778512, 0.09754516, -0.09754516, -0.27778512, -0.41573481, -0.49039264},
	{0.46193977, 0.19134172, -0.19134172, -0.46193977, -0.46193977, -0.19134172, 0.19134172, 0.46193977},
	{0.41573481, -0.09754516, -0.49039264, -0.27778512, 0.27778512, 0.49039264, 0.09754516, -0.41573481},
	{0.35355339, -0.35355339, -0.35355339, 0.35355339, 0.35355339, -0.35355339, -0.35355339, 0.35355339},
	{0.27778512, -0.49039264, 0.09754516, 0.41573481, -0.41573481, -0.09754516, 0.49039264, -0.27778512},
	{0.19134172, -0.46193977, 0.46193977, -0.19134172, -0.19134172, 0.46193977, -0.46193977, 0.19134172},
	{0.09754516, -0.27778512, 0.41573481, -0.49039264, 0.49039264, -0.41573481, 0.27778512, -0.09754516},
}

// Dequantizes one block (coefficients in raster order) and writes its 8x8
// inverse transform. Vectors hold the eight x positions of a row: the row
// pass weights the basis rows by each coded row's coefficients, the column
// pass combines rows up to the last nonzero one (often only the DC row).
@(private)
idct_put :: proc(block: []#simd[8]i32, weights: ^[8]F8, dst: [^]u16, stride: int, o: Output) #no_bounds_check {
	basis := transmute([8]F8)BASIS
	rows: [8]F8
	last := -1
	for v in 0 ..< 8 {
		coded := block[v]
		if simd.reduce_or(coded) == 0 do continue
		f := simd.to_array(cast(F8)coded * weights[v])
		rows[v] = F8(f[0]) * basis[0] + F8(f[1]) * basis[1] + F8(f[2]) * basis[2] + F8(f[3]) * basis[3] + F8(f[4]) * basis[4] + F8(f[5]) * basis[5] + F8(f[6]) * basis[6] + F8(f[7]) * basis[7]
		last = v
	}
	for y in 0 ..< 8 {
		acc: F8
		for v in 0 ..= last do acc += F8(BASIS[v][y]) * rows[v]
		s := simd.clamp(simd.nearest(acc * F8(o.scale)) + F8(o.bias), F8(o.min), F8(o.max))
		out := simd.to_array(cast(#simd[8]u16)s)
		copy(dst[y * stride:][:8], out[:])
	}
}
