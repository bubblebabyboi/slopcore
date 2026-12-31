#!/usr/bin/env bash
# Synthetic UART records test the report only. No board required.
set -euo pipefail
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"${CXX:-c++}" -std=c++17 -Wall -Wextra -Werror baseline.cpp -o "$work/report"
cd "$work"
{
  for ((i=0; i<48; ++i)); do
    printf 'SLOP PERF region=%d cycles=%d instret=128\n' "$i" "$((524288 >> (i % 2)))"
  done
  echo 'CRYPTO_LIB bytes=64,1024,65536 calls=4'
  echo 'CRYPTO_LIB CHECK OK: plain C and the library agree'
  echo 'SLOP TEST PASS crypto_lib_64k'
} >uart
awk '{printf "%s\r\n", $0}' uart | ./report >results
test "$(wc -l <results)" -eq 25
grep -Fx 'SHA-256,64,2048.00000,1024.00000,2.00000' results
grep -Fx 'AES-128-CTR,1024,128.00000,64.00000,2.00000' results
grep -Fx 'AES-256-GCM,65536,2.00000,1.00000,2.00000' results
for edit in '3d' '5s/region=4/region=3/' '6s/262144/0/' \
  '7s/instret=128/instret=-1/' '9s/524288/18446744073709551616/' \
  '49s/65536/8192/' '49s/calls=4/calls=1/' '50d' '51s/PASS/FAIL/' '51p'; do
  sed "$edit" uart >bad
  if ./report <bad >results 2>/dev/null || test -s results; then
    echo "Accepted corrupt record or printed results for $edit" >&2
    exit 1
  fi
done
