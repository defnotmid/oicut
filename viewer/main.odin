// One player for everything oicut decodes: MP4/MOV (H.264, H.265, ProRes,
// AAC, FLAC, PCM), WebM/MKV (VP9 with alpha, H.264, H.265, AAC, FLAC, PCM),
// WAV, FLAC, MP3, Ogg Opus, raw Annex-B H.264/H.265 streams and ADTS AAC. Alpha shows over a checkerboard; audio plays with a visualizer.
//
//   odin build viewer -collection:deps=.. -o:speed && ./viewer.bin [--native] [--fps N] FILE
//
// It runs on oplat (window/, gpu/ and audio/), from the directory beside
// oicut that -collection:deps names: github.com/defnotmid/oplat, v0.1.24.
//
// Space pause, Left/Right seek 5 s (step a frame when paused), Home restart,
// Up/Down volume, M mute, V visualizer, I info, F fullscreen, Q/Esc quit. The
// letters are the keyboard layout's, wherever they sit.
package viewer

import media "../media"
import native "../media/native"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "deps:oplat/audio"
import win "deps:oplat/window"
import "deps:oplat/work"

SEEK_SECONDS :: 5

// Playback time from the wall clock; audio pulls it into line when present.
Clock :: struct {
	anchor: time.Tick, // wall time of playback zero
	paused: bool,
	at:     f64, // playback time while paused
}

clock_now :: proc(c: ^Clock) -> f64 {
	return c.paused ? c.at : time.duration_seconds(time.tick_since(c.anchor))
}

clock_set :: proc(c: ^Clock, t: f64) {
	c.at = t
	c.anchor = time.tick_now()
	c.anchor._nsec -= i64(t * 1e9)
}

Player :: struct {
	source:     Source,
	audio:      Audio,
	visualizer: ^Visualizer,
	clock:      Clock,
	screen:     Screen,
	frame:      Frame, // on screen
	upload:     bool, // frame is not yet in the video texture
	have_frame: bool,
	video_done: bool,
	decode_ms:  f64,
}

// The viewer is a lane program of 8: the player is lane 0, and the others
// wait for its movie reads (movie_read), which every lane makes.
main :: proc() {
	work.run_lanes(8, proc(_: rawptr) {
		if lane, _ := work.lane_here(); lane == 0 {
			run()
			over := Movie_Read{over = true}
			work.lane_broadcast(&over)
			return
		}
		for {
			read: Movie_Read
			work.lane_broadcast(&read)
			if read.over do return
			movie_frame(read)
		}
	}, nil)
}

run :: proc() {
	path: string
	preference := media.Preference.Automatic
	raw_fps := 30.0
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--native":
			preference = .Native
		case "--fps":
			if i + 1 < len(args) {
				i += 1
				raw_fps = strconv.parse_f64(args[i]) or_else 30
			}
		case "-h", "--help":
			usage()
			return
		case:
			path = args[i]
		}
	}
	if path == "" {
		usage()
		os.exit(2)
	}

	options: native.Options

	p: Player
	s := &p.source
	if !source_open(s, path, &options, preference, raw_fps) {
		fmt.eprintfln("viewer: %s: %s", path, s.error_detail)
		os.exit(1)
	}
	defer source_close(s)

	win_w, win_h: i32 = 960, 540
	if s.has_video {
		scale := min(1.0, 1500 / f64(s.width), 850 / f64(s.height))
		win_w, win_h = max(i32(f64(s.width) * scale), 320), max(i32(f64(s.height) * scale), 180)
	}
	name := path[strings.last_index_byte(path, '/') + 1:]
	window, werr := win.open({title = fmt.tprintf("oicut viewer: %s", name), app_id = "oicut.viewer", width = win_w, height = win_h, flags = {.Resizable}})
	if werr != .None {fmt.eprintln("viewer: window:", werr); os.exit(1)}
	defer win.shutdown()
	sc := &p.screen
	handles := win.native_handle(window)
	if step, err := screen_init(sc, handles.display, handles.surface, s.has_video ? s.width : 0, s.height); err != .None {
		fmt.eprintfln("viewer: gpu %s: %v %s", step, err, sc.device.missing)
		os.exit(1)
	}
	defer screen_destroy(sc)

	if s.has_audio {
		if err := audio_open(&p.audio, s.sample_rate, s.channels); err == .None {
			p.visualizer = new(Visualizer)
			visualizer_init(p.visualizer, s.sample_rate)
		} else {
			fmt.eprintln("viewer: no audio device:", err)
		}
	}
	defer if p.visualizer != nil do free(p.visualizer)
	defer audio.shutdown()
	defer audio_close(&p.audio)

	show_visualizer, show_info := true, true
	clock_set(&p.clock, 0)
	last := time.tick_now()
	events: [64]win.Event
	running := true
	for running {
		// Each frame starts once at most one before it waits to be shown. A
		// hidden window shows none: give up after two refreshes.
		screen_wait(sc, 2 / f64(max(win.refresh_hz(window), 30)))
		for &ev in win.poll(events[:]) {
			#partial switch ev.kind {
			case .Close:
				running = false
			case .Key_Down:
				t := clock_now(&p.clock)
				step := 1 / max(s.fps, 1)
				#partial switch ev.layout_key {
				case .Escape, .Q:
					running = false
				case .Space:
					set_paused(&p, !p.clock.paused)
				case .Home:
					seek(&p, 0)
				case .Left:
					seek(&p, p.clock.paused && s.has_video ? p.frame.time - step : t - SEEK_SECONDS)
				case .Right:
					if p.clock.paused && s.has_video {
						step_frame(&p)
					} else {
						seek(&p, t + SEEK_SECONDS)
					}
				case .Up:
					audio_set_gain(&p.audio, p.audio.gain + 0.1)
				case .Down:
					audio_set_gain(&p.audio, p.audio.gain - 0.1)
				case .M:
					p.audio.muted = !p.audio.muted
					audio_set_gain(&p.audio, p.audio.gain)
				case .V:
					show_visualizer = !show_visualizer
				case .I:
					show_info = !show_info
				case .F:
					win.set_fullscreen(window, !win.is_fullscreen(window))
				}
			}
		}
		now := time.tick_now()
		dt := f32(time.duration_seconds(time.tick_diff(last, now)))
		last = now

		advance(&p)
		if p.visualizer != nil do visualizer_update(p.visualizer, &p.audio, p.clock.paused ? 0 : dt)

		pw, ph := win.pixel_size(window)
		grey := f32(120) / 255
		if screen_begin(sc, pw, ph, s.alpha ? {grey, grey, grey, 1} : {0, 0, 0, 1}) {
			if p.upload {
				screen_upload_video(sc, p.frame.rgba)
				p.upload = false
			}
			w, h := sc.width, sc.height
			if s.has_video do draw_video(&p, w, h)
			if p.visualizer != nil {
				if !s.has_video do visualizer_draw_full(p.visualizer, sc, w, h)
				else if show_visualizer do visualizer_draw_panel(p.visualizer, sc, w, h)
			}
			if show_info do draw_info(&p, name, h)
		}
		screen_end(sc)
		free_all(context.temp_allocator)
	}
}

usage :: proc() {
	fmt.println("usage: viewer [--native] [--fps N] FILE")
	fmt.println("plays .mp4 .mov .m4a .webm .mkv .wav .flac .mp3 .opus .ogg, raw .264/.h264/.265/.hevc and .aac")
}

set_paused :: proc(p: ^Player, paused: bool) {
	if paused == p.clock.paused do return
	if paused {
		p.clock.at = clock_now(&p.clock)
		p.clock.paused = true
	} else {
		p.clock.paused = false
		clock_set(&p.clock, p.clock.at)
	}
	audio_set_paused(&p.audio, paused)
}

seek :: proc(p: ^Player, target: f64) {
	s := &p.source
	end := s.duration > 0 ? s.duration - 1 / max(s.fps, 1) : 0
	t := clamp(target, 0, max(end, 0))
	start := time.tick_now()
	f, ok := source_seek(s, t)
	p.decode_ms = time.duration_milliseconds(time.tick_since(start))
	p.video_done = s.has_video && !ok
	if ok {
		show(p, f)
		t = f.time
	}
	audio_reset(&p.audio, t)
	clock_set(&p.clock, t)
}

step_frame :: proc(p: ^Player) {
	start := time.tick_now()
	f, ok := source_next_frame(&p.source)
	p.decode_ms = time.duration_milliseconds(time.tick_since(start))
	if !ok do return
	show(p, f)
	clock_set(&p.clock, f.time)
	p.clock.paused = true
	if p.source.has_audio {
		// Keep audio aligned with the stepped picture.
		source_seek_audio(&p.source, f.time)
		audio_reset(&p.audio, f.time)
	}
}

show :: proc(p: ^Player, f: Frame) {
	p.frame, p.have_frame, p.upload = f, true, true
}

// Feeds audio, follows its clock, and brings video up to the playback time;
// loops when everything has ended.
advance :: proc(p: ^Player) {
	s := &p.source
	if p.clock.paused do return
	audio_pump(&p.audio, s)
	if p.audio.stream != 0 && !p.audio.ended && p.audio.fed > 0 {
		// The audio device is the master: nudge the wall clock towards it.
		d := audio_time(&p.audio) - clock_now(&p.clock)
		if abs(d) > 0.2 do clock_set(&p.clock, audio_time(&p.audio))
		else do p.clock.anchor._nsec -= i64(d * 0.05 * 1e9)
	}
	t := clock_now(&p.clock)
	if s.has_video && !p.video_done {
		frame_time := 1 / max(s.fps, 1)
		decoded := 0
		for !p.have_frame || p.frame.time + frame_time <= t {
			start := time.tick_now()
			f, ok := source_next_frame(s)
			if !ok {
				p.video_done = true
				if s.error_detail != "" do fmt.eprintln("viewer:", s.error_detail)
				break
			}
			p.decode_ms = time.duration_milliseconds(time.tick_since(start))
			p.frame, p.have_frame = f, true
			decoded += 1
			if decoded == 4 do break // behind: show what we have
		}
		if decoded > 0 do p.upload = true
	}
	video_over := !s.has_video || p.video_done
	audio_over := audio_drained(&p.audio)
	if video_over && audio_over {
		if !s.has_video && t < s.duration && p.audio.stream == 0 do return
		seek(p, 0)
	}
}

// The video frame fitted to the window; a checkerboard shows through
// transparent pixels.
draw_video :: proc(p: ^Player, w, h: f32) {
	s := &p.source
	sc := &p.screen
	if s.alpha {
		cell :: 24
		light := f32(200) / 255
		for y: f32 = 0; y < h; y += cell do for x: f32 = 0; x < w; x += cell {
			if (int(x / cell) + int(y / cell)) & 1 == 0 do fill(sc, x, y, cell, cell, {light, light, light, 1})
		}
	}
	if !p.have_frame do return
	k := min(w / f32(s.width), h / f32(s.height))
	video_quad(sc, (w - f32(s.width) * k) / 2, (h - f32(s.height) * k) / 2, f32(s.width) * k, f32(s.height) * k)
}

draw_info :: proc(p: ^Player, name: string, h: f32) {
	s := &p.source
	sc := &p.screen
	scale := max(1, f32(int(h / 600 + 0.5)))
	t := p.have_frame && !s.has_audio ? p.frame.time : clock_now(&p.clock)
	rows := make([dynamic]string, 0, 6, context.temp_allocator)
	append(&rows, name)
	if s.label != "" do append(&rows, s.label)
	if s.audio_label != "" {
		volume := p.audio.muted ? "muted" : fmt.tprintf("volume %d%%", int(p.audio.gain * 100 + 0.5))
		append(&rows, fmt.tprintf("%s  %s", s.audio_label, volume))
	}
	position := fmt.tprintf("%s / %s", clock_text(t), clock_text(s.duration))
	if s.has_video {
		count := s.frame_count > 0 ? fmt.tprintf("%d", s.frame_count) : "?"
		append(&rows, fmt.tprintf("%s  frame %d/%s  decode %.1f ms%s", position, p.frame.index + 1, count, p.decode_ms, p.clock.paused ? "  [paused]" : ""))
	} else {
		append(&rows, fmt.tprintf("%s%s", position, p.clock.paused ? "  [paused]" : ""))
	}
	append(&rows, "space pause  <- -> seek  home  up/down volume  m mute  v visualizer  i info  f fullscreen  q quit")
	box_w: f32
	for r in rows do box_w = max(box_w, text_width(r, scale))
	fill(sc, 4 * scale, 4 * scale, box_w + 12 * scale, (f32(len(rows)) * LINE_HEIGHT + 8) * scale, {0, 0, 0, f32(140) / 255})
	for r, i in rows {
		c := i == len(rows) - 1 ? f32(170) / 255 : 1
		text(sc, 10 * scale, (8 + f32(i) * LINE_HEIGHT) * scale, r, scale, {c, c, c, 1})
	}
}

clock_text :: proc(t: f64) -> string {
	ms := int(max(t, 0) * 1000 + 0.5)
	return fmt.tprintf("%d:%02d.%03d", ms / 60000, ms / 1000 % 60, ms % 1000)
}
