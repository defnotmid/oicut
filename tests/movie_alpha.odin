// End-to-end check of video.Reader on alpha video (ProRes .mov, VP9 .webm)
// and QuickTime PCM: sequential decode, the RGBA alpha channel against
// FFmpeg's decoded alpha plane, random read_rgba_at seeks against the sequential
// frames, seek latency, and PCM against FFmpeg's f32 decode.
//
//   odin build tests/movie_alpha.odin -file -o:speed -out:/tmp/oicut-movie-alpha
//   /tmp/oicut-movie-alpha FILE [ORACLE.yuv|-] [THREADS] [PCM.f32]
//
// The oracle is FFmpeg's planar decode (tests/alpha_fixtures.sh writes
// NAME.yuv and NAME.fmt); without one only consistency is checked.
package movie_alpha

import benchmark_support "support"
import native "../media/native"
import video "../video"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

fail :: proc(args: ..any) {
	fmt.eprintln(..args)
	os.exit(1)
}

hash :: proc(b: []u8) -> u64 {
	h: u64 = 14695981039346656037
	for v in b do h = (h ~ u64(v)) * 1099511628211
	return h
}

main :: proc() {
	if len(os.args) < 2 do fail("usage: movie_alpha FILE [ORACLE.yuv|-] [THREADS] [PCM.f32]")
	path := os.args[1]
	threads := 1
	if len(os.args) > 3 do threads, _ = strconv.parse_int(os.args[3])
	if benchmark_support.on_lanes(threads, main) do return
	options: native.Options
	config := video.Reader_Config {
		preference     = .Native,
		native_options = &options,
	}
	r: video.Reader
	if e := video.open_reader(&r, path, config); e != .None do fail("open", e, r.error_detail)
	defer video.close_reader(&r)
	v := r.video
	fmt.printfln("%s: %v %dx%d %d frames %d/%d fps, %.3f s, alpha %v, colour %v", path, v.codec, v.width, v.height, v.frame_count, v.fps_num, v.fps_den, v.duration, v.has_alpha, v.color)
	fmt.printfln("  audio: %v present %v %d Hz %d ch %d samples", r.audio.codec, r.audio.present, r.audio.sample_rate, r.audio.channels, r.audio.samples)

	if r.video_index >= 0 do check_video(&r, threads)
	check_audio(&r)
}

check_video :: proc(r: ^video.Reader, threads: int) {
	v := r.video
	rgba: [dynamic]u8
	defer delete(rgba)
	// Throughput: decode and convert every frame, nothing else timed. Every
	// lane makes the whole run of reads, the last of them past the end, so
	// the figure has the reader's sync points and none of this program's.
	Sweep :: struct {
		r:     ^video.Reader,
		rgba:  ^[dynamic]u8,
		reads: int,
		timed: int,
		err:   video.Error,
	}
	sweep := Sweep{r = r, rgba = &rgba, reads = v.frame_count + 1}
	start := time.tick_now()
	benchmark_support.every_lane(&sweep, proc(s: ^Sweep) {
		for _ in 0 ..< s.reads {
			_, e := video.read_rgba(s.r, s.rgba)
			if !benchmark_support.lane0() || e == .End_Of_Stream do continue
			if e != .None && s.err == .None do s.err = e
			if e == .None do s.timed += 1
		}
	})
	if sweep.err != .None do fail("read_rgba", sweep.timed, sweep.err, r.error_detail)
	timed := sweep.timed
	elapsed := time.duration_seconds(time.tick_since(start))
	fmt.printfln("  sequential: %d frames, %.1f fps through RGBA (threads %d)", timed, f64(timed) / elapsed, threads)
	read_rgba_at(r, 0, &rgba) // back to the start

	// Sequential decode for checking.
	hashes := make([dynamic]u64)
	alphas := make([dynamic][]u8) // alpha channel of each frame
	append(&hashes, 0)
	{
		f, _ := read_rgba_at(r, 0, &rgba)
		hashes[0] = hash(rgba[:])
		a := make([]u8, f.width * f.height)
		for i in 0 ..< len(a) do a[i] = rgba[i * 4 + 3]
		append(&alphas, a)
	}
	for {
		f, e := read_rgba(r, &rgba)
		if e == .End_Of_Stream do break
		if e != .None do fail("read_rgba", len(hashes), e, r.error_detail)
		if f.index != len(hashes) do fail("frame index", f.index, "expected", len(hashes))
		append(&hashes, hash(rgba[:]))
		a := make([]u8, f.width * f.height)
		for i in 0 ..< len(a) do a[i] = rgba[i * 4 + 3]
		append(&alphas, a)
	}
	if len(hashes) != v.frame_count do fail("decoded", len(hashes), "frames, expected", v.frame_count)

	// Alpha against FFmpeg's alpha plane, scaled to 8 bits as the reader does.
	if len(os.args) > 2 && os.args[2] != "-" && v.has_alpha {
		oracle, err := os.read_entire_file(os.args[2], context.allocator)
		if err != nil do fail("cannot read", os.args[2])
		format_path := strings.concatenate({os.args[2][:len(os.args[2]) - 4], ".fmt"})
		format_bytes, _ := os.read_entire_file(format_path, context.allocator)
		format := strings.trim_space(string(format_bytes))
		depth, bytes := 8, 1
		chroma_div := 4 // yuva420p: chroma planes a quarter of luma
		if strings.contains(format, "444") do chroma_div = 1
		if strings.contains(format, "12le") do depth, bytes = 12, 2
		if strings.contains(format, "10le") do depth, bytes = 10, 2
		mul := u32(255 * 65536 / f64(int(1) << uint(depth) - 1) + 0.5)
		luma := v.width * v.height
		frame_bytes := (luma + 2 * luma / chroma_div + luma) * bytes
		worst, differing := 0, 0
		for a, i in alphas {
			base := i * frame_bytes + (luma + 2 * luma / chroma_div) * bytes
			for k in 0 ..< luma {
				s := u32(oracle[base + k * bytes])
				if bytes == 2 do s |= u32(oracle[base + k * bytes + 1]) << 8
				want := int((s * mul + 1 << 15) >> 16)
				d := abs(int(a[k]) - want)
				worst = max(worst, d)
				if d != 0 do differing += 1
			}
		}
		fmt.printfln("  alpha vs FFmpeg: max difference %d, %d differing samples of %d", worst, differing, luma * len(alphas))
	}

	// Random seeks must return the sequential frame for the requested time.
	if v.frame_count > 0 {
		latencies := make([dynamic]f64)
		mismatches := 0
		for k in 0 ..< 40 {
			index := int(rand.int31_max(i32(v.frame_count)))
			if k == 0 do index = v.frame_count - 1
			t := (f64(index) + 0.5) * f64(v.fps_den) / f64(v.fps_num)
			seek_start := time.tick_now()
			f, e := read_rgba_at(r, t, &rgba)
			append(&latencies, time.duration_milliseconds(time.tick_since(seek_start)))
			if e != .None do fail("read_rgba_at", t, e, r.error_detail)
			if f.index != index || hash(rgba[:]) != hashes[index] do mismatches += 1
		}
		slice.sort(latencies[:])
		fmt.printfln("  read_rgba_at: %d random seeks, %d mismatches, latency median %.2f ms, max %.2f ms", len(latencies), mismatches, latencies[len(latencies) / 2], latencies[len(latencies) - 1])
		if mismatches != 0 do fail("seek mismatch")
	}

}

// PCM against FFmpeg's f32le decode: the whole stream, then reads after
// random seeks against the same positions in it.
check_audio :: proc(r: ^video.Reader) {
	if !r.audio.present || len(os.args) <= 4 do return
	reference, err := os.read_entire_file(os.args[4], context.allocator)
	if err != nil do fail("cannot read", os.args[4])
	want := ([^]f32)(raw_data(reference))[:len(reference) / 4]
	ch := r.audio.channels
	video.seek_audio(r, 0)
	got := make([]f32, len(want) + 4096 * ch)
	n, _ := video.read_audio(r, got)
	worst: f32
	for i in 0 ..< min(n * ch, len(want)) do worst = max(worst, abs(got[i] - want[i]))
	fmt.printfln("  pcm: %d samples/channel (FFmpeg %d), max difference %g", n, len(want) / ch, worst)
	frames := len(want) / ch
	if frames < 2048 do return
	seek_worst: f32
	window := make([]f32, 1024 * ch)
	for k in 0 ..< 30 {
		at := int(rand.int31_max(i32(frames - 1024)))
		if k == 0 do at = frames - 1024
		video.seek_audio(r, f64(at) / f64(r.audio.sample_rate))
		m, _ := video.read_audio(r, window)
		if m != 1024 do fail("read after seek to", at, "returned", m)
		for i in 0 ..< 1024 * ch do seek_worst = max(seek_worst, abs(window[i] - want[at * ch + i]))
	}
	fmt.printfln("  pcm seeks: 30 random seeks, max difference %g", seek_worst)
}

// A read on every lane (on_lanes); lane 0's result.
Read :: struct {
	r:       ^video.Reader,
	into:    ^[dynamic]u8,
	seconds: f64,
	seek:    bool,
	frame:   video.Frame,
	err:     video.Error,
}

read_on_lanes :: proc(c: ^Read) -> (video.Frame, video.Error) {
	benchmark_support.every_lane(c, proc(c: ^Read) {
		frame: video.Frame
		err: video.Error
		if c.seek {
			frame, err = video.read_rgba_at(c.r, c.seconds, c.into)
		} else {
			frame, err = video.read_rgba(c.r, c.into)
		}
		if benchmark_support.lane0() do c.frame, c.err = frame, err
	})
	return c.frame, c.err
}

read_rgba :: proc(r: ^video.Reader, into: ^[dynamic]u8) -> (video.Frame, video.Error) {
	c := Read{r = r, into = into}
	return read_on_lanes(&c)
}

read_rgba_at :: proc(r: ^video.Reader, seconds: f64, into: ^[dynamic]u8) -> (video.Frame, video.Error) {
	c := Read{r = r, into = into, seconds = seconds, seek = true}
	return read_on_lanes(&c)
}
