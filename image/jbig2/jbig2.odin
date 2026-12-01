// JBIG2 (ITU-T T.88): bilevel pages from their segments, as PDF's
// JBIG2Decode filter decodes them (the embedded form: segments without the
// file header, with the /JBIG2Globals stream's segments first) and as
// standalone files (sequential or random-access) hold them.
//
// The data: segments are read in order; each region segment decodes into a
// bitmap of its own and is composed onto the page, while dictionaries
// (symbols, patterns), Huffman tables and intermediate regions are kept as
// the results of their segments, for the segments that refer to them. Every
// bitmap and table comes from one arena, freed with the decode, so results
// refer to each other without copies.
package jbig2

import "base:runtime"
import "core:mem/virtual"

Error :: enum {
	None,
	Invalid,     // malformed or truncated
	Unsupported, // a feature oicut does not decode (colour extension, 12 AT pixels)
	Out_Of_Memory,
}

// The page's size. Its rows are `(width + 7) / 8` bytes, MSB first, 1 black
// (PDF's JBIG2Decode gives 1 as black too, and its /Decode inverts).
Page :: struct {
	width, height: int,
}

// The first page's size: from its page information segment, or, for a
// striped page of unknown height, its end-of-stripe rows. `data` is a
// standalone file (it starts with the JBIG2 file header) or PDF's embedded
// segments, `globals` the /JBIG2Globals stream's (nil without).
get_page :: proc(data: []u8, globals: []u8 = nil, allocator := context.allocator) -> (page: Page, err: Error) {
	d := Decoder{}
	start(&d, allocator) or_return
	defer virtual.arena_destroy(&d.arena_state)
	read_segments(&d, data, globals) or_return
	return page_of(&d)
}

// Decodes the first page into `out`, its rows (get_page) or as many as fit.
// Scratch (the arena, the segment table) comes from `allocator`.
decode_into :: proc(data: []u8, out: []u8, globals: []u8 = nil, allocator := context.allocator) -> (page: Page, err: Error) {
	d := Decoder{}
	start(&d, allocator) or_return
	defer virtual.arena_destroy(&d.arena_state)
	read_segments(&d, data, globals) or_return
	page = page_of(&d) or_return
	stride := (page.width + 7) / 8
	rows := stride > 0 ? min(page.height, len(out) / stride) : 0
	d.out = {page.width, rows, stride, out[:rows * stride]}
	d.budget = 8 * page.width * page.height + 1 << 27
	for &s, i in d.segments {
		if s.page != d.page && s.page != 0 do continue
		decode_segment(&d, i) or_return
		if s.type == END_OF_PAGE do break
	}
	return page, .None
}

// The page's size from the segments read.
@(private)
page_of :: proc(d: ^Decoder) -> (page: Page, err: Error) {
	for s in d.segments do if s.type == PAGE_INFORMATION && s.page == d.page {
		if len(s.data) < 19 do return {}, .Invalid
		page = {int(be_u32(s.data[0:])), int(be_u32(s.data[4:]))}
		if be_u32(s.data[4:]) == 0xFFFFFFFF {
			page.height = 0
			for e in d.segments do if e.type == END_OF_STRIPE && e.page == d.page && len(e.data) >= 4 do page.height = max(page.height, int(be_u32(e.data)) + 1)
		}
		if page.width > MAX_SIDE || page.height > MAX_SIDE do return {}, .Invalid
		return page, .None
	}
	return {}, .Invalid
}

@(private)
MAX_SIDE :: 1 << 24

@(private)
MAX_PIXELS :: 1 << 28 // a region's, bounding the work a hostile header can ask for

@(private)
FILE_ID := [8]u8{0x97, 'J', 'B', '2', 0x0D, 0x0A, 0x1A, 0x0A}

// Segment types (T.88 7.3).
@(private)
SYMBOL_DICTIONARY :: 0
@(private)
INTERMEDIATE_TEXT :: 4
@(private)
IMMEDIATE_TEXT :: 6
@(private)
IMMEDIATE_LOSSLESS_TEXT :: 7
@(private)
PATTERN_DICTIONARY :: 16
@(private)
INTERMEDIATE_HALFTONE :: 20
@(private)
IMMEDIATE_HALFTONE :: 22
@(private)
IMMEDIATE_LOSSLESS_HALFTONE :: 23
@(private)
INTERMEDIATE_GENERIC :: 36
@(private)
IMMEDIATE_GENERIC :: 38
@(private)
IMMEDIATE_LOSSLESS_GENERIC :: 39
@(private)
INTERMEDIATE_REFINEMENT :: 40
@(private)
IMMEDIATE_REFINEMENT :: 42
@(private)
IMMEDIATE_LOSSLESS_REFINEMENT :: 43
@(private)
PAGE_INFORMATION :: 48
@(private)
END_OF_PAGE :: 49
@(private)
END_OF_STRIPE :: 50
@(private)
END_OF_FILE :: 51
@(private)
TABLES :: 53

@(private)
Segment :: struct {
	number:     u32,
	type:       int,
	page:       u32,
	refs:       [2]int, // its referred-to segments: [from, to) in Decoder.refs
	data:       []u8,
	// The result, for the segments referring to it.
	symbols:    []Bitmap, // a symbol dictionary's exported symbols, a pattern dictionary's patterns
	contexts:   ^Contexts, // a symbol dictionary's retained coding contexts
	table:      ^Table,
	region:     Bitmap, // an intermediate region
	region_at:  [2]int,
	has_region: bool,
}

@(private)
Decoder :: struct {
	arena_state: virtual.Arena,
	arena:       runtime.Allocator,
	segments:    [dynamic]Segment,
	refs:        [dynamic]u32,
	page:        u32, // the page decoded: the first one's number
	out:         Bitmap, // the page
	default_op:  Combination,
	striped:     bool,
	standard:    [15]^Table,
	budget:      int, // pixels left to decode or compose: 8 pages and 2^27
}

@(private)
start :: proc(d: ^Decoder, allocator: runtime.Allocator) -> Error {
	d.arena_state.flags = {.Single_Thread} // one decode, one thread
	if virtual.arena_init_growing(&d.arena_state) != nil do return .Out_Of_Memory
	d.arena = virtual.arena_allocator(&d.arena_state)
	d.segments.allocator, d.refs.allocator = d.arena, d.arena
	return .None
}

// Charges `pixels` of work to the decode, which a broken file could
// otherwise make endless within each item's own limits.
@(private)
spend :: proc(d: ^Decoder, pixels: int) -> Error {
	d.budget -= pixels
	return d.budget < 0 ? .Invalid : .None
}

@(private)
be_u32 :: #force_inline proc "contextless" (b: []u8) -> u32 {
	return u32(b[0]) << 24 | u32(b[1]) << 16 | u32(b[2]) << 8 | u32(b[3])
}

@(private)
be_i32 :: #force_inline proc "contextless" (b: []u8) -> i32 {
	return i32(be_u32(b))
}

@(private)
be_u16 :: #force_inline proc "contextless" (b: []u8) -> u16 {
	return u16(b[0]) << 8 | u16(b[1])
}

// The segment table: globals first, then the stream's segments (after a
// file header, sequential or random-access).
@(private)
read_segments :: proc(d: ^Decoder, data, globals: []u8) -> Error {
	if globals != nil do read_sequential(d, globals, true) or_return
	if len(data) >= 9 && string(data[:8]) == string(FILE_ID[:]) {
		flags := data[8]
		at := 9 + (flags & 2 == 0 ? 4 : 0) // the page count, when known
		if at > len(data) do return .Invalid
		if flags & 1 != 0 {
			read_sequential(d, data[at:], false) or_return
		} else {
			// Random access: every header, then every segment's data in order.
			first := len(d.segments)
			lengths: [dynamic]u32
			lengths.allocator = d.arena
			for at < len(data) {
				n, length := read_header(d, data, at) or_return
				append(&lengths, length)
				at += n
				if d.segments[len(d.segments) - 1].type == END_OF_FILE do break
			}
			for length, k in lengths {
				s := &d.segments[first + k]
				n := int(length)
				if length == 0xFFFFFFFF do n = unknown_length(data[at:]) or_return
				if at + n > len(data) {
					resize(&d.segments, first + k)
					break
				}
				s.data = data[at:][:n]
				at += n
			}
		}
	} else {
		read_sequential(d, data, false) or_return
	}
	// The page decoded: the first with page information.
	for s in d.segments do if s.type == PAGE_INFORMATION {
		d.page = s.page
		break
	}
	return .None
}

@(private)
read_sequential :: proc(d: ^Decoder, data: []u8, globals: bool) -> Error {
	at := 0
	for at < len(data) {
		n, length := read_header(d, data, at) or_return
		at += n
		s := &d.segments[len(d.segments) - 1]
		size := int(length)
		if length == 0xFFFFFFFF do size = unknown_length(data[at:]) or_return
		// A segment cut short is not decoded, as in jbig2dec: its data ran out.
		if at + size > len(data) {
			pop(&d.segments)
			break
		}
		s.data = data[at:][:size]
		at += size
		if s.type == END_OF_FILE do break
	}
	return .None
}

// A segment header (7.2), appended to the table: its size and the data's
// length (0xFFFFFFFF: unknown).
@(private)
read_header :: proc(d: ^Decoder, data: []u8, at: int) -> (n: int, length: u32, err: Error) {
	p := at
	if p + 6 > len(data) do return 0, 0, .Invalid
	s := Segment{number = be_u32(data[p:])}
	flags := data[p + 4]
	s.type = int(flags & 63)
	p += 5
	count := int(data[p] >> 5)
	if count == 7 {
		if p + 4 > len(data) do return 0, 0, .Invalid
		count = int(be_u32(data[p:]) & 0x1FFF_FFFF)
		p += 4 + (count + 8) / 8 // and a retain bit for each, and this one
	} else {
		if count > 4 do return 0, 0, .Invalid
		p += 1
	}
	size := s.number <= 256 ? 1 : s.number <= 65536 ? 2 : 4
	if count > len(data) || p + count * size + (flags & 0x40 != 0 ? 4 : 1) + 4 > len(data) do return 0, 0, .Invalid
	s.refs[0] = len(d.refs)
	for _ in 0 ..< count {
		r: u32
		switch size {
		case 1:
			r = u32(data[p])
		case 2:
			r = u32(be_u16(data[p:]))
		case:
			r = be_u32(data[p:])
		}
		append(&d.refs, r)
		p += size
	}
	s.refs[1] = len(d.refs)
	if flags & 0x40 != 0 {
		s.page = be_u32(data[p:])
		p += 4
	} else {
		s.page = u32(data[p])
		p += 1
	}
	length = be_u32(data[p:])
	p += 4
	append(&d.segments, s)
	return p - at, length, .None
}

// The length of an immediate generic region whose header does not give it
// (7.2.7): to its end marker (0xFF 0xAC, or 0x00 0x00 for MMR) and the row
// count after it.
@(private)
unknown_length :: proc(data: []u8) -> (n: int, err: Error) {
	if len(data) < 19 do return 0, .Invalid
	mmr := data[17] & 1 != 0
	for i in 18 ..< len(data) - 5 {
		if mmr ? data[i] == 0 && data[i + 1] == 0 : data[i] == 0xFF && data[i + 1] == 0xAC do return i + 6, .None
	}
	return 0, .Invalid
}

@(private)
decode_segment :: proc(d: ^Decoder, i: int) -> Error {
	s := &d.segments[i]
	switch s.type {
	case PAGE_INFORMATION:
		if len(s.data) < 19 do return .Invalid
		flags := s.data[16]
		// The page starts as its default pixel.
		fill: u8 = flags & 4 != 0 ? 0xFF : 0
		for &v in d.out.bits do v = fill
		d.default_op = Combination(min(flags >> 3 & 3, 4))
		d.striped = be_u16(s.data[17:]) & 0x8000 != 0
	case SYMBOL_DICTIONARY:
		return symbol_dictionary(d, s)
	case INTERMEDIATE_TEXT, IMMEDIATE_TEXT, IMMEDIATE_LOSSLESS_TEXT:
		return text_segment(d, s)
	case PATTERN_DICTIONARY:
		return pattern_dictionary(d, s)
	case INTERMEDIATE_HALFTONE, IMMEDIATE_HALFTONE, IMMEDIATE_LOSSLESS_HALFTONE:
		return halftone_segment(d, s)
	case INTERMEDIATE_GENERIC, IMMEDIATE_GENERIC, IMMEDIATE_LOSSLESS_GENERIC:
		return generic_segment(d, s)
	case INTERMEDIATE_REFINEMENT, IMMEDIATE_REFINEMENT, IMMEDIATE_LOSSLESS_REFINEMENT:
		return refinement_segment(d, s)
	case TABLES:
		s.table = read_custom_table(d, s.data) or_return
	}
	// End of page, stripe and file, profiles, extensions: nothing to draw.
	return .None
}
