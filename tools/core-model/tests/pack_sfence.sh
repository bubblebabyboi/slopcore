#!/usr/bin/env bash
# Check the aux word of each native Record (pc, aux, insn/info).
set -euo pipefail
export LC_ALL=C
model=${1:-../../build/core-model/core-model}

# Skip the setup instructions but keep their register writes. Deliberately
# include a write to x0 and a same-line effect to check pre-write operands.
# Fence operands are x31/x17, x31/x0, x0/x17 and x0/x0. A CSR with the
# same register bits must keep the full rs1 value.
"$model" pack skip=3 count=5 <<'TRACE' |
I 1 1 80000000 00003f83 x31=ffffffc123456789
I 2 1 80000004 00003883 x17=abcdef012345beef
I 3 1 80000008 00100013 x0=ffff
I 4 1 8000000c 131f8073 x31=abcedffc
I 5 1 80000010 120f8073
I 6 1 80000014 13100073
I 7 1 80000018 12000073
I 8 1 8000001c 131f9073
TRACE
  tail -n +2 | od -An -v -tx8 |
  awk '{ for (i=1; i<=NF; i++) if (++word % 3 == 2)
           print substr("0000000000000000" $i, length($i)+1) }
       END { if (word != 15) exit 1 }' |
  diff -u /dev/fd/3 - 3<<'EXPECTED'
0000beef04123456
00000000000abced
0000beef00000000
0000000000000000
00000000abcedffc
EXPECTED
