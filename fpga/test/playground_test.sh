#!/usr/bin/env bash
# Fake every installer, network and slot command. Run with no FPGA or SDK.
# shellcheck disable=SC2016  # variables in generated scripts expand during the test
set -euo pipefail
scripts=$(cd "$(dirname "$0")/../scripts" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME=$tmp/home PATH=$tmp/bin:/usr/bin:/bin
unset SLOP_AGFI SLOP_LINUX_TAG SLOP_EXPECT_TARGET
public=agfi-0137d4febc74b170c
vector=agfi-001832f8948ac0d11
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
  git:*|sudo:DEBIAN_FRONTEND=noninteractive|sudo:sh|flock:-n) ;;
  make:*) if [[ -s $HOME/change ]]; then cp "$HOME/change" "$HOME/target"; fi ;;
  sudo:*/slop_host)
    if [[ $2 == --info ]]; then
      if [[ -e $HOME/target ]]; then cat "$HOME/target"; exit "${MOCK_EXIT:-0}"; fi
      echo "core_clk_khz=$MOCK_KHZ"
      echo "vector_bits=$MOCK_BITS"
    fi ;;
  slop_host:--help) echo --info ;;
  sha256sum:-c) cat > "$HOME/checked" ;;
  stat:-c) echo 1 ;;
  od:-An)
    case "$*" in *-j1080*) echo ef53 ;; *"-j 1028"*) echo 1 ;; *) echo 0 ;; esac ;;
  sudo:fpga-describe-local-image) cat "$HOME/slot" ;;
  sudo:fpga-load-local-image) [[ ! -e $HOME/no-load ]] || exit 0; echo "AFI 0 $5 loaded 0 ok 0" > "$HOME/slot" ;;
  *) exit 99 ;;
esac
FAKE
chmod +x "$tmp/bin/sudo"
ln -s sudo "$tmp/bin/git"
ln -s sudo "$tmp/bin/make"
ln -s sudo "$tmp/bin/stat"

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
# Compiling for V must never switch images implicitly or reset the slot.
: > "$HOME/log"
if "$run" --vector hello.c 2>"$tmp/error"; then exit 1; else [[ $? == 2 ]]; fi
grep -Fq "SLOP_AGFI=$vector" "$tmp/error"
[[ ! -s $HOME/log ]]
SLOP_AGFI=$vector "$run" --vector vector.bin
grep -Fxq "sudo fpga-load-local-image -S 0 -I $vector -H" "$HOME/log"
: > "$HOME/log"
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

# Check C builds with the clock in Hz. Stage a different image during
# one build to make sure the old binary is never sent to the new target.
mkdir -p "$HOME/slopcore/sw/sdk/template"
echo mock >"$tmp/main.c"
target() {
  printf 'slot=0\nafi=%s\ncore_clk_khz=%s\ncore_clk_hz=%s\nl2_kib=4096\nvector_bits=%s\n' \
    "$candidate" "$1" "$2" "$3" >"$HOME/target"
}
for hz in 62500000 100000000 250000000 254605263 266666667 300000000 322265625; do
  args=("$tmp/main.c")
  bits=0
  if [[ $hz == 100000000 ]]; then args=(--vector "$tmp/main.c"); bits=512; fi
  target "$(((hz+500)/1000))" "$hz" "$bits"
  : >"$HOME/log"
  TMPDIR=$tmp "$run" "${args[@]}"
  grep -Fq "SLOP_CORE_HZ=$hz " "$HOME/log"
  grep -Fq 'slop_host --bin ' "$HOME/log"
  if grep -q 'fpga-load-' "$HOME/log"; then exit 1; fi
done
reject_target() {
  : >"$HOME/log"
  if TMPDIR=$tmp "$run" "$tmp/main.c" "$@" >"$tmp/error" 2>&1; then exit 1; fi
  if grep -Eq 'fpga-load-|slop_host --bin ' "$HOME/log"; then exit 1; fi
}
target 266667 266667000 0
reject_target
target 266667 266666667 0
echo 'core_clk_hz=250000000' >>"$HOME/target"
reject_target
target 300000 300000000 0
MOCK_EXIT=1 reject_target
reject_target -- --afi "$other"
reject_target -- --recipe-b 5
cp "$HOME/target" "$HOME/change"
target 266667 266666667 0
expected=$("$run" -- --sdk-target)
[[ $expected == "$candidate 266666667 4096" ]]
reject_target
grep -Fq 'target changed' "$tmp/error"
: >"$HOME/log"
if SLOP_EXPECT_TARGET=$expected "$run" app.bin 2>"$tmp/error"; then exit 1; fi
grep -Fq 'target changed' "$tmp/error"
if SLOP_AGFI=$other SLOP_EXPECT_TARGET=$expected "$run" app.bin 2>"$tmp/error"; then exit 1; fi
grep -Fq 'already have' "$tmp/error"
if grep -Eq 'fpga-load-|slop_host --bin ' "$HOME/log"; then exit 1; fi
rm "$HOME/change" "$HOME/target"

# Run the installed Linux wrapper against a tiny cached release. A stale
# device tree in that directory must not override the manifest.
export SLOP=$HOME/slopcore SLOP_LINUX_CACHE=$HOME/cache SLOP_LINUX_TMP=$tmp SLOP_DISK=$HOME/disk
dl=$SLOP_LINUX_CACHE/test
mkdir -p "$dl" "$SLOP/fpga/host"
ln -s "$tmp/bin/sudo" "$SLOP/fpga/host/slop_host"
for cmd in curl zstd truncate flock od sha256sum; do ln -s sudo "$tmp/bin/$cmd"; done
echo disk > "$SLOP_DISK"
for f in fw_jump.bin Image slop-debian-13-riscv64.ext4.zst slop-f2{,-250,-254,-266,-300,-322}{,-v}.dtb; do
  echo mock > "$dl/$f"
  echo "mock  $f" >> "$dl/SHA256SUMS"
done
# Check the two public image and Linux release pairs before testing overrides.
tag=slop-linux-f2-250-2026-12-30
old=slop-linux-f2-2026-12-26
ln -s "$dl" "$SLOP_LINUX_CACHE/$tag"
MOCK_KHZ=250000 MOCK_BITS=0 "$scripts/slop-linux" -- --timeout 60
[[ $(cat "$HOME/slot") == "AFI 0 $public loaded 0 ok 0" ]]
grep -Fq -- "--dtb $SLOP_LINUX_CACHE/$tag/slop-f2-250.dtb " "$HOME/log"
# A custom image may include UltraRAM. Pass the runtime switch through
# unchanged without turning it on for the default image.
if grep -Fq -- ' --l2' "$HOME/log"; then exit 1; fi
: > "$HOME/log"
SLOP_AGFI=$candidate MOCK_KHZ=250000 MOCK_BITS=0 "$scripts/slop-linux" --tag test -- --l2 --timeout 60
[[ $(cat "$HOME/slot") == "AFI 0 $candidate loaded 0 ok 0" ]]
grep -Fq -- "--dtb $dl/slop-f2-250.dtb " "$HOME/log"
grep -Fq -- '--console --on-reboot rerun --l2 --timeout 60' "$HOME/log"
legacy=$SLOP_LINUX_CACHE/$old
mkdir "$legacy"
for f in fw_jump.bin Image slop-debian-13-riscv64.ext4.zst slop-f2{,-100}.dtb; do
  echo mock > "$legacy/$f"
  echo "mock  $f" >> "$legacy/SHA256SUMS"
done
SLOP_AGFI=$vector MOCK_KHZ=100000 MOCK_BITS=512 "$scripts/slop-linux" --tag "$old" -- --timeout 60
[[ $(cat "$HOME/slot") == "AFI 0 $vector loaded 0 ok 0" ]]
grep -Fq -- "--dtb $legacy/slop-f2-100.dtb " "$HOME/log"
check_tree() {
  : > "$HOME/log"
  MOCK_KHZ=$1 MOCK_BITS=$2 "$HOME/bin/slop-linux" --tag test -- --timeout 60
  grep -Fxq "mock  $3" "$HOME/checked"
  grep -Fq -- "--dtb $dl/$3 " "$HOME/log"
}
check_tree 250000 0 slop-f2-250.dtb
check_tree 250000 512 slop-f2-250-v.dtb
check_tree 254605 0 slop-f2-254.dtb
check_tree 254605 512 slop-f2-254-v.dtb
check_tree 266667 0 slop-f2-266.dtb
check_tree 266667 512 slop-f2-266-v.dtb
check_tree 300000 0 slop-f2-300.dtb
check_tree 300000 512 slop-f2-300-v.dtb
check_tree 322266 512 slop-f2-322-v.dtb
grep -Ev -- '-(250|254|266|300)' "$dl/SHA256SUMS" > "$dl/old"
mv "$dl/old" "$dl/SHA256SUMS"
check_tree 250000 0 slop-f2.dtb
check_tree 250000 512 slop-f2-v.dtb
check_tree 254605 512 slop-f2-v.dtb
check_tree 266667 512 slop-f2-v.dtb
echo 'playground_test: safe image selection and installation passed'
