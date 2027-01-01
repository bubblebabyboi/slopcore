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
if [[ $1 == 0 ]]; then
  # Exercise the installed command from a project outside the relocated SDK.
  # Intercept the hardware handoff before any AWS tools or slot access.
  (
    cd "$out"
    mkdir mock
    cat >mock/slop-run <<'EOF'
#!/usr/bin/env bash
set -eu
echo called >>../calls
[[ $SLOP_AGFI == agfi-0fc649bfee983c436 && $# == 6 &&
   $1 == build/f2/hello.bin && $2 == -- && $3 == --l2 && $4 == --verify &&
   $5 == --exit && $6 == 'SLOP TEST PASS hello' ]] || exit 90
cmp ../expected.bin "$1"
exit "${HOST_STATUS:-0}"
EOF
    chmod +x mock/slop-run
    export PATH="$dest/bin:$out/mock:$PATH"
    test "$(command -v slop-run)" = "$out/mock/slop-run"
    unset SLOP_AGFI HOST_STATUS
    slop new hello --lang c
    echo '/* keep my changes */' >>hello/main.c
    if slop new hello >new.log 2>&1; then exit 1; fi
    grep -q 'keep my changes' hello/main.c
    if slop new search/escape >new.log 2>&1; then exit 1; fi
    if slop new cpp --lang cpp >new.log 2>&1; then exit 1; fi
    test ! -e cpp
    cd hello
    slop build
    for ext in bin elf dis; do test -s "build/f2/hello.$ext"; done
    grep -Fq -- '-DSLOP_CORE_HZ=250000000' build/f2/march
    cp build/f2/hello.bin ../expected.bin
    slop run --on f2 2>run.log
    grep -Fq 'billing' run.log
    if HOST_STATUS=17 slop run --on f2 >run.log 2>&1; then exit 1; else test "$?" = 17; fi
    if SLOP_AGFI=wrong slop run --on f2 >run.log 2>&1; then exit 1; fi
    if slop run --on unknown >run.log 2>&1; then exit 1; fi
    mv Makefile Makefile.sdk
    echo 'all: ; @true' >Makefile
    if slop run --on f2 >run.log 2>&1; then exit 1; fi
    mv Makefile.sdk Makefile
    # A failed rebuild must never send yesterday's binary to the board.
    echo '#error expected test failure' >>main.c
    if slop run --on f2 >run.log 2>&1; then exit 1; fi
    grep -Fq 'expected test failure' run.log
    test "$(wc -l <../calls)" -eq 2
  )
fi
(cd "$dest" && "${sum[@]}" -c SHA256SUMS >/dev/null)
echo "Installed SDK examples and template passed (VECTOR=$1)"
