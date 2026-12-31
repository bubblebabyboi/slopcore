#!/usr/bin/env bash
# Synthetic manifests and a saved report. Run after compiling f2-compare.
set -euo pipefail
tool=${1:-build/f2-compare}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
a=$work/baseline
b=$work/candidate
kit=coremark-250-o3-pgo
mkdir -p "$a/$kit" "$b/$kit"
cat >"$a/manifest.json" <<JSON
{
 "source":{"repository":"bubblebabyboi/slopcore","commit":"$(printf '%040d' 1)"},
 "host":{"tested_ubuntu_executable_sha256":"$(printf '%064d' 7)"},
 "board":{"platform":"AWS F2 Small Shell","shell":"0x10212415","hdk":"2.3.5","vivado":"2025.2",
          "core_hz":250000000,"issue_lanes":2,"sv39":true,"vectors":false,"l2_kib":0,
          "developer_cl":"fixture.tar","package_sha256":"$(printf '%064d' 1)","routed_dcp_sha256":"$(printf '%064d' 2)"},
 "coremark":{"compiler":"GCC 16.2.0 -O3, profile-guided optimization","iterations":25000,
   "validation":"validation mcycle=4100000000 minstret=4312345678 measured_Hz=250000000.0 bound_ppm=300.000",
   "performance":"performance mcycle=4000000000 minstret=5345678912 measured_Hz=250000000.0 bound_ppm=312.000 CoreMark/MHz=6.250000 CoreMark/s=1562.500000"}
}
JSON
printf '%064d  ./pgo-%s\n' 1 performance.bin 2 validation.bin 3 performance.flags 3 validation.flags >"$a/$kit/SHA256SUMS"
cp "$a/$kit/SHA256SUMS" "$b/$kit/"
sed -e '/source/s/01"/02"/' -e '/routed_dcp_sha256/s/02"/03"/' \
    -e 's/4000000000/5000000000/' -e '/performance/s/250000000[.]0/250010000.0/' \
    -e 's/6.250000/5.000000/' -e 's/1562.500000/1250.050000/' "$a/manifest.json" >"$b/manifest.json"
"$tool" "$a" "$b" >"$work/out"
grep -Fx 'change CoreMark/MHz=-20.000% CoreMark/s=-19.997%' "$work/out"

reject() {
  if "$tool" "${2:-$a}" "$b" >"$work/out" 2>"$work/err" || test -s "$work/out"; then
    echo "unexpected comparison for $1" >&2
    exit 1
  fi
}
for edit in 's/vectors":false/vectors":true/' 's/lanes":2/lanes":1/' 's/sv39":true/sv39":false/' \
  '/host/d' '/host/s/07"/08"/' '/routed_dcp_sha256/s/02"/xx"/' \
  's/l2_kib":0/l2_kib":16/' 's/core_hz":250/core_hz":254/' 's/-O3/-O2/' 's/iterations":25000/iterations":1/' \
  's/"developer_cl":"fixture.tar",//' 's/lanes":2/lanes":2.00000000000000001/' \
  's/iterations":25000/iterations":25000.000000000000001/' 's/4312345678/4312345679/' 's/5345678912/5345678911/' \
  's/4100000000/2500000000/' 's/300.000/9999.000/' '/validation/d' 's/6.250000/6.250001/' \
  's/1562.500000/1562.500001/' 's/minstret=[0-9]*/minstret=0/' 's/"board":/"board":{},"board":/'; do
  sed "$edit" "$a/manifest.json" >"$b/manifest.json"
  reject "$edit"
done
cp "$a/manifest.json" "$b/"
printf '\000{}\n' >>"$b/manifest.json"
reject 'NUL before trailing JSON'
# Even matching records cannot exceed two retired instructions per cycle.
sed 's/5345678912/8000000001/' "$a/manifest.json" >"$b/manifest.json"
reject 'impossible retirement rate' "$b"
cp "$a/manifest.json" "$b/"
for edit in '1d' '1p' '2s/2 /4 /' '3s/3 /5 /'; do
  sed "$edit" "$a/$kit/SHA256SUMS" >"$b/$kit/SHA256SUMS"
  reject "$edit"
done

# Replay the two optimized measurements in a synthetic manifest. The two
# seed sets differ in instruction count, even for the same hardware.
report=$(dirname "$0")/../../docs/evidence/f2-250mhz-coremark-2026-12-30/report.txt
validation=$(sed -n 's/^frost-validation /validation /p' "$report")
performance=$(sed -n 's/^frost-performance /performance /p' "$report")
sed -e "s|validation mcycle=[^\"]*|$validation|" -e "s|performance mcycle=[^\"]*|$performance|" \
    "$a/manifest.json" >"$b/manifest.json"
cp "$a/$kit/SHA256SUMS" "$b/$kit/"
"$tool" "$b" "$b" >"$work/out"
grep -Fq 'CoreMark/MHz=6.268804 CoreMark/s=1567.201877' "$work/out"
echo "Rejected mixed configurations, invalid measurements and missing or conflicting hashes"
