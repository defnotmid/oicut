// Decodes JPEG files with oicut/jpeg and with libjpeg-turbo (the reference
// and the speed to meet: TurboJPEG at its defaults, its integer IDCT and fancy
// upsampling) and compares the RGBA8 results, which must be identical.
// decode_components_into is compared too, in each Colour_Transform: Auto
// against libjpeg-turbo's gray, RGB or CMYK output, None and Apply against
// that output for the file given an Adobe marker of the same choice. Each
// file is compared again at 1/2, 1/4 and 1/8 (decode_into's reduce against
// libjpeg-turbo's scaling factor), in RGBA8 and its components.
// CMYK and YCCK files are compared through libjpeg-turbo's CMYK output and
// oicut's CMYK to RGB rule. Times are the best of several decodes each.
// tests/image_check.sh builds the pinned libjpeg-turbo (tools/fetch_third_party.sh)
// into .work/libjpeg-turbo and runs this; by hand:
//   odin run tests/jpeg_compare.odin -file -o:speed -extra-linker-flags:-L.work/libjpeg-turbo -- file...
package jpeg_compare

import jpeg "../image/jpeg"
import "core:c"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:time"

foreign import turbo "system:turbojpeg"

@(default_calling_convention = "c")
foreign turbo {
	tj3Init :: proc(init_type: c.int) -> rawptr ---
	tj3Destroy :: proc(handle: rawptr) ---
	tj3GetErrorStr :: proc(handle: rawptr) -> cstring ---
	tj3Get :: proc(handle: rawptr, param: c.int) -> c.int ---
	tj3DecompressHeader :: proc(handle: rawptr, jpeg: [^]u8, size: c.size_t) -> c.int ---
	tj3Decompress8 :: proc(handle: rawptr, jpeg: [^]u8, size: c.size_t, dst: [^]u8, pitch: c.int, pixel_format: c.int) -> c.int ---
	tj3SetScalingFactor :: proc(handle: rawptr, factor: Scaling_Factor) -> c.int ---
}

Scaling_Factor :: struct {
	num, denom: c.int,
}

TJINIT_DECOMPRESS :: 1
TJPARAM_JPEGWIDTH :: 5
TJPARAM_JPEGHEIGHT :: 6
TJPARAM_COLORSPACE :: 8
TJPF_RGB :: 0
TJPF_GRAY :: 6
TJPF_RGBA :: 7
TJPF_CMYK :: 11
TJCS_CMYK :: 3
TJCS_YCCK :: 4

// The scaling factor's denominator set last (TurboJPEG does not give it back).
denominator := 1

set_scaling :: proc(h: rawptr, denom: int) -> c.int {
	denominator = denom
	return tj3SetScalingFactor(h, {1, c.int(denom)})
}

// A side at the scaling factor, rounded up, as TJSCALED.
scaled :: proc(h: rawptr, side: int) -> int {
	return (side + denominator - 1) / denominator
}

// libjpeg-turbo's decode as RGBA8; nil if it refuses the file.
turbo_decode :: proc(h: rawptr, data: []u8, out: ^[dynamic]u8) -> (width, height: int, ok: bool) {
	if tj3DecompressHeader(h, raw_data(data), c.size_t(len(data))) != 0 do return
	width, height = int(tj3Get(h, TJPARAM_JPEGWIDTH)), int(tj3Get(h, TJPARAM_JPEGHEIGHT))
	cmyk := tj3Get(h, TJPARAM_COLORSPACE) == TJCS_CMYK || tj3Get(h, TJPARAM_COLORSPACE) == TJCS_YCCK
	// At libjpeg-turbo's scaling factor (TJSCALED).
	width, height = scaled(h, width), scaled(h, height)
	resize(out, width * height * 4)
	if tj3Decompress8(h, raw_data(data), c.size_t(len(data)), raw_data(out^), 0, cmyk ? TJPF_CMYK : TJPF_RGBA) != 0 do return
	if cmyk {
		blinn :: proc(x, y: u8) -> u8 {t := u32(x) * u32(y) + 128; return u8((t + t >> 8) >> 8)}
		for i := 0; i < len(out); i += 4 {
			k := out[i + 3]
			out[i], out[i + 1], out[i + 2], out[i + 3] = blinn(out[i], k), blinn(out[i + 1], k), blinn(out[i + 2], k), 255
		}
	}
	return width, height, true
}

// libjpeg-turbo's decode in the file's own space: gray, RGB or CMYK.
turbo_components :: proc(h: rawptr, data: []u8, n: int, out: ^[dynamic]u8) -> bool {
	if tj3DecompressHeader(h, raw_data(data), c.size_t(len(data))) != 0 do return false
	resize(out, scaled(h, int(tj3Get(h, TJPARAM_JPEGWIDTH))) * scaled(h, int(tj3Get(h, TJPARAM_JPEGHEIGHT))) * n)
	format: c.int = n == 1 ? TJPF_GRAY : n == 3 ? TJPF_RGB : TJPF_CMYK
	return tj3Decompress8(h, raw_data(data), c.size_t(len(data)), raw_data(out^), 0, format) == 0
}

// Every reduction (1/2, 1/4, 1/8) against libjpeg-turbo's scaled decode,
// RGBA8 and the components as Auto gives them; "" when all are identical.
compare_reduced :: proc(h: rawptr, data: []u8, reference: ^[dynamic]u8) -> string {
	ft, _ := jpeg.get_features(data)
	defer set_scaling(h, 1)
	for r in 1 ..= 3 {
		if set_scaling(h, 1 << uint(r)) != 0 do return fmt.tprintf("FAIL 1/%d: libjpeg-turbo will not scale (%s)", 1 << uint(r), tj3GetErrorStr(h))
		reduce, w, ht := jpeg.reduce_for(ft, (ft.width + (1 << uint(r)) - 1) >> uint(r), (ft.height + (1 << uint(r)) - 1) >> uint(r))
		if reduce != r && (w > 1 || ht > 1) do return fmt.tprintf("FAIL reduce_for gives %d for 1/%d", reduce, 1 << uint(r))
		tw, th, ok := turbo_decode(h, data, reference)
		if !ok do return fmt.tprintf("FAIL 1/%d: libjpeg-turbo refuses (%s)", 1 << uint(r), tj3GetErrorStr(h))
		if tw != w || th != ht do return fmt.tprintf("FAIL 1/%d: %dx%d, libjpeg-turbo %dx%d", 1 << uint(r), w, ht, tw, th)
		pixels := make([]u8, w * ht * 4)
		defer delete(pixels)
		if e := jpeg.decode_into(data, pixels, reduce = r); e != .None do return fmt.tprintf("FAIL 1/%d: %v", 1 << uint(r), e)
		if n := count_differences(pixels, reference[:]); n > 0 do return fmt.tprintf("FAIL 1/%d: %d samples differ", 1 << uint(r), n)
		samples := make([]u8, w * ht * ft.components)
		defer delete(samples)
		if !turbo_components(h, data, ft.components, reference) do return fmt.tprintf("FAIL 1/%d components: libjpeg-turbo refuses", 1 << uint(r))
		if e := jpeg.decode_components_into(data, samples, reduce = r); e != .None do return fmt.tprintf("FAIL 1/%d components: %v", 1 << uint(r), e)
		if n := count_differences(samples, reference[:]); n > 0 do return fmt.tprintf("FAIL 1/%d components: %d samples differ", 1 << uint(r), n)
	}
	return ""
}

// The file with its APP0 (JFIF) and Adobe markers replaced by an Adobe
// marker of `transform`, which libjpeg-turbo then follows.
with_adobe :: proc(data: []u8, transform: u8) -> []u8 {
	out: [dynamic]u8
	append(&out, 0xFF, 0xD8, 0xFF, 0xEE, 0, 14, 'A', 'd', 'o', 'b', 'e', 0, 100, 0, 0, 0, 0, transform)
	at := 2
	for at + 4 <= len(data) && data[at] == 0xFF && data[at + 1] != 0xDA {
		n := min(2 + (int(data[at + 2]) << 8 | int(data[at + 3])), len(data) - at)
		if data[at + 1] != 0xE0 && data[at + 1] != 0xEE do append(&out, ..data[at:][:n])
		at += n
	}
	append(&out, ..data[at:])
	return out[:]
}

main :: proc() {
	h := tj3Init(TJINIT_DECOMPRESS)
	failed := 0
	total_ours, total_turbo: f64
	reference: [dynamic]u8
	for path in os.args[1:] {
		name := filepath.base(path)
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil {fmt.println("cannot read", path); failed += 1; continue}
		w, ht, ok := turbo_decode(h, data, &reference)
		img, ierr := jpeg.decode(data)
		switch {
		case !ok && ierr != .None:
			fmt.printfln("%-30s both refuse (%v)", name, ierr)
			continue
		case !ok:
			fmt.printfln("%-30s libjpeg-turbo refuses (%s), oicut decodes %dx%d", name, tj3GetErrorStr(h), img.width, img.height)
			jpeg.destroy_image(&img)
			continue
		case ierr == .Unsupported:
			fmt.printfln("%-30s unsupported by oicut (libjpeg-turbo decodes %dx%d)", name, w, ht)
			continue
		case ierr != .None:
			fmt.printfln("%-30s FAIL oicut %v, libjpeg-turbo decodes %dx%d", name, ierr, w, ht)
			failed += 1
			continue
		}
		verdict := "identical"
		if img.width != w || img.height != ht {
			verdict = fmt.tprintf("FAIL size %dx%d, libjpeg-turbo %dx%d", img.width, img.height, w, ht)
		} else {
			differ, worst := 0, 0
			first := -1
			for v, i in img.pixels {
				d := abs(int(v) - int(reference[i]))
				if d == 0 do continue
				if first < 0 do first = i
				differ += 1
				worst = max(worst, d)
			}
			if first >= 0 {
				p := first / 4
				verdict = fmt.tprintf("FAIL %d samples differ (at most %d), first (%d, %d): %v vs %v", differ, worst, p % w, p / w, img.pixels[p * 4:][:4], reference[p * 4:][:4])
			}
		}
		if verdict == "identical" {
			ft, _ := jpeg.get_features(data)
			samples := make([]u8, ft.width * ft.height * ft.components)
			defer delete(samples)
			for transform in jpeg.Colour_Transform {
				if ft.components == 1 && transform != .Auto do continue
				source := data
				if transform != .Auto do source = with_adobe(data, transform == .None ? 0 : ft.components == 3 ? 1 : 2)
				defer if transform != .Auto do delete(source)
				if !turbo_components(h, source, ft.components, &reference) {
					verdict = fmt.tprintf("FAIL components %v: libjpeg-turbo refuses (%s)", transform, tj3GetErrorStr(h))
				} else if e := jpeg.decode_components_into(data, samples, transform); e != .None {
					verdict = fmt.tprintf("FAIL components %v: %v", transform, e)
				} else if differ := count_differences(samples, reference[:]); differ > 0 {
					verdict = fmt.tprintf("FAIL components %v: %d samples differ", transform, differ)
				}
			}
		}
		if verdict == "identical" {
			if v := compare_reduced(h, data, &reference); v != "" do verdict = v
		}
		if verdict != "identical" do failed += 1
		jpeg.destroy_image(&img)
		// Best of seven, each side.
		ours, theirs := max(f64), max(f64)
		for _ in 0 ..< 7 {
			t := time.tick_now()
			again, _ := jpeg.decode(data)
			ours = min(ours, time.duration_milliseconds(time.tick_since(t)))
			jpeg.destroy_image(&again)
			t = time.tick_now()
			turbo_decode(h, data, &reference)
			theirs = min(theirs, time.duration_milliseconds(time.tick_since(t)))
		}
		total_ours += ours
		total_turbo += theirs
		fmt.printfln("%-30s %4dx%-4d %s; %.2f ms (turbo %.2f, %.2fx)", name, w, ht, verdict, ours, theirs, ours / theirs)
		delete(data)
	}
	if total_turbo > 0 do fmt.printfln("total %.2f ms (turbo %.2f, %.2fx)", total_ours, total_turbo, total_ours / total_turbo)
	fmt.printfln("%d failed", failed)
	tj3Destroy(h)
	os.exit(failed == 0 ? 0 : 1)
}

count_differences :: proc(a, b: []u8) -> (n: int) {
	if len(a) != len(b) do return max(int)
	for v, i in a do if v != b[i] do n += 1
	return
}
