// oicut half of tests/compare.sh's decode cases: one track of a file, demuxed once
// by video.Reader's containers into resident packets, then decoded by the
// native provider through media, a fresh session per round. Decode and drain
// are timed (opening the session is not), median of seven after a warmup.
// Frames and PCM are received into warm buffers and counted. An image is a WebP file
// decoded whole to RGBA, its bytes resident. THREADS=n gives the native
// provider n lanes (the caller and n - 1 threads).
//   [THREADS=n] decode_benchmark FILE video|audio|image
package decode_benchmark

import benchmark_support "support"
import flac "../audio/flac"
import media "../media"
import native "../media/native"
import video "../video"
import mp3 "../audio/mp3"
import mp4 "../container/mp4"
import ogg "../container/ogg"
import webm "../container/webm"
import webp "../image/webp"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:time"

ROUNDS :: 8 // the first is a warmup

fail :: proc(what: string, args: ..any) -> ! {
	fmt.eprint("decode benchmark: ")
	fmt.eprintfln(what, ..args)
	os.exit(1)
}

Count :: struct {
	units: i64,
	frame: [dynamic]u8,
	pcm:   [dynamic]f32,
}

// Receives everything ready, counting frames or samples per channel.
receive_all :: proc(session: ^media.Session, c: ^Count) {
	for {
		ready: bool
		e: media.Error
		if media.is_audio(session.config.codec) {
			f: media.Decoded_Audio
			f, ready, e = media.receive_audio(session, &c.pcm)
			if ready do c.units += i64(f.samples_per_channel)
		} else {
			_, ready, e = media.receive_video(session, &c.frame)
			if ready do c.units += 1
		}
		if e != .None do fail("receive: %v %s", e, session.error_detail)
		if !ready do return
	}
}

// One round's sends, every lane (the decoders' parallel work is made by all):
// lane 0 has the results and receives the output.
Round :: struct {
	session: ^media.Session,
	setup:   [][]u8,
	packets: []media.Packet,
	framing: media.Framing,
	count:   ^Count,
}

decode_round :: proc(c: ^Round) {
	lane0 := benchmark_support.lane0()
	for nal in c.setup {
		e := media.decode(c.session, {data = nal, framing = c.framing})
		if lane0 && e != .None do fail("parameter set: %v", e)
	}
	for p in c.packets {
		e := media.decode(c.session, p)
		if !lane0 do continue
		if e != .None do fail("decode: %v %s", e, c.session.error_detail)
		receive_all(c.session, c.count)
	}
	e := media.drain(c.session)
	if !lane0 do return
	if e != .None do fail("drain: %v", e)
	receive_all(c.session, c.count)
}

main :: proc() {
	threads, _ := strconv.parse_int(os.get_env("THREADS", context.temp_allocator))
	if benchmark_support.on_lanes(threads, main) do return
	if len(os.args) != 3 || os.args[2] != "video" && os.args[2] != "audio" && os.args[2] != "image" {
		fmt.eprintln("usage: decode_benchmark FILE video|audio|image")
		os.exit(2)
	}
	if os.args[2] == "image" {
		image(os.args[1])
		return
	}
	is_video := os.args[2] == "video"
	r: video.Reader
	if e := video.open_reader(&r, os.args[1], {preference = .Native}); e != .None do fail("open: %v %s", e, r.error_detail)
	config: media.Config
	setup: [dynamic][]u8 // parameter sets, fed first each round
	packets: [dynamic]media.Packet
	if is_video {
		config = video_track(&r, &setup, &packets)
	} else {
		config = audio_track(&r, &packets)
	}
	options: native.Options
	providers := [1]media.Provider{native.provider(&options)}
	count: Count
	times: [ROUNDS - 1]f64
	units: i64
	for round in 0 ..< ROUNDS {
		session: media.Session
		if e := media.open(&session, config, providers[:]); e != .None do fail("session: %v %s", e, session.error_detail)
		count.units = 0
		start := time.tick_now()
		round_on_lanes := Round{&session, setup[:], packets[:], config.codec == .AV1 ? .Frame : .NAL, &count}
		benchmark_support.every_lane(&round_on_lanes, decode_round)
		ms := time.duration_milliseconds(time.tick_since(start))
		media.close(&session)
		if round > 0 do times[round - 1] = ms
		if round > 0 && count.units != units do fail("rounds disagree: %d then %d", units, count.units)
		units = count.units
	}
	slice.sort(times[:])
	fmt.printfln("oicut decode: codec=%v %s=%d packets=%d codec_ms=%.3f min_ms=%.3f max_ms=%.3f",
		config.codec, is_video ? "frames" : "samples", units, len(packets), times[3], times[0], times[6])
}

image :: proc(path: string) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do fail("cannot read %s", path)
	Rounds :: struct {
		data:          []u8,
		times:         [ROUNDS - 1]f64,
		width, height: int,
	}
	rounds := Rounds{data = data}
	// Every lane decodes each round; lane 0 has the image and times it.
	benchmark_support.every_lane(&rounds, proc(c: ^Rounds) {
		lane0 := benchmark_support.lane0()
		for round in 0 ..< ROUNDS {
			start := time.tick_now()
			img, e := webp.decode(c.data)
			if !lane0 do continue
			ms := time.duration_milliseconds(time.tick_since(start))
			if e != .None do fail("webp: %v", e)
			c.width, c.height = img.width, img.height
			webp.destroy_image(&img)
			if round > 0 do c.times[round - 1] = ms
		}
	})
	times, width, height := rounds.times, rounds.width, rounds.height
	slice.sort(times[:])
	fmt.printfln("oicut decode: codec=WebP pixels=%d codec_ms=%.3f min_ms=%.3f max_ms=%.3f", width * height, times[3], times[0], times[6])
}

video_track :: proc(r: ^video.Reader, setup: ^[dynamic][]u8, packets: ^[dynamic]media.Packet) -> media.Config {
	if r.video_index < 0 do fail("no video track")
	codec: media.Codec
	switch r.video.codec {
	case .H264: codec = .H264
	case .H265: codec = .H265
	case .ProRes: codec = .ProRes
	case .VP9: codec = .VP9
	case .AV1: codec = .AV1
	}
	config := media.default_config(codec, .Decode)
	config.preference = .Native
	config.width, config.height = r.video.width, r.video.height
	config.bit_depth = r.bit_depth
	config.chroma = r.video.chroma
	config.no_reordering = codec == .ProRes || codec == .VP9 || codec == .AV1
	nal := codec == .H264 || codec == .H265
	if nal || codec == .AV1 do for p in r.parameter_sets do append(setup, slice.clone(p))
	for i in 0 ..< len(r.index.pts) {
		data, alpha: []u8
		if r.audio.container == .WebM {
			p, e := webm.read_sample(&r.audio.webm, r.video_index, i)
			if e != .None do fail("video sample %d: %v", i, e)
			data, alpha = p.data, p.additional
		} else {
			p, e := mp4.read_sample(&r.audio.demux, r.video_index, i)
			if e != .None do fail("video sample %d: %v", i, e)
			data = p.data
		}
		if nal {
			append(packets, media.Packet{data = slice.clone(data), framing = .Length_Prefixed, nal_length_size = r.nal_length_size})
		} else {
			append(packets, media.Packet{data = slice.clone(data), framing = .Frame, alpha = alpha != nil ? slice.clone(alpha) : nil})
		}
	}
	return config
}

audio_track :: proc(r: ^video.Reader, packets: ^[dynamic]media.Packet) -> media.Config {
	codec: media.Codec
	#partial switch r.audio.codec {
	case .AAC: codec = .AAC
	case .FLAC: codec = .FLAC
	case .MP3: codec = .MP3
	case .Opus: codec = .Opus
	case .ALAC: codec = .ALAC
	case: fail("no coded audio track (%v)", r.audio.codec)
	}
	config := media.default_config(codec, .Decode)
	config.sample_rate, config.channels = r.audio.sample_rate, r.audio.channels
	config.extradata = r.audio.config
	framing: media.Framing = codec == .AAC ? .Raw_AAC : .Frame
	add :: proc(packets: ^[dynamic]media.Packet, data: []u8, framing: media.Framing) {
		append(packets, media.Packet{data = slice.clone(data), framing = framing})
	}
	switch r.audio.container {
	case .FLAC:
		if e := flac.seek(&r.audio.flac_file, 0); e != .None do fail("flac seek: %v", e)
		for {
			p, e := flac.read_frame(&r.audio.flac_file)
			if e == .End_Of_Stream do break
			if e != .None do fail("flac frame: %v", e)
			add(packets, p.data, framing)
		}
	case .MP3:
		for i in 0 ..< len(r.audio.mp3_file.frames) {
			data, e := mp3.read_frame(&r.audio.mp3_file, i)
			if e != .None do fail("mp3 frame %d: %v", i, e)
			add(packets, data, framing)
		}
	case .Ogg:
		for i in 2 ..< len(r.audio.ogg_file.packets) { 	// after OpusHead and OpusTags
			data, e := ogg.read_packet(&r.audio.ogg_file, i)
			if e != .None do fail("ogg packet %d: %v", i, e)
			add(packets, data, framing)
		}
	case .WebM:
		for i in 0 ..< len(r.audio.webm.tracks[r.audio.track].samples) {
			p, e := webm.read_sample(&r.audio.webm, r.audio.track, i)
			if e != .None do fail("audio sample %d: %v", i, e)
			add(packets, p.data, framing)
		}
	case .MP4:
		for i in 0 ..< len(r.audio.demux.tracks[r.audio.track].samples) {
			p, e := mp4.read_sample(&r.audio.demux, r.audio.track, i)
			if e != .None do fail("audio sample %d: %v", i, e)
			add(packets, p.data, framing)
		}
	case .WAV:
		fail("WAV is PCM, not decoded")
	}
	return config
}
