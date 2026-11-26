package common

// The MQ arithmetic decoder of JBIG2 (ITU-T T.88 annex E) and JPEG 2000
// (ITU-T T.800 annex C), which define the same coder: a context is its state
// index and its more probable symbol, packed as index << 1 | mps, 0 to
// start. As in the standard's software convention, C holds the 16-bit code
// register over 16 bits of look-ahead; a 0xFF byte followed by one above
// 0x8F is a marker, and from there (or past the data) the decoder reads 1s.
// A and Qe are kept pre-shifted left by 16 bits so comparisons and
// subtractions against C need no shifting.
MQ_Decoder :: struct {
	data: []u8,
	pos:  int, // the byte last read into C
	c:    u32,
	a:    u32,
	ct:   int, // bits left before the next byte
}

// Table E.1 by packed context: (Qe << 16) | (nmps << 32) | (nlps << 48),
// packed into one u64 so one load fetches Qe and both next states.
@(private, rodata)
MQ_STATES := [94]u64{
	0x0003_0002_5601_0000, 0x0002_0003_5601_0000, 0x000c_0004_3401_0000, 0x000d_0005_3401_0000,
	0x0012_0006_1801_0000, 0x0013_0007_1801_0000, 0x0018_0008_0ac1_0000, 0x0019_0009_0ac1_0000,
	0x003a_000a_0521_0000, 0x003b_000b_0521_0000, 0x0042_004c_0221_0000, 0x0043_004d_0221_0000,
	0x000d_000e_5601_0000, 0x000c_000f_5601_0000, 0x001c_0010_5401_0000, 0x001d_0011_5401_0000,
	0x001c_0012_4801_0000, 0x001d_0013_4801_0000, 0x001c_0014_3801_0000, 0x001d_0015_3801_0000,
	0x0022_0016_3001_0000, 0x0023_0017_3001_0000, 0x0024_0018_2401_0000, 0x0025_0019_2401_0000,
	0x0028_001a_1c01_0000, 0x0029_001b_1c01_0000, 0x002a_003a_1601_0000, 0x002b_003b_1601_0000,
	0x001d_001e_5601_0000, 0x001c_001f_5601_0000, 0x001c_0020_5401_0000, 0x001d_0021_5401_0000,
	0x001e_0022_5101_0000, 0x001f_0023_5101_0000, 0x0020_0024_4801_0000, 0x0021_0025_4801_0000,
	0x0022_0026_3801_0000, 0x0023_0027_3801_0000, 0x0024_0028_3401_0000, 0x0025_0029_3401_0000,
	0x0026_002a_3001_0000, 0x0027_002b_3001_0000, 0x0026_002c_2801_0000, 0x0027_002d_2801_0000,
	0x0028_002e_2401_0000, 0x0029_002f_2401_0000, 0x002a_0030_2201_0000, 0x002b_0031_2201_0000,
	0x002c_0032_1c01_0000, 0x002d_0033_1c01_0000, 0x002e_0034_1801_0000, 0x002f_0035_1801_0000,
	0x0030_0036_1601_0000, 0x0031_0037_1601_0000, 0x0032_0038_1401_0000, 0x0033_0039_1401_0000,
	0x0034_003a_1201_0000, 0x0035_003b_1201_0000, 0x0036_003c_1101_0000, 0x0037_003d_1101_0000,
	0x0038_003e_0ac1_0000, 0x0039_003f_0ac1_0000, 0x003a_0040_09c1_0000, 0x003b_0041_09c1_0000,
	0x003c_0042_08a1_0000, 0x003d_0043_08a1_0000, 0x003e_0044_0521_0000, 0x003f_0045_0521_0000,
	0x0040_0046_0441_0000, 0x0041_0047_0441_0000, 0x0042_0048_02a1_0000, 0x0043_0049_02a1_0000,
	0x0044_004a_0221_0000, 0x0045_004b_0221_0000, 0x0046_004c_0141_0000, 0x0047_004d_0141_0000,
	0x0048_004e_0111_0000, 0x0049_004f_0111_0000, 0x004a_0050_0085_0000, 0x004b_0051_0085_0000,
	0x004c_0052_0049_0000, 0x004d_0053_0049_0000, 0x004e_0054_0025_0000, 0x004f_0055_0025_0000,
	0x0050_0056_0015_0000, 0x0051_0057_0015_0000, 0x0052_0058_0009_0000, 0x0053_0059_0009_0000,
	0x0054_005a_0005_0000, 0x0055_005b_0005_0000, 0x0056_005a_0001_0000, 0x0057_005b_0001_0000,
	0x005c_005c_5601_0000, 0x005d_005d_5601_0000,
}

@(private)
mq_byte :: #force_inline proc "contextless" (m: ^MQ_Decoder, at: int) -> u32 #no_bounds_check {
	return at < len(m.data) ? u32(m.data[at]) : 0xFF // at only grows from 0
}

// INITDEC.
mq_start :: proc "contextless" (m: ^MQ_Decoder, data: []u8) {
	m^ = {data = data}
	m.c = mq_byte(m, 0) << 16
	mq_byte_in(m)
	m.c <<= 7
	m.ct -= 7
	m.a = 0x8000_0000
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

// DECODE: a decision in context `cx`, which it updates. A caller decoding
// many decisions keeps its MQ_Decoder in a local, so that its registers
// stay in registers. A context only ever holds one of the table's values (0
// to start), so its lookup goes unchecked.
mq_decode :: #force_inline proc "contextless" (m: ^MQ_Decoder, cx: ^u8) -> int #no_bounds_check {
	state := cx^
	entry := MQ_STATES[state]
	qe := u32(entry)
	m.a -= qe
	d: int
	if m.c >= qe {
		m.c -= qe
		if m.a & 0x8000_0000 != 0 do return int(state & 1)
		if m.a < qe {
			d, cx^ = int(state & 1) ~ 1, u8(entry >> 48)
		} else {
			d, cx^ = int(state & 1), u8(entry >> 32)
		}
	} else {
		if m.a < qe {
			d, cx^ = int(state & 1), u8(entry >> 32)
		} else {
			d, cx^ = int(state & 1) ~ 1, u8(entry >> 48)
		}
		m.a = qe
	}
	// RENORMD.
	for {
		if m.ct == 0 do mq_byte_in(m)
		m.a <<= 1
		m.c <<= 1
		m.ct -= 1
		if m.a & 0x8000_0000 != 0 do break
	}
	return d
}
