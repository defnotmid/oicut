# JPEG 2000

JPEG 2000 Part 1 (ITU-T T.800) codestreams and JP2 files, decoded to samples
as PDF's `JPXDecode` filter needs them: every component at the image's size,
in its own precision. OpenJPEG 2.5 is the reference. Every conformance
stream and file oicut decodes is identical to it, including those coded
with the irreversible 9/7 wavelet.

```odin
import jpx "../jpx"

info, err := jpx.get_info(data)                          // size, components, precisions, colour space (JP2)
samples := make([]u16, info.width * info.height * info.components)
err = jpx.decode_into(data, samples)                     // interleaved, rows top-down

// For an image drawn at 300 by 200 pixels: the smallest resolution at least
// that size, in 8-bit samples.
reduce, width, height := jpx.reduce_for(info, 300, 200)
pixels := make([]u8, width * height * info.components)
err = jpx.decode_into(data, pixels, reduce)
```

## The output

- **Precision:** in u16, each sample is in its component's precision (1 to
  16 bits); in u8, it is scaled to 0 to 255, rounded.
- **Reduced resolution:** `reduce` halvings decode the image at its
  resolution that many levels down, as OpenJPEG's reduce does, and skip the
  code blocks above it. `reduce_for` picks the most halvings that keep the
  image at least a target size, up to `Info.levels`.
- **Signed components** are offset by half their range, so they come out
  unsigned.
- **Subsampled components** are upsampled to the image's size by repeating
  samples. `Info.x0`, `y0` and `subsampling` say where each component sample
  lies.
- **A JP2 palette** (`pclr`, `cmap`) is applied.
- **Channel definitions** (`cdef`) put the colour channels in their colours'
  order, as OpenJPEG does. `Info.alpha` is the opacity channel.
- **No colour conversion:** sYCC, and any ICC profile, are reported in
  `Info.colour` and `Info.icc`, not applied. A PDF reader handles colour
  itself, and `icc/` can convert.

## Decoded

- Every code-block style: bypass, reset, terminate all, vertically causal,
  predictable termination, segmentation symbols.
- Every progression order, and progression order changes (POC).
- Precincts, layers, tiles and tile-parts.
- Packed packet headers (PPM, PPT), in their segments' index order.
- SOP and EPH markers.
- Region of interest by maxshift (RGN).
- Quantization: none, derived and expounded.
- Reversible 5/3 and irreversible 9/7 wavelets, and the inverse RCT and ICT.

### Not decoded

- More than 16 components (conformance stream p0_13 has 257).
- Precisions past 16 bits.
- HTJ2K (Part 15: the CAP marker or a high-throughput code-block style).
- Part 2 extensions.

These return `.Unsupported`.

## OpenJPEG's arithmetic

The irreversible path follows OpenJPEG step by step, in f32:
- **Coefficients:** tier 1 keeps twice the magnitude, with a half bit below
  the last decoded one. They are halved for 5/3, or multiplied by half the
  step size for 9/7.
- **Step sizes:** for 9/7 the step size leaves out the sub-band gain.
- **Lifting:** the low-pass samples are scaled by K = 1.230174105 and the
  high-pass ones by 1.625732422. OpenJPEG labels that constant
  `BUG_WEIRD_TWO_INVK`; the step sizes compensate for it. Then come the four
  lifting steps, each `w + (left + right) * c`.
- **Colour and rounding:** OpenJPEG's ICT constants, then rounding half to
  even (`lrintf`).

## Data layout

A tile's parts are copied once into one buffer, sized first; so are its
packed headers. Its components, resolutions, bands, precincts, code blocks
and tag-tree nodes are flat tables referred to by index, counted from the
parameters before they are filled.

Packets are read in their progression order, each one once. Each packet
header appends its code blocks' passes to their segments, as linked
`(offset, length)` pieces of the tile's buffer. Each code block is then
decoded on the MQ coder (`common/mq.odin`, shared with JBIG2) into its band
of the component's coefficients.

Tier 1 keeps one flags word for each column of a four-row stripe. It holds
the significance of the 3 by 6 window around the column, and each row's
sign, refinement and visit, so a context is one lookup in a fixed table on
the word shifted by the row. A column with nothing left to code costs one
test, and a sample that becomes significant updates at most five words.
Each pass keeps the coder's registers in locals, runs the full stripes'
four rows as steps with the row a constant, and the short last stripe
apart. The MQ coder's state table gives Qe and both next contexts in one
load.

The wavelet transform is undone level by level, rows then columns, eight
lines at a time in the lanes of `#simd` vectors; rows load as eight-by-eight
tiles, transposed. A tile's scratch comes from one arena, freed after the
tile. The samples are written channel by channel and row by row.

On one core, decoding takes 0.82 to 1.00 times OpenJPEG's instructions:
5.02G against 5.04G for conformance stream p0_07 (2048 by 2048, three 12-bit
components, 5/3), and 2.91G against 3.18G for zoo1.jp2 (3906 by 2602, 9/7).
Reduced, p0_07 takes 1.65G at half its size, 0.54G at a quarter and 0.19G
at an eighth; u8 output costs as much as u16 at 8 bits, and 2% more at 12.

## Verification

`tests/jpx_check.sh` links the system's libopenjp2. It uses the library
directly, so as to avoid `opj_decompress`'s colour conversions: that tool
guesses sYCC for subsampled components, and applies ICC profiles. It
compares every component sample on two sets:
- **The conformance set:** ISO/IEC 15444-4's codestreams and JP2 files, as
  in OpenJPEG's test data (profiles 0 and 1, and the a1 to g4 streams).
- **Streams coded by `opj_compress`:**
  - every code-block style, alone and all together, with 5/3 and 9/7;
  - every progression order, with precincts and with tiles and tile-parts;
  - levels from 1 to 6, and code blocks from 4x64 to 64x4;
  - SOP and EPH, ROI, POC, image and tile offsets, no MCT;
  - 16-bit gray, lossless and 9/7, and JP2 files.

Each is compared at full size and at every halving OpenJPEG decodes, and
its u8 output is checked to be its u16 output scaled. (OpenJPEG refuses a
halving that leaves a tile empty: four, on p1_05 and p1_06.)

The gate also runs a fuzz pass, under AddressSanitizer, over every file cut
short and with bits flipped. `odin test image/jpx` decodes an embedded
lossless stream to its picture, and every truncation of it.
