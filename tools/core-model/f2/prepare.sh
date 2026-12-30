#!/usr/bin/env bash
# Make a fresh disposable benchmark disk from the compressed 250 MHz
# release on Linux. No mount, sudo, FPGA programming or change to the input.
set -euo pipefail
umask 077
if (( $# != 2 )); then
  echo "usage: $0 slop-debian-13-riscv64.ext4.zst NEW.ext4" >&2
  exit 2
fi
src=$1
dst=$2
if [[ ! -f $src || -e $dst || -L $dst ]]; then
  echo "Need the release disk and a new destination" >&2
  exit 1
fi
export PATH=$PATH:/usr/sbin:/sbin
for cmd in sha256sum zstd curl debugfs cmp; do command -v "$cmd" >/dev/null; done
repo=$(cd "$(dirname "$0")/../../.." && pwd)
case $src in /*) ;; *) src=$PWD/$src ;; esac
case $dst in /*) ;; *) dst=$PWD/$dst ;; esac
tmp=$(mktemp -d "$(dirname "$dst")/.slop-stage.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"
echo "7d0cac92690d97000c65d41c6653b2296c8738a3d837cdbbd21049bce36adbb5  $src" | sha256sum -c -
mkdir files
cp "$repo/tools/core-model/guest.sh" "$repo/tools/linux-check/qemu_slop_check.c" \
   "$repo/tools/core-model/f2/"{bench.sh,slop-count.c} files/

# Use the same Debian snapshot package list as the original workloads.
awk 'length($1)==64 && $2~/\.deb$/ {print $1, $2}' "$repo/tools/core-model/record_qemu.sh" > packages
[[ $(wc -l < packages) == 10 ]]
while read -r sha rel; do
  [[ $sha =~ ^[0-9a-f]{64}$ && $rel =~ ^[a-zA-Z0-9._/+~-]+\.deb$ && $rel != *..* ]]
  file=files/${rel##*/}
  [[ ! -e $file ]]
  curl -q -fsSL --retry 3 --connect-timeout 10 --max-time 120 --proto '=https' --proto-redir '=https' \
    "https://snapshot.debian.org/archive/debian/20261020T000000Z/pool/main/$rel" -o "$file"
  echo "$sha  $file" | sha256sum -c -
done < packages
zstd -dq --sparse "$src" -o disk
echo 'dbbca94fc37ffcdde8f3483f5e4cdfa77c30fd8cabc2b6a41a7679afcff6c2f7  disk' | sha256sum -c -
dir=/root/real-programs
debugfs -w -R "mkdir $dir" disk
for f in files/*; do
  debugfs -w -R "write $f $dir/${f##*/}" disk
  debugfs -R "cat $dir/${f##*/}" disk | cmp "$f" -
done
ln -T disk "$dst"
echo "Benchmark disk ready at $dst"
