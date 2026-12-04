package video

import work "deps:oplat/work"
import mp4 "../container/mp4"
import media "../media"
import native "../media/native"
import "core:math"
import "core:slice"
import "core:testing"

@(private = "file")
convert_pixel :: proc(r, g, b, a: u8, alpha: Alpha, background: [3]u8 = {}) -> (y, u, v: u8) {
	c := rgb_to_yuv_coefficients(.BT709, false)
	px := [16]u8{}
	for i in 0 ..< 4 do px[i * 4], px[i * 4 + 1], px[i * 4 + 2], px[i * 4 + 3] = r, g, b, a
	planes: [3][4]u8
	rgba_to_i420(px[:], 8, 2, 2, {planes[0][:], planes[1][:], planes[2][:]}, {2, 1, 1}, &c, alpha, background)
	return planes[0][0], planes[1][0], planes[2][0]
}

@(test)
test_bt709_limited_range_code_values :: proc(t: ^testing.T) {
	y, u, v := convert_pixel(255, 255, 255, 255, .Straight)
	testing.expect_value(t, [3]u8{y, u, v}, [3]u8{235, 128, 128})
	y, u, v = convert_pixel(0, 0, 0, 255, .Straight)
	testing.expect_value(t, [3]u8{y, u, v}, [3]u8{16, 128, 128})
	y, u, v = convert_pixel(255, 0, 0, 255, .Straight)
	testing.expect_value(t, [3]u8{y, u, v}, [3]u8{63, 102, 240})
	y, u, v = convert_pixel(0, 0, 255, 255, .Opaque)
	testing.expect_value(t, [3]u8{y, u, v}, [3]u8{32, 240, 118})

	// Alpha: straight composites over the background, premultiplied adds it
	// under the uncovered part, opaque ignores alpha.
	y, _, _ = convert_pixel(255, 255, 255, 0, .Straight, {0, 0, 0})
	testing.expect_value(t, y, 16)
	y, _, _ = convert_pixel(255, 255, 255, 0, .Opaque)
	testing.expect_value(t, y, 235)
	y, _, _ = convert_pixel(0, 0, 0, 0, .Premultiplied, {255, 255, 255})
	testing.expect_value(t, y, 235)
	y, _, _ = convert_pixel(128, 128, 128, 128, .Premultiplied, {0, 0, 0})
	a, _, _ := convert_pixel(128, 128, 128, 255, .Opaque)
	testing.expect_value(t, y, a)

	inverse := yuv_to_rgb_coefficients(.BT709, false, 8)
	samples := [3][2]u8{{16, 235}, {128, 128}, {128, 128}}
	rgba: [8]u8
	yuv_to_rgba({samples[0][:], samples[1][:1], samples[2][:1]}, {2, 1, 1}, 2, 1, 8, 1, 1, &inverse, rgba[:], 8)
	testing.expect_value(t, rgba, [8]u8{0, 0, 0, 255, 255, 255, 255, 255})
	deep := yuv_to_rgb_coefficients(.BT709, false, 10)
	words := [4]u16{64, 940, 512, 512}
	bytes := transmute([8]u8)words
	yuv_to_rgba({bytes[0:4], bytes[4:6], bytes[6:8]}, {4, 2, 2}, 2, 1, 16, 1, 1, &deep, rgba[:], 8)
	testing.expect_value(t, rgba, [8]u8{0, 0, 0, 255, 255, 255, 255, 255})
}

// alpha_row's eight-pixel steps and its tail give each pixel the per-pixel
// arithmetic, and leave the pixels past the width alone.
@(test)
test_alpha_row_matches_pixel_formula :: proc(t: ^testing.T) {
	check :: proc(t: ^testing.T, $T: typeid, depth: int, premultiply: bool) {
		W :: 33
		top := u32(1) << uint(depth) - 1
		samples: [W]T
		colour: [W][4]u8
		seed := u32(0x9E3779B9)
		for x in 0 ..< W {
			seed = seed * 1664525 + 1013904223
			samples[x] = T((seed >> 8) & top)
			colour[x] = {u8(seed >> 3), u8(seed >> 11), u8(seed >> 19), 7}
		}
		samples[0], samples[W - 1] = 0, T(top)
		a := alpha_scale({slice.to_bytes(samples[:]), W * size_of(T), premultiply}, depth)
		for width in 1 ..= W {
			out := colour
			alpha_row(&a, 0, out[:width], width, T)
			for x in 0 ..< W {
				want := colour[x]
				if x < width {
					alpha := (u32(samples[x]) * a.mul + 1 << 15) >> 16
					if premultiply do for c in 0 ..< 3 do want[c] = u8(div255(u32(want[c]) * alpha))
					want[3] = u8(alpha)
				}
				testing.expect_value(t, out[x], want)
			}
		}
	}
	check(t, u8, 8, false)
	check(t, u8, 8, true)
	check(t, u16, 10, true)
	check(t, u16, 12, false)
	check(t, u16, 16, true)
}

@(test)
test_rgb_round_trip_is_close :: proc(t: ^testing.T) {
	W, H :: 64, 32
	src := make([]u8, W * H * 4)
	defer delete(src)
	fill_gradient(src, W, H, 3)
	planes := make([]u8, W * H * 3 / 2)
	defer delete(planes)
	c := rgb_to_yuv_coefficients(.BT709, false)
	p := [3][]u8{planes[:W * H], planes[W * H:][:W * H / 4], planes[W * H * 5 / 4:]}
	rgba_to_i420(src, W * 4, W, H, p, {W, W / 2, W / 2}, &c, .Straight, {})
	back := make([]u8, W * H * 4)
	defer delete(back)
	inverse := yuv_to_rgb_coefficients(.BT709, false, 8)
	yuv_to_rgba(p, {W, W / 2, W / 2}, W, H, 8, 1, 1, &inverse, back, W * 4)
	// The remaining loss is 4:2:0 subsampling of the diagonal sine and box.
	testing.expectf(t, psnr(src, back, W, H) > 36, "psnr %v", psnr(src, back, W, H))

	// Flat colours carry no subsampling loss: the matrices must invert to
	// within the 8-bit limited-range quantization.
	for colour in ([?][3]u8{{0, 0, 0}, {255, 255, 255}, {255, 0, 0}, {0, 255, 0}, {0, 0, 255}, {37, 150, 201}, {128, 128, 128}}) {
		for i in 0 ..< W * H do src[i * 4], src[i * 4 + 1], src[i * 4 + 2], src[i * 4 + 3] = colour[0], colour[1], colour[2], 255
		rgba_to_i420(src, W * 4, W, H, p, {W, W / 2, W / 2}, &c, .Opaque, {})
		yuv_to_rgba(p, {W, W / 2, W / 2}, W, H, 8, 1, 1, &inverse, back, W * 4)
		for k in 0 ..< 3 {
			d := abs(int(back[k]) - int(colour[k]))
			testing.expectf(t, d <= 2, "colour %v channel %d came back %d", colour, k, back[k])
		}
	}
}

// A smooth moving gradient with a moving box whose edges fall on 2x2 chroma
// block boundaries, opaque.
fill_gradient :: proc(rgba: []u8, w, h, frame: int) {
	for y in 0 ..< h {
		for x in 0 ..< w {
			p := (y * w + x) * 4
			rgba[p] = u8(x * 200 / max(w - 1, 1) + frame % 28 * 2)
			rgba[p + 1] = u8(y * 255 / max(h - 1, 1))
			rgba[p + 2] = u8(128 + 100 * math.sin(f64(x + y + frame * 3) * 0.05))
			rgba[p + 3] = 255
			bx := (frame * 4) % max(w - 12, 2) &~ 1
			by := h / 4 &~ 1
			if x >= bx && x < bx + 12 && y >= by && y < by + 12 {
				rgba[p], rgba[p + 1], rgba[p + 2] = 250, 250, 20
			}
		}
	}
}

// PSNR of the RGB channels in dB.
psnr :: proc(a, b: []u8, w, h: int) -> f64 {
	sum: f64
	for i in 0 ..< w * h {
		for c in 0 ..< 3 {
			d := f64(a[i * 4 + c]) - f64(b[i * 4 + c])
			sum += d * d
		}
	}
	mse := sum / f64(w * h * 3)
	return mse == 0 ? 99 : 10 * math.log10(255 * 255 / mse)
}

@(private = "file")
tone :: proc(i, channel, rate: int) -> f32 {
	return f32(0.4 * math.sin(2 * math.PI * f64(i) * f64(440 + 220 * channel) / f64(rate)))
}

@(private = "file")
round_trip :: proc(t: ^testing.T, codec: Video_Codec) {
	W, H, FRAMES, FPS :: 96, 64, 14, 24
	RATE, CHANNELS :: 48000, 2
	AUDIO :: RATE * FRAMES / FPS + 333 // not a whole number of AAC frames
	m: mp4.Memory_Stream
	defer delete(m.data)
	config := default_writer_config(W, H, FPS, 1)
	config.codec = codec
	config.qp = 18
	config.gop = 5
	config.preference = .Native
	config.sample_rate, config.channels = RATE, CHANNELS
	w: Writer
	testing.expect_value(t, create_stream(&w, mp4.memory_stream(&m), config), Error.None)
	frames := make([][]u8, FRAMES)
	defer {for f in frames do delete(f); delete(frames)}
	pcm := make([]f32, AUDIO * CHANNELS)
	defer delete(pcm)
	for i in 0 ..< AUDIO do for c in 0 ..< CHANNELS do pcm[i * CHANNELS + c] = tone(i, c, RATE)
	// All audio first, as a renderer with a pre-mixed soundtrack would.
	testing.expect_value(t, write_audio(&w, pcm[:1000 * CHANNELS]), Error.None)
	testing.expect_value(t, write_audio(&w, pcm[1000 * CHANNELS:]), Error.None)
	for i in 0 ..< FRAMES {
		frames[i] = make([]u8, W * H * 4)
		fill_gradient(frames[i], W, H, i)
		testing.expect_value(t, write_frame(&w, frames[i], W * 4), Error.None)
	}
	testing.expect_value(t, finish(&w), Error.None)
	destroy(&w)

	r: Reader
	testing.expect_value(t, open_reader_stream(&r, mp4.memory_stream(&m), {preference = .Native}), Error.None)
	defer close_reader(&r)
	testing.expect_value(t, r.video.width, W)
	testing.expect_value(t, r.video.height, H)
	testing.expect_value(t, r.video.frame_count, FRAMES)
	testing.expect_value(t, r.video.fps_num, FPS)
	testing.expect_value(t, r.video.fps_den, 1)
	testing.expect_value(t, r.video.color, BT709_LIMITED)
	// WebM timestamps are whole milliseconds.
	tolerance := codec == .VP9 ? 1e-3 : 1e-9
	testing.expect(t, abs(r.video.duration - f64(FRAMES) / FPS) < tolerance)
	if codec != .VP9 do testing.expect(t, r.audio.demux.tracks[r.video_index].no_reordering)

	// Sequential playback.
	buf: [dynamic]u8
	defer delete(buf)
	for i in 0 ..< FRAMES {
		f, err := read_rgba(&r, &buf)
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, f.index, i)
		testing.expect(t, abs(f.time - f64(i) / FPS) < tolerance)
		quality := psnr(frames[i], buf[:], W, H)
		testing.expectf(t, quality > 32, "frame %d psnr %v", i, quality)
	}
	_, end := read_rgba(&r, &buf)
	testing.expect_value(t, end, Error.End_Of_Stream)

	// Random access lands on the exact frame shown at each instant.
	order := [?]int{7, 3, 3, 4, 12, 0, 13, 9, 10, 2}
	for i in order {
		at := f64(i) / FPS + 0.5 / FPS // mid-frame
		f, err := read_rgba_at(&r, at, &buf)
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, f.index, i)
		testing.expect(t, psnr(frames[i], buf[:], W, H) > 32)
		g, e2 := read_rgba_at(&r, f64(i) / FPS, &buf) // exact boundary
		testing.expect_value(t, e2, Error.None)
		testing.expect_value(t, g.index, i)
	}
	before, _ := read_rgba_at(&r, -1, &buf)
	testing.expect_value(t, before.index, 0)
	after, _ := read_rgba_at(&r, 100, &buf)
	testing.expect_value(t, after.index, FRAMES - 1)
	// read_rgba continues after a random access.
	read_rgba_at(&r, 5.0 / FPS, &buf)
	next, _ := read_rgba(&r, &buf)
	testing.expect_value(t, next.index, 6)

	// Audio: priming and padding trimmed to the exact input length.
	testing.expect(t, r.audio.present)
	testing.expect_value(t, r.audio.samples, i64(AUDIO))
	decoded := make([]f32, (AUDIO + 4096) * CHANNELS)
	defer delete(decoded)
	total := 0
	for {
		n, err := read_audio(&r, decoded[total * CHANNELS:][:777 * CHANNELS])
		if err == .End_Of_Stream do break
		testing.expect_value(t, err, Error.None)
		total += n
	}
	testing.expect_value(t, total, AUDIO)
	signal, noise: f64
	for i in 2048 ..< AUDIO - 2048 {
		for c in 0 ..< CHANNELS {
			s := f64(pcm[i * CHANNELS + c])
			d := f64(decoded[i * CHANNELS + c]) - s
			signal += s * s
			noise += d * d
		}
	}
	snr := 10 * math.log10(signal / max(noise, 1e-20))
	testing.expectf(t, snr > 12, "audio SNR %v dB (alignment or decode error)", snr)

	// Seeking resumes at the same samples as sequential decoding.
	position := 12345
	testing.expect_value(t, seek_audio(&r, f64(position) / RATE), Error.None)
	chunk: [256 * CHANNELS]f32
	n, err := read_audio(&r, chunk[:])
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, n, 256)
	worst: f32
	for v, i in chunk do worst = max(worst, abs(v - decoded[position * CHANNELS + i]))
	// Opus decoders converge over the pre-roll rather than match: 80 ms
	// after a seek, libopus differs as much on this tone (its postfilter's
	// memory).
	seek_tolerance: f32 = codec == .VP9 ? 0.08 : 1e-3
	testing.expectf(t, worst < seek_tolerance, "seek mismatch %v", worst)
}

@(test)
test_h264_movie_round_trip :: proc(t: ^testing.T) {
	when native.OICUT_NATIVE_H264 {
		round_trip(t, .H264)
	} else {
		m: mp4.Memory_Stream
		defer delete(m.data)
		config := default_writer_config(64, 48, 30, 1)
		config.codec, config.preference = .H264, .Native
		w: Writer
		testing.expect_value(t, create_stream(&w, mp4.memory_stream(&m), config), Error.Unsupported)
		testing.expect_value(t, w.error_detail, "no VideoToolbox, Vulkan Video or libavcodec H.264 encoder admits this configuration, and native H.264 is not built in (-define:OICUT_PATENTED=true)")
	}
}

@(test)
test_h265_movie_round_trip :: proc(t: ^testing.T) {
	when native.OICUT_NATIVE_H265 {
		round_trip(t, .H265)
	} else {
		m: mp4.Memory_Stream
		defer delete(m.data)
		config := default_writer_config(64, 48, 30, 1)
		config.codec, config.preference = .H265, .Native
		w: Writer
		testing.expect_value(t, create_stream(&w, mp4.memory_stream(&m), config), Error.Unsupported)
		testing.expect_value(t, w.error_detail, "no VideoToolbox, Vulkan Video or libavcodec H.265 encoder admits this configuration, and native H.265 is not built in (-define:OICUT_PATENTED=true)")
	}
}

@(test)
test_av1_movie_round_trip :: proc(t: ^testing.T) {
	round_trip(t, .AV1)
}

// WebM's Opus reads back at exactly the samples written, whatever the last
// frame's fill (the drain decision flips at 840; DiscardPadding's top bit is
// set for some of these), with audio shorter than the video, and none.
@(test)
test_vp9_opus_lengths :: proc(t: ^testing.T) {
	FPS, FRAMES :: 30, 30
	for samples in ([?]int{48000, 48001, 48002, 48003, 48200, 48403, 48805, 48840, 48841, 48959, 24000, 0}) {
		m: mp4.Memory_Stream
		defer delete(m.data)
		config := default_writer_config(32, 32, FPS, 1)
		config.codec, config.preference = .VP9, .Native
		config.sample_rate, config.channels = 48000, 2
		w: Writer
		testing.expect_value(t, create_stream(&w, mp4.memory_stream(&m), config), Error.None)
		pcm := make([]f32, samples * 2)
		defer delete(pcm)
		for i in 0 ..< samples do pcm[2 * i], pcm[2 * i + 1] = tone(i, 0, 48000), tone(i, 1, 48000)
		rgba := make([]u8, 32 * 32 * 4)
		defer delete(rgba)
		// In step: each frame's audio, then the frame.
		per := 48000 / FPS
		for f in 0 ..< FRAMES {
			at, end := min(f * per, samples), min((f + 1) * per, samples)
			if f == FRAMES - 1 do end = samples
			testing.expect_value(t, write_audio(&w, pcm[at * 2:end * 2]), Error.None)
			testing.expect_value(t, write_frame(&w, rgba, 32 * 4), Error.None)
		}
		testing.expect_value(t, finish(&w), Error.None)
		destroy(&w)
		r: Reader
		testing.expect_value(t, open_reader_stream(&r, mp4.memory_stream(&m), {preference = .Native}), Error.None)
		defer close_reader(&r)
		testing.expect_value(t, r.video.frame_count, FRAMES)
		testing.expectf(t, r.audio.samples == i64(samples), "%d samples written, %d read", samples, r.audio.samples)
	}
}

// WebM with Opus audio.
@(test)
test_vp9_movie_round_trip :: proc(t: ^testing.T) {
	round_trip(t, .VP9)
}

@(test)
test_writer_refuses_unrepresentable_configs :: proc(t: ^testing.T) {
	m: mp4.Memory_Stream
	defer delete(m.data)
	w: Writer
	odd := default_writer_config(65, 64, 30, 1)
	testing.expect_value(t, create_stream(&w, mp4.memory_stream(&m), odd), Error.Invalid_Config)
	rate := default_writer_config(64, 64, 30, 1)
	rate.sample_rate, rate.channels = 44056, 2
	testing.expect_value(t, create_stream(&w, mp4.memory_stream(&m), rate), Error.Unsupported)
	fps := default_writer_config(64, 64, 0, 1)
	testing.expect_value(t, create_stream(&w, mp4.memory_stream(&m), fps), Error.Invalid_Config)
}

// Remuxes a clip with its timeline shifted back by `shift` ticks and ended at
// `end`: the edit list hides pre-roll and tail frames. This is also the
// packet-level remux/concatenation path segments use.
@(private = "file")
remux_shifted :: proc(t: ^testing.T, src: ^mp4.Memory_Stream, dst: ^mp4.Memory_Stream, shift, end: i64) {
	r: mp4.Reader
	testing.expect_value(t, mp4.open_stream(&r, mp4.memory_stream(src)), mp4.Error.None)
	defer mp4.close(&r)
	v := &r.tracks[0]
	w: mp4.Writer
	config := mp4.Track_Config{codec = .H264, timescale = v.timescale, width = v.width, height = v.height, color = v.color, default_duration = v.samples[0].duration}
	testing.expect_value(t, mp4.create_stream(&w, mp4.memory_stream(dst), {config}), mp4.Error.None)
	defer mp4.destroy(&w)
	for i in 0 ..< len(v.samples) {
		p, _ := mp4.read_sample(&r, 0, i)
		testing.expect_value(t, mp4.begin_sample(&w, 0, p.pts - shift, p.dts - shift), mp4.Error.None)
		if i == 0 {
			// Parameter sets travel in avcC; hand them to the new sample entry.
			c := v.config
			pos := 6
			for set in 0 ..< 2 {
				count := set == 0 ? int(c[5] & 0x1F) : int(c[pos])
				if set == 1 do pos += 1
				for _ in 0 ..< count {
					n := int(c[pos]) << 8 | int(c[pos + 1])
					testing.expect_value(t, mp4.add_nal(&w, c[pos + 2:][:n]), mp4.Error.None)
					pos += 2 + n
				}
			}
		}
		for pos := 0; pos < len(p.data); {
			n := int(p.data[pos]) << 24 | int(p.data[pos + 1]) << 16 | int(p.data[pos + 2]) << 8 | int(p.data[pos + 3])
			testing.expect_value(t, mp4.add_nal(&w, p.data[pos + 4:][:n]), mp4.Error.None)
			pos += 4 + n
		}
		testing.expect_value(t, mp4.end_sample(&w, p.sync), mp4.Error.None)
	}
	testing.expect_value(t, mp4.set_track_end(&w, 0, end), mp4.Error.None)
	testing.expect_value(t, mp4.finish(&w), mp4.Error.None)
}

@(test)
test_edit_list_hidden_frames_are_not_presented :: proc(t: ^testing.T) {
	when !native.OICUT_NATIVE_H264 do return
	W, H, FRAMES :: 64, 48, 20
	src: mp4.Memory_Stream
	defer delete(src.data)
	config := default_writer_config(W, H, 30, 1)
	config.preference, config.qp, config.gop = .Native, 18, 5
	w: Writer
	testing.expect_value(t, create_stream(&w, mp4.memory_stream(&src), config), Error.None)
	frames := make([][]u8, FRAMES)
	defer {for f in frames do delete(f); delete(frames)}
	for i in 0 ..< FRAMES {
		frames[i] = make([]u8, W * H * 4)
		fill_gradient(frames[i], W, H, i)
		testing.expect_value(t, write_frame(&w, frames[i], W * 4), Error.None)
	}
	testing.expect_value(t, finish(&w), Error.None)
	destroy(&w)
	// 30/1 frames last 512 ticks. Whole frames hidden at both ends, then a
	// shift that leaves a frame straddling time zero.
	for shift in ([2]i64{3 * 512, 5 * 512 / 2}) {
		dst: mp4.Memory_Stream
		defer delete(dst.data)
		end := 14 * 512 - (shift % 512)
		remux_shifted(t, &src, &dst, shift, end)
		first := int(shift / 512) // source frame on screen at time zero
		last := int((end + shift + 511) / 512) - 1 // last source frame starting before end
		r: Reader
		testing.expect_value(t, open_reader_stream(&r, mp4.memory_stream(&dst), {preference = .Native}), Error.None)
		defer close_reader(&r)
		buf: [dynamic]u8
		defer delete(buf)
		count := 0
		for {
			f, e := read_rgba(&r, &buf)
			if e == .End_Of_Stream do break
			testing.expect_value(t, e, Error.None)
			testing.expect_value(t, f.index, count)
			testing.expectf(t, psnr(frames[first + count], buf[:], W, H) > 30, "shift %d frame %d", shift, count)
			count += 1
		}
		testing.expect_value(t, count, r.video.frame_count)
		testing.expect_value(t, r.video.frame_count, last - first + 1)
		before, e := read_rgba_at(&r, -1, &buf)
		testing.expect_value(t, e, Error.None)
		testing.expect_value(t, before.index, 0)
		testing.expect(t, psnr(frames[first], buf[:], W, H) > 30)
		after, _ := read_rgba_at(&r, 100, &buf)
		testing.expect_value(t, after.index, r.video.frame_count - 1)
		testing.expect(t, psnr(frames[first + r.video.frame_count - 1], buf[:], W, H) > 30)
		// The first presented frame, then source keyframes 5, 10 and 15.
		times := keyframe_times(&r)
		testing.expect_value(t, len(times), 4)
		for k, j in ([4]int{first, 5, 10, 15}) do testing.expectf(t, abs(times[j] - (f64(k) * 512 - f64(shift)) / 15360) < 1e-9, "shift %d keyframe %d: %v", shift, j, times[j])
		// Each span decodes forward from its start, walked last span first.
		for j := len(times) - 1; j >= 0; j -= 1 {
			f, fe := read_rgba_at(&r, times[j], &buf)
			testing.expect_value(t, fe, Error.None)
			testing.expect_value(t, f.time, times[j])
			n := 1
			for {
				g, ge := read_rgba(&r, &buf)
				if ge == .End_Of_Stream || j + 1 < len(times) && g.time >= times[j + 1] do break
				testing.expect_value(t, g.index, f.index + n)
				n += 1
			}
			span_end := j + 1 < len(times) ? int(math.round(times[j + 1] * 30 + f64(shift) / 512)) - first : r.video.frame_count
			testing.expect_value(t, f.index + n, span_end)
		}
	}
}

@(test)
test_color_resolution :: proc(t: ^testing.T) {
	// QuickTime nclc has no range flag: the VUI's full range wins, and
	// unspecified container fields defer to the VUI.
	color := resolve_color({2, 2, 1, false}, false, {1, 1, 1, true}, 1080)
	testing.expect_value(t, color, media.Color{1, 1, 1, true})
	// nclx carries the range: it stands.
	color = resolve_color({1, 1, 1, false}, true, {1, 1, 1, true}, 1080)
	testing.expect_value(t, color, media.Color{1, 1, 1, false})
	// Nothing signalled: BT.601 for SD, BT.709 for HD.
	testing.expect_value(t, resolve_color({}, false, {}, 480).matrix_coeffs, 6)
	testing.expect_value(t, resolve_color({}, false, {}, 720).matrix_coeffs, 1)
}

// Planar output: the planes and their description, converted by
// planar_to_rgba, give exactly the reader's RGBA, including after a seek.
@(test)
test_planar_matches_rgba :: proc(t: ^testing.T) {
	W, H, FRAMES :: 96, 64, 6
	m: mp4.Memory_Stream
	defer delete(m.data)
	config := default_writer_config(W, H, 24, 1)
	config.codec = native.OICUT_NATIVE_H265 ? .H265 : .VP9
	config.preference = .Native
	w: Writer
	testing.expect_value(t, create_stream(&w, mp4.memory_stream(&m), config), Error.None)
	frame := make([]u8, W * H * 4)
	defer delete(frame)
	for i in 0 ..< FRAMES {
		fill_gradient(frame, W, H, i)
		write_frame(&w, frame, W * 4)
	}
	testing.expect_value(t, finish(&w), Error.None)
	destroy(&w)
	a, b: Reader
	testing.expect_value(t, open_reader_stream(&a, mp4.memory_stream(&m), {preference = .Native}), Error.None)
	testing.expect_value(t, open_reader_stream(&b, mp4.memory_stream(&m), {preference = .Native}), Error.None)
	defer {close_reader(&a); close_reader(&b)}
	check :: proc(t: ^testing.T, rgba: []u8, planar_buf: []u8, p: Planar, scratch: []u8) {
		testing.expect(t, p.width == W && p.height == H && p.chroma == .YUV420 && p.bit_depth == 8 && p.storage_bits == 8)
		testing.expect_value(t, p.strides[1], W / 2)
		testing.expect_value(t, p.color, BT709_LIMITED)
		planar_to_rgba(p, planar_buf, scratch)
		testing.expect(t, string(scratch) == string(rgba))
	}
	rgba_buf, planar_buf: [dynamic]u8
	scratch := make([]u8, W * H * 4)
	defer {delete(rgba_buf); delete(planar_buf); delete(scratch)}
	for _ in 0 ..< FRAMES {
		_, _ = read_rgba(&a, &rgba_buf)
		p, _ := read_planar(&b, &planar_buf)
		check(t, rgba_buf[:], planar_buf[:], p, scratch)
	}
	_, _ = read_rgba_at(&a, 2.0 / 24, &rgba_buf)
	p, _ := read_planar_at(&b, 2.0 / 24, &planar_buf)
	check(t, rgba_buf[:], planar_buf[:], p, scratch)
}

@(test)
test_reader_caller_owned_contract :: proc(t: ^testing.T) {
	W, H, FRAMES :: 96, 64, 5
	m: mp4.Memory_Stream
	defer delete(m.data)
	config := default_writer_config(W, H, 24, 1)
	config.codec = native.OICUT_NATIVE_H265 ? .H265 : .VP9
	config.preference = .Native
	w: Writer
	testing.expect_value(t, create_stream(&w, mp4.memory_stream(&m), config), Error.None)
	src := make([]u8, W * H * 4)
	defer delete(src)
	for i in 0 ..< FRAMES {
		fill_gradient(src, W, H, i)
		testing.expect_value(t, write_frame(&w, src, W * 4), Error.None)
	}
	testing.expect_value(t, finish(&w), Error.None)
	destroy(&w)

	r, ref: Reader
	testing.expect_value(t, open_reader_stream(&r, mp4.memory_stream(&m), {preference = .Native}), Error.None)
	testing.expect_value(t, open_reader_stream(&ref, mp4.memory_stream(&m), {preference = .Native}), Error.None)
	defer {close_reader(&r); close_reader(&ref)}

	_, nil_err := read_rgba(nil, ([]u8)(nil))
	testing.expect_value(t, nil_err, Error.Closed)
	var_nil: ^[dynamic]u8
	_, nil_into_err := read_rgba(&r, var_nil)
	testing.expect_value(t, nil_into_err, Error.Invalid_Input)

	// Fixed-span peek with empty and short spans leaves frame unconsumed and buffer untouched.
	short_rgba := make([]u8, W * H * 4 - 1)
	defer delete(short_rgba)
	for &b in short_rgba do b = 0xA5
	peek_f, peek_e := read_rgba(&r, []u8{})
	testing.expect_value(t, peek_e, Error.Output_Too_Small)
	testing.expect_value(t, peek_f.index, 0)
	testing.expect_value(t, peek_f.size, W * H * 4)
	short_f, short_e := read_rgba(&r, short_rgba)
	testing.expect_value(t, short_e, Error.Output_Too_Small)
	testing.expect_value(t, short_f.index, 0)
	for b in short_rgba do if b != 0xA5 do testing.fail_now(t, "short span modified")

	// Sequential fill after peek matches reference; repeated seek to same pts also works.
	exact_rgba := make([]u8, peek_f.size)
	ref_buf, dyn_buf: [dynamic]u8
	defer {delete(exact_rgba); delete(ref_buf); delete(dyn_buf)}
	got_f, got_e := read_rgba(&r, exact_rgba)
	testing.expect_value(t, got_e, Error.None)
	testing.expect_value(t, got_f.index, 0)
	_, ref_e := read_rgba(&ref, &ref_buf)
	testing.expect_value(t, ref_e, Error.None)
	testing.expect(t, string(exact_rgba) == string(ref_buf[:]))

	// Dynamic buffer grows once, preserves high-water capacity, stays untouched on EOS.
	_, _ = read_rgba(&r, &dyn_buf) // frame 1
	cap_after_first := cap(dyn_buf)
	testing.expect_value(t, len(dyn_buf), W * H * 4)
	testing.expect(t, cap_after_first >= W * H * 4)
	for {
		_, e := read_rgba(&r, &dyn_buf)
		if e == .End_Of_Stream do break
		testing.expect_value(t, e, Error.None)
	}
	testing.expect_value(t, cap(dyn_buf), cap_after_first)
	testing.expect_value(t, len(dyn_buf), W * H * 4)
	// End_Of_Stream left dyn_buf unchanged even when non-empty with sentinel byte.
	resize(&dyn_buf, 7)
	dyn_buf[0] = 0x3C
	_, eos_e := read_rgba(&r, &dyn_buf)
	testing.expect_value(t, eos_e, Error.End_Of_Stream)
	testing.expect_value(t, len(dyn_buf), 7)
	testing.expect_value(t, dyn_buf[0], u8(0x3C))

	// Planar peek followed by RGBA fill, then seek peek-then-fill to final (drained) frame and repeat seek.
	_, p_peek_e := read_planar(&r, []u8{})
	testing.expect_value(t, p_peek_e, Error.End_Of_Stream)
	last_t := f64(FRAMES - 1) / 24.0
	sp_p, sp_e := read_planar_at(&r, last_t, []u8{})
	testing.expect_value(t, sp_e, Error.Output_Too_Small)
	testing.expect_value(t, sp_p.index, FRAMES - 1)
	planar_span := make([]u8, sp_p.size)
	defer delete(planar_span)
	sp_f, sp_fe := read_planar_at(&r, last_t, planar_span)
	testing.expect_value(t, sp_fe, Error.None)
	testing.expect_value(t, sp_f.index, FRAMES - 1)
	rep_f, rep_e := read_planar_at(&r, last_t, &dyn_buf)
	testing.expect_value(t, rep_e, Error.None)
	testing.expect_value(t, rep_f.index, FRAMES - 1)
	testing.expect(t, string(dyn_buf[:]) == string(planar_span))

	// Restart at frame 0, peek with read_planar, fill with read_rgba.
	_, _ = read_planar_at(&r, 0, &dyn_buf)
	pp, ppe := read_planar(&r, []u8{})
	testing.expect_value(t, ppe, Error.Output_Too_Small)
	testing.expect_value(t, pp.index, 1)
	f1, f1e := read_rgba(&r, &dyn_buf)
	testing.expect_value(t, f1e, Error.None)
	testing.expect_value(t, f1.index, 1)
	_, _ = read_rgba_at(&ref, 1.0 / 24.0, &ref_buf)
	testing.expect(t, string(dyn_buf[:]) == string(ref_buf[:]))
}

// I420 and NV12 input are the same picture in two layouts: the files match.
@(test)
test_nv12_matches_i420 :: proc(t: ^testing.T) {
	W, H :: 96, 64
	for codec in ([]Video_Codec{.H264, .H265, .VP9}) {
		if (codec == .H264 && !native.OICUT_NATIVE_H264) || (codec == .H265 && !native.OICUT_NATIVE_H265) do continue
		files: [2]mp4.Memory_Stream
		defer for f in files do delete(f.data)
		rgba := make([]u8, W * H * 4)
		defer delete(rgba)
		planes := make([]u8, W * H * 3 / 2)
		defer delete(planes)
		nv12 := make([]u8, W * H / 2)
		defer delete(nv12)
		y, u, v := planes[:W * H], planes[W * H:][:W * H / 4], planes[W * H * 5 / 4:]
		k := rgb_to_yuv_coefficients(.BT709, false)
		for &file, layout in files {
			config := default_writer_config(W, H, 30, 1)
			config.codec, config.preference = codec, .Native
			w: Writer
			testing.expect_value(t, create_stream(&w, mp4.memory_stream(&file), config), Error.None)
			for i in 0 ..< 6 {
				fill_gradient(rgba, W, H, i)
				rgba_to_i420(rgba, W * 4, W, H, {y, u, v}, {W, W / 2, W / 2}, &k, .Opaque, {})
				if layout == 0 {
					testing.expect_value(t, write_i420(&w, {y, u, v}, {W, W / 2, W / 2}), Error.None)
				} else {
					for j in 0 ..< len(u) do nv12[2 * j], nv12[2 * j + 1] = u[j], v[j]
					testing.expect_value(t, write_nv12(&w, {y, nv12}, {W, W}), Error.None)
				}
			}
			testing.expect_value(t, finish(&w), Error.None)
			destroy(&w)
		}
		testing.expectf(t, string(files[0].data[:]) == string(files[1].data[:]), "%v: NV12 file differs from I420", codec)
	}
}

// Transparent H.265 keeps alpha in both stored forms and reads back as
// written: premultiplied output is the picture over black either way.
@(test)
test_transparent_round_trip :: proc(t: ^testing.T) {
	when !native.OICUT_NATIVE_H265 do return
	W, H :: 96, 64
	rgba := make([]u8, W * H * 4)
	defer delete(rgba)
	for y in 0 ..< H do for x in 0 ..< W {
		a := u8(x * 255 / (W - 1))
		p := rgba[(y * W + x) * 4:][:4]
		p[0], p[1], p[2], p[3] = u8(int(a) * 200 / 255), u8(int(a) * y / H), 0, a // premultiplied
	}
	for stored in ([]Transparency{.Premultiplied, .Straight}) {
		m: mp4.Memory_Stream
		defer delete(m.data)
		config := default_writer_config(W, H, 30, 1)
		config.codec, config.qp = .H265, 12
		config.alpha, config.transparency = .Premultiplied, stored
		w: Writer
		testing.expect_value(t, create_stream(&w, mp4.memory_stream(&m), config), Error.None)
		for _ in 0 ..< 3 do testing.expect_value(t, write_frame(&w, rgba, W * 4), Error.None)
		testing.expect_value(t, finish(&w), Error.None)
		destroy(&w)

		r: Reader
		testing.expect_value(t, open_reader_stream(&r, mp4.memory_stream(&m), {preference = .Native, premultiplied_alpha = true}), Error.None)
		defer close_reader(&r)
		testing.expect(t, r.video.has_alpha)
		rgba_out: [dynamic]u8
		defer delete(rgba_out)
		_, e := read_rgba(&r, &rgba_out)
		testing.expect_value(t, e, Error.None)
		worst := 0
		for v, i in rgba_out do worst = max(worst, abs(int(v) - int(rgba[i])))
		testing.expectf(t, worst <= 8, "%v: max error %d", stored, worst)
	}
}

@(test)
test_audio_only_m4a_round_trip :: proc(t: ^testing.T) {
	RATE, CHANNELS, SAMPLES :: 48000, 2, 16000
	m: mp4.Memory_Stream
	defer delete(m.data)
	config := default_audio_writer_config(RATE, CHANNELS)
	w: Writer
	testing.expect_value(t, create_stream(&w, mp4.memory_stream(&m), config), Error.None)
	pcm := make([]f32, SAMPLES * CHANNELS)
	defer delete(pcm)
	for i in 0 ..< SAMPLES do for c in 0 ..< CHANNELS do pcm[i * CHANNELS + c] = tone(i, c, RATE)
	testing.expect_value(t, write_audio(&w, pcm), Error.None)
	testing.expect_value(t, write_frame(&w, nil, 0), Error.Invalid_Config)
	testing.expect_value(t, finish(&w), Error.None)
	destroy(&w)

	r: Reader
	testing.expect_value(t, open_reader_stream(&r, mp4.memory_stream(&m)), Error.None)
	defer close_reader(&r)
	testing.expect_value(t, string(r.audio.demux.major_brand[:]), "M4A ")
	testing.expect_value(t, r.video.frame_count, 0)
	rgba_out: [dynamic]u8
	_, ve := read_rgba(&r, &rgba_out)
	testing.expect_value(t, ve, Error.Unsupported)
	testing.expect(t, r.audio.present)
	testing.expect_value(t, r.audio.codec, Audio_Codec.AAC)
	testing.expect_value(t, r.audio.sample_rate, RATE)
	testing.expect_value(t, r.audio.channels, CHANNELS)
	testing.expect_value(t, r.audio.samples, i64(SAMPLES))

	decoded := make([]f32, (SAMPLES + 1024) * CHANNELS)
	defer delete(decoded)
	n, ae := read_audio(&r, decoded)
	testing.expect_value(t, ae, Error.None)
	testing.expect_value(t, n, SAMPLES)
	signal, noise: f64
	for i in 2048 ..< SAMPLES - 2048 {
		for c in 0 ..< CHANNELS {
			s := f64(pcm[i * CHANNELS + c])
			d := f64(decoded[i * CHANNELS + c]) - s
			signal += s * s
			noise += d * d
		}
	}
	snr := 10 * math.log10(signal / max(noise, 1e-20))
	testing.expectf(t, snr > 12, "audio-only M4A SNR %v dB", snr)
}

@(test)
test_movie_chapters_round_trip :: proc(t: ^testing.T) {
	W, H :: 64, 48
	chapters := []Chapter{
		{0, "Opening"},
		{0.1, "Scène 2: Café & 🎬"},
		{0.2, "Credits"},
	}
	rgba := make([]u8, W * H * 4)
	defer delete(rgba)
	fill_gradient(rgba, W, H, 0)
	for codec in ([2]Video_Codec{.H264, .VP9}) {
		if codec == .H264 && !native.OICUT_NATIVE_H264 do continue
		m: mp4.Memory_Stream
		defer delete(m.data)
		config := default_writer_config(W, H, 30, 1)
		config.codec = codec
		config.preference = .Native
		config.chapters = chapters
		w: Writer
		testing.expect_value(t, create_stream(&w, mp4.memory_stream(&m), config), Error.None)
		for _ in 0 ..< 9 do testing.expect_value(t, write_frame(&w, rgba, W * 4), Error.None)
		testing.expect_value(t, finish(&w), Error.None)
		destroy(&w)

		r: Reader
		testing.expect_value(t, open_reader_stream(&r, mp4.memory_stream(&m), {preference = .Native}), Error.None)
		defer close_reader(&r)
		testing.expect_value(t, len(r.chapters), len(chapters))
		for c, i in r.chapters {
			testing.expect_value(t, c.title, chapters[i].title)
			if codec == .VP9 {
				testing.expect_value(t, c.start, chapters[i].start)
			} else {
				testing.expect(t, abs(c.start - chapters[i].start) <= 1.0 / f64(r.audio.demux.movie_timescale))
			}
		}
	}
}



// Frames written at their own times, as a capture's are (a late start, a
// dropped frame's gap), read back at those times, and the frame after them
// without a time follows at the configured rate. A time no later than the
// frame before, NaN or negative, or in WebM within its millisecond, is
// refused, and the writer goes on.
@(private = "file")
timed_round_trip :: proc(t: ^testing.T, codec: Video_Codec) {
	W, H, FPS :: 64, 48, 30
	times := [?]f64{0.012, 0.045, 0.080, 0.300, 0.333, 0.5, 1.25, 1.2834}
	m: mp4.Memory_Stream
	defer delete(m.data)
	config := default_writer_config(W, H, FPS, 1)
	config.codec, config.preference = codec, .Native
	w: Writer
	testing.expect_value(t, create_stream(&w, mp4.memory_stream(&m), config), Error.None)
	rgba := make([]u8, W * H * 4)
	defer delete(rgba)
	for s, i in times {
		fill_gradient(rgba, W, H, i)
		testing.expect_value(t, write_frame(&w, rgba, W * 4, s), Error.None)
		if i != 2 do continue
		testing.expect_value(t, write_frame(&w, rgba, W * 4, s), Error.Invalid_Input)
		testing.expect_value(t, write_frame(&w, rgba, W * 4, s - 0.01), Error.Invalid_Input)
		testing.expect_value(t, write_frame(&w, rgba, W * 4, math.nan_f64()), Error.Invalid_Input)
		testing.expect_value(t, write_frame(&w, rgba, W * 4, -1.0), Error.Invalid_Input)
		if codec == .VP9 do testing.expect_value(t, write_frame(&w, rgba, W * 4, s + 0.0005), Error.Invalid_Input)
	}
	testing.expect_value(t, write_frame(&w, rgba, W * 4), Error.None)
	testing.expect_value(t, finish(&w), Error.None)
	destroy(&w)

	expected: [len(times) + 1]f64
	for s, i in times do expected[i] = s
	expected[len(times)] = times[len(times) - 1] + 1.0 / FPS
	// MP4 rounds to its clock (30 Hz doubled to 15360 Hz); WebM then keeps the
	// millisecond below.
	tolerance := (codec == .VP9 ? 1e-3 : 0) + 0.5 / 15360 + 1e-9
	r: Reader
	testing.expect_value(t, open_reader_stream(&r, mp4.memory_stream(&m), {preference = .Native}), Error.None)
	defer close_reader(&r)
	testing.expect_value(t, r.video.frame_count, len(expected))
	end := expected[len(expected) - 1] + 1.0 / FPS
	testing.expectf(t, abs(r.video.duration - end) < tolerance, "duration %v, want %v", r.video.duration, end)
	rgba_out: [dynamic]u8
	defer delete(rgba_out)
	for want, i in expected {
		f, err := read_rgba(&r, &rgba_out)
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, f.index, i)
		testing.expectf(t, abs(f.time - want) < tolerance, "frame %d at %v, want %v", i, f.time, want)
	}
	// Inside the dropped frame's gap, the frame before it shows.
	held, err := read_rgba_at(&r, 0.2, &rgba_out)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, held.index, 2)
}

@(test)
test_timed_frames_av1 :: proc(t: ^testing.T) {
	timed_round_trip(t, .AV1)
}

@(test)
test_timed_frames_vp9 :: proc(t: ^testing.T) {
	timed_round_trip(t, .VP9)
}

@(test)
test_timed_frames_h26x :: proc(t: ^testing.T) {
	when native.OICUT_NATIVE_H264 do timed_round_trip(t, .H264)
	when native.OICUT_NATIVE_H265 do timed_round_trip(t, .H265)
}

@(test)
test_planar_to_rgba_stop_on_lanes :: proc(t: ^testing.T) {
	Call :: struct {
		p:       Planar,
		src:     []u8,
		dst:     []u8,
		stopped: bool,
	}
	for size in ([?][2]int{{16, 16}, {64, 128}}) {
		w, h := size[0], size[1]
		y_size := w * h
		c_size := (w / 2) * (h / 2)
		src := make([]u8, y_size + 2 * c_size)
		dst := make([]u8, w * h * 4)
		defer {delete(src); delete(dst)}
		p := Planar {
			offsets      = {0, y_size, y_size + c_size},
			strides      = {w, w / 2, w / 2},
			size         = len(src),
			width        = w,
			height       = h,
			chroma       = .YUV420,
			bit_depth    = 8,
			storage_bits = 8,
			color        = BT709_LIMITED,
		}
		stop := true
		c := Call{p = p, src = src, dst = dst}
		for lanes in ([?]int{1, 2, 4, 8}) {
			c.stopped = false
			work.run_lanes(lanes, proc(data: rawptr) {
				c := (^Call)(data)
				stopped := planar_to_rgba(c.p, c.src, c.dst, false)
				if lane, _ := work.lane_here(); lane == 0 do c.stopped = stopped
			}, &c, &stop)
			testing.expect(t, c.stopped)
		}
		testing.expect(t, !planar_to_rgba(p, src, dst, false))
	}
}

// A movie written and read by every lane of a lane program: the file and
// the frames are the one-lane ones, a refused write and reads past the end
// leave no lane waiting, and so does a stop.
@(private = "file")
Movie_Call :: struct {
	w:       ^Writer,
	r:       ^Reader,
	rgba:    []u8,
	into:    ^[dynamic]u8,
	seconds: f64,
	op:      enum {
		Write,
		Write_Short,
		Finish,
		Read,
		Read_At,
		Read_Planar_At,
	},
	frame:   Frame,
	err:     Error,
}

@(private = "file")
movie_on :: proc(lanes: int, c: ^Movie_Call, stop: ^bool = nil) -> Error {
	W :: 128
	work.run_lanes(lanes, proc(data: rawptr) {
		c := (^Movie_Call)(data)
		frame: Frame
		err: Error
		switch c.op {
		case .Write:
			err = write_frame(c.w, c.rgba, W * 4)
		case .Write_Short:
			err = write_frame(c.w, c.rgba[:100], W * 4)
		case .Finish:
			err = finish(c.w)
		case .Read:
			frame, err = read_rgba(c.r, c.into)
		case .Read_At:
			frame, err = read_rgba_at(c.r, c.seconds, c.into)
		case .Read_Planar_At:
			_, err = read_planar_at(c.r, c.seconds, c.into)
		}
		if lane, _ := work.lane_here(); lane == 0 do c.frame, c.err = frame, err
	}, c, stop)
	return c.err
}

@(private = "file")
movie_on_lanes :: proc(t: ^testing.T, codec: Video_Codec, transparency: Transparency) {
	W, H, FRAMES :: 128, 96, 6
	rgba := make([]u8, W * H * 4)
	defer delete(rgba)
	want_file, want_frames: [dynamic]u8
	defer delete(want_file)
	defer delete(want_frames)
	for lanes in ([?]int{1, 2, 4, 8}) {
		m: mp4.Memory_Stream
		defer delete(m.data)
		config := default_writer_config(W, H, 30, 1)
		config.codec, config.preference, config.transparency = codec, .Native, transparency
		if transparency != .None do config.alpha = .Straight
		w: Writer
		if !testing.expect_value(t, create_stream(&w, mp4.memory_stream(&m), config), Error.None) do return
		c := Movie_Call{w = &w, rgba = rgba}
		for i in 0 ..< FRAMES {
			fill_gradient(rgba, W, H, i)
			if transparency != .None do for y in 0 ..< H do for x in 0 ..< W do rgba[(y * W + x) * 4 + 3] = u8((x * 2 + y + i * 9) & 255)
			c.op = .Write
			testing.expect_value(t, movie_on(lanes, &c), Error.None)
			if i == 2 {
				c.op = .Write_Short
				testing.expect_value(t, movie_on(lanes, &c), Error.Invalid_Input)
			}
		}
		c.op = .Finish
		testing.expect_value(t, movie_on(lanes, &c), Error.None)
		testing.expect_value(t, movie_on(lanes, &c), Error.Closed)
		c.op = .Write
		testing.expect_value(t, movie_on(lanes, &c), Error.Closed)
		destroy(&w)
		if lanes == 1 {
			append(&want_file, ..m.data[:])
		} else {
			testing.expectf(t, slice.equal(m.data[:], want_file[:]), "%v on %d lanes: the file differs from the one-lane file", codec, lanes)
		}

		r: Reader
		if !testing.expect_value(t, open_reader_stream(&r, mp4.memory_stream(&m), {preference = .Native}), Error.None) do return
		defer close_reader(&r)
		out, frames: [dynamic]u8
		defer delete(out)
		defer delete(frames)
		c = {r = &r, into = &out, op = .Read}
		for i in 0 ..< FRAMES {
			testing.expect_value(t, movie_on(lanes, &c), Error.None)
			testing.expect_value(t, c.frame.index, i)
			append(&frames, ..out[:])
		}
		testing.expect_value(t, movie_on(lanes, &c), Error.End_Of_Stream)
		testing.expect_value(t, movie_on(lanes, &c), Error.End_Of_Stream)
		// Back, forward within the group, and planar.
		c.op, c.seconds = .Read_At, 1.0 / 30
		testing.expect_value(t, movie_on(lanes, &c), Error.None)
		testing.expect_value(t, c.frame.index, 1)
		append(&frames, ..out[:])
		c.seconds = 4.0 / 30
		testing.expect_value(t, movie_on(lanes, &c), Error.None)
		testing.expect_value(t, c.frame.index, 4)
		append(&frames, ..out[:])
		c.op, c.seconds = .Read_Planar_At, 2.0 / 30
		testing.expect_value(t, movie_on(lanes, &c), Error.None)
		append(&frames, ..out[:])
		// A stopped read, then the same frame again.
		stop := true
		c.op, c.seconds = .Read_At, 0
		testing.expect_value(t, movie_on(lanes, &c, &stop), Error.Stopped)
		testing.expect_value(t, movie_on(lanes, &c), Error.None)
		testing.expect_value(t, c.frame.index, 0)
		append(&frames, ..out[:])
		if lanes == 1 {
			append(&want_frames, ..frames[:])
		} else {
			testing.expectf(t, slice.equal(frames[:], want_frames[:]), "%v on %d lanes: the frames differ from the one-lane frames", codec, lanes)
		}
	}
}

@(test)
test_movie_on_lanes :: proc(t: ^testing.T) {
	movie_on_lanes(t, .VP9, .None)
	movie_on_lanes(t, .VP9, .Straight)
	movie_on_lanes(t, .AV1, .None)
	when native.OICUT_NATIVE_H264 do movie_on_lanes(t, .H264, .None)
	when native.OICUT_NATIVE_H265 {
		movie_on_lanes(t, .H265, .None)
		movie_on_lanes(t, .H265, .Premultiplied)
	}
}
