// Common-API integration gate. --hardware refuses software fallback on both
// encode and decode. Native and Vulkan pixels must match, including final drain.
// Optional arguments: prefix h264|h265 depth gop frames width height.
package main

import media "../media"
import native "../media/native"
import vulkan "../media/vulkan"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"

Sink :: struct {
	stream, pixels:               [dynamic]u8,
	units:                        [dynamic][2]int, // each packet's bytes in stream: one access unit
	frame:                        [dynamic]u8,
	frames, width, height, depth: int,
}
take_packets :: proc(s: ^Sink, encoder: ^media.Session) {
	for {
		_, ready, e := media.receive_packet(encoder, &s.frame)
		check(e)
		if !ready do return
		append(&s.units, [2]int{len(s.stream), len(s.stream) + len(s.frame)})
		append(&s.stream, ..s.frame[:])
	}
}
take_frames :: proc(s: ^Sink, decoder: ^media.Session) {
	for {
		frame, ready, e := media.receive_video(decoder, &s.frame)
		check(e)
		if !ready do return
		if frame.width != s.width || frame.height != s.height || frame.bit_depth != s.depth || frame.storage_bits != (s.depth > 8 ? 16 : 8) do os.exit(1)
		// The tight layout is the .yuv file's: Y', Cb, Cr with no padding.
		append(&s.pixels, ..s.frame[:])
		s.frames += 1
	}
}
// Decodes the encoded stream a packet at a time.
decode :: proc(decoder: ^media.Session, encoded: ^Sink, s: ^Sink) {
	for u in encoded.units {
		check(media.decode(decoder, {data = encoded.stream[u[0]:u[1]], framing = .Annex_B}))
		take_frames(s, decoder)
	}
	check(media.drain(decoder))
	take_frames(s, decoder)
}
check :: proc(err: media.Error) {if err != .None {fmt.eprintln(err); os.exit(1)}}
argument_int :: proc(index, fallback: int) -> int {
	if len(os.args) <= index do return fallback
	value, ok := strconv.parse_int(os.args[index]); if !ok do os.exit(1)
	return value
}

main :: proc() {
	hardware := len(os.args) > 1 && os.args[1] == "--hardware"
	prefix := len(os.args) > 2 ? os.args[2] : "/tmp/oicut-media"
	codec: media.Codec = .H264
	if len(os.args) > 3 {
		if os.args[3] == "h265" {codec = .H265} else if os.args[3] != "h264" do os.exit(1)
	}
	depth, gop, frames := argument_int(4, 8), argument_int(5, 15), argument_int(6, 37)
	w, h := argument_int(7, 320), argument_int(8, 240)
	if frames < 1 || frames > 1000 do os.exit(1)
	providers := []media.Provider{native.provider(), vulkan.provider()}
	config := media.default_config(codec, .Encode)
	config.width, config.height, config.bit_depth, config.gop_size = w, h, depth, gop
	if hardware do config.preference = .Require_Hardware
	encoder: media.Session
	check(media.open(&encoder, config, providers)); defer media.close(&encoder)
	fmt.printfln(
		"selected=%s hardware_admission=%v",
		encoder.provider_name,
		encoder.hardware_error,
	)
	sink := Sink {
		width  = w,
		height = h,
		depth  = depth,
	}
	defer {delete(sink.stream); delete(sink.pixels); delete(sink.units); delete(sink.frame)}
	sample_bytes := depth > 8 ? 2 : 1
	planes: [3][]u8
	defer for plane in planes do delete(plane)
	for &plane, i in planes do plane = make([]u8, (i == 0 ? w * h : w * h / 4) * sample_bytes)
	frame := media.Video_Frame {
		width        = w,
		height       = h,
		bit_depth    = depth,
		storage_bits = sample_bytes * 8,
		chroma       = .YUV420,
	}
	for plane, i in planes do frame.planes[i] = {plane, (i == 0 ? w : w / 2) * sample_bytes}
	mask := (1 << uint(depth)) - 1
	for f in 0 ..< frames {
		for plane, i in planes {
			pw, ph := i == 0 ? w : w / 2, i == 0 ? h : h / 2
			for row in 0 ..< ph do for col in 0 ..< pw {
				value := i == 0 ? (col + row + f * 17) & mask : ((i == 1 ? 80 : 170) + f * (i == 1 ? 20 : -15)) & mask
				at := (row * pw + col) * sample_bytes
				plane[at] = u8(value & 255)
				if sample_bytes == 2 do plane[at + 1] = u8(value >> 8)
			}
		}
		check(media.encode_video(&encoder, frame))
		take_packets(&sink, &encoder)
	}
	check(media.drain(&encoder))
	take_packets(&sink, &encoder)
	check(media.close(&encoder))
	extension := codec == .H264 ? "264" : "265"
	if os.write_entire_file(fmt.tprintf("%s.%s", prefix, extension), sink.stream[:]) != nil do os.exit(1)
	config.operation, config.preference = .Decode, .Native
	decoder: media.Session
	check(media.open(&decoder, config, providers)); defer media.close(&decoder)
	decode(&decoder, &sink, &sink)
	check(media.close(&decoder))
	if sink.frames !=
	   frames {fmt.eprintfln("decoded %d frames, expected %d", sink.frames, frames); os.exit(1)}
	if hardware {
		actual := Sink {
			width  = w,
			height = h,
			depth  = depth,
		}; defer {delete(actual.pixels); delete(actual.frame)}
		config.preference = .Require_Hardware
		check(media.open(&decoder, config, providers))
		decode(&decoder, &sink, &actual)
		check(media.close(&decoder))
		if actual.frames != frames ||
		   !slice.equal(
				   actual.pixels[:],
				   sink.pixels[:],
			   ) {fmt.eprintln("Vulkan/native decoded pixels differ"); os.exit(1)}
	}
	if os.write_entire_file(fmt.tprintf("%s.yuv", prefix), sink.pixels[:]) != nil do os.exit(1)
	fmt.printfln(
		"frames=%d bytes=%d pixels=%d depth=%d gop=%d native/hardware_exact=%v",
		sink.frames,
		len(sink.stream),
		len(sink.pixels),
		depth,
		gop,
		hardware,
	)
}
