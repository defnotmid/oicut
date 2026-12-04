package oicut_image

import webp "webp"
import work "deps:oplat/work"
import "core:testing"

// A WebP decode on the caller's lanes: the one-lane pixels, and a stop is
// Stopped (not Invalid) from decode and decode_into, at 1, 2, 4 and 8 lanes.
@(test)
webp_on_lanes :: proc(t: ^testing.T) {
	Call :: struct {
		data:   []u8,
		pixels: []u8,
		into:   bool,
		img:    Image,
		err:    Error,
	}
	on :: proc(lanes: int, c: ^Call, stop: ^bool = nil) -> Error {
		work.run_lanes(lanes, proc(data: rawptr) {
			c := (^Call)(data)
			img: Image
			err: Error
			if c.into {
				err = decode_into(c.data, c.pixels)
			} else {
				img, err = decode(c.data)
			}
			if lane, _ := work.lane_here(); lane == 0 do c.img, c.err = img, err
		}, c, stop)
		return c.err
	}
	W, H :: 96, 200
	rgba := make([]u8, W * H * 4)
	defer delete(rgba)
	for &v, i in rgba do v = u8(i * 7 + i / (W * 4) * 3)
	pixels := make([]u8, W * H * 4)
	defer delete(pixels)
	for lossy in ([?]bool{false, true}) {
		file: []u8
		e: webp.Error
		if lossy {
			file, e = webp.encode_lossy(rgba, W, H, 80)
		} else {
			file, e = webp.encode(rgba, W, H)
		}
		if !testing.expect_value(t, e, webp.Error.None) do return
		defer delete(file)
		want: Image
		defer destroy_image(&want)
		for lanes in ([?]int{1, 2, 4, 8}) {
			c := Call{data = file}
			testing.expect_value(t, on(lanes, &c), Error.None)
			if lanes == 1 {
				want = c.img
			} else {
				testing.expect(t, string(c.img.pixels) == string(want.pixels), "the pixels differ from the one-lane pixels")
				destroy_image(&c.img)
			}
			c = {data = file, pixels = pixels, into = true}
			testing.expect_value(t, on(lanes, &c), Error.None)
			testing.expect(t, string(pixels) == string(want.pixels), "decode_into differs from decode")
			// A lossy decode converts its rows on the lanes, which a stop cuts
			// short; a lossless one has no parallel work and finishes.
			stop := true
			stopped: Error = lossy ? .Stopped : .None
			c = {data = file}
			testing.expect_value(t, on(lanes, &c, &stop), stopped)
			testing.expect(t, (c.img.pixels == nil) == lossy)
			destroy_image(&c.img)
			c = {data = file, pixels = pixels, into = true}
			testing.expect_value(t, on(lanes, &c, &stop), stopped)
			c = {data = file[:len(file) / 2]}
			testing.expect_value(t, on(lanes, &c), Error.Invalid)
		}
	}
}
