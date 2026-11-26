// Converts colours to sRGB with oicut/icc and with Little CMS 2 (the
// reference, MIT licensed, linked from the system) and compares the 8-bit
// results per channel: at most 1 apart for matrix/TRC and gray profiles
// and 2 for LUT profiles, from its default (optimized) transform or from
// its exact one (cmsFLAGS_NOOPTIMIZE), where the optimization is coarse:
// for a linear gray profile it samples the steep start of the sRGB curve
// too sparsely. Each profile is tried in every intent, without and with
// black point compensation, over every 8-bit gray, RGB at a step of 3 per
// channel, or CMYK at a step of 15.
//   -fuzz  parses every profile cut short and with bytes changed instead,
//          and builds and applies what parses (built with -sanitize:address)
//   odin run tests/icc_compare.odin -file -- profile.icc...
package icc_compare

import icc "../icc"
import "core:c"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:path/filepath"

foreign import lcms "system:lcms2"

@(default_calling_convention = "c")
foreign lcms {
	cmsOpenProfileFromMem :: proc(data: rawptr, size: u32) -> rawptr ---
	cmsCreate_sRGBProfile :: proc() -> rawptr ---
	cmsCloseProfile :: proc(p: rawptr) -> c.int ---
	cmsCreateTransform :: proc(input: rawptr, in_format: u32, output: rawptr, out_format: u32, intent: u32, flags: u32) -> rawptr ---
	cmsDeleteTransform :: proc(t: rawptr) ---
	cmsDoTransform :: proc(t: rawptr, input: rawptr, output: rawptr, size: u32) ---
}

TYPE_GRAY_8 :: 3 << 16 | 1 << 3 | 1
TYPE_RGB_8 :: 4 << 16 | 3 << 3 | 1
TYPE_CMYK_8 :: 6 << 16 | 4 << 3 | 1
BLACK_POINT_COMPENSATION :: 0x2000
NO_OPTIMIZE :: 0x0100

main :: proc() {
	if len(os.args) > 1 && os.args[1] == "-fuzz" {
		fuzz(os.args[2:])
		return
	}
	srgb := cmsCreate_sRGBProfile()
	failed := 0
	for path in os.args[1:] {
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil {fmt.println("cannot read", path); failed += 1; continue}
		defer delete(data)
		name := filepath.base(path)
		p, perr := icc.parse(data)
		if perr != .None {
			fmt.printfln("%-28s oicut: %v", name, perr)
			continue
		}
		defer icc.destroy_profile(&p)
		ref := cmsOpenProfileFromMem(raw_data(data), u32(len(data)))
		if ref == nil {fmt.printfln("%-28s Little CMS refuses it", name); continue}
		defer cmsCloseProfile(ref)
		channels, format := 3, u32(TYPE_RGB_8)
		#partial switch p.space {
		case .Gray:
			channels, format = 1, TYPE_GRAY_8
		case .CMYK:
			channels, format = 4, TYPE_CMYK_8
		case .RGB:
		case:
			fmt.printfln("%-28s %v: not compared", name, p.space)
			continue
		}
		// The samples.
		step := channels == 1 ? 1 : channels == 3 ? 3 : 15
		levels := 255 / step + 1
		n := 1
		for _ in 0 ..< channels do n *= levels
		input := make([]u8, n * channels)
		defer delete(input)
		for i in 0 ..< n {
			k := i
			for c := channels - 1; c >= 0; c -= 1 {
				input[i * channels + c] = u8(min(k % levels * step, 255))
				k /= levels
			}
		}
		ours, theirs, exact := make([]u8, n * 3), make([]u8, n * 3), make([]u8, n * 3)
		defer {delete(ours); delete(theirs); delete(exact)}
		tolerance := p.has_matrix || p.space == .Gray ? 1 : 2
		for intent in icc.Intent do for bpc in ([2]bool{false, true}) {
			t, terr := icc.build(&p, intent, bpc)
			if terr != .None {
				fmt.printfln("%-28s %v bpc=%v: oicut %v", name, intent, bpc, terr)
				failed += 1
				continue
			}
			icc.apply_8(&t, input, channels, ours, 3, n)
			icc.destroy_transform(&t)
			flags := u32(bpc ? BLACK_POINT_COMPENSATION : 0)
			x := cmsCreateTransform(ref, format, srgb, TYPE_RGB_8, u32(intent), flags)
			if x == nil {fmt.printfln("%-28s %v: Little CMS makes no transform", name, intent); continue}
			cmsDoTransform(x, raw_data(input), raw_data(theirs), u32(n))
			cmsDeleteTransform(x)
			// And unoptimized: its pipeline evaluated for each colour.
			x = cmsCreateTransform(ref, format, srgb, TYPE_RGB_8, u32(intent), flags | NO_OPTIMIZE)
			cmsDoTransform(x, raw_data(input), raw_data(exact), u32(n))
			cmsDeleteTransform(x)
			exact_worst := 0
			for v, i in ours do exact_worst = max(exact_worst, abs(int(v) - int(exact[i])))
			worst, over, at := 0, 0, -1
			for v, i in ours {
				d := abs(int(v) - int(theirs[i]))
				if d > worst {worst, at = d, i / 3}
				// Within reach of either: Little CMS's default (optimized), or its
				// pipeline evaluated exactly, where its optimization is coarse.
				if d > tolerance && abs(int(v) - int(exact[i])) > tolerance do over += 1
			}
			verdict := over == 0 ? "ok" : "FAIL"
			if over > 0 do failed += 1
			fmt.printf("%-28s %-21v bpc=%-5v max %d (unoptimized %d), %d of %d over %d %s", name, intent, bpc, worst, exact_worst, over, n * 3, tolerance, verdict)
			if at >= 0 && worst > tolerance do fmt.printf("; worst at %v: %v vs %v", input[at * channels:][:channels], ours[at * 3:][:3], theirs[at * 3:][:3])
			fmt.println()
		}
	}
	cmsCloseProfile(srgb)
	fmt.printfln("%d failed", failed)
	os.exit(failed == 0 ? 0 : 1)
}

fuzz :: proc(paths: []string) {
	rand.reset(1)
	tries, parsed := 0, 0
	pixels: [64 * 4]u8
	for &v, i in pixels do v = u8(i * 37)
	out: [64 * 4]u8
	try :: proc(data: []u8, pixels, out: []u8) -> bool {
		p, err := icc.parse(data)
		if err != .None do return false
		defer icc.destroy_profile(&p)
		// One intent and choice of compensation a try: each build samples a grid.
		{
			t, terr := icc.build(&p, icc.Intent(rand.int_max(4)), rand.int_max(2) == 0)
			if terr != .None do return true
			channels := p.space == .Gray ? 1 : p.space == .CMYK ? 4 : 3
			icc.apply_8(&t, pixels, channels, out, 4, 64)
			_ = icc.colour(&t, {0.2, 0.5, 0.7, 0.1})
			icc.destroy_transform(&t)
		}
		return true
	}
	for path in paths {
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil do continue
		defer delete(data)
		for n := 0; n < len(data); n += max(1, len(data) / 64) {
			tries += 1
			if try(data[:n], pixels[:], out[:]) do parsed += 1
		}
		bad := make([]u8, len(data))
		defer delete(bad)
		for _ in 0 ..< 200 {
			copy(bad, data)
			for _ in 0 ..< 1 + rand.int_max(8) {
				i := rand.int_max(len(bad))
				if rand.int_max(2) == 0 {
					bad[i] = u8(rand.int_max(256)) // a whole byte: counts, offsets, sizes
				} else {
					bad[i] ~= u8(1) << uint(rand.int_max(8))
				}
			}
			tries += 1
			if try(bad, pixels[:], out[:]) do parsed += 1
		}
	}
	fmt.printfln("fuzz: %d profiles tried (%d parsed and built), none read or wrote out of bounds", tries, parsed)
}
