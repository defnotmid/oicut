# JBIG2

ITU-T T.88 bilevel images, as PDF's `JBIG2Decode` filter decodes them and as
standalone files hold them. Rows are `(width + 7) / 8` bytes, MSB first, with
1 for black.

```odin
import jbig2 "../jbig2"

page, err := jbig2.get_page(data, globals)       // width, height; globals: /JBIG2Globals, or nil
out := make([]u8, (page.width + 7) / 8 * page.height)
page, err = jbig2.decode_into(data, out, globals) // the first page
```

`data` is one of two things:
- a file, which starts with the JBIG2 file header (sequential or random-access);
- PDF's embedded form: segments without a header, with the global segments
  (page 0's) in their own stream.

The first page is decoded. A striped page of unknown height takes its height
from its end-of-stripe segments.

## Decoded

- Generic regions: templates 0 to 3, adaptive pixels anywhere, TPGDON, and
  MMR (through `image/ccitt`).
- Generic refinement regions: templates 0 and 1, TPGRON. The reference is an
  intermediate region, or the page itself.
- Symbol dictionaries:
  - arithmetic or Huffman coded, with standard or custom tables;
  - refinement and aggregation;
  - collective bitmaps, uncompressed or MMR;
  - coding contexts reused from an earlier dictionary.
- Text regions: arithmetic or Huffman coded, a run-coded symbol ID table,
  every reference corner, transposed, refinement of each instance.
- Pattern dictionaries and halftone regions: Gray-coded bit planes,
  arithmetic or MMR, the skip bitmap, any grid vector.
- Tables segments; page information, stripes, end of page and file.

### Not decoded

- Colour extension.
- The 12-pixel extended template.

Both return `.Unsupported`. A segment whose data is cut short is skipped, as
in jbig2dec, and the page keeps what came before it.

## Differences from jbig2dec

jbig2dec 0.20 decodes 33 of the SerenityOS test files to something other
than their picture. That is the picture SerenityOS's own decoder must
produce. Among the causes:
- it does not decode intermediate generic regions;
- for TPGRON with refinement template 1 it takes context 0x40, which sets a
  neighbour of the pixel under the one being decoded. T.88 6.3.5.6 sets only
  that pixel, which is 0x80 in this order, as 0x100 is for template 0.

oicut decodes all of those files to the picture.

## Data layout

The decoder works through a segment table. Each segment holds its result for
the segments that refer to it:
- a dictionary's symbols or patterns;
- a Huffman table;
- an intermediate region and its position.

Every bitmap and table comes from one growing arena, which is freed with the
decode. Its blocks never move, so symbols refer to each other's bitmaps
without copies. Bitmaps are packed bits. Composition works a whole
destination byte at a time, from the source bits shifted into place, with
the region's edges masked. The arithmetic decoder is the MQ coder in
`common/mq.odin`, which JPEG 2000 uses too.

Work is bounded on hostile input:
- regions and pages have at most 2²⁸ pixels;
- dictionaries and text regions have at most 2²⁴ symbols or instances;
- empty height classes and export runs have limits.

## Verification

`tests/jbig2_check.sh` fetches SerenityOS's 111 JBIG2 test files at a pinned
commit. It checks these:
- every `bitmap-*` file decodes to `bmp/bitmap.bmp`;
- T.88's example (annex H.1) decodes as jbig2dec decodes it;
- the 108 sequential files decode the same when split as PDF holds them;
- a fuzz pass, under AddressSanitizer, decodes every file cut short and with
  bits flipped.

`odin test image/jbig2` decodes the annex H stream to jbig2dec's first page.
It also decodes every truncation of that stream.
