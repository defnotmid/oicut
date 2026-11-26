package jpx

import common "../../common"

// EBCOT tier 1 (T.800 annex D): a code block's coefficients from its
// passes. Values are kept as OpenJPEG keeps them, twice the magnitude with
// a half bit below the last decoded one, so that reconstruction is its
// own: halved for 5/3, times half the step size for 9/7.
//
// The passes sweep a stripe column by column, and each column of four
// samples has one flags word: the significance of the 3 by 6 window
// around it (rows -1 to 4, columns x - 1 to x + 1), and for each row its
// sign, whether it was refined, and whether this bit-plane's significance
// pass coded it. Row r's bits are row 0's shifted by 3r, so a sample's
// context is one lookup on its word shifted, a column with nothing to code
// is one test, and a sample becoming significant updates at most five
// words: its own, the two beside it, and those above or below where it is
// the stripe's first or last row. With VSC a stripe's first row does not
// tell the stripe above, so the last row there never sees the row below.

// A row's window, as its word shifted by 3r holds it: NW N NE, W self E,
// SW S SE in bits 0 to 8.
@(private)
SELF :: u32(1 << 4)
@(private)
NEIGHBOURS :: u32(0x1EF)
// The row's own state, shifted by 3r alike; the sign of row -1 (bit 18)
// and of row 4 (bit 31, row 4's sign bit) come from the stripes around.
@(private)
SIGN :: u32(1 << 19)
@(private)
REFINED :: u32(1 << 20)
@(private)
VISIT :: u32(1 << 21)
@(private)
SIGN_ABOVE :: u32(1 << 18)
@(private)
SIGN_BELOW :: u32(1 << 31)
// All four rows' significance, and their visits.
@(private)
SELVES :: SELF | SELF << 3 | SELF << 6 | SELF << 9
@(private)
VISITS :: VISIT | VISIT << 3 | VISIT << 6 | VISIT << 9

// The 19 contexts: zero coding 0 to 8, sign 9 to 13, refinement 14 to 16,
// run length 17, uniform 18.
@(private)
CTX_RL :: 17
@(private)
CTX_UNI :: 18

@(private)
Block_Decoder :: struct {
	w, h:   int,
	stride: int, // w + 2: a border of one column on each side
	values: []i32, // w * h
	flags:  []u32, // one word per stripe column, (w + 2) * (stripes + 2), with a border
	cx:     [19]u8,
	m:      common.MQ_Decoder,
	raw:    Raw_Bits,
	vsc:    bool,
	orient: int,
}

// Table D.1 for each orientation and 9-bit neighbour window.
@(private, rodata)
ZC_TABLE := [4][512]u8{
	{
		0, 1, 3, 3, 1, 2, 3, 3, 5, 6, 7, 7, 6, 6, 7, 7, 0, 1, 3, 3, 1, 2, 3, 3, 5, 6, 7, 7, 6, 6, 7, 7,
		5, 6, 7, 7, 6, 6, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8, 5, 6, 7, 7, 6, 6, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8,
		1, 2, 3, 3, 2, 2, 3, 3, 6, 6, 7, 7, 6, 6, 7, 7, 1, 2, 3, 3, 2, 2, 3, 3, 6, 6, 7, 7, 6, 6, 7, 7,
		6, 6, 7, 7, 6, 6, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8, 6, 6, 7, 7, 6, 6, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8,
		3, 3, 4, 4, 3, 3, 4, 4, 7, 7, 7, 7, 7, 7, 7, 7, 3, 3, 4, 4, 3, 3, 4, 4, 7, 7, 7, 7, 7, 7, 7, 7,
		7, 7, 7, 7, 7, 7, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8, 7, 7, 7, 7, 7, 7, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8,
		3, 3, 4, 4, 3, 3, 4, 4, 7, 7, 7, 7, 7, 7, 7, 7, 3, 3, 4, 4, 3, 3, 4, 4, 7, 7, 7, 7, 7, 7, 7, 7,
		7, 7, 7, 7, 7, 7, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8, 7, 7, 7, 7, 7, 7, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8,
		1, 2, 3, 3, 2, 2, 3, 3, 6, 6, 7, 7, 6, 6, 7, 7, 1, 2, 3, 3, 2, 2, 3, 3, 6, 6, 7, 7, 6, 6, 7, 7,
		6, 6, 7, 7, 6, 6, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8, 6, 6, 7, 7, 6, 6, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8,
		2, 2, 3, 3, 2, 2, 3, 3, 6, 6, 7, 7, 6, 6, 7, 7, 2, 2, 3, 3, 2, 2, 3, 3, 6, 6, 7, 7, 6, 6, 7, 7,
		6, 6, 7, 7, 6, 6, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8, 6, 6, 7, 7, 6, 6, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8,
		3, 3, 4, 4, 3, 3, 4, 4, 7, 7, 7, 7, 7, 7, 7, 7, 3, 3, 4, 4, 3, 3, 4, 4, 7, 7, 7, 7, 7, 7, 7, 7,
		7, 7, 7, 7, 7, 7, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8, 7, 7, 7, 7, 7, 7, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8,
		3, 3, 4, 4, 3, 3, 4, 4, 7, 7, 7, 7, 7, 7, 7, 7, 3, 3, 4, 4, 3, 3, 4, 4, 7, 7, 7, 7, 7, 7, 7, 7,
		7, 7, 7, 7, 7, 7, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8, 7, 7, 7, 7, 7, 7, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8,
	},
	{
		0, 1, 5, 6, 1, 2, 6, 6, 3, 3, 7, 7, 3, 3, 7, 7, 0, 1, 5, 6, 1, 2, 6, 6, 3, 3, 7, 7, 3, 3, 7, 7,
		3, 3, 7, 7, 3, 3, 7, 7, 4, 4, 7, 7, 4, 4, 7, 7, 3, 3, 7, 7, 3, 3, 7, 7, 4, 4, 7, 7, 4, 4, 7, 7,
		1, 2, 6, 6, 2, 2, 6, 6, 3, 3, 7, 7, 3, 3, 7, 7, 1, 2, 6, 6, 2, 2, 6, 6, 3, 3, 7, 7, 3, 3, 7, 7,
		3, 3, 7, 7, 3, 3, 7, 7, 4, 4, 7, 7, 4, 4, 7, 7, 3, 3, 7, 7, 3, 3, 7, 7, 4, 4, 7, 7, 4, 4, 7, 7,
		5, 6, 8, 8, 6, 6, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 5, 6, 8, 8, 6, 6, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8,
		7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8,
		6, 6, 8, 8, 6, 6, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 6, 6, 8, 8, 6, 6, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8,
		7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8,
		1, 2, 6, 6, 2, 2, 6, 6, 3, 3, 7, 7, 3, 3, 7, 7, 1, 2, 6, 6, 2, 2, 6, 6, 3, 3, 7, 7, 3, 3, 7, 7,
		3, 3, 7, 7, 3, 3, 7, 7, 4, 4, 7, 7, 4, 4, 7, 7, 3, 3, 7, 7, 3, 3, 7, 7, 4, 4, 7, 7, 4, 4, 7, 7,
		2, 2, 6, 6, 2, 2, 6, 6, 3, 3, 7, 7, 3, 3, 7, 7, 2, 2, 6, 6, 2, 2, 6, 6, 3, 3, 7, 7, 3, 3, 7, 7,
		3, 3, 7, 7, 3, 3, 7, 7, 4, 4, 7, 7, 4, 4, 7, 7, 3, 3, 7, 7, 3, 3, 7, 7, 4, 4, 7, 7, 4, 4, 7, 7,
		6, 6, 8, 8, 6, 6, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 6, 6, 8, 8, 6, 6, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8,
		7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8,
		6, 6, 8, 8, 6, 6, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 6, 6, 8, 8, 6, 6, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8,
		7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8, 7, 7, 8, 8,
	},
	{
		0, 1, 3, 3, 1, 2, 3, 3, 5, 6, 7, 7, 6, 6, 7, 7, 0, 1, 3, 3, 1, 2, 3, 3, 5, 6, 7, 7, 6, 6, 7, 7,
		5, 6, 7, 7, 6, 6, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8, 5, 6, 7, 7, 6, 6, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8,
		1, 2, 3, 3, 2, 2, 3, 3, 6, 6, 7, 7, 6, 6, 7, 7, 1, 2, 3, 3, 2, 2, 3, 3, 6, 6, 7, 7, 6, 6, 7, 7,
		6, 6, 7, 7, 6, 6, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8, 6, 6, 7, 7, 6, 6, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8,
		3, 3, 4, 4, 3, 3, 4, 4, 7, 7, 7, 7, 7, 7, 7, 7, 3, 3, 4, 4, 3, 3, 4, 4, 7, 7, 7, 7, 7, 7, 7, 7,
		7, 7, 7, 7, 7, 7, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8, 7, 7, 7, 7, 7, 7, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8,
		3, 3, 4, 4, 3, 3, 4, 4, 7, 7, 7, 7, 7, 7, 7, 7, 3, 3, 4, 4, 3, 3, 4, 4, 7, 7, 7, 7, 7, 7, 7, 7,
		7, 7, 7, 7, 7, 7, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8, 7, 7, 7, 7, 7, 7, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8,
		1, 2, 3, 3, 2, 2, 3, 3, 6, 6, 7, 7, 6, 6, 7, 7, 1, 2, 3, 3, 2, 2, 3, 3, 6, 6, 7, 7, 6, 6, 7, 7,
		6, 6, 7, 7, 6, 6, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8, 6, 6, 7, 7, 6, 6, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8,
		2, 2, 3, 3, 2, 2, 3, 3, 6, 6, 7, 7, 6, 6, 7, 7, 2, 2, 3, 3, 2, 2, 3, 3, 6, 6, 7, 7, 6, 6, 7, 7,
		6, 6, 7, 7, 6, 6, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8, 6, 6, 7, 7, 6, 6, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8,
		3, 3, 4, 4, 3, 3, 4, 4, 7, 7, 7, 7, 7, 7, 7, 7, 3, 3, 4, 4, 3, 3, 4, 4, 7, 7, 7, 7, 7, 7, 7, 7,
		7, 7, 7, 7, 7, 7, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8, 7, 7, 7, 7, 7, 7, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8,
		3, 3, 4, 4, 3, 3, 4, 4, 7, 7, 7, 7, 7, 7, 7, 7, 3, 3, 4, 4, 3, 3, 4, 4, 7, 7, 7, 7, 7, 7, 7, 7,
		7, 7, 7, 7, 7, 7, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8, 7, 7, 7, 7, 7, 7, 7, 7, 8, 8, 8, 8, 8, 8, 8, 8,
	},
	{
		0, 3, 1, 4, 3, 6, 4, 7, 1, 4, 2, 5, 4, 7, 5, 7, 0, 3, 1, 4, 3, 6, 4, 7, 1, 4, 2, 5, 4, 7, 5, 7,
		1, 4, 2, 5, 4, 7, 5, 7, 2, 5, 2, 5, 5, 7, 5, 7, 1, 4, 2, 5, 4, 7, 5, 7, 2, 5, 2, 5, 5, 7, 5, 7,
		3, 6, 4, 7, 6, 8, 7, 8, 4, 7, 5, 7, 7, 8, 7, 8, 3, 6, 4, 7, 6, 8, 7, 8, 4, 7, 5, 7, 7, 8, 7, 8,
		4, 7, 5, 7, 7, 8, 7, 8, 5, 7, 5, 7, 7, 8, 7, 8, 4, 7, 5, 7, 7, 8, 7, 8, 5, 7, 5, 7, 7, 8, 7, 8,
		1, 4, 2, 5, 4, 7, 5, 7, 2, 5, 2, 5, 5, 7, 5, 7, 1, 4, 2, 5, 4, 7, 5, 7, 2, 5, 2, 5, 5, 7, 5, 7,
		2, 5, 2, 5, 5, 7, 5, 7, 2, 5, 2, 5, 5, 7, 5, 7, 2, 5, 2, 5, 5, 7, 5, 7, 2, 5, 2, 5, 5, 7, 5, 7,
		4, 7, 5, 7, 7, 8, 7, 8, 5, 7, 5, 7, 7, 8, 7, 8, 4, 7, 5, 7, 7, 8, 7, 8, 5, 7, 5, 7, 7, 8, 7, 8,
		5, 7, 5, 7, 7, 8, 7, 8, 5, 7, 5, 7, 7, 8, 7, 8, 5, 7, 5, 7, 7, 8, 7, 8, 5, 7, 5, 7, 7, 8, 7, 8,
		3, 6, 4, 7, 6, 8, 7, 8, 4, 7, 5, 7, 7, 8, 7, 8, 3, 6, 4, 7, 6, 8, 7, 8, 4, 7, 5, 7, 7, 8, 7, 8,
		4, 7, 5, 7, 7, 8, 7, 8, 5, 7, 5, 7, 7, 8, 7, 8, 4, 7, 5, 7, 7, 8, 7, 8, 5, 7, 5, 7, 7, 8, 7, 8,
		6, 8, 7, 8, 8, 8, 8, 8, 7, 8, 7, 8, 8, 8, 8, 8, 6, 8, 7, 8, 8, 8, 8, 8, 7, 8, 7, 8, 8, 8, 8, 8,
		7, 8, 7, 8, 8, 8, 8, 8, 7, 8, 7, 8, 8, 8, 8, 8, 7, 8, 7, 8, 8, 8, 8, 8, 7, 8, 7, 8, 8, 8, 8, 8,
		4, 7, 5, 7, 7, 8, 7, 8, 5, 7, 5, 7, 7, 8, 7, 8, 4, 7, 5, 7, 7, 8, 7, 8, 5, 7, 5, 7, 7, 8, 7, 8,
		5, 7, 5, 7, 7, 8, 7, 8, 5, 7, 5, 7, 7, 8, 7, 8, 5, 7, 5, 7, 7, 8, 7, 8, 5, 7, 5, 7, 7, 8, 7, 8,
		7, 8, 7, 8, 8, 8, 8, 8, 7, 8, 7, 8, 8, 8, 8, 8, 7, 8, 7, 8, 8, 8, 8, 8, 7, 8, 7, 8, 8, 8, 8, 8,
		7, 8, 7, 8, 8, 8, 8, 8, 7, 8, 7, 8, 8, 8, 8, 8, 7, 8, 7, 8, 8, 8, 8, 8, 7, 8, 7, 8, 8, 8, 8, 8,
	},
}

// Table D.3: sign context | XOR bit << 7, indexed by sign_index.
@(private, rodata)
SC_TABLE := [256]u8{
	0x09, 0x09, 0x0a, 0x0a, 0x09, 0x09, 0x0a, 0x0a, 0x0c, 0x8c, 0x0d, 0x8b, 0x0c, 0x8c, 0x0d, 0x8b,
	0x09, 0x09, 0x8a, 0x8a, 0x09, 0x09, 0x8a, 0x8a, 0x0c, 0x8c, 0x0b, 0x8d, 0x0c, 0x8c, 0x0b, 0x8d,
	0x0c, 0x0c, 0x0d, 0x0d, 0x8c, 0x8c, 0x8b, 0x8b, 0x0c, 0x09, 0x0d, 0x0a, 0x09, 0x8c, 0x0a, 0x8b,
	0x0c, 0x0c, 0x0b, 0x0b, 0x8c, 0x8c, 0x8d, 0x8d, 0x0c, 0x09, 0x0b, 0x8a, 0x09, 0x8c, 0x8a, 0x8d,
	0x09, 0x09, 0x0a, 0x0a, 0x09, 0x09, 0x0a, 0x0a, 0x0c, 0x8c, 0x0d, 0x8b, 0x0c, 0x8c, 0x0d, 0x8b,
	0x09, 0x09, 0x8a, 0x8a, 0x09, 0x09, 0x8a, 0x8a, 0x0c, 0x8c, 0x0b, 0x8d, 0x0c, 0x8c, 0x0b, 0x8d,
	0x0c, 0x0c, 0x0d, 0x0d, 0x8c, 0x8c, 0x8b, 0x8b, 0x0c, 0x09, 0x0d, 0x0a, 0x09, 0x8c, 0x0a, 0x8b,
	0x0c, 0x0c, 0x0b, 0x0b, 0x8c, 0x8c, 0x8d, 0x8d, 0x0c, 0x09, 0x0b, 0x8a, 0x09, 0x8c, 0x8a, 0x8d,
	0x0a, 0x0a, 0x0a, 0x0a, 0x0a, 0x0a, 0x0a, 0x0a, 0x0d, 0x8b, 0x0d, 0x8b, 0x0d, 0x8b, 0x0d, 0x8b,
	0x0a, 0x0a, 0x09, 0x09, 0x0a, 0x0a, 0x09, 0x09, 0x0d, 0x8b, 0x0c, 0x8c, 0x0d, 0x8b, 0x0c, 0x8c,
	0x0d, 0x0d, 0x0d, 0x0d, 0x8b, 0x8b, 0x8b, 0x8b, 0x0d, 0x0a, 0x0d, 0x0a, 0x0a, 0x8b, 0x0a, 0x8b,
	0x0d, 0x0d, 0x0c, 0x0c, 0x8b, 0x8b, 0x8c, 0x8c, 0x0d, 0x0a, 0x0c, 0x09, 0x0a, 0x8b, 0x09, 0x8c,
	0x8a, 0x8a, 0x09, 0x09, 0x8a, 0x8a, 0x09, 0x09, 0x0b, 0x8d, 0x0c, 0x8c, 0x0b, 0x8d, 0x0c, 0x8c,
	0x8a, 0x8a, 0x8a, 0x8a, 0x8a, 0x8a, 0x8a, 0x8a, 0x0b, 0x8d, 0x0b, 0x8d, 0x0b, 0x8d, 0x0b, 0x8d,
	0x0b, 0x0b, 0x0c, 0x0c, 0x8d, 0x8d, 0x8c, 0x8c, 0x0b, 0x8a, 0x0c, 0x09, 0x8a, 0x8d, 0x09, 0x8c,
	0x0b, 0x0b, 0x0b, 0x0b, 0x8d, 0x8d, 0x8d, 0x8d, 0x0b, 0x8a, 0x0b, 0x8a, 0x8a, 0x8d, 0x8a, 0x8d,
}

@(private)
zc_context :: proc(orient, h, v, d: int) -> int {
	h, v := h, v
	switch orient {
	case 1: // HL: horizontal and vertical swap
		h, v = v, h
		fallthrough
	case 0, 2:
		switch {
		case h == 2:
			return 8
		case h == 1:
			return v >= 1 ? 7 : d >= 1 ? 6 : 5
		case v == 2:
			return 4
		case v == 1:
			return 3
		case d >= 2:
			return 2
		}
		return d
	}
	hv := h + v
	switch {
	case d >= 3:
		return 8
	case d == 2:
		return hv >= 1 ? 7 : 6
	case d == 1:
		return hv >= 2 ? 5 : hv == 1 ? 4 : 3
	}
	return hv >= 2 ? 2 : hv
}

// Raw (bypass) bits: MSB first, after 0xFF only seven, a marker read as 1s.
@(private)
Raw_Bits :: struct {
	data: []u8,
	at:   int,
	c:    u32,
	ct:   int,
}

raw_bit :: #force_inline proc "contextless" (r: ^Raw_Bits) -> int {
	if r.ct == 0 {
		next := r.at < len(r.data) ? u32(r.data[r.at]) : 0xFF
		if r.c == 0xFF {
			if next > 0x8F {
				r.c, r.ct = 0xFF, 8
			} else {
				r.c, r.ct = next, 7
				r.at += 1
			}
		} else {
			r.c, r.ct = next, 8
			r.at += 1
		}
	}
	r.ct -= 1
	return int(r.c >> uint(r.ct)) & 1
}

@(private)
reset_contexts :: proc(b: ^Block_Decoder) {
	b.cx = {}
	b.cx[CTX_UNI] = 46 << 1
	b.cx[CTX_RL] = 3 << 1
	b.cx[0] = 4 << 1
}

// The sign context's index for row r of a column: N, W, E and S
// significance where the window has them (bits 1, 3, 5, 7), and their
// signs beside them: W's in bit 0 and E's in bit 2 from the words beside,
// N's in bit 4 and S's in bit 6 from its own.
@(private)
sign_index :: #force_inline proc "contextless" (word, west, east: u32, $r: uint) -> u32 {
	i := word >> (3 * r) & 0xAA
	i |= west >> (19 + 3 * r) & 1
	i |= east >> (17 + 3 * r) & 4
	i |= (word >> 14 when r == 0 else word >> (12 + 3 * r)) & 0x10
	i |= word >> (16 + 3 * r) & 0x40
	return i
}

// What a pass works with besides the coder, the raw bits and the contexts
// (locals of their own, apart, since the contexts are indexed): the
// block's pointers and sizes, and the column it is at.
@(private)
Pass :: struct {
	zc:     [^]u8,
	flags:  [^]u32,
	values: [^]i32,
	w, s:   int,
	vsc:    bool,
	at:     int, // the column's word
	vi:     int, // its row 0's value
	word:   u32, // the column's word, held
}

// Row r of the column is significant: its sign, its value, and its
// neighbours' words.
@(private)
became_significant :: #force_inline proc "contextless" (p: ^Pass, m: ^common.MQ_Decoder, rb: ^Raw_Bits, cx: [^]u8, one: i32, $r: uint, $raw: bool) #no_bounds_check {
	sign: u32
	when raw {
		sign = u32(raw_bit(rb))
	} else {
		e := SC_TABLE[sign_index(p.word, p.flags[p.at - 1], p.flags[p.at + 1], r)]
		sign = u32(common.mq_decode(m, &cx[e & 0x7F])) ~ u32(e >> 7)
	}
	value := one | one >> 1
	p.values[p.vi + int(r) * p.w] = sign == 1 ? -value : value
	p.word |= (SELF | sign * SIGN) << (3 * r)
	p.flags[p.at - 1] |= SELF << 1 << (3 * r) // the west column sees it east
	p.flags[p.at + 1] |= SELF >> 1 << (3 * r)
	when r == 0 {
		if !p.vsc {
			n := p.at - p.s // row 4 of the stripe above
			p.flags[n] |= SELF << 12 | sign * SIGN_BELOW
			p.flags[n - 1] |= SELF << 13
			p.flags[n + 1] |= SELF << 11
		}
	}
	when r == 3 {
		n := p.at + p.s // row -1 of the stripe below
		p.flags[n] |= SELF >> 3 | sign * SIGN_ABOVE
		p.flags[n - 1] |= SELF >> 2
		p.flags[n + 1] |= SELF >> 4
	}
}

@(private)
significance_step :: #force_inline proc "contextless" (p: ^Pass, m: ^common.MQ_Decoder, rb: ^Raw_Bits, cx: [^]u8, one: i32, $r: uint, $raw: bool) #no_bounds_check {
	f := p.word >> (3 * r)
	if f & (SELF | VISIT) != 0 do return
	if f & NEIGHBOURS == 0 do return
	bit := raw_bit(rb) when raw else common.mq_decode(m, &cx[p.zc[f & 0x1FF]])
	if bit == 1 do became_significant(p, m, rb, cx, one, r, raw)
	p.word |= VISIT << (3 * r)
}

@(private)
refinement_step :: #force_inline proc "contextless" (p: ^Pass, m: ^common.MQ_Decoder, rb: ^Raw_Bits, cx: [^]u8, half: i32, todo: u32, $r: uint, $raw: bool) #no_bounds_check {
	if todo & (SELF << (3 * r)) == 0 do return
	bit: int
	when raw {
		bit = raw_bit(rb)
	} else {
		ctx := p.word & (REFINED << (3 * r)) != 0 ? 2 : p.word & (NEIGHBOURS << (3 * r)) != 0 ? 1 : 0
		bit = common.mq_decode(m, &cx[ctx])
	}
	value := &p.values[p.vi + int(r) * p.w]
	value^ += (bit == 1) != (value^ < 0) ? half : -half
	p.word |= REFINED << (3 * r)
}

@(private)
cleanup_step :: #force_inline proc "contextless" (p: ^Pass, m: ^common.MQ_Decoder, cx: [^]u8, one: i32, $r: uint) #no_bounds_check {
	f := p.word >> (3 * r)
	if f & (SELF | VISIT) != 0 do return
	if common.mq_decode(m, &cx[p.zc[f & 0x1FF]]) == 1 do became_significant(p, m, nil, cx, one, r, false)
}

// A pass keeps its state in a local Pass, so that it stays in registers
// (stores into the flags could otherwise be stores into a Block_Decoder),
// and puts back what it changed. Full stripes run unguarded across all four
// rows; a trailing short stripe handles only the remaining rows.
@(private)
start_pass :: #force_inline proc "contextless" (b: ^Block_Decoder) -> Pass {
	return {zc = &ZC_TABLE[b.orient][0], flags = raw_data(b.flags), values = raw_data(b.values), w = b.w, s = b.stride, vsc = b.vsc}
}

@(private)
significance_pass :: #force_no_inline proc(b: ^Block_Decoder, bp: int, $raw: bool) #no_bounds_check {
	p := start_pass(b)
	w, h, s, flags := p.w, b.h, p.s, p.flags
	m: common.MQ_Decoder = ---
	rb: Raw_Bits = ---
	cx: [19]u8 = ---
	when raw {
		rb = b.raw
		defer b.raw = rb
	} else {
		m, cx = b.m, b.cx
		defer b.m, b.cx = m, cx
	}
	one := i32(1) << uint(bp)
	y0 := 0
	for ; y0 + 4 <= h; y0 += 4 {
		at := (y0 >> 2 + 1) * s + 1
		end := at + w
		vi := y0 * w
		for ; at < end; at, vi = at + 1, vi + 1 {
			word := flags[at]
			if word == 0 do continue
			if word & SELVES == SELVES do continue
			p.at, p.vi, p.word = at, vi, word
			significance_step(&p, &m, &rb, &cx[0], one, 0, raw)
			significance_step(&p, &m, &rb, &cx[0], one, 1, raw)
			significance_step(&p, &m, &rb, &cx[0], one, 2, raw)
			significance_step(&p, &m, &rb, &cx[0], one, 3, raw)
			flags[at] = p.word
		}
	}
	if y0 < h {
		rows := h - y0
		at := (y0 >> 2 + 1) * s + 1
		end := at + w
		vi := y0 * w
		for ; at < end; at, vi = at + 1, vi + 1 {
			word := flags[at]
			if word == 0 do continue
			p.at, p.vi, p.word = at, vi, word
			significance_step(&p, &m, &rb, &cx[0], one, 0, raw)
			if rows > 1 do significance_step(&p, &m, &rb, &cx[0], one, 1, raw)
			if rows > 2 do significance_step(&p, &m, &rb, &cx[0], one, 2, raw)
			flags[at] = p.word
		}
	}
}

@(private)
refinement_pass :: #force_no_inline proc(b: ^Block_Decoder, bp: int, $raw: bool) #no_bounds_check {
	p := start_pass(b)
	w, h, s, flags := p.w, b.h, p.s, p.flags
	m: common.MQ_Decoder = ---
	rb: Raw_Bits = ---
	cx: [3]u8 = ---
	when raw {
		rb = b.raw
		defer b.raw = rb
	} else {
		m = b.m
		cx = {b.cx[14], b.cx[15], b.cx[16]}
		defer {
			b.m = m
			b.cx[14], b.cx[15], b.cx[16] = cx[0], cx[1], cx[2]
		}
	}
	half := (i32(1) << uint(bp)) >> 1
	y0 := 0
	for ; y0 + 4 <= h; y0 += 4 {
		at := (y0 >> 2 + 1) * s + 1
		end := at + w
		vi := y0 * w
		for ; at < end; at, vi = at + 1, vi + 1 {
			word := flags[at]
			todo := (word &~ (word >> 17)) & SELVES
			if todo == 0 do continue
			p.at, p.vi, p.word = at, vi, word
			refinement_step(&p, &m, &rb, &cx[0], half, todo, 0, raw)
			refinement_step(&p, &m, &rb, &cx[0], half, todo, 1, raw)
			refinement_step(&p, &m, &rb, &cx[0], half, todo, 2, raw)
			refinement_step(&p, &m, &rb, &cx[0], half, todo, 3, raw)
			flags[at] = p.word
		}
	}
	if y0 < h {
		rows := h - y0
		at := (y0 >> 2 + 1) * s + 1
		end := at + w
		vi := y0 * w
		for ; at < end; at, vi = at + 1, vi + 1 {
			word := flags[at]
			todo := (word &~ (word >> 17)) & SELVES
			if todo == 0 do continue
			p.at, p.vi, p.word = at, vi, word
			refinement_step(&p, &m, &rb, &cx[0], half, todo, 0, raw)
			if rows > 1 do refinement_step(&p, &m, &rb, &cx[0], half, todo, 1, raw)
			if rows > 2 do refinement_step(&p, &m, &rb, &cx[0], half, todo, 2, raw)
			flags[at] = p.word
		}
	}
}

// The cleanup pass also clears the column's visits for the next bit-plane.
@(private)
cleanup_pass :: #force_no_inline proc(b: ^Block_Decoder, bp: int, segmentation: bool) #no_bounds_check {
	p := start_pass(b)
	w, h, s, flags := p.w, b.h, p.s, p.flags
	m, cx := b.m, b.cx
	defer b.m, b.cx = m, cx
	one := i32(1) << uint(bp)
	y0 := 0
	for ; y0 + 4 <= h; y0 += 4 {
		at := (y0 >> 2 + 1) * s + 1
		end := at + w
		vi := y0 * w
		for ; at < end; at, vi = at + 1, vi + 1 {
			word := flags[at]
			p.at, p.vi = at, vi
			// Run-length mode: four rows, none significant or coded, and none
			// with a significant neighbour. A run ends at the first significant
			// row, and the rows after it are coded as usual.
			if word == 0 {
				if common.mq_decode(&m, &cx[CTX_RL]) == 0 do continue
				first := common.mq_decode(&m, &cx[CTX_UNI]) << 1
				first |= common.mq_decode(&m, &cx[CTX_UNI])
				p.word = 0
				switch first {
				case 0:
					became_significant(&p, &m, nil, &cx[0], one, 0, false)
					p.word |= VISIT
				case 1:
					became_significant(&p, &m, nil, &cx[0], one, 1, false)
					p.word |= VISIT | VISIT << 3
				case 2:
					became_significant(&p, &m, nil, &cx[0], one, 2, false)
					p.word |= VISIT | VISIT << 3 | VISIT << 6
				case:
					became_significant(&p, &m, nil, &cx[0], one, 3, false)
					flags[at] = p.word
					continue
				}
			} else {
				if word & (SELVES | VISITS) == SELVES do continue
				if ((word >> 4) | (word >> 21)) & 0x249 == 0x249 {
					flags[at] = word &~ VISITS
					continue
				}
				p.word = word
				cleanup_step(&p, &m, &cx[0], one, 0)
			}
			cleanup_step(&p, &m, &cx[0], one, 1)
			cleanup_step(&p, &m, &cx[0], one, 2)
			cleanup_step(&p, &m, &cx[0], one, 3)
			flags[at] = p.word &~ VISITS
		}
	}
	if y0 < h {
		rows := h - y0
		at := (y0 >> 2 + 1) * s + 1
		end := at + w
		vi := y0 * w
		for ; at < end; at, vi = at + 1, vi + 1 {
			p.at, p.vi, p.word = at, vi, flags[at]
			cleanup_step(&p, &m, &cx[0], one, 0)
			if rows > 1 do cleanup_step(&p, &m, &cx[0], one, 1)
			if rows > 2 do cleanup_step(&p, &m, &cx[0], one, 2)
			flags[at] = p.word &~ VISITS
		}
	}
	if segmentation do for _ in 0 ..< 4 do common.mq_decode(&m, &cx[CTX_UNI])
}

// A code block's passes, segment by segment, into b.values (all 0).
@(private)
decode_block :: proc(s: ^Tile_State, b: ^Block_Decoder, blk: ^Block, style: u8, roi: int, scratch: ^[dynamic]u8) {
	reset_contexts(b)
	b.vsc = style & 0x08 != 0
	bp := roi + blk.numbps // OpenJPEG's bpno_plus_one: one above the plane
	if bp >= 31 do return
	kind := 2 // the first pass is a cleanup pass
	for seg := blk.first; seg >= 0; seg = s.segments[seg].next {
		sg := &s.segments[seg]
		// Use a single-piece segment in place; join multi-piece segments into scratch.
		seg_data: []u8
		pc := sg.pieces[0]
		if pc >= 0 && s.pieces[pc].next < 0 {
			seg_data = s.data[s.pieces[pc].at:][:s.pieces[pc].size]
		} else {
			clear(scratch)
			for ; pc >= 0; pc = s.pieces[pc].next do append(scratch, ..s.data[s.pieces[pc].at:][:s.pieces[pc].size])
			seg_data = scratch[:]
		}
		raw := style & 0x01 != 0 && bp <= blk.numbps - 4 && kind < 2
		if raw {
			b.raw = {data = seg_data}
		} else {
			common.mq_start(&b.m, seg_data)
		}
		for _ in 0 ..< sg.passes {
			if bp < 1 do break
			switch kind {
			case 0:
				if raw do significance_pass(b, bp, true)
				else do significance_pass(b, bp, false)
			case 1:
				if raw do refinement_pass(b, bp, true)
				else do refinement_pass(b, bp, false)
			case 2:
				cleanup_pass(b, bp, style & 0x20 != 0)
			}
			if style & 0x02 != 0 && !raw do reset_contexts(b)
			kind += 1
			if kind == 3 {
				kind = 0
				bp -= 1
			}
		}
	}
	// ROI (maxshift): values at or past the shift come down by it.
	if roi > 0 {
		thresh := i32(1) << uint(roi)
		for &v in b.values {
			mag := abs(v)
			if mag >= thresh do v = v < 0 ? -(mag >> uint(roi)) : mag >> uint(roi)
		}
	}
}
