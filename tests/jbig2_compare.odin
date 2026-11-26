// Decodes JBIG2 files with oicut/jbig2 and compares the first page with a
// reference PBM (1 black), which must be identical, padding bits aside.
// tests/jbig2_check.sh fetches the files and makes the references; each
// argument is a file, its reference beside it in ref/ as name.pbm.
//   -embedded  splits each sequential file as a PDF holds it, page 0's
//              segments in a globals stream and the rest in the page
//              stream, both without the file header, and decodes those
//   -fuzz      decodes every file cut short and with bits flipped instead
//              (built with -sanitize:address)
//   odin run tests/jbig2_compare.odin -file -- [-embedded | -fuzz] file...
package jbig2_compare

import jbig2 "../image/jbig2"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:time"

// A binary PBM's size and rows.
read_pbm :: proc(data: []u8) -> (w, h: int, rows: []u8, ok: bool) {
	if len(data) < 3 || data[0] != 'P' || data[1] != '4' do return
	at := 2
	field :: proc(data: []u8, at: ^int) -> (int, bool) {
		for at^ < len(data) && (data[at^] == ' ' || data[at^] == '\n' || data[at^] == '\r' || data[at^] == '\t') do at^ += 1
		start := at^
		for at^ < len(data) && data[at^] >= '0' && data[at^] <= '9' do at^ += 1
		return strconv.parse_int(string(data[start:at^]))
	}
	w = field(data, &at) or_return
	h = field(data, &at) or_return
	at += 1
	if at + (w + 7) / 8 * h > len(data) do return
	return w, h, data[at:][:(w + 7) / 8 * h], true
}

main :: proc() {
	args := os.args[1:]
	fuzz := len(args) > 0 && args[0] == "-fuzz"
	if fuzz do args = args[1:]
	embedded := len(args) > 0 && args[0] == "-embedded"
	if embedded do args = args[1:]
	failed := 0
	compared := 0
	total: f64
	rand.reset(1)
	decodes := 0
	for path in args {
		name := filepath.base(path)
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil {fmt.println("cannot read", path); failed += 1; continue}
		defer delete(data)
		if fuzz {
			out := make([]u8, 1 << 20)
			defer delete(out)
			for n := 0; n < len(data); n += max(1, len(data) / 48) {
				slow(name, "cut", n, data[:n], out)
				decodes += 1
			}
			bad := make([]u8, len(data))
			defer delete(bad)
			for flips in 0 ..< 24 {
				copy(bad, data)
				for _ in 0 ..< 1 + rand.int_max(6) {
					i := rand.int_max(len(bad))
					bad[i] ~= u8(1) << uint(rand.int_max(8))
				}
				slow(name, "flipped", flips, bad, out)
				decodes += 1
			}
			continue
		}
		ref_path := fmt.tprintf("%s/ref/%s.pbm", filepath.dir(path), filepath.stem(path))
		ref, rerr := os.read_entire_file(ref_path, context.allocator)
		if rerr != nil {fmt.println("cannot read", ref_path); failed += 1; continue}
		defer delete(ref)
		w, h, rows, ok := read_pbm(ref)
		if !ok {fmt.println("bad PBM", ref_path); failed += 1; continue}
		globals: []u8
		if embedded {
			g, p, split_ok := split(data)
			if !split_ok do continue
			globals, data = g, p
		}
		page, perr := jbig2.get_page(data, globals)
		verdict := "identical"
		out := make([]u8, (page.width + 7) / 8 * page.height)
		defer delete(out)
		t := time.tick_now()
		_, derr := jbig2.decode_into(data, out, globals)
		ms := time.duration_milliseconds(time.tick_since(t))
		total += ms
		switch {
		case perr != .None || derr != .None:
			verdict = fmt.tprintf("FAIL %v %v", perr, derr)
		case page.width != w || page.height != h:
			verdict = fmt.tprintf("FAIL size %dx%d, jbig2dec %dx%d", page.width, page.height, w, h)
		case:
			stride := (w + 7) / 8
			last := u8(0xFF) << uint((8 - w % 8) % 8)
			differ, first := 0, -1
			for y in 0 ..< h do for i in 0 ..< stride {
				m := i == stride - 1 ? last : 0xFF
				x := (out[y * stride + i] ~ rows[y * stride + i]) & m
				if x != 0 {
					if first < 0 do first = y
					for b in 0 ..< 8 do if x & (0x80 >> uint(b)) != 0 do differ += 1
				}
			}
			if differ > 0 do verdict = fmt.tprintf("FAIL %d pixels differ, first in row %d", differ, first)
		}
		if verdict != "identical" do failed += 1
		compared += 1
		fmt.printfln("%-58s %5dx%-5d %s; %.2f ms", name, w, h, verdict, ms)
	}
	if fuzz {
		fmt.printfln("fuzz: %d decodes of %d files, none read or wrote out of bounds", decodes, len(args))
		return
	}
	fmt.printfln("%d files, %d failed; %.1f ms", compared, failed, total)
	os.exit(failed == 0 && compared > 0 ? 0 : 1)
}

// A sequential file's segments as PDF holds them: page 0's (the globals) and
// the others, without the file header. False for a random-access file or a
// segment of unknown length.
split :: proc(file: []u8) -> (globals, page: []u8, ok: bool) {
	if len(file) < 9 || file[8] & 1 == 0 do return
	at := 9 + (file[8] & 2 == 0 ? 4 : 0)
	g, p: [dynamic]u8
	for at + 6 <= len(file) {
		start := at
		number := u32(file[at]) << 24 | u32(file[at + 1]) << 16 | u32(file[at + 2]) << 8 | u32(file[at + 3])
		flags := file[at + 4]
		at += 5
		count := int(file[at] >> 5)
		if count == 7 {
			count = int((u32(file[at]) << 24 | u32(file[at + 1]) << 16 | u32(file[at + 2]) << 8 | u32(file[at + 3])) & 0x1FFF_FFFF)
			at += 4 + (count + 8) / 8
		} else {
			at += 1
		}
		at += count * (number <= 256 ? 1 : number <= 65536 ? 2 : 4)
		page_number: u32
		if flags & 0x40 != 0 {
			page_number = u32(file[at]) << 24 | u32(file[at + 1]) << 16 | u32(file[at + 2]) << 8 | u32(file[at + 3])
			at += 4
		} else {
			page_number = u32(file[at])
			at += 1
		}
		length := u32(file[at]) << 24 | u32(file[at + 1]) << 16 | u32(file[at + 2]) << 8 | u32(file[at + 3])
		at += 4
		if length == 0xFFFFFFFF || at + int(length) > len(file) do return
		at += int(length)
		if flags & 63 == 51 do break // end of file: not in PDF
		append(page_number == 0 ? &g : &p, ..file[start:at])
	}
	return g[:], p[:], true
}

// A fuzz decode; one taking over a second is reported, for the work a broken
// file can ask for is bounded but should stay small.
slow :: proc(name, how: string, n: int, data, out: []u8) {
	t := time.tick_now()
	_, _ = jbig2.decode_into(data, out)
	if ms := time.duration_milliseconds(time.tick_since(t)); ms > 1000 do fmt.eprintfln("slow: %s %s %d: %.0f ms", name, how, n, ms)
}
