package video

import "base:intrinsics"
import work "deps:oplat/work"
import media "../media"

// A frame's decoded planar samples in the caller's destination buffer, with
// what is needed to convert or upload them. Rows are tight. Samples are
// bytes at 8 bits and little-endian u16 above, LSB-aligned (0 ..
// 2^bit_depth - 1; P010 would be MSB-aligned). Colour planes are never
// premultiplied unless alpha_premultiplied is set. planar_to_rgba is the
// reader's own conversion, a reference for a shader.
Planar :: struct {
	offsets, strides:           [3]int, // Y', Cb, Cr (or G, B, R when color.matrix_coeffs == 0); Cb, Cr strides 0 for monochrome
	alpha_offset, alpha_stride: int, // luma-sized and -deep; stride 0 without alpha
	size:                       int, // total bytes required in the destination
	width, height:              int,
	chroma:                     media.Chroma, // subsampling of planes 1 and 2
	bit_depth:                  int, // 8, 10 or 12
	storage_bits:               int, // 8 or 16
	color:                      media.Color, // as resolved for conversion (see the colour notes in the README)
	chroma_location:            u8, // H.273 ChromaSampleLocType: the reader does not read siting, so 0, the H.264/H.265 default
	// The colour planes are premultiplied by alpha (HEVC alpha_channel_use_idc
	// 1, as Apple writes); otherwise colour is straight.
	alpha_premultiplied:        bool,
	pts:                        i64, // Video_Info.timescale ticks; the frame shows from pts until the next frame
	time:                       f64, // seconds
	index:                      int, // presentation-order frame number
}

// The reader's conversion of a planar frame in `src` to RGBA8 (width x
// height x 4 bytes) in `dst`, including tone mapping for HDR. It runs in
// bands on the caller's lanes. `dst` must not overlap `src`. stopped: a stop (oplat:work)
// left `dst` part converted.
planar_to_rgba :: proc(p: Planar, src: []u8, #no_alias dst: []u8, premultiplied := false) -> (stopped: bool) {
	lane, _ := work.lane_here()
	job: Convert_Job
	cache: Conversion_Cache
	if lane == 0 {
		job = {
			frame = {
				width        = p.width,
				height       = p.height,
				bit_depth    = p.bit_depth,
				storage_bits = p.storage_bits,
				chroma       = p.chroma,
			},
			dst = dst,
		}
		for i in 0 ..< (p.chroma == .Monochrome ? 1 : 3) {
			job.frame.planes[i] = {src[p.offsets[i]:], p.strides[i]}
		}
		alpha := Alpha_Plane {
			data        = p.alpha_stride != 0 ? src[p.alpha_offset:] : nil,
			stride      = p.alpha_stride,
			premultiply = premultiplied,
		}
		set_alpha(&job, alpha, p.alpha_premultiplied)
		prepare_conversion(&cache, &job, p.color)
	}
	stopped = run_bands(lane == 0 ? &job : nil)
	if lane == 0 do free(cache.tone)
	return
}

// Coefficients or a tone map, rebuilt when the colour or depth changes.
@(private)
Conversion_Cache :: struct {
	coefficients: Yuv_To_Rgb,
	key:          Conversion_Key,
	tone:         ^Tone_Map,
	tone_key:     Conversion_Key,
}

@(private)
Conversion_Key :: struct {
	matrix_coeffs: u8,
	full_range:    bool,
	bit_depth:     int,
	transfer:      u8,
	primaries:     u8,
}

// Chooses the job's conversion for `color`: G, B, R planes (matrix 0 at
// 4:4:4), the HDR/wide-gamut path, or the integer SDR matrix.
@(private)
prepare_conversion :: proc(c: ^Conversion_Cache, job: ^Convert_Job, color: media.Color) {
	f := &job.frame
	job.gbr = color.matrix_coeffs == 0 && f.chroma == .YUV444
	if job.gbr do return
	key := Conversion_Key{color.matrix_coeffs, color.full_range, f.bit_depth, color.transfer, color.primaries}
	if needs_tone_map(color) {
		if c.tone == nil do c.tone = new(Tone_Map)
		if key != c.tone_key {
			init_tone_map(c.tone, color, f.bit_depth)
			c.tone_key = key
		}
		job.tone = c.tone
		return
	}
	if key != c.key {
		m: Matrix = .BT709
		switch color.matrix_coeffs {
		case 5, 6:
			m = .BT601
		case 9, 10:
			m = .BT2020
		}
		c.coefficients = yuv_to_rgb_coefficients(m, color.full_range, f.bit_depth)
		c.key = key
	}
	job.coefficients = &c.coefficients
}

// Every lane claims bands of the job lane 0 has, which is none if it passes
// nil; what the other lanes pass is not read. stopped is for lane 0.
@(private)
run_bands :: proc(job: ^Convert_Job) -> (stopped: bool) {
	job := job
	if job != nil do set_bands(job)
	work.lane_broadcast(&job)
	return convert_bands(job)
}

// Lane 0: the job's bands, before the lanes have it.
@(private)
set_bands :: proc(job: ^Convert_Job) {
	job.bands = (job.frame.height + CONVERT_BAND - 1) / CONVERT_BAND
	job.next = 0
}

// A lane's share of a job every lane has, and the sync point after it; none
// for a nil job. stopped is for lane 0.
@(private)
convert_bands :: proc(job: ^Convert_Job) -> (stopped: bool) {
	if job == nil do return false
	for !work.stopped() {
		band := intrinsics.atomic_add_explicit(&job.next, 1, .Relaxed)
		if band >= job.bands do break
		convert_band(job, band)
	}
	work.lane_sync()
	return work.stopped()
}
