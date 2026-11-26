package common

// The MQ arithmetic decoder of JBIG2 (ITU-T T.88 annex E) and JPEG 2000
// (ITU-T T.800 annex C), which define the same coder: a context is its state
// index and its more probable symbol, packed as index << 1 | mps, 0 to
// start. As in the standard's software convention, C holds the 16-bit code
// register over 16 bits of look-ahead; a 0xFF byte followed by one above
// 0x8F is a marker, and from there (or past the data) the decoder reads 1s.
MQ_Decoder :: struct {
	data: []u8,
	pos:  int, // the byte last read into C
	c:    u32,
	a:    u32,
	ct:   int, // bits left before the next byte
}

@(private, rodata)
MQ_QE := [47]struct {
	qe:         u32,
	nmps, nlps: u8,
	switch_mps: bool,
} {
	{0x5601, 1, 1, true}, {0x3401, 2, 6, false}, {0x1801, 3, 9, false}, {0x0AC1, 4, 12, false},
	{0x0521, 5, 29, false}, {0x0221, 38, 33, false}, {0x5601, 7, 6, true}, {0x5401, 8, 14, false},
	{0x4801, 9, 14, false}, {0x3801, 10, 14, false}, {0x3001, 11, 17, false}, {0x2401, 12, 18, false},
	{0x1C01, 13, 20, false}, {0x1601, 29, 21, false}, {0x5601, 15, 14, true}, {0x5401, 16, 14, false},
	{0x5101, 17, 15, false}, {0x4801, 18, 16, false}, {0x3801, 19, 17, false}, {0x3401, 20, 18, false},
	{0x3001, 21, 19, false}, {0x2801, 22, 19, false}, {0x2401, 23, 20, false}, {0x2201, 24, 21, false},
	{0x1C01, 25, 22, false}, {0x1801, 26, 23, false}, {0x1601, 27, 24, false}, {0x1401, 28, 25, false},
	{0x1201, 29, 26, false}, {0x1101, 30, 27, false}, {0x0AC1, 31, 28, false}, {0x09C1, 32, 29, false},
	{0x08A1, 33, 30, false}, {0x0521, 34, 31, false}, {0x0441, 35, 32, false}, {0x02A1, 36, 33, false},
	{0x0221, 37, 34, false}, {0x0141, 38, 35, false}, {0x0111, 39, 36, false}, {0x0085, 40, 37, false},
	{0x0049, 41, 38, false}, {0x0025, 42, 39, false}, {0x0015, 43, 40, false}, {0x0009, 44, 41, false},
	{0x0005, 45, 42, false}, {0x0001, 45, 43, false}, {0x5601, 46, 46, false},
}

@(private)
mq_byte :: #force_inline proc "contextless" (m: ^MQ_Decoder, at: int) -> u32 {
	return at < len(m.data) ? u32(m.data[at]) : 0xFF
}

// INITDEC.
mq_start :: proc "contextless" (m: ^MQ_Decoder, data: []u8) {
	m^ = {data = data}
	m.c = mq_byte(m, 0) << 16
	mq_byte_in(m)
	m.c <<= 7
	m.ct -= 7
	m.a = 0x8000
}

// BYTEIN: the next byte into C, unless a marker stands there.
@(private)
mq_byte_in :: #force_inline proc "contextless" (m: ^MQ_Decoder) {
	if mq_byte(m, m.pos) == 0xFF {
		if mq_byte(m, m.pos + 1) > 0x8F {
			m.c += 0xFF00
			m.ct = 8
		} else {
			m.pos += 1
			m.c += mq_byte(m, m.pos) << 9
			m.ct = 7
		}
	} else {
		m.pos += 1
		m.c += mq_byte(m, m.pos) << 8
		m.ct = 8
	}
}

// DECODE: a decision in context `cx`, which it updates.
mq_decode :: #force_inline proc "contextless" (m: ^MQ_Decoder, cx: ^u8) -> int {
	index, mps := int(cx^ >> 1), int(cx^ & 1)
	q := &MQ_QE[index]
	m.a -= q.qe
	d: int
	if m.c >> 16 < q.qe {
		// The LPS interval, or the MPS one where it is the larger.
		if m.a < q.qe {
			d = mps
			index = int(q.nmps)
		} else {
			d = 1 - mps
			if q.switch_mps do mps = d
			index = int(q.nlps)
		}
		m.a = q.qe
	} else {
		m.c -= q.qe << 16
		if m.a & 0x8000 != 0 do return mps
		if m.a < q.qe {
			d = 1 - mps
			if q.switch_mps do mps = d
			index = int(q.nlps)
		} else {
			d = mps
			index = int(q.nmps)
		}
	}
	// RENORMD.
	for {
		if m.ct == 0 do mq_byte_in(m)
		m.a <<= 1
		m.c <<= 1
		m.ct -= 1
		if m.a & 0x8000 != 0 do break
	}
	cx^ = u8(index << 1 | mps)
	return d
}
