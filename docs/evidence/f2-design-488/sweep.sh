#!/bin/bash
# Run from the repository root on the F2 v2 model. Use one trace at
# a time to bound memory. Each output line is one measured region.
set -euo pipefail
export LC_ALL=C
[[ $# == 1 ]] || { echo "usage: bash $0 directory-of-45-traces" >&2;exit 2; }
manifest=$PWD/docs/evidence/l1-model-557/inputs.sha256
(cd "$1" && sha256sum -c "$manifest") >&2
make -C tools/core-model >&2
while read -r _ name;do
  for cfg in 'lat=84,90,101,108' 'lat=108 l2lat=12' 'lat=108 front=6' \
             'lat=108 recover=4' 'lat=108 lag=5' 'lat=108 load=4' \
             'lat=108 alu=2' 'lat=108 front=6 recover=4' \
             'lat=108 front=6 l2lat=12' 'lat=108 load=4 recover=4' \
             'lat=108 load=4 front=6 recover=4 l2lat=12';do
    read -r -a opts <<<"$cfg"
    build/core-model/core-model memory f2-v2-l2 "${opts[@]}" : "$1/$name" | tail -n +2
  done
done <"$manifest"
