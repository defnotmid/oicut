# CCITT fax

ITU-T T.4 Group 3 (one-dimensional, and two-dimensional with rows of either
kind) and T.6 Group 4, to 1-bit rows, as PDF's `CCITTFaxDecode` filter
decodes them. `Params` holds the filter's parameters under their PDF names,
and `DEFAULT_PARAMS` has PDF's defaults.

```odin
import ccitt "../ccitt"

p := ccitt.DEFAULT_PARAMS
p.k, p.columns = -1, width                     // Group 4
out := make([]u8, height * ccitt.row_bytes(p)) // yours
rows, err := ccitt.decode_into(data, p, out)   // rows decoded; on an error, the rows before it
```

Each row is `columns` bits, MSB first, padded to a byte with white bits. As
in PDF, 0 is black unless `black_is_1`. Decoding stops at the end of the
data: EOFB in Group 4, RTC in Group 3, or the data itself, or, without
`end_of_block`, at `rows`. It also stops when `out` is full, so a picture's
height bounds it.

## Scaled down, in grey

For an image drawn smaller than it is, `decode_grey_into` decodes it
straight to the drawn size in grey bytes. Each byte is the exact area mean
of the 1-bit samples under it (after `black_is_1`, as the rows are), scaled
to 255: the box filter a renderer would run on the full rows, without them.
In units where sample i spans `[i * width, (i + 1) * width)` and output
column j spans `[j * columns, (j + 1) * columns)`, and rows likewise, every
weight is a whole number. So the sums are exact, and a byte is
`u8(f64(255 * ones) * (1 / f64(columns * rows)) + 0.5)`. Each row is summed
from its black runs, never as bits. Rows the data does not reach are white.

```odin
grey := make([]u8, w * h)                           // at most columns by rows
decoded, err := ccitt.decode_grey_into(data, p, rows, grey, w, h) // rows: the image's height
```

## The parameters, as Ghostscript reads them

- **EOLs are accepted in every mode.** With `end_of_line`, an EOL's fill bits
  come before it, so that it ends on a byte boundary. The decoder looks for
  the EOL before aligning: a row can end inside the EOL's zeros. Without
  `end_of_line`, it aligns first. There the fill and the next row's first
  zeros can together look like an EOL.
- **Mixed Group 3 (`k > 0`):** a tag bit follows each EOL. Without EOLs there
  are no tags, and the rows follow K: one one-dimensional row, then K − 1
  two-dimensional ones. That is how Ghostscript's `CCITTFaxEncode` writes
  them and its `CCITTFaxDecode` reads them. xpdf, poppler and pdf.js read a
  tag bit after every row, so they decode such a stream differently.

## Not decoded

- **Uncompressed mode (the T.4 extension):** returns `.Unsupported`.
- **`DamagedRowsBeforeError`:** a damaged row is an error, and the rows
  before it are kept.

## Data layout

A row is its changing elements: the columns where the colour changes,
starting white. A one-dimensional row is decoded as runs, alternately white
and black, each one or more makeup codes and then a terminating code. A
two-dimensional row is decoded as modes against the row above:
- pass, to the reference row's next-but-one change;
- horizontal, two runs;
- vertical, a change within three columns of the reference row's.

Codes are found with one table lookup on the next 13 bits (runs) or 7 bits
(modes). Each row's changes are then written as bytes: the white fill, then
each black run's whole bytes and its two partial ones. The row's changes
then become the next row's reference.

## Verification

`tests/ccitt_check.sh` checks against two other implementations:
- **Ghostscript:** its `CCITTFaxEncode` codes the test pictures with every
  combination of PDF's parameters: K −1, 0 and 4, and `EndOfLine`,
  `EncodedByteAlign`, `EndOfBlock` and `BlackIs1` each off and on. That is
  384 streams, and oicut decodes each one to its picture. The pictures are:
  - text;
  - noise;
  - runs of every length in both colours (every terminating, makeup and
    extended code, and runs past 2560);
  - edges moving −3 to 3 columns a row (every vertical mode);
  - 13- and 1-column pictures;
  - white and black pages.
  
  Ghostscript's own `CCITTFaxDecode` decodes 4 of the 384 to something other
  than the picture: the black page, with K 0, byte alignment and no
  `EndOfBlock`, loses a row.
- **libtiff:** TIFF Group 4, and Group 3 one- and two-dimensional with and
  without fill bits: 40 strips, each decoded as libtiff decodes it.
- **Grey:** every one of the 424 streams at five sizes, from whole down to
  one byte, against an area-mean box filter of its rows (each sample's
  overlap with each output pixel, as odpdf filters them).
- **Fuzz:** every stream cut short and with bits flipped, in bits and grey, under
  AddressSanitizer.

`odin test image/ccitt` decodes an embedded Group 4 stream and a mixed
Group 3 stream (EOLs, alignment, RTC) to their picture. It also refuses a
flood of zero-length runs, which would add more changes than a row has
columns, and checks grey decoding at nine sizes against a direct sum over
every sample.
