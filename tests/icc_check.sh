#!/usr/bin/env bash
# ICC (icc/) against Little CMS 2 (the system's liblcms2, 2.19 here): every
# profile in every intent, without and with black point compensation, over
# every 8-bit gray, RGB at a step of 3 and CMYK at a step of 15, within 1
# (matrix/TRC and gray) or 2 (LUT profiles) per channel. The profiles:
# saucecontrol's Compact-ICC-Profiles (CC0, fetched at a pinned commit and
# never committed), and Ghostscript's and Blender's where installed. Then a
# fuzz pass (AddressSanitizer) over every profile cut short and with bytes
# changed.
# Development only: Little CMS is the oracle.
#   bash tests/icc_check.sh [work-dir]
set -euo pipefail
cd "$(dirname "$0")/.."
work=${1:-.work/icc-check}
fx=.work/icc-fixtures/compact
commit=bdd84663061bc4ae95ca70decff54f581e27f702
mkdir -p "$work" "$fx"
fail=0

if [ ! -f "$fx/CGATS001Compat-v2-micro.icc" ]; then
	repo=.work/icc-fixtures/repo
	rm -rf "${repo:?}"
	git init -q "$repo"
	git -C "$repo" remote add origin https://github.com/saucecontrol/Compact-ICC-Profiles.git
	git -C "$repo" sparse-checkout set --no-cone /profiles/
	git -C "$repo" fetch -q --depth 1 --filter=blob:none origin "$commit"
	git -C "$repo" checkout -q FETCH_HEAD
	cp "$repo"/profiles/*.icc "$fx/"
fi

timeout 300 odin test icc -collection:deps="${OICUT_DEPS:-..}" -out:"$work/icc_test" > "$work/test.log" 2>&1 || { cat "$work/test.log"; fail=1; }
profiles=("$fx"/*.icc)
for dir in /usr/share/ghostscript/iccprofiles /usr/share/blender/*/datafiles/colormanagement/icc; do
	[ -d "$dir" ] && profiles+=("$dir"/*.icc)
done

echo "== against Little CMS (${#profiles[@]} profiles)"
odin build tests/icc_compare.odin -collection:deps="${OICUT_DEPS:-..}" -file -o:speed -out:"$work/icc_compare"
"$work/icc_compare" "${profiles[@]}" > "$work/compare.log" || fail=1
grep FAIL "$work/compare.log" || true
echo "  $(grep -c ' ok' "$work/compare.log") cases within reach; $(tail -1 "$work/compare.log")"

echo "== fuzz"
odin build tests/icc_compare.odin -collection:deps="${OICUT_DEPS:-..}" -file -o:speed -sanitize:address -out:"$work/icc_fuzz"
# The tool keeps its buffers to the end; leaks in icc show in odin test.
ASAN_OPTIONS=detect_leaks=0 "$work/icc_fuzz" -fuzz "${profiles[@]}" || fail=1

[ $fail = 0 ] && echo "icc gate: ok" || echo "icc gate: FAILED"
exit $fail
