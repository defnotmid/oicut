#!/usr/bin/env bash
# JPEG 2000 (image/jpx) against OpenJPEG (libopenjp2 from the system,
# through its API): every component sample identical, or within 1.
# - ISO/IEC 15444-4's conformance codestreams and JP2 files, as OpenJPEG's
#   test data holds them (fetched at a pinned commit, never committed);
# - pictures coded by opj_compress across its options: code-block styles
#   one by one and together, every progression order, layers, levels,
#   code-block and precinct sizes, tiles and tile-parts, SOP and EPH, ROI,
#   POC, 9/7, image and tile offsets, 16-bit and gray input;
# - a fuzz pass (AddressSanitizer) over every file cut short and with bits
#   flipped.
# Development only: OpenJPEG and ImageMagick are oracles.
#   bash tests/jpx_check.sh [work-dir]
set -euo pipefail
cd "$(dirname "$0")/.."
work=${1:-.work/jpx-check}
repo=.work/jpx-fixtures/repo
commit=39524bd3a601d90ed8e0177559400d23945f96a9
mkdir -p "$work/coded"
fail=0

if [ ! -d "$repo/input/conformance" ]; then
	rm -rf "${repo:?}"
	git init -q "$repo"
	git -C "$repo" remote add origin https://github.com/uclouvain/openjpeg-data.git
	git -C "$repo" sparse-checkout set --no-cone /input/conformance/
	git -C "$repo" fetch -q --depth 1 --filter=blob:none origin "$commit"
	git -C "$repo" checkout -q FETCH_HEAD
fi

odin build tests/jpx_compare.odin -collection:deps="${OICUT_DEPS:-..}" -file -o:speed -out:"$work/jpx_compare"

echo "== conformance"
conformance=("$repo"/input/conformance/*.j2k "$repo"/input/conformance/*.j2c "$repo"/input/conformance/*.jp2)
"$work/jpx_compare" "${conformance[@]}" > "$work/conformance.log" || fail=1
grep -v "identical\|within" "$work/conformance.log" || true

echo "== coded by opj_compress"
magick logo: -resize 389x271! "$work/coded/rgb.ppm"
magick logo: -resize 257x190! -colorspace gray -depth 16 "$work/coded/gray16.pgm"
code() {
	local name=$1 input=$2; shift 2
	opj_compress -i "$work/coded/$input" -o "$work/coded/$name" "$@" > "$work/coded/$name.log" 2>&1 || { echo "  opj_compress fails: $name $*"; return 0; }
}
for m in 1 2 4 8 16 32 63; do code "mode$m.j2k" rgb.ppm -M $m -r 40,20,10 -n 4; done
for m in 1 2 4 8 16 32 63; do code "mode$m-97.j2k" rgb.ppm -M $m -r 30,10 -I; done
for p in LRCP RLCP RPCL PCRL CPRL; do
	code "prog-$p.j2k" rgb.ppm -p $p -r 50,25,8 -c '[64,64],[32,32],[16,16]' -n 3
	# Tile-parts split along the order's first dimension (none for position).
	tp=(-TP "${p:0:1}"); [ "${p:0:1}" = P ] && tp=()
	# (OpenJPEG's encoder fails on 100x80 tiles with 32 precincts in LRCP and RLCP.)
	tiles=100,80; [[ $p == LRCP || $p == RLCP ]] && tiles=128,96
	code "prog-$p-tiles.j2k" rgb.ppm -p $p -t $tiles -c '[32,32]' "${tp[@]}"
done
code levels0.j2k rgb.ppm -n 1
code levels6.j2k rgb.ppm -n 6
code block4x64.j2k rgb.ppm -b 4,64
code block64x4.j2k rgb.ppm -b 64,4
code block1024.j2k rgb.ppm -b 32,32 -n 5
code sop-eph.j2k rgb.ppm -SOP -EPH -r 20,5
code roi.j2k rgb.ppm -ROI c=0,U=3
code poc.j2k rgb.ppm -POC T1=0,0,1,4,3,CPRL/T1=0,0,3,6,3,LRCP -r 10,5,2 -n 5
code offsets.j2k rgb.ppm -d 7,5 -T 3,2 -t 64,64
code tileparts-c.j2k rgb.ppm -t 128,128 -TP C
code tileparts-l.j2k rgb.ppm -t 128,128 -TP L -r 20,10
code nomct.j2k rgb.ppm -mct 0
code gray16.j2k gray16.pgm -r 20,4
code gray16-97.j2k gray16.pgm -I -r 15
code gray16-lossless.jp2 gray16.pgm
code rgb.jp2 rgb.ppm -r 25
"$work/jpx_compare" "$work"/coded/*.j2k "$work"/coded/*.jp2 > "$work/coded.log" || fail=1
grep -v "identical\|within" "$work/coded.log" || true

echo "== fuzz"
odin build tests/jpx_compare.odin -collection:deps="${OICUT_DEPS:-..}" -file -o:speed -sanitize:address -out:"$work/jpx_fuzz"
# The small files: every conformance stream under 300 KB, and the coded ones.
small=()
for f in "${conformance[@]}" "$work"/coded/*.j2k; do [ "$(stat -c %s "$f")" -lt 300000 ] && small+=("$f"); done
ASAN_OPTIONS=detect_leaks=0 "$work/jpx_fuzz" -fuzz "${small[@]}" || fail=1

[ $fail = 0 ] && echo "jpx gate: ok" || echo "jpx gate: FAILED"
exit $fail
