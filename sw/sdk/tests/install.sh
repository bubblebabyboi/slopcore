#!/usr/bin/env bash
# Test the deployed source tree independently of the repository's paths and outputs.
set -euo pipefail
[[ $# == 1 && ( $1 == 0 || $1 == 1 ) ]] || exit 2
unset CDPATH
cd "$(dirname "$0")/../../.."
unset MAKEFLAGS MFLAGS MAKEOVERRIDES
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
# The directory selected by cd must be the one mkdir created. Leave
# sentinels wherever the shell might otherwise redirect the install.
(
  installer=$PWD/sw/sdk/install.sh
  cd "$out"
  mkdir -p search/relative previous existing
  for dir in search/relative previous existing; do echo keep >"$dir/LICENSE"; done
  CDPATH="$PWD/search" bash "$installer" relative
  OLDPWD="$PWD/previous" bash "$installer" -
  ln -s search/relative link
  bash "$installer" "$PWD/link/../existing"
  for dir in search/relative previous existing; do grep -Fxq keep "$dir/LICENSE"; done
  for dir in relative ./- search/existing; do test -s "$dir/SHA256SUMS"; done
)
bash sw/sdk/install.sh "$out/staged"
mv "$out/staged" "$out/installed"
dest=$out/installed
echo keep >"$dest/user-file"
if bash sw/sdk/install.sh "$dest" >"$out/reinstall.log" 2>&1; then
  echo "Installer accepted an existing directory" >&2; exit 1
fi
grep -Fxq keep "$dest/user-file"
if command -v sha256sum >/dev/null; then sum=(sha256sum); else sum=(shasum -a 256); fi
(cd "$dest" && "${sum[@]}" -c SHA256SUMS >/dev/null)
# Use the checkout only to discover examples. A new example must ship as well.
for source in sw/examples/*/Makefile; do
  name=$(basename "$(dirname "$source")")
  example=$dest/examples/$name
  if [[ $name == vector_dot && $1 == 0 ]]; then
    if make -s -C "$example" VECTOR=0 >"$out/negative.log" 2>&1; then exit 1; fi
    grep -Fq 'needs a core with the vector unit' "$out/negative.log"
    continue
  fi
  make -s -C "$example" VECTOR="$1" OUT=out SLOP_CORE_HZ=250000000
  for ext in bin elf dis; do test -s "$example/out/$name.$ext"; done
done
cp -R "$dest/sdk/template" "$out/myapp"
make -s -C "$out/myapp" SLOP_SDK="$dest/sdk" VECTOR="$1" OUT=out
test -s "$out/myapp/out/myapp.bin"
(cd "$dest" && "${sum[@]}" -c SHA256SUMS >/dev/null)
echo "Installed SDK examples and template passed (VECTOR=$1)"
