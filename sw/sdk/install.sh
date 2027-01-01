#!/usr/bin/env bash
# Install a relocatable source SDK. Never reuse a directory containing user files.
set -euo pipefail
export LC_ALL=C
[[ $# == 1 && -n $1 && $1 != *[[:space:]]* ]] ||
  { echo "usage: bash sw/sdk/install.sh NEW_DIRECTORY (without spaces)" >&2; exit 2; }
unset CDPATH
root=$(cd -P -- "$(dirname "$0")/../.." && pwd -P)
# Keep cd on mkdir's physical path, even for "-" or a symlink before "..".
dest=$1
[[ $dest == /* ]] || dest=./$dest
mkdir -- "$dest"
cd -P -- "$dest"
mkdir -p sdk/{include,lib,template} examples bin
cp "$root/LICENSE" .
src=$root/sw/sdk
cp "$src/slop" bin/
chmod +x bin/slop
cp "$src"/{link.ld,sdk.mk,no_vector.sh} sdk/
cp "$src"/include/{slop,slop_crypto,slop_crypto_lib,slop_csr,slop_events,slop_time}.h sdk/include/
cp "$src"/lib/{crt0.S,runtime.c,slop_crypto_lib.c} sdk/lib/
cp "$src"/template/{Makefile,main.c} sdk/template/
for name in aes block_timer crypto_instr event_counters fp_math hbm_touch hello sha256 timer_irq vector_dot; do
  mkdir "examples/$name"
  cp "$root/sw/examples/$name/"{Makefile,"$name.c"} "examples/$name/"
done
# Include sources only. Local object files and simulator builds stay behind.
if command -v sha256sum >/dev/null; then sum=(sha256sum); else sum=(shasum -a 256); fi
"${sum[@]}" LICENSE bin/slop examples/*/* sdk/{include,lib,template}/* sdk/{link.ld,no_vector.sh,sdk.mk} >SHA256SUMS
