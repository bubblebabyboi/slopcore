#!/usr/bin/env bash
# Fails if a program for a core without the vector unit has a vector
# instruction, or was compiled or assembled with V: GCC makes such
# instructions from plain C, too, and which ones depends on its version.
#   sw/sdk/no_vector.sh [--compiled-with-v] <toolchain prefix> <file.elf>...
# --compiled-with-v: only the instructions count.
set -euo pipefail
with_v=
[ "${1:-}" != --compiled-with-v ] || { with_v=1; shift; }
prefix=${1:-}; shift || true
[ $# -gt 0 ] || { echo "usage: no_vector.sh [--compiled-with-v] <toolchain prefix> <file.elf>..." >&2; exit 2; }
for elf in "$@"; do
  # OP-V and OP-VE, and FP loads and stores with the widths of vectors: by
  # their bits, because objdump has no name for the ones made by .insn.
  code=$("${prefix}objdump" -d "$elf")
  found=$(awk -F'\t' '
    { word = $2; gsub(/ /, "", word) }
    length(word) == 8 { n++ }
    $3 !~ /^\.(word|half|short|byte|dword)/ &&
      (word ~ /^......[57df]7$/ || word ~ /^....[05678def].[028a]7$/) { print; bad++ }
    END { if (!n) print "no code found"; else if (bad) print bad " vector instructions" }' <<< "$code")
  arch=$("${prefix}readelf" -A "$elf" | sed -n 's/.*Tag_RISCV_arch: "\(.*\)"/\1/p')
  case "$with_v$arch" in
    1rv64*_v[0-9]*) ;;
    "") found+=$'\n'"no architecture in the file" ;;
    *_v[0-9]* | *_zve* | *_zvl*) found+=$'\n'"compiled with V" ;;
  esac
  if [ -n "$found" ]; then
    echo "$found" | tail -12 >&2
    echo "$elf: only for a core with the vector unit. Build it with VECTOR=1, or without V in -march" >&2
    exit 1
  fi
done
