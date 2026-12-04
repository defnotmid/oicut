// Decode through the common API and optionally save visible raw YUV.
package main

import media "../media"
import native "../media/native"
import vulkan "../media/vulkan"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:time"

Sink :: struct {
	frames:       int,
	write_pixels: bool,
	pixels:       [dynamic]u8,
	frame:        [dynamic]u8,
}
// Receives every frame ready; their tight layout is the .yuv file's.
receive :: proc(session: ^media.Session, s: ^Sink) {
	for {
		_, ready, e := media.receive_video(session, &s.frame)
		check(e)
		if !ready do return
		s.frames += 1
		if s.write_pixels do append(&s.pixels, ..s.frame[:])
	}
}
integer :: proc(s: string) -> int {v, ok := strconv.parse_int(s); if !ok do os.exit(2); return v}
check :: proc(err: media.Error) {if err != .None {fmt.eprintln(err); os.exit(1)}}

main :: proc() {
	if len(os.args) < 7 {
		fmt.eprintln(
			"usage: media_decode input.264|265 h264|h265 width height bit_depth native|hardware|auto [output.yuv]",
		)
		os.exit(2)
	}
	config := media.default_config(.H265, .Decode)
	if os.args[2] == "h264" {config.codec = .H264} else if os.args[2] != "h265" do os.exit(2)
	config.width, config.height, config.bit_depth =
		integer(os.args[3]), integer(os.args[4]), integer(os.args[5])
	switch os.args[6] {
	case "native":
		config.preference = .Native
	case "hardware":
		config.preference = .Require_Hardware
	case "auto":
	case:
		os.exit(2)
	}
	data, err := os.read_entire_file(
		os.args[1],
		context.allocator,
	); if err != nil {fmt.eprintln(err); os.exit(1)}
	defer delete(data)
	session: media.Session
	check(media.open(&session, config, []media.Provider{native.provider(), vulkan.provider()}))
	defer media.close(&session)
	fmt.printfln(
		"selected=%s hardware_admission=%v",
		session.provider_name,
		session.hardware_error,
	)
	sink := Sink {
		write_pixels = len(os.args) > 7,
	}
	defer {delete(sink.pixels); delete(sink.frame)}
	start := time.tick_now()
	// One access unit a packet, as a demuxer gives them.
	units := media.access_units(data, config.codec)
	for {
		unit, done, e := media.next_access_unit(&units)
		check(e)
		if done do break
		check(media.decode(&session, {data = unit, framing = .Annex_B}))
		receive(&session, &sink)
	}
	check(media.drain(&session))
	receive(&session, &sink)
	seconds := time.duration_seconds(time.tick_since(start))
	if sink.frames == 0 {fmt.eprintln("no output frames"); os.exit(1)}
	fmt.printfln(
		"frames=%d seconds=%.6f fps=%.3f output_bytes=%d",
		sink.frames,
		seconds,
		f64(sink.frames) / seconds,
		len(sink.pixels),
	)
	if sink.write_pixels && os.write_entire_file(os.args[7], sink.pixels[:]) != nil do os.exit(1)
}
