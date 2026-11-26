// Decodes JPEG 2000 codestreams and JP2 files with oicut/jpx and with
// OpenJPEG (the reference, BSD licensed: libopenjp2 from the system,
// through its API, so without opj_decompress's colour conversions, which
// guess sYCC for subsampled components and apply ICC profiles) and
// compares every component sample: identical, or within 1.
//   odin run tests/jpx_compare.odin -file -- file...
// With -fuzz, it instead decodes every file cut short and with bits flipped
// (built with -sanitize:address).
package jpx_compare

import jpx "../image/jpx"
import "core:c"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

foreign import openjp2 "system:openjp2"

Opj_Image_Comp :: struct {
	dx, dy, w, h, x0, y0: u32,
	prec, bpp, sgnd:      u32,
	resno_decoded:        u32,
	factor:               u32,
	data:                 [^]i32,
	alpha:                u16,
}

Opj_Image :: struct {
	x0, y0, x1, y1:  u32,
	numcomps:        u32,
	color_space:     c.int,
	comps:           [^]Opj_Image_Comp,
	icc_profile_buf: rawptr,
	icc_profile_len: u32,
}

@(default_calling_convention = "c")
foreign openjp2 {
	opj_create_decompress :: proc(format: c.int) -> rawptr ---
	opj_set_default_decoder_parameters :: proc(parameters: rawptr) ---
	opj_setup_decoder :: proc(codec: rawptr, parameters: rawptr) -> b32 ---
	opj_stream_create_default_file_stream :: proc(fname: cstring, is_read: b32) -> rawptr ---
	opj_read_header :: proc(stream: rawptr, codec: rawptr, image: ^^Opj_Image) -> b32 ---
	opj_decode :: proc(codec: rawptr, stream: rawptr, image: ^Opj_Image) -> b32 ---
	opj_end_decompress :: proc(codec: rawptr, stream: rawptr) -> b32 ---
	opj_image_destroy :: proc(image: ^Opj_Image) ---
	opj_stream_destroy :: proc(stream: rawptr) ---
	opj_destroy_codec :: proc(codec: rawptr) ---
}

// OpenJPEG's decode of a file; nil if it refuses it.
reference :: proc(path: string, jp2: bool) -> ^Opj_Image {
	codec := opj_create_decompress(jp2 ? 2 : 0)
	if codec == nil do return nil
	defer opj_destroy_codec(codec)
	parameters := new([65536]u8) // opj_dparameters_t, filled by OpenJPEG
	defer free(parameters)
	opj_set_default_decoder_parameters(parameters)
	if !opj_setup_decoder(codec, parameters) do return nil
	stream := opj_stream_create_default_file_stream(strings.clone_to_cstring(path, context.temp_allocator), true)
	if stream == nil do return nil
	defer opj_stream_destroy(stream)
	image: ^Opj_Image
	if !opj_read_header(stream, codec, &image) do return nil
	if !opj_decode(codec, stream, image) || !opj_end_decompress(codec, stream) {
		opj_image_destroy(image)
		return nil
	}
	return image
}

main :: proc() {
	args := os.args[1:]
	if len(args) > 0 && args[0] == "-fuzz" {
		fuzz(args[1:])
		return
	}
	failed, files := 0, 0
	total: f64
	for path in args {
		name := filepath.base(path)
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil {fmt.println("cannot read", path); failed += 1; continue}
		defer delete(data)
		files += 1
		jp2 := len(data) >= 12 && data[4] == 'j' && data[5] == 'P'
		ref := reference(path, jp2)
		defer if ref != nil do opj_image_destroy(ref)
		info, ierr := jpx.get_info(data)
		if ierr != .None {
			fmt.printfln("%-28s oicut %v%s", name, ierr, ref == nil ? ", OpenJPEG refuses it too" : "")
			if ref != nil && ierr != .Unsupported do failed += 1
			continue
		}
		samples := make([]u16, info.width * info.height * info.components)
		defer delete(samples)
		t := time.tick_now()
		derr := jpx.decode_into(data, samples)
		ms := time.duration_milliseconds(time.tick_since(t))
		total += ms
		switch {
		case derr != .None && ref == nil:
			fmt.printfln("%-28s both refuse (%v)", name, derr)
			continue
		case derr != .None:
			fmt.printfln("%-28s %dx%d: oicut %v", name, info.width, info.height, derr)
			failed += 1
			continue
		case ref == nil:
			fmt.printfln("%-28s OpenJPEG refuses it, oicut decodes it", name)
			continue
		case int(ref.numcomps) != info.components:
			fmt.printfln("%-28s FAIL %d components, OpenJPEG %d", name, info.components, ref.numcomps)
			failed += 1
			continue
		}
		worst := 0
		for k in 0 ..< info.components {
			comp := ref.comps[k]
			offset := comp.sgnd != 0 ? i32(1) << (comp.prec - 1) : 0
			// Component sample (x, y) sits at output pixel (x0 + x) dx - image x0.
			for y in 0 ..< int(comp.h) do for x in 0 ..< int(comp.w) {
				ix := clamp((int(comp.x0) + x) * int(comp.dx) - int(ref.x0), 0, info.width - 1)
				iy := clamp((int(comp.y0) + y) * int(comp.dy) - int(ref.y0), 0, info.height - 1)
				ours := i32(samples[(iy * info.width + ix) * info.components + k])
				worst = max(worst, int(abs(ours - (comp.data[y * int(comp.w) + x] + offset))))
			}
		}
		verdict := worst == 0 ? "identical" : worst <= 1 ? fmt.tprintf("within %d", worst) : fmt.tprintf("FAIL max %d", worst)
		if worst > 1 do failed += 1
		fmt.printfln("%-28s %5dx%-5d %d comp %-14s %.1f ms", name, info.width, info.height, info.components, verdict, ms)
	}
	fmt.printfln("%d files, %d failed; %.0f ms", files, failed, total)
	os.exit(failed == 0 ? 0 : 1)
}

fuzz :: proc(paths: []string) {
	rand.reset(1)
	decodes := 0
	for path in paths {
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil do continue
		defer delete(data)
		try :: proc(data: []u8) {
			info, ierr := jpx.get_info(data)
			if ierr != .None || info.width * info.height * info.components > 1 << 26 do return
			samples := make([]u16, info.width * info.height * info.components)
			defer delete(samples)
			_ = jpx.decode_into(data, samples)
		}
		for n := 0; n < len(data); n += max(1, len(data) / 32) {
			try(data[:n])
			decodes += 1
		}
		bad := make([]u8, len(data))
		defer delete(bad)
		for _ in 0 ..< 16 {
			copy(bad, data)
			for _ in 0 ..< 1 + rand.int_max(6) {
				i := rand.int_max(len(bad))
				bad[i] ~= u8(1) << uint(rand.int_max(8))
			}
			try(bad)
			decodes += 1
		}
	}
	fmt.printfln("fuzz: %d decodes of %d files, none read or wrote out of bounds", decodes, len(paths))
}
