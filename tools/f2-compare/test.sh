#!/usr/bin/env bash
# Synthetic manifests and a saved report. Run after compiling f2-compare.
set -euo pipefail
export LC_ALL=C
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

# D128 shape with real, independently recorded release counters. Only
# the 250 MHz reports are board data. The cross-clock fixture below is synthetic.
evidence=$(dirname "$0")/../../docs/evidence/f2-250mhz-f79d7c66
old=$(printf '%064d' 7)
new=$(printf '%064d' 8)
cat >"$a/manifest.json" <<JSON
{
 "source":{"commit":"$(printf '%040d' 1)","tree":"$(printf '%040d' 2)"},
 "host":{"tested_ubuntu_executable_sha256":"$old"},
 "board":{"platform":"AWS F2","shell":"0x10212415","hdk":"2.3.5","vivado":"2025.2",
   "core_hz":250000000,"measured_hz":249999781.4,"issue_lanes":2,"sv39":true,"vectors":false,
   "l1i_kib":64,"l1d_kib":128,"l2_kib":4096,"l2_activation":"--l2",
   "developer_cl":"fixture.tar","package_sha256":"$(printf '%064d' 1)","routed_dcp_sha256":"$(printf '%064d' 2)",
   "timing":{"period_ns":4.000,"wns_ns":0.000,"whs_ns":0,"wpws_ns":0,"ddr4_min_skew_slack_ns":0.307,
     "setup_failing_endpoints":0,"hold_failing_endpoints":0,"pulse_failing_endpoints":0,"routing_errors":0,"fully_routed_nets":270244}},
 "coremark":{"compiler":"GCC 16.2.0 -O3, profile-guided optimization","iterations":25000,
   "cache_on":["$(head -1 "$evidence/coremark-on.txt")","$(tail -1 "$evidence/coremark-on.txt")"],
   "cache_off":["$(head -1 "$evidence/coremark-off.txt")","$(tail -1 "$evidence/coremark-off.txt")"]}
}
JSON
ref=(--d128 on 250000000 250000000)
cross=(--d128 on 250000000 266666667)
pin=(--host-pins "$old" "$new")
deny() {
  if "$tool" "$@" "$a" "$b" >"$work/out" 2>"$work/err" || test -s "$work/out"; then
    echo "unexpected comparison for $*" >&2
    exit 1
  fi
}
cp "$a/manifest.json" "$b/"
deny
deny "${cross[@]}"
deny --d128 on 250000000 266667000
deny "${ref[@]}" "${pin[@]}"
"$tool" "${ref[@]}" --exact-cycles "$a" "$b" >"$work/out"
grep -Fq 'CoreMark/MHz=6.268471 CoreMark/s=1567.116173' "$work/out"
"$tool" --d128 off 250000000 250000000 "$a" "$b" >"$work/out"
grep -Fq 'CoreMark/MHz=6.268745 CoreMark/s=1567.185123' "$work/out"

# One cycle may be invisible at six decimals. Compare the integer counters.
for edit in 's/4008167319/4008167320/' 's/3988213390/3988213391/'; do
  sed "$edit" "$a/manifest.json" >"$b/manifest.json"
  "$tool" "${ref[@]}" "$a" "$b" >"$work/out"
  deny "${ref[@]}" --exact-cycles
done
for edit in 's/249999781.4/248000000.0/' 's/128/64/' 's/4096/0/' 's/4.000,/3.750,/' \
    's/"wns_ns":0/"wns_ns":-1/' 's/routing_errors":0/routing_errors":1/' 's/692.152/999.999/' \
    's/249999748.2/266666666.7/' 's/5669620712/5669620711/g' 's/5691969485/5691969486/g' \
    's/pgo-performance/pgo-validation/' 's/1567.116173/1567.116172/' 's/1567.185123/1567.185124/'; do
  sed "$edit" "$a/manifest.json" >"$b/manifest.json"
  deny "${ref[@]}"
done

# Keep the same cycle counts, use a measured rate distinct from nominal,
# and require the same host unless the caller pins both executable digests.
sed '/"core_hz"/a\
   "agfi":"agfi-0123456789abcdef0","afi":"afi-0123456789abcdef0","calibration_hz":249999781.4,
' "$a/manifest.json" >"$work/base"
cp "$work/base" "$a/manifest.json"
on=$(awk 'BEGIN{printf "%.6f", 25000*266666500.0/3988213390}')
off=$(awk 'BEGIN{printf "%.6f", 25000*266666500.0/3988039007}')
sed -e "s/$old/$new/" -e 's/250000000/266666667/' -e 's/4.000,/3.750,/' \
    -e 's/-0123456789abcdef0/-1123456789abcdef0/g' \
    -e '/"developer_cl"/s/01"/03"/' -e '/"developer_cl"/s/02"/04"/' \
    -e 's/249999[0-9][0-9][0-9][.][0-9]/266666500.0/g' \
    -e "s/1567.116173/$on/" -e "s/1567.185123/$off/" "$a/manifest.json" >"$b/manifest.json"
deny "${ref[@]}"
deny "${cross[@]}"
deny "${cross[@]}" --host-pins "$new" "$old"
"$tool" "${cross[@]}" "${pin[@]}" --exact-cycles "$a" "$b" >"$work/out"
grep -Fq "CoreMark/MHz=6.268471 CoreMark/s=$on" "$work/out"
"$tool" --d128 off 250000000 266666667 "${pin[@]}" --exact-cycles "$a" "$b" >"$work/out"
grep -Fq "CoreMark/MHz=6.268745 CoreMark/s=$off" "$work/out"

# Vary one identity at a time. A fixed-MMCM change needs a different
# checkpoint, package and FPGA image even when all counters match.
cp "$b/manifest.json" "$work/candidate.json"
sed 's/"calibration_hz":266666500.0,//' "$work/candidate.json" >"$b/manifest.json"
"$tool" --d128 on 266666667 250000000 --host-pins "$new" "$old" "$b" "$a" >"$work/out"
for edit in '/"developer_cl"/s/03"/01"/' '/"developer_cl"/s/04"/02"/' \
    's/agfi-1/agfi-0/' 's/afi-1/afi-0/' 's/agfi-1/agfi-g/' 's/afi-1/afi-/' \
    's/"agfi"/"missing_agfi"/' 's/"afi"/"missing_afi"/' \
    's/"calibration_hz":266666500/"calibration_hz":266666501/'; do
  sed "$edit" "$work/candidate.json" >"$b/manifest.json"
  if cmp -s "$work/candidate.json" "$b/manifest.json"; then echo "inert edit: $edit" >&2; exit 1; fi
  deny "${cross[@]}" "${pin[@]}"
done
cp "$work/candidate.json" "$b/manifest.json"
sed 's/"agfi"/"missing_agfi"/' "$work/base" >"$a/manifest.json"
deny "${cross[@]}" "${pin[@]}"
cp "$work/base" "$a/manifest.json"
for edit in '1s/1 /4 /' '3s/3 /4 /'; do
  sed "$edit" "$a/$kit/SHA256SUMS" >"$b/$kit/SHA256SUMS"
  deny "${cross[@]}" "${pin[@]}"
done
echo "Checked both D128 modes, exact cycles, clock, image IDs, uncertainty and host pins"
bash "$(dirname "$0")/test-logs.sh"
