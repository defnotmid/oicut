package viewer

import "core:math"
import "deps:oplat/audio"

// Audio playback through an oplat audio stream, plus the visualizer that
// draws what is playing right now: a log-frequency spectrum, an oscilloscope
// and level meters.

RING :: 1 << 15 // frames of read audio kept for the visualizer
FFT_N :: 2048
BANDS :: 64
SCOPE :: 512
LINE_WIDTH :: 1.5 // pixels: a pixel-wide quad drops pixels on its diagonals
QUEUE_MS :: 250 // the stream's buffer, which is the only queue
CHUNK :: 2048 // frames per read

Audio :: struct {
	stream:         audio.Stream,
	rate, channels: int,
	base:           f64, // seconds of the first frame read since the last reset
	read:           i64, // frames read from the source since the reset
	fed:            i64, // of them, frames the stream has taken
	ended:          bool,
	muted:          bool,
	gain:           f32,
	// The last read, of which chunk[sent:][:pending] frames
	// are still to go: the stream takes what fits in its buffer.
	chunk:          []f32,
	sent, pending:  int,
	// Read audio as left/right, indexed by frame number since the reset.
	left, right:    []f32,
}

audio_open :: proc(a: ^Audio, rate, channels: int) -> audio.Error {
	err: audio.Error
	a.stream, err = audio.open({sample_rate = u32(rate), channels = u32(channels), buffer_ms = QUEUE_MS})
	if err != .None do return err
	a.rate, a.channels, a.gain = rate, channels, 1
	a.chunk = make([]f32, CHUNK * channels)
	a.left = make([]f32, RING)
	a.right = make([]f32, RING)
	return .None
}

audio_close :: proc(a: ^Audio) {
	if a.stream != 0 do audio.close(a.stream)
	delete(a.chunk)
	delete(a.left)
	delete(a.right)
	a^ = {}
}

// Drops queued audio; playback continues from `seconds` with the next pump.
audio_reset :: proc(a: ^Audio, seconds: f64) {
	if a.stream == 0 do return
	audio.clear(a.stream)
	a.base, a.read, a.fed, a.ended = seconds, 0, 0, false
	a.sent, a.pending = 0, 0
	for &x in a.left do x = 0
	for &x in a.right do x = 0
}

audio_set_paused :: proc(a: ^Audio, paused: bool) {
	if a.stream != 0 do audio.set_paused(a.stream, paused)
}

// The stream's own volume, 0 to 1, heard at once; muting sets it to 0.
audio_set_gain :: proc(a: ^Audio, gain: f32) {
	a.gain = clamp(gain, 0, 1)
	if a.stream != 0 do audio.set_volume(a.stream, a.muted ? 0 : a.gain)
}

// Frames heard since the reset: what the stream took, less what it still
// holds and what is on its way to the speaker.
audio_played :: proc(a: ^Audio) -> i64 {
	if a.stream == 0 do return 0
	return max(a.fed - i64(audio.queued_frames(a.stream)) - i64(audio.latency_frames(a.stream)), 0)
}

audio_time :: proc(a: ^Audio) -> f64 {
	return a.base + f64(audio_played(a)) / f64(a.rate)
}

audio_drained :: proc(a: ^Audio) -> bool {
	return a.stream == 0 || (a.ended && a.pending == 0 && audio.queued_frames(a.stream) == 0)
}

// Fills the stream's buffer.
audio_pump :: proc(a: ^Audio, s: ^Source) {
	if a.stream == 0 do return
	ch := a.channels
	for {
		if a.pending == 0 {
			if a.ended do return
			n := source_read_audio(s, a.chunk)
			if n == 0 {
				a.ended = true
				return
			}
			for i in 0 ..< n {
				frame := a.chunk[i * ch:][:ch]
				at := (a.read + i64(i)) & (RING - 1)
				if ch == 1 {
					a.left[at], a.right[at] = frame[0], frame[0]
					continue
				}
				// Even channels to the left, odd to the right.
				l, r: f32
				for k := 0; k < ch; k += 2 do l += frame[k]
				for k := 1; k < ch; k += 2 do r += frame[k]
				a.left[at], a.right[at] = l / f32((ch + 1) / 2), r / f32(ch / 2)
			}
			a.read += i64(n)
			a.sent, a.pending = 0, n
		}
		taken, err := audio.push(a.stream, a.chunk[a.sent * ch:][:a.pending * ch])
		if err != .None {
			// The device went away: play on without sound.
			a.ended, a.pending = true, 0
			return
		}
		a.fed += i64(taken)
		a.sent += taken
		a.pending -= taken
		if a.pending > 0 do return // the buffer is full
	}
}

// ---- Visualizer -------------------------------------------------------------

Visualizer :: struct {
	window:                     [FFT_N]f32, // Hann
	re, im:                     [FFT_N]f32,
	cos_t, sin_t:               [FFT_N / 2]f32,
	reverse:                    [FFT_N]u16,
	band_lo, band_hi:           [BANDS]int, // FFT bins [lo, hi)
	level, peak, hold:          [BANDS]f32, // 0..1
	scope:                      [SCOPE]f32,
	meter, meter_peak:          [2]f32, // 0..1 RMS and held peak
	bass:                       f32,
	hue:                        f32, // slowly turning colour offset
	points:                     [SCOPE + 1][2]f32, // the oscilloscope's line
}

visualizer_init :: proc(v: ^Visualizer, rate: int) {
	for i in 0 ..< FFT_N do v.window[i] = 0.5 - 0.5 * math.cos(2 * math.PI * f32(i) / f32(FFT_N))
	for i in 0 ..< FFT_N / 2 {
		angle := -2 * math.PI * f64(i) / f64(FFT_N)
		v.cos_t[i], v.sin_t[i] = f32(math.cos(angle)), f32(math.sin(angle))
	}
	bits :: 11 // log2(FFT_N)
	#assert(1 << bits == FFT_N)
	for i in 0 ..< FFT_N {
		r := 0
		for b in 0 ..< bits do r |= (i >> uint(b) & 1) << uint(bits - 1 - b)
		v.reverse[i] = u16(r)
	}
	// Log-spaced bands from 30 Hz to 18 kHz (or near Nyquist).
	lo_hz, hi_hz := 30.0, min(18000.0, f64(rate) * 0.48)
	bin_hz := f64(rate) / f64(FFT_N)
	for b in 0 ..< BANDS {
		f0 := lo_hz * math.pow(hi_hz / lo_hz, f64(b) / BANDS)
		f1 := lo_hz * math.pow(hi_hz / lo_hz, f64(b + 1) / BANDS)
		lo := max(1, int(f0 / bin_hz))
		v.band_lo[b], v.band_hi[b] = lo, max(lo + 1, int(f1 / bin_hz))
	}
}

@(private = "file")
fft :: proc(v: ^Visualizer) #no_bounds_check {
	for i in 0 ..< FFT_N {
		j := int(v.reverse[i])
		if j > i {
			v.re[i], v.re[j] = v.re[j], v.re[i]
			v.im[i], v.im[j] = v.im[j], v.im[i]
		}
	}
	for size := 2; size <= FFT_N; size <<= 1 {
		half, step := size / 2, FFT_N / size
		for start := 0; start < FFT_N; start += size {
			for k in 0 ..< half {
				wr, wi := v.cos_t[k * step], v.sin_t[k * step]
				a, b := start + k, start + k + half
				tr := v.re[b] * wr - v.im[b] * wi
				ti := v.re[b] * wi + v.im[b] * wr
				v.re[b], v.im[b] = v.re[a] - tr, v.im[a] - ti
				v.re[a], v.im[a] = v.re[a] + tr, v.im[a] + ti
			}
		}
	}
}

@(private = "file")
to_unit :: proc(amplitude: f32, floor_db: f32) -> f32 {
	db := 20 * math.log10(max(amplitude, 1e-9))
	return clamp((db - floor_db) / -floor_db, 0, 1)
}

// Analyses the audio the device is playing now. dt is the frame time.
visualizer_update :: proc(v: ^Visualizer, a: ^Audio, dt: f32) {
	end := audio_played(a)
	oldest := a.read - RING
	sample :: proc(a: ^Audio, at, oldest: i64) -> (l, r: f32) {
		if at < 0 || at < oldest || at >= a.read do return 0, 0
		k := at & (RING - 1)
		return a.left[k], a.right[k]
	}
	for i in 0 ..< FFT_N {
		l, r := sample(a, end - FFT_N + i64(i), oldest)
		v.re[i], v.im[i] = 0.5 * (l + r) * v.window[i], 0
	}
	for i in 0 ..< SCOPE {
		l, r := sample(a, end - SCOPE + i64(i), oldest)
		v.scope[i] = 0.5 * (l + r)
	}
	// Meters over the last 1024 frames.
	sum, top: [2]f32
	for i in 0 ..< 1024 {
		l, r := sample(a, end - 1024 + i64(i), oldest)
		sum += {l * l, r * r}
		top = {max(top[0], abs(l)), max(top[1], abs(r))}
	}
	for c in 0 ..< 2 {
		rms := to_unit(math.sqrt(sum[c] / 1024), -60)
		v.meter[c] = rms > v.meter[c] ? rms : max(rms, v.meter[c] - 1.5 * dt)
		v.meter_peak[c] = max(to_unit(top[c], -60), v.meter_peak[c] - 0.5 * dt)
	}
	fft(v)
	// A full-scale sine under a Hann window peaks at FFT_N/4.
	norm := f32(4) / FFT_N
	bass: f32
	for b in 0 ..< BANDS {
		m: f32
		for k in v.band_lo[b] ..< v.band_hi[b] do m = max(m, v.re[k] * v.re[k] + v.im[k] * v.im[k])
		x := to_unit(math.sqrt(m) * norm, -70)
		// Fast attack, slow fall.
		v.level[b] = x > v.level[b] ? 0.4 * v.level[b] + 0.6 * x : max(x, v.level[b] - 1.4 * dt)
		if v.level[b] >= v.peak[b] {
			v.peak[b], v.hold[b] = v.level[b], 0.4
		} else {
			v.hold[b] -= dt
			if v.hold[b] <= 0 do v.peak[b] = max(v.level[b], v.peak[b] - 0.5 * dt)
		}
		if b < 8 do bass += v.level[b] / 8
	}
	v.bass = bass > v.bass ? bass : max(bass, v.bass - 1.2 * dt)
	v.hue += dt * (0.015 + 0.05 * v.bass)
	v.hue -= math.floor(v.hue)
}

@(private = "file")
hsv :: proc(h, s, v, alpha: f32) -> Color {
	h6 := (h - math.floor(h)) * 6
	c := v * s
	x := c * (1 - abs(math.mod(h6, 2) - 1))
	rgb: [3]f32
	switch int(h6) {
	case 0: rgb = {c, x, 0}
	case 1: rgb = {x, c, 0}
	case 2: rgb = {0, c, x}
	case 3: rgb = {0, x, c}
	case 4: rgb = {x, 0, c}
	case: rgb = {c, 0, x}
	}
	m := v - c
	return {rgb[0] + m, rgb[1] + m, rgb[2] + m, alpha}
}

@(private = "file")
band_color :: proc(v: ^Visualizer, b: int, brightness, alpha: f32) -> Color {
	return hsv(v.hue + 0.55 + 0.5 * f32(b) / BANDS, 0.85, brightness, alpha)
}

// Level meters: green to yellow to red, with a held peak tick.
@(private = "file")
meters :: proc(v: ^Visualizer, sc: ^Screen, x, y, w, h: f32) {
	stops := [4]f32{0, 0.6, 0.85, 1}
	colors := [4]Color{{0.1, 0.85, 0.3, 0.95}, {0.6, 0.95, 0.2, 0.95}, {1, 0.85, 0.1, 0.95}, {1, 0.15, 0.1, 0.95}}
	bar := (w - 4) / 2
	for c in 0 ..< 2 {
		bx := x + f32(c) * (bar + 4)
		rect(sc, bx, y, bar, h, {1, 1, 1, 0.08}, {1, 1, 1, 0.08})
		level := v.meter[c]
		for s in 0 ..< 3 {
			lo, hi := stops[s], min(stops[s + 1], level)
			if hi <= lo do break
			t := (hi - lo) / (stops[s + 1] - lo)
			top := colors[s] + (colors[s + 1] - colors[s]) * t
			rect(sc, bx, y + h * (1 - hi), bar, h * (hi - lo), colors[s], top)
		}
		py := y + h * (1 - v.meter_peak[c])
		rect(sc, bx, py, bar, 2, {1, 1, 1, 0.9}, {1, 1, 1, 0.9})
	}
}

// A translucent spectrum panel over the bottom of the video.
visualizer_draw_panel :: proc(v: ^Visualizer, sc: ^Screen, w, h: f32) {
	ph := max(90, h * 0.24)
	y0 := h - ph
	rect(sc, 0, y0, w, ph, {0, 0, 0, 0.7}, {0, 0, 0, 0.15})
	meter_w: f32 = 28
	area := w - meter_w - 24
	slot := area / BANDS
	gap := max(1, slot * 0.18)
	pad: f32 = 8
	bars_h := ph - 2 * pad
	base := h - pad
	for b in 0 ..< BANDS {
		x := 8 + f32(b) * slot
		bh := max(2, v.level[b] * bars_h)
		rect(sc, x, base - bh, slot - gap, bh, band_color(v, b, 0.55, 0.85), band_color(v, b, 1, 0.95))
		py := base - v.peak[b] * bars_h - 3
		rect(sc, x, py, slot - gap, 2, {1, 1, 1, 0.85}, {1, 1, 1, 0.85})
	}
	meters(v, sc, w - meter_w - 8, y0 + pad, meter_w, bars_h)
	// The oscilloscope across the panel.
	mid := y0 + ph * 0.5
	for i in 0 ..< SCOPE do v.points[i] = {8 + area * f32(i) / (SCOPE - 1), mid - clamp(v.scope[i], -1, 1) * ph * 0.42}
	polyline(sc, v.points[:SCOPE], LINE_WIDTH, {1, 1, 1, 150.0 / 255})
}

// The audio-only scene: a radial spectrum around a ring that pulses with the
// bass, a circular oscilloscope inside it, and meters.
visualizer_draw_full :: proc(v: ^Visualizer, sc: ^Screen, w, h: f32) {
	glow := 0.05 + 0.12 * v.bass
	quad(sc, {0, 0}, {w, 0}, {w, h}, {0, h}, hsv(v.hue + 0.6, 0.7, 0.08 + glow, 1), hsv(v.hue + 0.8, 0.8, 0.02 + glow * 0.5, 1))
	cx, cy := w * 0.5, h * 0.47
	size := min(w, h)
	r0 := size * (0.17 + 0.05 * v.bass)
	spoke := size * 0.26
	// Two mirrored half circles of bands, low frequencies at the top.
	for side in 0 ..< 2 {
		for b in 0 ..< BANDS {
			t := (f32(b) + 0.5) / BANDS
			angle := math.PI * t * (side == 0 ? 1 : -1) - math.PI / 2
			half_width := f32(math.PI / BANDS * 0.36)
			length := max(2, v.level[b] * spoke)
			a0, a1 := angle - half_width, angle + half_width
			c0 := band_color(v, b, 0.6, 0.9)
			c1 := band_color(v, b, 1, 0.95)
			quad(sc, {cx + r0 * math.cos(a0), cy + r0 * math.sin(a0)}, {cx + r0 * math.cos(a1), cy + r0 * math.sin(a1)}, {cx + (r0 + length) * math.cos(a1), cy + (r0 + length) * math.sin(a1)}, {cx + (r0 + length) * math.cos(a0), cy + (r0 + length) * math.sin(a0)}, c0, c1)
			pr := r0 + v.peak[b] * spoke + 3
			quad(sc, {cx + pr * math.cos(a0), cy + pr * math.sin(a0)}, {cx + pr * math.cos(a1), cy + pr * math.sin(a1)}, {cx + (pr + 2) * math.cos(a1), cy + (pr + 2) * math.sin(a1)}, {cx + (pr + 2) * math.cos(a0), cy + (pr + 2) * math.sin(a0)}, {1, 1, 1, 0.8}, {1, 1, 1, 0.8})
		}
	}
	// A flat spectrum along the bottom, mirrored.
	slot := w / BANDS
	floor_y := h - 6
	for b in 0 ..< BANDS {
		bh := v.level[b] * h * 0.12
		rect(sc, f32(b) * slot + 1, floor_y - bh, slot - 2, bh, band_color(v, b, 0.4, 0.5), band_color(v, b, 0.9, 0.7))
	}
	meters(v, sc, w - 40, h * 0.2, 28, h * 0.6)
	// The circular scope.
	for i in 0 ..= SCOPE {
		k := i % SCOPE
		angle := 2 * math.PI * f32(i) / SCOPE - math.PI / 2
		r := r0 * (0.8 + 0.35 * clamp(v.scope[k], -1, 1))
		v.points[i] = {cx + r * math.cos(angle), cy + r * math.sin(angle)}
	}
	c := hsv(v.hue + 0.1, 0.4, 1, 1)
	polyline(sc, v.points[:], LINE_WIDTH, {c.r, c.g, c.b, 220.0 / 255})
}
