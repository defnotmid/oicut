// The CCITT fax gate's tool (tests/ccitt_check.sh runs it):
//   pictures dir     bilevel PBM pictures (1 = black): runs of every length
//                    in both colours, edges moving -3..3 columns a row, and
//                    narrow, one-column, white and black pages
//   compare manifest decodes each stream with oicut/ccitt and compares its
//                    rows with the reference, which must be identical,
//                    padding bits aside, and decode_grey_into at five sizes
//                    with an area-mean box filter of those rows
//   fuzz manifest    decodes every stream cut short and with bits flipped:
//                    each must decode or be refused, in bits and grey (built with
//                    -sanitize:address)
// Each manifest line is
//   stream reference k columns rows end_of_line encoded_byte_align end_of_block black_is_1
// with the flags 0 or 1.
package ccitt_compare

import ccitt "../image/ccitt"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"

Case :: struct {
	stream, reference: string,
	p:                 ccitt.Params,
	flags:             [4]int,
}

read_manifest :: proc(path: string) -> (cases: [dynamic]Case) {
	manifest, err := os.read_entire_file(path, context.allocator)
	if err != nil {fmt.println("cannot read", path); os.exit(1)}
	text := string(manifest)
	for line in strings.split_lines_iterator(&text) {
		f := strings.fields(line)
		if len(f) != 9 do continue
		n: [7]int
		for &v, i in n do v, _ = strconv.parse_int(f[2 + i])
		append(&cases, Case{f[0], f[1], {n[0], n[1], n[2], n[3] == 1, n[4] == 1, n[5] == 1, n[6] == 1}, {n[3], n[4], n[5], n[6]}})
	}
	return
}

compare :: proc(cases: []Case) -> (failed: int) {
	total: f64
	for c in cases {
		data, e1 := os.read_entire_file(c.stream, context.allocator)
		reference, e2 := os.read_entire_file(c.reference, context.allocator)
		if e1 != nil || e2 != nil {fmt.println("cannot read", c.stream, c.reference); failed += 1; continue}
		defer {delete(data); delete(reference)}
		stride := ccitt.row_bytes(c.p)
		// Room for a row more than the reference, to see one too many.
		out := make([]u8, len(reference) + stride)
		defer delete(out)
		t := time.tick_now()
		rows, err := ccitt.decode_into(data, c.p, out)
		ms := time.duration_milliseconds(time.tick_since(t))
		total += ms
		want := len(reference) / stride
		verdict := "identical"
		if err != .None || rows != want {
			verdict = fmt.tprintf("FAIL %v after %d rows, reference %d", err, rows, want)
		} else {
			last := u8(0xFF) << uint((8 - c.p.columns % 8) % 8)
			check: for r in 0 ..< rows {
				a, b := out[r * stride:][:stride], reference[r * stride:][:stride]
				for i in 0 ..< stride {
					if (a[i] ~ b[i]) & (i == stride - 1 ? last : 0xFF) != 0 {
						verdict = fmt.tprintf("FAIL row %d differs at byte %d", r, i)
						break check
					}
				}
			}
		}
		if verdict == "identical" do verdict = compare_grey(data, c.p, out[:rows * stride], rows)
		if verdict != "identical" do failed += 1
		fmt.printfln("%-30s k=%-2d %5dx%-5d eol=%d align=%d eob=%d b1=%d %s; %.2f ms", filepath.base(c.stream), c.p.k, c.p.columns, want, c.flags[0], c.flags[1], c.flags[2], c.flags[3], verdict, ms)
	}
	fmt.printfln("%d cases, %d failed; %.1f ms", len(cases), failed, total)
	return
}

fuzz :: proc(cases: []Case) {
	rand.reset(1)
	decodes := 0
	for c in cases {
		data, _ := os.read_entire_file(c.stream, context.allocator)
		defer delete(data)
		reference, _ := os.read_entire_file(c.reference, context.allocator)
		out := make([]u8, len(reference) + ccitt.row_bytes(c.p))
		delete(reference)
		defer delete(out)
		for n := 0; n < len(data); n += max(1, len(data) / 64) {
			_, _ = ccitt.decode_into(data[:n], c.p, out)
			_, _ = ccitt.decode_grey_into(data[:n], c.p, 64, out, max(1, c.p.columns / 3), 21)
			decodes += 1
		}
		bad := make([]u8, len(data))
		defer delete(bad)
		for _ in 0 ..< 32 {
			copy(bad, data)
			for _ in 0 ..< 1 + rand.int_max(8) do if len(bad) > 0 {
				i := rand.int_max(len(bad))
				bad[i] ~= u8(1) << uint(rand.int_max(8))
			}
			_, _ = ccitt.decode_into(bad, c.p, out)
			_, _ = ccitt.decode_grey_into(bad, c.p, 64, out, max(1, c.p.columns / (1 + rand.int_max(8))), 1 + rand.int_max(64))
			decodes += 1
		}
	}
	fmt.printfln("fuzz: %d decodes of %d streams, none read or wrote out of bounds", decodes, len(cases))
}

pbm :: proc(path: string, w, h: int, black: proc(x, y: int) -> bool) {
	out: [dynamic]u8
	append(&out, ..transmute([]u8)fmt.tprintf("P4\n%d %d\n", w, h))
	row := make([]u8, (w + 7) / 8)
	defer delete(row)
	for y in 0 ..< h {
		for &v in row do v = 0
		for x in 0 ..< w do if black(x, y) do row[x >> 3] |= 0x80 >> uint(x & 7)
		append(&out, ..row)
	}
	if os.write_entire_file(path, out[:]) != nil {fmt.println("cannot write", path); os.exit(1)}
	delete(out)
}

pictures :: proc(dir: string) {
	// Row y: runs alternately white and black whose lengths step through
	// 0..2799, so that every terminating, makeup and extended code appears
	// in both colours, and runs past 2560 take several makeup codes.
	pbm(fmt.tprintf("%s/runs.pbm", dir), 6007, 120, proc(x, y: int) -> bool {
		at, colour := 0, false
		for k := y; ; k += 1 {
			length := k % 9 == 0 ? k % 64 : (k * 61 + y * 7) % 2800
			if x < at + length do return colour
			at += length
			colour = !colour
		}
	})
	// Edges with slopes of -3..3 columns a row (every vertical mode), and
	// blocks that end above a run (pass mode).
	pbm(fmt.tprintf("%s/edges.pbm", dir), 1000, 400, proc(x, y: int) -> bool {
		slope := x / 100 % 7 - 3
		edge := 50 + slope * y % 40
		inside := x % 100 > edge && x % 100 < edge + 30 + y / 13 % 20
		return inside != (y / 17 % 3 == 0 && x / 7 % 5 == 0)
	})
	pbm(fmt.tprintf("%s/narrow.pbm", dir), 13, 50, proc(x, y: int) -> bool {return (x * 3 + y * 5) % 7 < 3})
	pbm(fmt.tprintf("%s/one.pbm", dir), 1, 9, proc(x, y: int) -> bool {return y % 2 == 0})
	pbm(fmt.tprintf("%s/white.pbm", dir), 1728, 20, proc(x, y: int) -> bool {return false})
	pbm(fmt.tprintf("%s/black.pbm", dir), 1728, 20, proc(x, y: int) -> bool {return true})
}

main :: proc() {
	if len(os.args) != 3 {fmt.println("usage: ccitt_compare pictures dir | compare manifest | fuzz manifest"); os.exit(2)}
	switch os.args[1] {
	case "pictures":
		pictures(os.args[2])
	case "compare":
		cases := read_manifest(os.args[2])
		os.exit(len(cases) > 0 && compare(cases[:]) == 0 ? 0 : 1)
	case "fuzz":
		cases := read_manifest(os.args[2])
		fuzz(cases[:])
	case:
		fmt.println("unknown mode", os.args[1])
		os.exit(2)
	}
}

// decode_grey_into at several sizes against an area-mean box filter over
// the 1-bit rows just checked, as odpdf's: each sample's overlap with each
// output column, then each row's with each output row, in whole units, and
// u8(f64(sum) * (1 / f64(columns * rows)) + 0.5).
compare_grey :: proc(data: []u8, p: ccitt.Params, bits: []u8, rows: int) -> string {
	if rows == 0 do return "identical"
	stride := ccitt.row_bytes(p)
	sw, sh := p.columns, rows
	overlap :: proc(i, j, n, o: int) -> u64 {return u64(max(0, min((i + 1) * o, (j + 1) * n) - max(i * o, j * n)))}
	for s in ([5][2]int{{sw, sh}, {(sw + 1) / 2, (sh + 1) / 2}, {sw / 3, sh / 5}, {sw * 2 / 3, sh * 3 / 4}, {1, 1}}) {
		ow, oh := max(s[0], 1), max(s[1], 1)
		grey := make([]u8, ow * oh)
		defer delete(grey)
		got, err := ccitt.decode_grey_into(data, p, sh, grey, ow, oh)
		if err != .None || got != sh do return fmt.tprintf("FAIL grey %dx%d: %v after %d rows", ow, oh, err, got)
		sums := make([]u64, ow * oh)
		defer delete(sums)
		hsum := make([]u64, ow)
		defer delete(hsum)
		for y in 0 ..< sh {
			for &h in hsum do h = 0
			for x in 0 ..< sw do if bits[y * stride + x >> 3] >> uint(7 - x & 7) & 1 != 0 {
				for j := x * ow / sw; j < ow && j * sw < (x + 1) * ow; j += 1 do hsum[j] += 255 * overlap(x, j, sw, ow)
			}
			for k := y * oh / sh; k < oh && k * sh < (y + 1) * oh; k += 1 do for h, j in hsum do sums[k * ow + j] += h * overlap(y, k, sh, oh)
		}
		per_area := 1 / f64(sw * sh)
		for v, i in sums {
			if want := u8(f64(v) * per_area + 0.5); grey[i] != want do return fmt.tprintf("FAIL grey %dx%d: (%d, %d) is %d, not %d", ow, oh, i % ow, i / ow, grey[i], want)
		}
	}
	return "identical"
}
