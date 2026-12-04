package video

import work "deps:oplat/work"
import media "../media"

// What a Frame carries.
Frame_Format :: enum u8 {
	RGBA,   // converted RGBA8 in Frame.rgba (the default)
	Planar, // the decoded planes in Frame.planar, for the caller to convert (in a shader, say)
}

// A frame's decoded samples with what is needed to convert them. Rows are
// tight. Samples are bytes at 8 bits and little-endian u16 above, LSB-
// aligned (0 .. 2^bit_depth - 1; P010 would be MSB-aligned). Colour planes
// are never premultiplied. planar_to_rgba is the reader's own conversion,
// a reference for a shader.
Planar :: struct {
	planes:          [3][]u8, // Y', Cb, Cr; G, B, R when color.matrix_coeffs is 0 (identity). Cb, Cr empty for monochrome
	strides:         [3]int, // bytes
	alpha:           []u8, // luma-sized and -deep; empty without alpha
	alpha_stride:    int,
	width, height:   int,
	chroma:          media.Chroma, // subsampling of planes 1 and 2
	bit_depth:       int, // 8, 10 or 12
	storage_bits:    int, // 8 or 16
	color:           media.Color, // as resolved for conversion (see the colour notes in the README)
	chroma_location: u8, // H.273 ChromaSampleLocType: the reader does not read siting, so 0, the H.264/H.265 default
	// The colour planes are premultiplied by alpha (HEVC alpha_channel_use_idc
	// 1, as Apple writes); otherwise colour is straight.
	alpha_premultiplied: bool,
}

// The reader's conversion of a planar frame to RGBA8 (width x height x 4
// bytes), including tone mapping for HDR. On `pool` it runs in bands. `dst`
// must not overlap the planes. stopped: a stop (oplat:work) left `dst` part
// converted.
planar_to_rgba :: proc(p: Planar, #no_alias dst: []u8, premultiplied := false, pool: ^work.Pool = nil) -> (stopped: bool) {
	job := Convert_Job {
		frame = {
			width = p.width,
			height = p.height,
			bit_depth = p.bit_depth,
			storage_bits = p.storage_bits,
			chroma = p.chroma,
			planes = {{p.planes[0], p.strides[0]}, {p.planes[1], p.strides[1]}, {p.planes[2], p.strides[2]}},
		},
		dst = dst,
	}
	set_alpha(&job, {p.alpha, p.alpha_stride, premultiplied}, p.alpha_premultiplied)
	cache: Conversion_Cache
	defer free(cache.tone)
	prepare_conversion(&cache, &job, p.color)
	return run_bands(&job, pool)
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

@(private)
run_bands :: proc(job: ^Convert_Job, pool: ^work.Pool) -> (stopped: bool) {
	bands := (job.frame.height + CONVERT_BAND - 1) / CONVERT_BAND
	if pool != nil && bands > 1 do return work.run(pool, bands, convert_bands, job)
	convert_bands(job, 0, bands)
	return false
}

// A picture received into data (media's tight layout: the planes one after
// another, then alpha) as a Planar. Alpha only when the track has it.
@(private)
planar_view :: proc(f: media.Decoded_Video, color: media.Color, alpha: bool, data: []u8) -> (p: Planar) {
	p = {
		width        = f.width,
		height       = f.height,
		chroma       = f.chroma,
		bit_depth    = f.bit_depth,
		storage_bits = f.storage_bits,
		color        = color,
	}
	_, sy := media.chroma_subsampling(f.chroma)
	for i in 0 ..< (f.chroma == .Monochrome ? 1 : 3) {
		rows := i == 0 ? f.height : (f.height + sy - 1) / sy
		p.planes[i], p.strides[i] = data[f.offsets[i]:][:f.strides[i] * rows], f.strides[i]
	}
	if alpha && f.alpha_stride != 0 {
		p.alpha, p.alpha_stride = data[f.alpha_offset:][:f.alpha_stride * f.height], f.alpha_stride
		p.alpha_premultiplied = f.alpha_premultiplied
	}
	return
}
