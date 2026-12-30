#!/usr/bin/env bash
# Fake every installer, network and slot command. Run with no FPGA or SDK.
# shellcheck disable=SC2016  # variables in generated scripts expand during the test
set -euo pipefail
scripts=$(cd "$(dirname "$0")/../scripts" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME=$tmp/home PATH=$tmp/bin:/usr/bin:/bin
unset SLOP_AGFI
public=agfi-001832f8948ac0d11
candidate=agfi-0123456789abcdef0
other=agfi-0abcdef0123456789
src=$HOME/slopcore/fpga/scripts
mkdir -p "$src" "$HOME/aws-fpga" "$tmp/bin"
cp "$scripts"/{slop-run,slop-linux} "$src/"
echo 'echo sdk >> "$HOME/log"' > "$HOME/aws-fpga/sdk_setup.sh"
echo 'export PATH=$HOME/bin:$PATH' > "$HOME/.bashrc"
cat > "$tmp/bin/sudo" <<'FAKE'
#!/bin/bash
set -eu
echo "${0##*/} $*" >> "$HOME/log"
case "${0##*/}:$1" in
  git:*|make:*|sudo:DEBIAN_FRONTEND=noninteractive|sudo:*/slop_host) ;;
  sudo:fpga-describe-local-image) cat "$HOME/slot" ;;
  sudo:fpga-load-local-image) [[ ! -e $HOME/no-load ]] || exit 0; echo "AFI 0 $5 loaded 0 ok 0" > "$HOME/slot" ;;
  *) exit 99 ;;
esac
FAKE
chmod +x "$tmp/bin/sudo"
ln -s sudo "$tmp/bin/git"
ln -s sudo "$tmp/bin/make"

setup=$scripts/f2_playground_setup.sh
run=$HOME/bin/slop-run
: > "$HOME/log"
for bad in '' 'agfi-.*' 'agfi-123' "$candidate " "${candidate}a" 'agfi-0123456789abcdefg'; do
  for script in "$setup" "$scripts/slop-run" "$scripts/slop-linux"; do
    if SLOP_AGFI=$bad "$script" hello.bin 2>/dev/null; then exit 1; else [[ $? == 2 ]]; fi
  done
done
[[ ! -s $HOME/log && ! -d $HOME/bin ]]

# Match the exact slot, image and status in the SDK's AFI record.
echo "AFI 0 $public loaded 0 ok 0" > "$HOME/slot"
"$setup"
for s in slop-run slop-linux; do cmp "$HOME/bin/$s" "$src/$s"; done
"$run" hello.bin
if grep -q 'fpga-load-' "$HOME/log"; then exit 1; fi
cat > "$HOME/slot" <<END
AFI 1 $candidate loaded 0 ok 0
AFI 0 ${candidate}a loaded 0 ok 0
AFI 0 $candidate unloaded
END
SLOP_AGFI=$candidate "$setup"
grep -Fxq "sudo fpga-load-local-image -S 0 -I $candidate -H" "$HOME/log"
"$run" hello.bin
[[ $(grep -c 'fpga-load-' "$HOME/log") == 1 ]]
grep -Fq 'slop_host --bin hello.bin --timeout 60' "$HOME/log"

# Stop the installed Linux helper just after it chooses the image.
sed '/^AGFI=/q' "$HOME/bin/slop-linux" > "$tmp/id"
echo 'echo "$AGFI"' >> "$tmp/id"
[[ $(bash "$tmp/id") == "$candidate" && $(SLOP_AGFI=$other bash "$tmp/id") == "$other" ]]
SLOP_AGFI=$other "$run" hello.bin -- --log run.log
grep -Fq 'slop_host --bin hello.bin --timeout 60 --log run.log' "$HOME/log"
grep -Fxq "sudo fpga-load-local-image -S 0 -I $other -H" "$HOME/log"
[[ $(grep -c 'fpga-load-' "$HOME/log") == 2 ]]
if grep -q "$candidate" "$HOME/.bashrc"; then exit 1; fi
cmp "$src/slop-linux" "$scripts/slop-linux"
cmp "$src/slop-run" "$scripts/slop-run"

# Do not reset a slot or start a host if its state could not be read.
rm "$HOME/slot"
: > "$HOME/log"
if "$run" hello.bin 2>/dev/null; then exit 1; fi
[[ $(cat "$HOME/log") == 'sudo fpga-describe-local-image -S 0 -H' ]]
echo "AFI 0 $other loaded 0 ok 0" > "$HOME/slot"

# The SDK may exit successfully while the slot still reports a different image.
: > "$HOME/no-load"
: > "$HOME/log"
if "$run" hello.bin 2>/dev/null; then exit 1; fi
if grep -q 'slop_host' "$HOME/log"; then exit 1; fi
rm "$HOME/no-load"

# An old checkout cannot silently replace an installed candidate helper.
echo "AGFI=$public" > "$src/slop-run"
if SLOP_AGFI=$other "$setup" 2>/dev/null; then exit 1; fi
"$run" hello.bin
[[ $(cat "$HOME/slot") == "AFI 0 $candidate loaded 0 ok 0" ]]
echo 'playground_test: safe image selection and installation passed'
