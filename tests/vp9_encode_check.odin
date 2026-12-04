// Native encoder + muxer oracle harness. No reference library is linked.
package vp9_encode_check

import benchmark_support "support"
import encoder "../video/vp9/encoder"
import decoder "../video/vp9/decoder"
import webm "../container/webm"
import video "../video"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:time"
import "core:math"

require :: proc(ok: bool, detail: string) {if !ok {fmt.eprintln(detail); os.exit(1)}}
number :: proc(s: string) -> int {v, ok := strconv.parse_int(s); require(ok, "invalid integer"); return v}

main :: proc() {
	if len(os.args) < 9 || len(os.args) > 11 {fmt.eprintln("usage: vp9_encode_check PREFIX WIDTH HEIGHT Q WORKERS FRAMES ALPHA animation|noise|flat [BLOCK_LOG2 [GOP]]"); os.exit(2)}
	prefix := os.args[1]
	w, h, q, workers, frames, alpha := number(os.args[2]), number(os.args[3]), number(os.args[4]), number(os.args[5]), number(os.args[6]), number(os.args[7]) != 0
	content := os.args[8]
	raw_source: []u8
	if content != "animation" && content != "noise" && content != "flat" {
		err: os.Error
		raw_source, err = os.read_entire_file(content, context.allocator)
		require(err == nil, "read raw camera source")
	}
	defer delete(raw_source)
	block_log2 := len(os.args) > 9 ? number(os.args[9]) : 3
	gop := len(os.args) > 10 ? number(os.args[10]) : 3
	require(frames > 0 && workers > 0, "positive frames and workers required")
	if benchmark_support.on_lanes(workers, main) do return
	e, ae: encoder.Encoder
	config := encoder.Encoder_Config{width = w, height = h, base_q_idx = q, keyframe_interval = gop, block_log2 = block_log2, tile_cols_log2 = 2}
	require(encoder.init_encoder(&e, config) == .None, "init colour")
	defer encoder.destroy_encoder(&e)
	if alpha do require(encoder.init_encoder(&ae, config) == .None, "init alpha")
	defer if alpha do encoder.destroy_encoder(&ae)
	input, ai: [3][]u8
	strides := [3]int{w, (w + 1) / 2, (w + 1) / 2}
	for p in 0 ..< 3 {
		ph := p == 0 ? h : (h + 1) / 2
		input[p] = make([]u8, strides[p] * ph)
		ai[p] = make([]u8, strides[p] * ph)
		if p > 0 do for &v in ai[p] do v = 128
	}
	defer for p in 0 ..< 3 {delete(input[p]); delete(ai[p])}
	cw, aw: webm.Writer
	save := prefix != "-"
	chapters := []webm.Chapter{{0, "Intro"}, {0.1, "Scène 2: Café & 🎬"}, {0.2, "Finale"}}
	use_chapters := frames >= 8
	if save {
		require(webm.create(&cw, fmt.tprintf("%s.webm", prefix), {width = w, height = h, alpha = alpha, default_duration = 33_333_333, chapters = use_chapters ? chapters : nil}) == .None, "create WebM")
		if alpha {
			require(webm.create(&aw, fmt.tprintf("%s.alpha.webm", prefix), {width = w, height = h, default_duration = 33_333_333}) == .None, "create alpha oracle WebM")
		}
	}
	defer if save {webm.destroy(&cw); if alpha do webm.destroy(&aw)}
	source, rec, ar: [dynamic]u8
	defer {delete(source); delete(rec); delete(ar)}
	milliseconds: f64
	bytes: int
	sse: u64
	for f in 0 ..< frames {
		if len(raw_source) == 0 {
			generate(input, ai, strides, w, h, f, content)
		} else {
			frame_bytes := w * h + 2 * strides[1] * ((h + 1) / 2)
			require(len(raw_source) >= frame_bytes * frames, "short raw camera source")
			at := f * frame_bytes
			for p in 0 ..< 3 {copy(input[p], raw_source[at:][:len(input[p])]); at += len(input[p])}
			for &v in ai[0] do v = 255
		}
		if save do for plane in input do append(&source, ..plane)
		tick := time.tick_now()
		packet, key, err := encode_vp9(&e, input, strides)
		milliseconds += time.duration_milliseconds(time.tick_since(tick))
		require(err == .None, "encode colour")
		bytes += len(packet)
		ap: []u8
		if alpha {
			tick = time.tick_now()
			ak: bool
			ap, ak, err = encode_vp9(&ae, ai, strides)
			milliseconds += time.duration_milliseconds(time.tick_since(tick))
			require(err == .None && ak == key, "encode alpha/frame type")
			if save do require(webm.write_sample(&aw, ap, i64(f) * 33_333_333, key) == .None, "write alpha oracle")
		}
		if save do require(webm.write_sample(&cw, packet, i64(f) * 33_333_333, key, ap) == .None, "write colour + alpha")
		planes, rs := encoder.reconstruction(&e)
		for p in 0 ..< 3 {
			ph := p == 0 ? h : (h + 1) / 2
			for y in 0 ..< ph {
				row := planes[p][y * rs[p]:][:strides[p]]
				if save do append(&rec, ..row)
				for v, x in row {
					d := i64(v) - i64(input[p][y * strides[p] + x])
					sse += u64(d * d)
				}
			}
		}
		if alpha && save {
			planes, rs = encoder.reconstruction(&ae)
			for p in 0 ..< 3 {
				ph := p == 0 ? h : (h + 1) / 2
				for y in 0 ..< ph do append(&ar, ..planes[p][y * rs[p]:][:strides[p]])
			}
		}
	}
	pixels := (w * h + 2 * strides[1] * ((h + 1) / 2)) * frames
	psnr := sse == 0 ? math.inf_f64(1) : 10 * math.log10(255.0 * 255.0 * f64(pixels) / f64(sse))
	fmt.printfln("%dx%d q=%d workers=%d frames=%d alpha=%v content=%s bytes=%d PSNR=%.4f encode_ms=%.3f fps=%.3f", w, h, q, workers, frames, alpha, content, bytes, psnr, milliseconds, f64(frames) * 1000 / milliseconds)
	if save {
		require(webm.finish(&cw) == .None, "finish WebM")
		if alpha do require(webm.finish(&aw) == .None, "finish alpha WebM")
		require(os.write_entire_file(fmt.tprintf("%s.source.yuv", prefix), source[:]) == nil, "write source")
		require(os.write_entire_file(fmt.tprintf("%s.rec.yuv", prefix), rec[:]) == nil, "write reconstruction")
		if alpha {
			require(os.write_entire_file(fmt.tprintf("%s.alpha.rec.yuv", prefix), ar[:]) == nil, "write alpha reconstruction")
			luma: [dynamic]u8
			defer delete(luma)
			frame_bytes := w * h + 2 * strides[1] * ((h + 1) / 2)
			for f in 0 ..< frames do append(&luma, ..ar[f * frame_bytes:][:w * h])
			require(os.write_entire_file(fmt.tprintf("%s.alpha.luma", prefix), luma[:]) == nil, "write alpha luma")
		}
		verify(fmt.tprintf("%s.webm", prefix), rec[:], ar[:], w, h, frames, gop, alpha)
	}
}

generate :: proc(input, ai: [3][]u8, strides: [3]int, w, h, f: int, content: string) {
	for p in 0 ..< 3 {
		pw, ph := strides[p], p == 0 ? h : (h + 1) / 2
		for y in 0 ..< ph do for x in 0 ..< pw {
			v := p > 0 ? 128 : 16 + x * 180 / max(1, pw - 1)
			if content == "noise" {
				seed := u32(x * 137 + y * 977 + f * 113 + p * 859 + 1)
				seed ~= seed << 13; seed ~= seed >> 17; seed ~= seed << 5
				v = int(seed & 255)
			} else if content == "flat" {v = p > 0 ? 128 : 100} else if p == 0 {
				// Moving flat vector shape, one-pixel AA border, text-like strokes.
				dx, dy := abs(x - (w / 2 + f * 2)), abs(y - h / 2)
				if dx < w / 5 && dy < h / 4 do v = 210
				if y % 13 < 2 && x % 17 < 9 do v = 24
				ai[0][y * pw + x] = u8(clamp((min(w / 3 - dx, h / 3 - dy) + 2) * 64, 0, 255))
			}
			input[p][y * pw + x] = u8(v)
		}
	}
	if content != "animation" do for &v, i in ai[0] do v = u8((i + f * 13) & 255)
}

verify :: proc(path: string, expected, expected_alpha: []u8, w, h, frames, gop: int, alpha: bool) {
	r: webm.Reader
	require(webm.open(&r, path) == .None, "open own WebM")
	defer webm.close(&r)
	require(len(r.tracks) == 1 && len(r.tracks[0].samples) == frames && r.tracks[0].alpha == alpha, "WebM tracks/sample count/alpha")
	require(r.tracks[0].color.matrix_coeffs == 1 && r.tracks[0].color.range == 1, "WebM BT.709 limited")
	d, ad: decoder.Decoder
	decoder.init_decoder(&d); decoder.init_decoder(&ad)
	defer {decoder.destroy_decoder(&d); decoder.destroy_decoder(&ad)}
	mr: video.Reader
	require(video.open_reader(&mr, path, {preference = .Native}) == .None, "movie open")
	defer video.close_reader(&mr)
	require(mr.video.has_alpha == alpha, "movie alpha metadata")
	if frames >= 8 {
		want := [3]webm.Chapter{{0, "Intro"}, {0.1, "Scène 2: Café & 🎬"}, {0.2, "Finale"}}
		require(len(r.chapters) == len(want) && len(mr.chapters) == len(want), "WebM chapter count")
		for c, i in want {
			require(r.chapters[i] == c && mr.chapters[i] == c, "WebM chapter mismatch")
		}
	}
	at := 0
	buf: [dynamic]u8
	defer delete(buf)
	for f in 0 ..< frames {
		packet, err := webm.read_sample(&r, 0, f)
		require(err == .None && packet.sync == (f % gop == 0), "read packet/keyframe")
		pic, shown, de := decode_vp9(&d, packet.data)
		require(de == .None && shown, "native decode colour")
		p, me := read_planar(&mr, &buf)
		require(me == .None, "movie decode")
		ap: decoder.Picture
		if alpha {
			ap, shown, de = decode_vp9(&ad, packet.additional)
			require(de == .None && shown, "native decode alpha")
		}
		for plane_idx in 0 ..< 3 {
			pw, ph := plane_idx == 0 ? w : (w + 1) / 2, plane_idx == 0 ? h : (h + 1) / 2
			plane := buf[p.offsets[plane_idx]:]
			alpha_plane := p.alpha_stride != 0 ? buf[p.alpha_offset:] : nil
			for y in 0 ..< ph {
				require(string(pic.planes8[plane_idx][y * pic.strides[plane_idx]:][:pw]) == string(expected[at:][:pw]), "decoder != encoder reconstruction")
				require(string(plane[y * p.strides[plane_idx]:][:pw]) == string(expected[at:][:pw]), "movie != encoder reconstruction")
				if alpha {
					require(string(ap.planes8[plane_idx][y * ap.strides[plane_idx]:][:pw]) == string(expected_alpha[at:][:pw]), "alpha decoder != encoder reconstruction")
					if plane_idx == 0 do require(string(alpha_plane[y * p.alpha_stride:][:pw]) == string(expected_alpha[at:][:pw]), "movie alpha != encoder reconstruction")
				}
				at += pw
			}
		}
	}
	_, end := read_planar(&mr, &buf)
	require(end == .End_Of_Stream, "movie frame count")
}

// decode_packet on every lane (on_lanes); lane 0's result.
decode_vp9 :: proc(d: ^decoder.Decoder, data: []u8) -> (decoder.Picture, bool, decoder.Error) {
	Call :: struct {
		d:     ^decoder.Decoder,
		data:  []u8,
		pic:   decoder.Picture,
		shown: bool,
		err:   decoder.Error,
	}
	c := Call{d = d, data = data}
	benchmark_support.every_lane(&c, proc(c: ^Call) {
		pic, shown, err := decoder.decode_packet(c.d, c.data)
		if benchmark_support.lane0() do c.pic, c.shown, c.err = pic, shown, err
	})
	return c.pic, c.shown, c.err
}

// encode_frame on every lane (on_lanes); lane 0's result.
encode_vp9 :: proc(e: ^encoder.Encoder, planes: [3][]u8, strides: [3]int) -> ([]u8, bool, encoder.Error) {
	Call :: struct {
		e:       ^encoder.Encoder,
		planes:  [3][]u8,
		strides: [3]int,
		packet:  []u8,
		key:     bool,
		err:     encoder.Error,
	}
	c := Call{e = e, planes = planes, strides = strides}
	benchmark_support.every_lane(&c, proc(c: ^Call) {
		packet, key, err := encoder.encode_frame(c.e, c.planes, c.strides)
		if benchmark_support.lane0() do c.packet, c.key, c.err = packet, key, err
	})
	return c.packet, c.key, c.err
}

// read_planar on every lane (on_lanes); lane 0's result.
read_planar :: proc(r: ^video.Reader, into: ^[dynamic]u8) -> (video.Planar, video.Error) {
	Call :: struct {
		r:     ^video.Reader,
		into:  ^[dynamic]u8,
		frame: video.Planar,
		err:   video.Error,
	}
	c := Call{r = r, into = into}
	benchmark_support.every_lane(&c, proc(c: ^Call) {
		frame, err := video.read_planar(c.r, c.into)
		if benchmark_support.lane0() do c.frame, c.err = frame, err
	})
	return c.frame, c.err
}
