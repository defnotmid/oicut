# JPEG

Baseline and progressive JPEG (8-bit, Huffman-coded, 1, 3 or 4 components) to
RGBA8. The output is exactly what libjpeg-turbo produces at its defaults:
- its default integer IDCT (Loeffler, Ligtenberg and Moschytz, 13-bit
  constants);
- "fancy" triangle upsampling for 2x ratios, with libjpeg's alternating
  rounding, and repeated samples for other whole ratios;
- its YCbCr constants;
- its choice of colour space from JFIF, the Adobe transform and the component
  IDs.

CMYK and YCCK become RGB as Adobe files store them (inverted): R = C × K / 255,
rounded.

```odin
import jpeg "../jpeg"

img, err := jpeg.decode(data)                 // RGBA8, alpha 255; jpeg.destroy_image(&img)
ft, e := jpeg.get_features(data)              // width, height, components, progressive, adobe
err = jpeg.decode_into(data, pixels)          // into width * height * 4 bytes you own
err = jpeg.decode_components_into(data, samples, .None) // the components, width * height * ft.components bytes
```

The components (`decode_components_into`) are for a caller that applies its
own colour handling, as a PDF reader applies `/Decode` and the image's colour
space. They come interleaved at the image's size, upsampled as for RGBA: gray,
RGB or CMYK, as libjpeg-turbo gives them in `JCS_GRAYSCALE`, `JCS_RGB` and
`JCS_CMYK`. Its `transform` says whether YCbCr becomes RGB and YCCK CMYK:
`.Auto` (decode's choice, from JFIF, the Adobe marker and the component IDs),
`.None` or `.Apply` (a PDF's `/ColorTransform`). CMYK comes as stored, so
inverted where `ft.adobe >= 0` (the Adobe marker's transform; -1 without one).

## Reduced

For an image drawn smaller than it is, `reduce` decodes it at 1/2, 1/4 or
1/8 of its size (rounded up), as libjpeg-turbo's scaling factors do:
- blocks become 4x4, 2x2 or single samples through its reduced IDCTs
  (jidctred.c's arithmetic, clamped as its SIMD versions clamp);
- a subsampled component keeps a larger IDCT where its sampling allows, so
  4:2:0 chroma is decoded 8x8 at a half and not upsampled at all;
- fancy upsampling stays on above an eighth, where blocks are single samples
  and samples repeat.

```odin
reduce, w, h := jpeg.reduce_for(ft, 300, 200)  // the smallest scale at least 300 by 200
err = jpeg.decode_into(data, pixels, reduce = reduce) // w * h * 4 bytes
```

On one core a 1080p 4:2:0 file takes 77M instructions whole, 40M at a half,
29M at a quarter and 22M at an eighth; a progressive one 148M whole and 110M
at a half, its Huffman decoding being most of it. Full size costs 0.5% more
instructions for the choice of IDCT per block.

## Data layout

Samples live only as long as their rows are needed. Each component keeps a
ring of three bands, each one MCU row high: the band being converted and its
neighbours above and below, which fancy upsampling reads. For 1080p 4:2:0
that is about 140 KB instead of 3 MB of planes.

- **Single-scan images** stream: band m is decoded (Huffman, then each
  block's IDCT into the ring), then band m − 1 is converted to RGBA while
  still in cache.
- **Multi-scan images** (progressive, or one component per scan) keep every
  block's coefficients until the last scan, then make their bands by IDCT
  into the same ring and the same conversion.

The Huffman decoder reads through a 64-bit window. It takes eight bytes at a
time when none is 0xFF, and uses 9-bit lookup tables, which also resolve
small AC coefficients in one step. A scan's kind (sequential, DC or AC,
first or refining) is chosen once, so the block loop under it handles one
kind of block. The IDCT, the upsampling and the YCbCr conversion are
portable `#simd`:
- the IDCT runs eight columns, then eight rows, in 32-bit lanes, with
  dequantization folded in and a flat fill for DC-only blocks;
- upsampling and YCbCr each handle sixteen samples at a time.

## Not decoded

- **Arithmetic coding:** rare; stb_image refuses it too.
- **12-bit and lossless JPEG, and hierarchical files.**
- **A height given only by a DNL marker.**

These return `.Unsupported`.

libjpeg-turbo smooths the blocks of a progressive image whose scans stop
before refining the low AC coefficients. oicut does not, so such files
differ. Complete progressive files are identical.

A file that ends without its EOI marker decodes from the scans it has, as
libjpeg-turbo's `djpeg` does with a warning. stb_image skips its final pass in
that case, so for progressive files it returns pixels it never computed.

A sequential file may leave out its Huffman tables, as Motion-JPEG frames
(webcams' MJPEG) do: where table 0 or 1 is undefined at the first scan it is
Annex K's standard table, as in libjpeg-turbo. Any other undefined table a
scan takes, and any in a progressive file, is `.Invalid`, as libjpeg-turbo
refuses it.

## Verification

`tests/image_check.sh` fetches the pinned libjpeg-turbo, builds it into
`.work`, and runs `tests/jpeg_compare.odin` on each fixture. Every decodable
fixture is identical to libjpeg-turbo, as RGBA and as components in each
transform (`.None` and `.Apply` against libjpeg-turbo on a copy whose Adobe
marker asks the same):
- baseline 4:2:0, 4:2:2, 4:4:4, 4:4:0 and 4:1:1;
- odd sizes, restart markers, optimized tables and quality 100;
- grayscale, RGB-named components, CMYK and YCCK;
- progressive, and progressive with restarts;
- libjpeg-turbo's own test images.

Each is compared again at 1/2, 1/4 and 1/8 against libjpeg-turbo's scaling
factors, as RGBA and as components.

Against stb_image the same files are at least 58 dB PSNR. The fuzz pass
(AddressSanitizer, reduced decodes included)
covers every fixture. `odin test jpeg`:
- checks an embedded baseline file and its progressive re-encoding against
  libjpeg-turbo's output;
- checks the SIMD IDCT against a scalar version of the same arithmetic;
- decodes every truncation of both files.
- checks the components of the embedded file in each transform against its
  RGBA;
- decodes a Motion-JPEG frame with no DHT to libjpeg-turbo's pixels, and
  refuses a scan whose tables are undefined.

## Speed

1080p decode times on one core against libjpeg-turbo 3.1.2 with its SIMD
(AVX2), decoding into a reused buffer as `decode_into` does, with oicut built
for this machine (`-microarch:native`), for `x86-64-v3` (AVX2) and for any
x86-64, and against stb_image, are in [BENCHMARKS.md](../../BENCHMARKS.md)
(`bash tests/compare.sh run 'decode/(jpeg|stb)'`). Built for AVX2 only, the gap
to libjpeg-turbo is its hand-written 16-bit IDCT.
