// Checks read_planar against read_rgba: every frame's planes, converted by
// planar_to_rgba (the reference for a shader), must equal the RGBA the
// reader produces itself, byte for byte. Also reports the planar layout and
// the bytes per pixel saved.
//
//   /tmp/movie_planar FILE [hardware]
package movie_planar

import media "../media"
import video "../video"
import "core:fmt"
import "core:os"

main :: proc() {
	if len(os.args) < 2 {fmt.eprintln("usage: movie_planar FILE [hardware]"); os.exit(2)}
	config: video.Reader_Config
	config.preference = len(os.args) > 2 && os.args[2] == "hardware" ? .Automatic : .Native
	rgba_reader, planar_reader: video.Reader
	if e := video.open_reader(&rgba_reader, os.args[1], config); e != .None {fmt.eprintln("open", e, rgba_reader.error_detail); os.exit(1)}
	if e := video.open_reader(&planar_reader, os.args[1], config); e != .None {fmt.eprintln("open", e); os.exit(1)}
	defer video.close_reader(&rgba_reader)
	defer video.close_reader(&planar_reader)
	rgba_buf, planar_buf, scratch: [dynamic]u8
	defer {delete(rgba_buf); delete(planar_buf); delete(scratch)}
	frames, mismatched := 0, 0
	layout: video.Planar
	for {
		a, ea := video.read_rgba(&rgba_reader, &rgba_buf)
		b, eb := video.read_planar(&planar_reader, &planar_buf)
		if ea != eb {fmt.eprintln("frame", frames, ea, "vs", eb); os.exit(1)}
		if ea != .None {
			if ea != .End_Of_Stream {fmt.eprintln("frame", frames, ea, rgba_reader.error_detail, planar_reader.error_detail); os.exit(1)}
			break
		}
		if b.strides[0] == 0 {fmt.eprintln("planar frame without planes"); os.exit(1)}
		resize(&scratch, a.width * a.height * 4)
		video.planar_to_rgba(b, planar_buf[:], scratch[:])
		if string(scratch[:]) != string(rgba_buf[:]) do mismatched += 1
		layout = b
		frames += 1
	}
	_, sy := media.chroma_subsampling(layout.chroma)
	bytes := layout.strides[0] * layout.height
	if layout.chroma != .Monochrome {
		ch := (layout.height + sy - 1) / sy
		bytes += (layout.strides[1] + layout.strides[2]) * ch
	}
	bytes += layout.alpha_stride * layout.height
	fmt.printfln("%s: %d frames, %d differ; %dx%d %v %d-bit in %d-bit storage, alpha %v, colour %v; %.2f bytes/pixel planar vs 4 RGBA", os.args[1], frames, mismatched, layout.width, layout.height, layout.chroma, layout.bit_depth, layout.storage_bits, layout.alpha_stride > 0, layout.color, f64(bytes) / f64(layout.width * layout.height))
	if mismatched != 0 || frames == 0 do os.exit(1)
}
