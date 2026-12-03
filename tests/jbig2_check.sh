#!/usr/bin/env bash
# JBIG2 (image/jbig2) against SerenityOS's test files and jbig2dec:
# - every bitmap-*.jbig2 of SerenityOS's suite (generic regions in each
#   template, with TPGDON, custom adaptive pixels and MMR; refinement;
#   symbol dictionaries and text regions, arithmetic and Huffman, standard
#   and custom tables, every corner and transposed; halftones; stripes;
#   globals; random access) must decode to its one picture, bmp/bitmap.bmp,
#   as SerenityOS's own test requires; where jbig2dec does not, that is
#   reported;
# - T.88's example data stream (annex H.1) must decode as jbig2dec does;
# - the sequential files, split as PDF holds them (page 0's segments as
#   /JBIG2Globals, the rest without the file header), must decode the same;
# - a fuzz pass (AddressSanitizer) over every file cut short and with bits
#   flipped.
# Development only: the files are fetched at a pinned SerenityOS commit (BSD
# 2-clause) and never committed; jbig2dec and ImageMagick are oracles.
#   bash tests/jbig2_check.sh [work-dir]
set -euo pipefail
cd "$(dirname "$0")/.."
work=${1:-.work/jbig2-check}
fx=.work/jbig2-fixtures/serenity
commit=835d22663febc14427577fc91468c1e4c1fcc914
inputs=Tests/LibGfx/test-inputs
mkdir -p "$work/cases/ref"
fail=0

if [ ! -f "$fx/$inputs/bmp/bitmap.bmp" ]; then
	rm -rf "${fx:?}"
	git init -q "$fx"
	git -C "$fx" remote add origin https://github.com/SerenityOS/serenity.git
	git -C "$fx" sparse-checkout set --no-cone "/$inputs/jbig2/" "/$inputs/bmp/bitmap.bmp"
	git -C "$fx" fetch -q --depth 1 --filter=blob:none origin "$commit"
	git -C "$fx" checkout -q FETCH_HEAD
fi

timeout 300 odin test image/jbig2 -collection:deps="${OICUT_DEPS:-..}" -out:"$work/jbig2_test" > "$work/test.log" 2>&1 || { cat "$work/test.log"; fail=1; }
odin build tests/jbig2_compare.odin -collection:deps="${OICUT_DEPS:-..}" -file -o:speed -out:"$work/jbig2_compare"

# The references: the one picture for bitmap-*, jbig2dec for annex H.
magick "$fx/$inputs/bmp/bitmap.bmp" -threshold 50% -monochrome pbm:"$work/truth.pbm"
jbig2dec_wrong=0
for f in "$fx/$inputs"/jbig2/*.jbig2; do
	name=$(basename "$f" .jbig2)
	ln -sf "$PWD/$f" "$work/cases/$name.jbig2"
	jbig2dec -q -t pbm -o "$work/cases/$name.jbig2dec.pbm" "$f" > /dev/null 2>&1 || true
	if [[ $name == bitmap* ]]; then
		cp "$work/truth.pbm" "$work/cases/ref/$name.pbm"
		cmp -s "$work/cases/$name.jbig2dec.pbm" "$work/truth.pbm" || jbig2dec_wrong=$((jbig2dec_wrong + 1))
	else
		cp "$work/cases/$name.jbig2dec.pbm" "$work/cases/ref/$name.pbm"
	fi
done

echo "== against the picture (and annex H against jbig2dec)"
"$work/jbig2_compare" "$work"/cases/*.jbig2 > "$work/files.log" || fail=1
grep FAIL "$work/files.log" || true
tail -1 "$work/files.log"
echo "  jbig2dec does not decode $jbig2dec_wrong of the bitmap files to the picture"

echo "== as PDF holds them (globals, no file header)"
"$work/jbig2_compare" -embedded "$work"/cases/*.jbig2 > "$work/embedded.log" || fail=1
grep FAIL "$work/embedded.log" || true
tail -1 "$work/embedded.log"

echo "== fuzz"
odin build tests/jbig2_compare.odin -collection:deps="${OICUT_DEPS:-..}" -file -o:speed -sanitize:address -out:"$work/jbig2_fuzz"
# The tool keeps its buffers to the end; leaks in the decoder show in odin test.
ASAN_OPTIONS=detect_leaks=0 "$work/jbig2_fuzz" -fuzz "$work"/cases/*.jbig2 || fail=1

[ $fail = 0 ] && echo "jbig2 gate: ok" || echo "jbig2 gate: FAILED"
exit $fail
