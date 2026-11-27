# ICC

ICC colour profiles (ICC.1, versions 2 and 4) to sRGB. The package imports
no codec: a renderer or a decoder can use it alone. A profile is parsed once
into plain data. A transform is built once from it for an intent, and is
then applied to the caller's buffers. Applying it allocates nothing, uses no
callbacks or threads, and keeps no shared state, so many threads can apply
one transform to disjoint spans.

```odin
import icc "oicut/icc"

p, err := icc.parse(profile_bytes)                     // checked; .Invalid or .Unsupported on a bad one
defer icc.destroy_profile(&p)
t, terr := icc.build(&p, .Relative_Colorimetric, bpc = false)
defer icc.destroy_transform(&t)
icc.apply_8(&t, src, src_stride, dst, dst_stride, count) // gray, RGB or CMYK bytes to RGB8 or RGBA8
rgb := icc.colour(&t, {c, m, y, k})                     // one colour, f32 sRGB, exact: for paints
v := icc.pcs_to_srgb({x, y, z}, .XYZ)                   // or L*a*b*: CIE-based spaces (CalRGB, Lab)
```

## Profiles

- **Classes:** input, display, output and colour space.
- **Colour spaces:** gray, RGB and CMYK, with an XYZ or L\*a\*b\* PCS.
- **Matrix/TRC:** `rXYZ`/`gXYZ`/`bXYZ` with `rTRC`/`gTRC`/`bTRC`, or
  `kTRC`. Curves are `curv` (identity, gamma or table) or `para` (all five
  functions).
- **LUTs:** `A2B0`, `A2B1` and `A2B2` (and `B2A0`, for black points) as
  lut8, lut16, lutAtoB or lutBtoA. A lut16 with a L\*a\*b\* PCS uses
  version 2's legacy encoding.
- **Limits:** every offset, size and count is checked at parse. A CLUT has
  at most 2²² values: a hostile grid^inputs is refused.

## Intents and black points

The intent picks its A2B tag, falling back to perceptual and then
colorimetric, as Little CMS does. Absolute colorimetric scales by the media
white point. A version 2 display profile's white point is D50.

Black point compensation follows Little CMS 2.19:
- **When it applies:** always for perceptual and saturation (its built-in
  sRGB is a version 4 profile), and never for absolute colorimetric.
- **Version 4 perceptual and saturation LUTs:** the source black is the
  perceptual reference black.
- **CMYK printer profiles in relative colorimetric:** the black comes from
  a round trip through the perceptual B2A table. For version 4 that round
  trip starts from the reference black.
- **Otherwise:** the darkest colorant through the intent, with its chroma
  kept.

## Transforms

- **Matrix/TRC RGB:** Little CMS's 8-bit matrix-shaper path: input curves
  and the matrix in 1.14 fixed point, and its 16385-entry output curve,
  which is the same for every profile and so one fixed table.
- **Gray:** a 256-entry table.
- **LUT profiles:** a 16-bit grid sampled from the pipeline, 33 points for
  three inputs and 17 for four. It is interpolated with Little CMS's
  fixed-point tetrahedral interpolation, the three output channels in the
  lanes of one `#simd` vector; four inputs are interpolated linearly in
  the first, between two lookups in the same tetrahedron.
- **Single colours** (`colour`, `pcs_to_srgb`) go through the f64 pipeline
  exactly.

Building uses only Odin's own maths: its `ln` and `cbrt`, `pow` and `exp`
here (FreeBSD's msun algorithms), and `sqrt`, which IEEE rounds exactly.
core:math's `pow` and `exp` are libm's, which round differently on
different targets; with these, a transform's tables are the same bits on
every target. Applying one is integer
arithmetic only.

On one core, converting a CMYK pixel takes about 307 instructions and an
RGB one 61; building a transform takes about 170 thousand for matrix/TRC RGB
and 150 million for a CMYK LUT profile.

## Not yet

- 16-bit and float image inputs.
- RGBA16F, gray and premultiplied outputs.
- Destination profiles other than sRGB.
- Named colour, device link and abstract profiles. Parsing these returns
  `.Unsupported`.

## Verification

`tests/icc_compare.odin` compares the 8-bit results per channel with Little
CMS 2.19's. It runs every intent, with and without black point
compensation, over every gray, RGB at a step of 3 or CMYK at a step of 15.
The profiles are:
- Ghostscript's 14, including its CMYK, gray and Lab profiles;
- Blender's Rec. 2020, Rec. 709, XYZ and P3 display profiles;
- saucecontrol's 44 compact profiles (CC0), among them
  `CGATS001Compat-v2-micro.icc`, the lut-based CMYK profile odpdf uses for
  DeviceCMYK.

All 488 cases are within 1 for matrix/TRC and gray profiles, and within 2
for LUT profiles. The matrix/TRC profiles are identical to Little CMS's.

The comparison is with Little CMS's default (optimized) transform, or with
its exact one (`cmsFLAGS_NOOPTIMIZE`) where the default is the coarse one.
For a linear gray profile it samples the steep start of the sRGB curve too
sparsely: gray 2 is sRGB 21.6 exactly, which its exact transform and oicut
give as 22, and its default as 12.

The same tool's `-fuzz` mode parses every profile cut short and with bytes
changed, and builds and applies what parses, under AddressSanitizer.
`odin test icc` checks an embedded sRGB profile maps to itself, the PCS
entry's white and black, and refusals.
