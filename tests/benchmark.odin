package main
import avc_enc "../video/h264/encoder"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:time"
import benchmark_support "support"

integer :: proc(s: string) -> int {v, ok := strconv.parse_int(s); if !ok do os.exit(2); return v}

// Resident input and codec calls, including output accumulation.
// Setup and disk writes are outside the codec timer.
main :: proc() {
	fmt.printfln("Odin target: %s, microarchitecture: %s", ODIN_ARCH_STRING, ODIN_MICROARCH_STRING)
	if len(os.args) < 9 {
		fmt.eprintln(
			"usage: benchmark input.yuv width height frames workers slices qp output.264 [exhaustive]",
		)
		os.exit(2)
	}
	w, h, frames := integer(os.args[2]), integer(os.args[3]), integer(os.args[4])
	workers, slices, qp := integer(os.args[5]), integer(os.args[6]), integer(os.args[7])
	exhaustive := false
	for arg in os.args[9:] {
		switch arg {
		case "exhaustive":
			exhaustive = true
		case:
			fmt.eprintln("unknown option:", arg); os.exit(2)
		}
	}
	if w <= 0 || h <= 0 || w > 16384 || h > 16384 || (w | h) & 1 != 0 || frames < 2 || frames > 100000 || workers < 1 || workers > benchmark_support.MAX_WORKERS || slices < 1 || qp < 0 || qp > 51 do os.exit(2)
	data, err := os.read_entire_file(os.args[1], context.allocator)
	if err != nil {fmt.eprintln(err); os.exit(1)}
	defer delete(data)
	frame_bytes := w * h * 3 / 2
	if len(data) % frame_bytes != 0 ||
	   frames > len(data) / frame_bytes {fmt.eprintln("incomplete input frames"); os.exit(1)}
	if benchmark_support.on_lanes(workers, main) do return
	if err := benchmark_support.pin_video_cpus(workers);
	   err != .None {
		fmt.eprintln(benchmark_support.pin_error_description(err)); os.exit(2)
	}
	out := make([dynamic]u8, 0, 4 * 1024 * 1024)
	defer delete(out)
	// ROUNDS (1 to 7, default 7): one round when only the stream matters.
	rounds := 7
	if v, ok := strconv.parse_int(os.get_env("ROUNDS", context.temp_allocator)); ok do rounds = clamp(v, 1, 7)
	frame_times := make([]f64, frames * rounds)
	defer delete(frame_times)
	totals, initializations, first_frames, steady: [7]f64
	baseline: []u8
	defer delete(baseline)
	for rep in 0 ..< rounds {
		st: avc_enc.Encoder_State
		t := time.tick_now()
		avc_enc.init_encoder(
			&st,
			{
				width = w,
				height = h,
				qp = i32(qp),
				gop_size = 15,
				num_ref_frames = 1,
				slice_count = slices,
				exhaustive_intra = exhaustive,
			},
		)
		initializations[rep] = time.duration_milliseconds(time.tick_since(t))
		clear(&out)
		t = time.tick_now()
		// Every lane encodes each frame; lane 0 has the stream and the times.
		Rep :: struct {
			st:                    ^avc_enc.Encoder_State,
			data:                  []u8,
			out:                   ^[dynamic]u8,
			times:                 []f64,
			frames, frame_bytes, w, h: int,
		}
		rep_on_lanes := Rep{&st, data, &out, frame_times[rep * frames:][:frames], frames, frame_bytes, w, h}
		benchmark_support.every_lane(&rep_on_lanes, proc(c: ^Rep) {
			lane0 := benchmark_support.lane0()
			w, h := c.w, c.h
			for frame in 0 ..< c.frames {
				src := c.data[frame * c.frame_bytes:]
				start := time.tick_now()
				err := avc_enc.encode_frame(c.st, raw_data(src), &src[w * h], &src[w * h * 5 / 4], w, w / 2, frame % 15 == 0, c.out)
				if !lane0 do continue
				c.times[frame] = time.duration_milliseconds(time.tick_since(start))
				if err != .None {fmt.eprintln(err); os.exit(1)}
			}
		})
		totals[rep] = time.duration_milliseconds(time.tick_since(t))
		first_frames[rep] = frame_times[rep * frames]
		steady[rep] = totals[rep] - first_frames[rep]
		assert(st.frames_coded == frames)
		avc_enc.destroy_encoder(&st)
		if rep ==
		   0 {baseline = make([]u8, len(out)); copy(baseline, out[:])} else if len(baseline) != len(out) || mem.compare(baseline, out[:]) != 0 {fmt.eprintln("nondeterministic encoded output"); os.exit(1)}
	}
	if write_err := os.write_entire_file(os.args[8], out[:]); write_err != nil {fmt.eprintln(write_err); os.exit(1)}
	slice.sort(totals[:rounds])
	slice.sort(initializations[:rounds])
	slice.sort(first_frames[:rounds])
	slice.sort(steady[:rounds])
	slice.sort(frame_times)
	m := rounds / 2
	fmt.printfln(
		"oicu encode: frames=%d workers=%d slices=%d qp=%d bytes=%d init_ms=%.3f codec_ms=%.3f fps=%.1f first_frame_ms=%.3f steady_fps=%.1f frame_p50_ms=%.3f frame_p95_ms=%.3f",
		frames,
		workers,
		min(slices, (h + 15) / 16),
		qp,
		len(out),
		initializations[m],
		totals[m],
		f64(frames) * 1000 / totals[m],
		first_frames[m],
		f64(frames - 1) * 1000 / steady[m],
		frame_times[len(frame_times) / 2],
		frame_times[len(frame_times) * 95 / 100],
	)
}
