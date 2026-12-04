package viewer

import "core:time"
import "core:math"
import "deps:oplat/gpu"
import mu "vendor:microui"

// The viewer draws through oplat's gpu/: one pipeline of textured,
// coloured triangles in pixels. The video frame is a texture of its own,
// uploaded when a new frame is decoded; everything else samples microui's
// font atlas, whose white patch fills shapes.

DRAW_VERT :: gpu.Shader {
	spirv       = #load("shaders/draw.vert.spv"),
	spirv_entry = "main",
	msl         = #load("shaders/draw.vert.metal", string),
	msl_entry   = "oksl_main",
}

DRAW_FRAG :: gpu.Shader {
	spirv       = #load("shaders/draw.frag.spv"),
	spirv_entry = "main",
	msl         = #load("shaders/draw.frag.metal", string),
	msl_entry   = "oksl_main",
}

FRAMES_IN_FLIGHT :: 2
// Glyph rows in the atlas, and the advance from one line to the next.
LINE_HEIGHT :: 18

// shaders/draw.vert's vertex and push block (push_layout.odin checks them).
Vertex :: struct {
	pos:   [2]f32,
	uv:    [2]f32,
	color: [4]f32,
}

Draw :: struct {
	verts:  gpu.Gpu_Ptr,
	target: [2]f32,
	tex:    gpu.Texture,
	smp:    gpu.Sampler,
}

// Straight alpha, 0 to 1; premultiplied as vertices are written.
Color :: [4]f32

// A run of the frame's vertices drawn with one texture.
Batch :: struct {
	texture: gpu.Texture,
	sampler: gpu.Sampler,
	first:   u32,
	count:   u32,
}

// What one frame in flight holds until the GPU is done with it.
Frame_Slot :: struct {
	recorder: gpu.Recorder,
	done:     gpu.Timeline,
	vertices: gpu.Slab, // Cpu_Write, grown to the largest frame
	capacity: int, // vertices it holds
	staging:  gpu.Slab, // Cpu_Write: the video frame's upload
}

Screen :: struct {
	device:   gpu.Device,
	surface:  gpu.Surface,
	pipeline: gpu.Graphics_Pipeline,
	atlas:    gpu.Texture,
	video:    gpu.Texture,
	video_w:  int,
	video_h:  int,
	slots:    [FRAMES_IN_FLIGHT]Frame_Slot,
	slot:     int,
	image:    gpu.Texture, // this frame's target, 0 when none was ready
	width:    f32, // the target's size in pixels
	height:   f32,
	background: Color,
	// This frame's geometry, copied into its slot's slab at the end.
	vertices: [dynamic]Vertex,
	batches:  [dynamic]Batch,
}

WHITE_UV :: [2]f32{(125 + 1.5) / mu.DEFAULT_ATLAS_WIDTH, (68 + 1.5) / mu.DEFAULT_ATLAS_HEIGHT}

// Makes the device, a surface on the window's native handles and the
// textures, and uploads the atlas. Returns the failing step and its error.
screen_init :: proc(sc: ^Screen, display, surface: rawptr, video_w, video_h: int) -> (step: string, err: gpu.Error) {
	d := &sc.device
	if err = gpu.device_init(d, {}); err != .None do return "device", err
	if sc.surface, err = gpu.surface_create(d, {display = display, surface = surface, present = .Fifo, latency = 1}); err != .None do return "surface", err
	color := gpu.Color_State {
		format    = gpu.surface_format(d, sc.surface),
		blend     = true,
		src_color = .One,
		dst_color = .One_Minus_Src_Alpha,
		src_alpha = .One,
		dst_alpha = .One_Minus_Src_Alpha,
	}
	if sc.pipeline, err = gpu.pipeline_create(d, {vertex = DRAW_VERT, fragment = DRAW_FRAG, colors = {color, {}, {}, {}}}); err != .None do return "pipeline", err
	for &s in sc.slots do if err = gpu.recorder_init(d, &s.recorder); err != .None do return "recorder", err
	if video_w > 0 {
		sc.video_w, sc.video_h = video_w, video_h
		if sc.video, err = gpu.texture_create(d, {width = u32(video_w), height = u32(video_h), format = .RGBA8_Unorm, usage = {.Sampled}}); err != .None do return "video texture", err
		for &s in sc.slots do if s.staging, err = gpu.slab_create(d, .Cpu_Write, video_w * video_h * 4); err != .None do return "video staging", err
	}

	// The atlas as premultiplied white, its coverage in every channel.
	W, H :: mu.DEFAULT_ATLAS_WIDTH, mu.DEFAULT_ATLAS_HEIGHT
	if sc.atlas, err = gpu.texture_create(d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Sampled}}); err != .None do return "atlas texture", err
	upload: gpu.Slab
	if upload, err = gpu.slab_create(d, .Cpu_Write, W * H * 4); err != .None do return "atlas upload", err
	texels := ([^][4]u8)(raw_data(gpu.slab_cpu(d, upload)))[:W * H]
	for a, i in mu.default_atlas_alpha do texels[i] = {a, a, a, a}
	r := &sc.slots[0].recorder
	gpu.begin(r)
	// Both textures start here: the atlas's first use is the copy below, the
	// video's the first frame's upload, in a recorder submitted after this one.
	gpu.texture_init(r, sc.atlas)
	if sc.video != 0 do gpu.texture_init(r, sc.video)
	gpu.copy_buffer_to_texture(r, gpu.slab_gpu(d, upload), sc.atlas)
	gpu.barrier(r, {.Copy}, {.Fragment})
	gpu.wait(d, gpu.submit(r))
	gpu.slab_destroy(d, upload)
	return "", .None
}

screen_destroy :: proc(sc: ^Screen) {
	d := &sc.device
	for s in sc.slots do gpu.wait(d, s.done)
	for &s in sc.slots {
		gpu.recorder_destroy(&s.recorder)
		if s.vertices != 0 do gpu.slab_destroy(d, s.vertices)
		if s.staging != 0 do gpu.slab_destroy(d, s.staging)
	}
	if sc.surface != 0 do gpu.surface_destroy(d, sc.surface)
	gpu.device_destroy(d)
	delete(sc.vertices)
	delete(sc.batches)
}

// Starts a frame of width x height pixels: waits for the slot's last frame
// and takes the surface's next image. False when none is ready (a hidden or
// resizing window); the frame is then skipped, and screen_end still submits.
screen_begin :: proc(sc: ^Screen, width, height: i32, background: Color) -> bool {
	s := &sc.slots[sc.slot]
	gpu.wait(&sc.device, s.done)
	gpu.begin(&s.recorder)
	clear(&sc.vertices)
	clear(&sc.batches)
	sc.background = background
	ok: bool
	sc.image, ok = gpu.acquire(&s.recorder, sc.surface, u32(max(width, 1)), u32(max(height, 1)))
	if !ok do return false
	w, h := gpu.texture_size(&sc.device, sc.image)
	sc.width, sc.height = f32(w), f32(h)
	return true
}

// Copies a decoded frame (tight RGBA rows, premultiplied) into the video
// texture before this frame draws.
screen_upload_video :: proc(sc: ^Screen, rgba: []u8) {
	s := &sc.slots[sc.slot]
	copy(gpu.slab_cpu(&sc.device, s.staging), rgba[:sc.video_w * sc.video_h * 4])
	// The frame before may still be sampling the texture.
	gpu.barrier(&s.recorder, {.Fragment}, {.Copy})
	gpu.copy_buffer_to_texture(&s.recorder, gpu.slab_gpu(&sc.device, s.staging), sc.video)
	gpu.barrier(&s.recorder, {.Copy}, {.Fragment})
}

// Draws the frame's batches and submits it, presenting the image.
screen_end :: proc(sc: ^Screen) {
	d := &sc.device
	s := &sc.slots[sc.slot]
	defer sc.slot = (sc.slot + 1) % FRAMES_IN_FLIGHT
	if sc.image != 0 {
		if len(sc.vertices) > s.capacity {
			// The slot's last frame is done (screen_begin waited for it).
			if s.vertices != 0 do gpu.slab_destroy(d, s.vertices)
			s.capacity = max(len(sc.vertices), 2 * s.capacity, 4096)
			err: gpu.Error
			if s.vertices, err = gpu.slab_create(d, .Cpu_Write, s.capacity * size_of(Vertex)); err != .None {
				s.vertices, s.capacity = 0, 0
				clear(&sc.batches)
			}
		}
		if len(sc.batches) > 0 do copy(([^]Vertex)(raw_data(gpu.slab_cpu(d, s.vertices)))[:len(sc.vertices)], sc.vertices[:])
		pass: gpu.Pass
		pass.colors[0] = {texture = sc.image, load = .Clear, clear = premultiply(sc.background)}
		gpu.pass_begin(&s.recorder, pass)
		for b in sc.batches {
			args := Draw{gpu.slab_gpu(d, s.vertices), {sc.width, sc.height}, b.texture, b.sampler}
			gpu.draw(&s.recorder, sc.pipeline, &args, b.count, first_vertex = b.first)
		}
		gpu.pass_end(&s.recorder)
	}
	s.done = gpu.submit(&s.recorder)
	sc.image = 0
}

premultiply :: proc(c: Color) -> [4]f32 {
	return {c.r * c.a, c.g * c.a, c.b * c.a, c.a}
}

// Appends a triangle list's vertices to the batch of `texture`, starting a
// new batch when the texture changes.
@(private = "file")
emit :: proc(sc: ^Screen, texture: gpu.Texture, sampler: gpu.Sampler, verts: ..Vertex) {
	n := len(sc.batches)
	if n == 0 || sc.batches[n - 1].texture != texture || sc.batches[n - 1].sampler != sampler {
		append(&sc.batches, Batch{texture, sampler, u32(len(sc.vertices)), 0})
		n += 1
	}
	append(&sc.vertices, ..verts)
	sc.batches[n - 1].count += u32(len(verts))
}

NEAREST :: gpu.Sampler_Desc{filter = .Nearest}

// A quad with one colour on its first edge (p0, p1) and another on (p3, p2).
quad :: proc(sc: ^Screen, p0, p1, p2, p3: [2]f32, c0, c1: Color) {
	a, b := premultiply(c0), premultiply(c1)
	emit(sc, sc.atlas, gpu.sampler(NEAREST), {p0, WHITE_UV, a}, {p1, WHITE_UV, a}, {p2, WHITE_UV, b}, {p0, WHITE_UV, a}, {p2, WHITE_UV, b}, {p3, WHITE_UV, b})
}

// A rectangle shaded from `bottom` up to `top`.
rect :: proc(sc: ^Screen, x, y, w, h: f32, bottom, top: Color) {
	quad(sc, {x, y + h}, {x + w, y + h}, {x + w, y}, {x, y}, bottom, top)
}

fill :: proc(sc: ^Screen, x, y, w, h: f32, c: Color) {
	rect(sc, x, y, w, h, c, c)
}

// Joined segments through `points`, `width` pixels wide.
polyline :: proc(sc: ^Screen, points: [][2]f32, width: f32, c: Color) {
	for i in 1 ..< len(points) {
		a, b := points[i - 1], points[i]
		d := b - a
		length := math.sqrt(d.x * d.x + d.y * d.y)
		if length == 0 do continue
		n := [2]f32{-d.y, d.x} * (0.5 * width / length)
		quad(sc, a + n, b + n, b - n, a - n, c, c)
	}
}

// The video texture, scaled into the rectangle.
video_quad :: proc(sc: ^Screen, x, y, w, h: f32) {
	white := [4]f32{1, 1, 1, 1}
	p0, p1, p2, p3 := [2]f32{x, y}, [2]f32{x + w, y}, [2]f32{x + w, y + h}, [2]f32{x, y + h}
	emit(sc, sc.video, gpu.sampler({}), {p0, {0, 0}, white}, {p1, {1, 0}, white}, {p2, {1, 1}, white}, {p0, {0, 0}, white}, {p2, {1, 1}, white}, {p3, {0, 1}, white})
}

@(private = "file")
glyph :: proc(ch: rune) -> mu.Rect {
	return mu.default_atlas[mu.DEFAULT_ATLAS_FONT + min(int(ch), 127)]
}

text_width :: proc(s: string, scale: f32) -> f32 {
	w: f32
	for ch in s do w += f32(glyph(ch).w) * scale
	return w
}

// Draws `s` from (x, y), its top left, at a whole-number scale.
text :: proc(sc: ^Screen, x, y: f32, s: string, scale: f32, c: Color) {
	col := premultiply(c)
	sampler := gpu.sampler(NEAREST)
	at := x
	for ch in s {
		g := glyph(ch)
		w, h := f32(g.w) * scale, f32(g.h) * scale
		u0, v0 := f32(g.x) / mu.DEFAULT_ATLAS_WIDTH, f32(g.y) / mu.DEFAULT_ATLAS_HEIGHT
		u1, v1 := f32(g.x + g.w) / mu.DEFAULT_ATLAS_WIDTH, f32(g.y + g.h) / mu.DEFAULT_ATLAS_HEIGHT
		p0, p1, p2, p3 := [2]f32{at, y}, [2]f32{at + w, y}, [2]f32{at + w, y + h}, [2]f32{at, y + h}
		emit(sc, sc.atlas, sampler, {p0, {u0, v0}, col}, {p1, {u1, v0}, col}, {p2, {u1, v1}, col}, {p0, {u0, v0}, col}, {p2, {u1, v1}, col}, {p3, {u0, v1}, col})
		at += w
	}
}

// Waits until at most one frame is still to be shown (the surface's
// latency), or `seconds` pass: a hidden window shows none.
screen_wait :: proc(sc: ^Screen, seconds: f64) {
	gpu.surface_wait(&sc.device, sc.surface, time.Duration(seconds * f64(time.Second)))
}
