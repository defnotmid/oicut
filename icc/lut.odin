package icc

import "base:runtime"

// lut8 (mft1), lut16 (mft2), lutAtoB (mAB) and lutBtoA (mBA) tags, read
// into one Lut each, every offset and count checked here.
@(private)
read_lut :: proc(t: []u8, lab_pcs: bool, allocator: runtime.Allocator) -> (l: Lut, err: Error) {
	if len(t) < 32 do return {}, .Invalid
	defer if err != .None do destroy_lut(&l, allocator)
	l.inputs, l.outputs = int(t[8]), int(t[9])
	if l.inputs < 1 || l.inputs > 15 || l.outputs < 1 || l.outputs > 15 do return l, .Invalid
	switch be_u32(t, 0) {
	case sig("mft1"), sig("mft2"):
		wide := be_u32(t, 0) == sig("mft2")
		l.kind = wide ? .Lut16 : .Lut8
		l.legacy_lab = wide && lab_pcs
		points := int(t[10])
		if points < 2 do return l, .Invalid
		for r in 0 ..< 3 do for c in 0 ..< 3 do l.mat[r][c] = s15(t, 12 + 4 * (3 * r + c))
		l.has_matrix = l.inputs == 3
		ins, outs, size, at := 256, 256, 1, 48
		if wide {
			if len(t) < 52 do return l, .Invalid
			ins, outs = int(be_u16(t, 48)), int(be_u16(t, 50))
			if ins < 2 || ins > 4096 || outs < 2 || outs > 4096 do return l, .Invalid
			size, at = 2, 52
		}
		n := clut_count(points, l.inputs, l.outputs) or_return
		if at + size * (ins * l.inputs + n + outs * l.outputs) > len(t) do return l, .Invalid
		for i in 0 ..< l.inputs {
			l.a[i] = table_curve(t[at:], ins, size, allocator) or_return
			at += ins * size
		}
		l.has_a = true
		for i in 0 ..< l.inputs do l.grid[i] = points
		l.clut = read_clut(t[at:], n, size, allocator) or_return
		at += n * size
		for i in 0 ..< l.outputs {
			l.b[i] = table_curve(t[at:], outs, size, allocator) or_return
			at += outs * size
		}
		l.has_b = true
	case sig("mAB "), sig("mBA "):
		l.kind = be_u32(t, 0) == sig("mAB ") ? .A_To_B : .B_To_A
		b_at, matrix_at, m_at, clut_at, a_at := int(be_u32(t, 12)), int(be_u32(t, 16)), int(be_u32(t, 20)), int(be_u32(t, 24)), int(be_u32(t, 28))
		// The A curves are on the device side, the B curves on the PCS side.
		device, pcs := l.inputs, l.outputs
		if l.kind == .B_To_A do device, pcs = l.outputs, l.inputs
		if b_at == 0 do return l, .Invalid
		read_curves(t, b_at, pcs, &l.b, allocator) or_return
		l.has_b = true
		if m_at != 0 {
			if pcs != 3 do return l, .Invalid
			read_curves(t, m_at, 3, &l.m, allocator) or_return
			l.has_m = true
		}
		if matrix_at != 0 {
			if pcs != 3 || matrix_at > len(t) - 48 do return l, .Invalid
			for r in 0 ..< 3 {
				for c in 0 ..< 3 do l.mat[r][c] = s15(t, matrix_at + 4 * (3 * r + c))
				l.mat[r][3] = s15(t, matrix_at + 36 + 4 * r)
			}
			l.has_matrix = true
		}
		if a_at != 0 {
			read_curves(t, a_at, device, &l.a, allocator) or_return
			l.has_a = true
		}
		if clut_at != 0 {
			if clut_at > len(t) - 20 do return l, .Invalid
			n := 1
			for i in 0 ..< l.inputs {
				l.grid[i] = int(t[clut_at + i])
				if l.grid[i] < 2 do return l, .Invalid
				n *= l.grid[i]
				if n > MAX_CLUT do return l, .Invalid
			}
			n *= l.outputs
			if n > MAX_CLUT do return l, .Invalid
			size := int(t[clut_at + 16])
			if size != 1 && size != 2 do return l, .Invalid
			if clut_at + 20 + n * size > len(t) do return l, .Invalid
			l.clut = read_clut(t[clut_at + 20:], n, size, allocator) or_return
		} else if l.inputs != l.outputs || l.has_a {
			// Without a CLUT the channels pass through, so the counts match.
			if l.inputs != l.outputs do return l, .Invalid
		}
	case:
		return l, .Unsupported
	}
	return l, .None
}

// points^inputs * outputs, refused past MAX_CLUT.
@(private)
clut_count :: proc(points, inputs, outputs: int) -> (n: int, err: Error) {
	n = outputs
	for _ in 0 ..< inputs {
		n *= points
		if n > MAX_CLUT do return 0, .Invalid
	}
	return n, .None
}

@(private)
read_clut :: proc(b: []u8, n, size: int, allocator: runtime.Allocator) -> (clut: []f32, err: Error) {
	e: runtime.Allocator_Error
	clut, e = make([]f32, n, allocator)
	if e != nil do return nil, .Out_Of_Memory
	if size == 1 {
		for &v, i in clut do v = f32(b[i]) / 255
	} else {
		for &v, i in clut do v = f32(be_u16(b, 2 * i)) / 65535
	}
	return clut, .None
}

// A lut8 or lut16 table as a curve.
@(private)
table_curve :: proc(b: []u8, n, size: int, allocator: runtime.Allocator) -> (c: Curve, err: Error) {
	table := read_clut(b, n, size, allocator) or_return
	return {kind = .Table, table = table}, .None
}

// `n` curv or para curves from `at`, each padded to 4 bytes.
@(private)
read_curves :: proc(t: []u8, at: int, n: int, curves: ^[16]Curve, allocator: runtime.Allocator) -> Error {
	at := at
	for i in 0 ..< n {
		if at < 32 || at > len(t) - 12 do return .Invalid
		c, used := read_curve_used(t[at:], allocator) or_return
		curves[i] = c
		at += (used + 3) &~ 3
	}
	return .None
}
