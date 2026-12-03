#!/usr/bin/env bash
# CCITT fax (image/ccitt) against its sources and two other decoders:
# - Ghostscript's CCITTFaxEncode codes each test picture with every
#   combination of PDF's parameters (K -1, 0 and 4; EndOfLine,
#   EncodedByteAlign, EndOfBlock and BlackIs1 each off and on), and oicut
#   must decode each stream to the picture; Ghostscript's CCITTFaxDecode is
#   run too, and where it does not give the picture back that is reported;
# - libtiff codes the pictures as TIFF Group 4, and Group 3 one- and
#   two-dimensional with and without fill bits, and oicut must decode each
#   strip as libtiff decodes it;
# - a fuzz pass (AddressSanitizer) over every stream cut short and with bits
#   flipped.
# Development only: Ghostscript, libtiff's tools and ImageMagick are oracles.
#   bash tests/ccitt_check.sh [work-dir]
set -euo pipefail
cd "$(dirname "$0")/.."
work=${1:-.work/ccitt-check}
mkdir -p "$work/img" "$work/cases"
fail=0

odin test image/ccitt -collection:deps="${OICUT_DEPS:-..}" -out:"$work/ccitt_test" > "$work/test.log" 2>&1 || { cat "$work/test.log"; fail=1; }
odin build tests/ccitt_compare.odin -collection:deps="${OICUT_DEPS:-..}" -file -o:speed -out:"$work/ccitt_compare"
"$work/ccitt_compare" pictures "$work/img"
font=$(fc-match -f '%{file}' sans)
magick -size 1728x1100 -background white -fill black -font "$font" -pointsize 22 caption:"$(sed -n 1,60p image/jpeg/README.md)" -threshold 50% -monochrome "$work/img/text.pbm"
magick -size 1001x300 xc: +noise Random -colorspace gray -threshold 50% -monochrome "$work/img/noise.pbm"

cat > "$work/encode.ps" <<'EOF'
/in IN (r) file def
/out OUT (w) file def
/f out << /K K /Columns COLS /EndOfLine EOL /EncodedByteAlign ALIGN /EndOfBlock EOB /BlackIs1 B1 >> /CCITTFaxEncode filter def
/buf 65536 string def
{ in buf readstring exch f exch writestring not {exit} if } loop
f closefile out closefile
EOF
cat > "$work/decode.ps" <<'EOF'
/in IN (r) file def
/out OUT (w) file def
/f in << /K K /Columns COLS /Rows ROWS /EndOfLine EOL /EncodedByteAlign ALIGN /EndOfBlock EOB /BlackIs1 B1 >> /CCITTFaxDecode filter def
/buf 65536 string def
{ f buf readstring exch out exch writestring not {exit} if } loop
out closefile
EOF
gs_run() { gs -q -dNOSAFER -dNODISPLAY -dBATCH -dNOPAUSE "$@"; }
flag() { [ "$1" = 1 ] && echo true || echo false; }

echo "== Ghostscript's encoder, every parameter combination"
: > "$work/gs.tsv"
gs_differs=0
for f in "$work"/img/*.pbm; do
	name=$(basename "$f" .pbm)
	read -r w h < <(sed -n 2p "$f")
	# The picture's rows: 1 is black, and inverted, 0 is black.
	tail -c +$(($(head -2 "$f" | wc -c) + 1)) "$f" > "$work/cases/$name.b1.raw"
	perl -e 'local $/; $_ = <STDIN>; print ~$_' < "$work/cases/$name.b1.raw" > "$work/cases/$name.b0.raw"
	for k in -1 0 4; do for eol in 0 1; do for align in 0 1; do for eob in 0 1; do for b1 in 0 1; do
		c="$work/cases/$name.k$k.e$eol.a$align.b$eob.i$b1"
		params=(-dK="$k" -dCOLS="$w" -dEOL="$(flag $eol)" -dALIGN="$(flag $align)" -dEOB="$(flag $eob)" -dB1="$(flag $b1)")
		gs_run -sIN="$work/cases/$name.b$b1.raw" -sOUT="$c.fax" "${params[@]}" "$work/encode.ps"
		gs_run -sIN="$c.fax" -sOUT="$c.gs" -dROWS="$h" "${params[@]}" "$work/decode.ps"
		cmp -s "$c.gs" "$work/cases/$name.b$b1.raw" || { echo "  Ghostscript does not decode $(basename "$c") to the picture"; gs_differs=$((gs_differs + 1)); }
		echo "$c.fax $work/cases/$name.b$b1.raw $k $w $h $eol $align $eob $b1" >> "$work/gs.tsv"
	done; done; done; done; done
done
"$work/ccitt_compare" compare "$work/gs.tsv" > "$work/gs.log" || fail=1
grep FAIL "$work/gs.log" || true
tail -1 "$work/gs.log"
echo "  Ghostscript's own decode differs from the picture in $gs_differs"

echo "== libtiff's encoder (TIFF Group 3 and 4)"
: > "$work/tiff.tsv"
strip() { tiffinfo -s "$1" 2>/dev/null | sed -n 's/^ *0: \[ *\([0-9]*\), *\([0-9]*\)\]/\1 \2/p'; }
for f in "$work"/img/*.pbm; do
	name=$(basename "$f" .pbm)
	read -r w h < <(sed -n 2p "$f")
	magick "$f" -compress none "$work/cases/$name.tif"
	for scheme in g4 g3:1d g3:2d g3:1d:fill g3:2d:fill; do
		t="$work/cases/$name.${scheme//:/_}"
		tiffcp -c "$scheme" -r "$h" "$work/cases/$name.tif" "$t.tif"
		tiffcp -c none "$t.tif" "$t.none.tif"
		read -r at n < <(strip "$t.tif")
		tail -c +$((at + 1)) "$t.tif" | head -c "$n" > "$t.fax"
		read -r at n < <(strip "$t.none.tif")
		tail -c +$((at + 1)) "$t.none.tif" | head -c "$n" > "$t.libtiff"
		# libtiff codes 0 bits as white runs, whatever the photometric.
		case $scheme in g4) k=-1 ;; g3:1d*) k=0 ;; *) k=1 ;; esac
		eol=1; [ $k = -1 ] && eol=0
		align=0; [[ $scheme == *fill ]] && align=1
		echo "$t.fax $t.libtiff $k $w $h $eol $align 1 1" >> "$work/tiff.tsv"
	done
done
"$work/ccitt_compare" compare "$work/tiff.tsv" > "$work/tiff.log" || fail=1
grep FAIL "$work/tiff.log" || true
tail -1 "$work/tiff.log"

echo "== fuzz"
odin build tests/ccitt_compare.odin -collection:deps="${OICUT_DEPS:-..}" -file -o:speed -sanitize:address -out:"$work/ccitt_fuzz"
cat "$work/gs.tsv" "$work/tiff.tsv" > "$work/all.tsv"
# The tool keeps its manifest to the end; leaks in the decoder show in odin test.
ASAN_OPTIONS=detect_leaks=0 "$work/ccitt_fuzz" fuzz "$work/all.tsv" || fail=1

[ $fail = 0 ] && echo "ccitt gate: ok" || echo "ccitt gate: FAILED"
exit $fail
