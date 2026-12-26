#!/usr/bin/env bash
# What every size of the out-of-order core brings: one part is limited, all
# others are larger than needed. The tables of docs/CORE_MODEL.md.
#
#   tools/core-model/record.sh coremark dhrystone kernels programs large linux
#   tools/core-model/sizes.sh LANES         2, 3 or 4; minutes
set -euo pipefail
cd "$(dirname "$0")/../.."

LARGE="window=256 iqint=64 iqmem=64 iqmul=32 lq=64 sq=64 snaps=64 pregs=320 fq=64 misses=8"
for sizes in window=16,24,32,48,64,96,128,256 iqint=4,6,8,12,16,24,32,64 \
  iqmem=4,6,8,12,16,24,64 iqmul=1,2,4,8,32 lq=4,6,8,12,16,24,32,64 \
  sq=4,6,8,12,16,24,32,64 snaps=2,4,6,8,12,16,24,64 \
  pregs=40,48,56,64,80,96,128,160,320 misses=1,2,4,8; do
  # shellcheck disable=SC2086
  build/core-model/core-model run gain "ooo$1" lat=40 $LARGE "$sizes" : \
    build/core-model/traces/{coremark,dhrystone,kernels,programs,large,linux}.trc.gz
done
