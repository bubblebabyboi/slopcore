#!/usr/bin/env bash
# debian-qemu.yml on a CodeBuild worker without a loop device or mount.
set -euo pipefail
if [[ -z ${CODEBUILD_BUILD_ID:-} || $EUID != 0 ]]; then
  echo "slop-ci: use a disposable CodeBuild worker" >&2
  exit 1
fi
# shellcheck source=scripts/aws-ci/run.sh disable=SC1091
source /tmp/slopcore-ci.sh
[[ $# == 1 && ($1 == 0 || $1 == 1) ]] || fail "expected VECTOR (0 or 1)"
[[ -f tools/linux-check/Makefile && $(git rev-parse --show-toplevel) == "$PWD" ]] ||
  fail "run from the Slopcore checkout root"
[[ ${CODEBUILD_RESOLVED_SOURCE_VERSION:-} =~ ^[0-9a-f]{40}$ &&
   $(git rev-parse HEAD) == "$CODEBUILD_RESOLVED_SOURCE_VERSION" ]] || fail "wrong checkout"

unset SLOP_LINUX_DIR SLOP_ROOTFS_IMG
export VECTOR=$1 DEBIAN_FRONTEND=noninteractive PATH="$PATH:/usr/sbin:/sbin"
packages=(qemu-system-misc device-tree-compiler zstd build-essential e2fsprogs)
apt=(apt-get -o Acquire::Retries=3 -o Acquire::http::Timeout=45 -o Acquire::https::Timeout=45)
"${apt[@]}" update -qq
"${apt[@]}" install -y "${packages[@]}"
dpkg-query -W "${packages[@]}"
guard_python
qemu-system-riscv64 --version
work=$(mktemp -d /tmp/slop-debian.XXXXXXXX)
git worktree add --quiet --detach "$work" "$CODEBUILD_RESOLVED_SOURCE_VERSION"
cd "$work"
bash scripts/build_dtbs.sh
image=build/debian/slop-debian-13-riscv64.ext4
mkdir -p build/debian
(
  cd build/linux
  release=https://github.com/bubblebabyboi/slopcore/releases/download/slop-linux-f2-2026-12-26
  for file in fw_jump.bin Image slop-debian-13-riscv64.ext4.zst; do
    curl -fsSL --proto '=https' --retry 5 --connect-timeout 20 --max-time 600 -o "$file" "$release/$file"
  done
  sha256sum -c --strict <<'EOF'
d98908b4ce2187b3a7e26b27f78747b03eb9bd2ee457e4e974d05a49649cacbf  fw_jump.bin
2c716086d2d280d70d0dde05903fc00b0238ad40fb05ad4d32c73cf5692a2fad  Image
5b06b971093808e89d4141acc086ddf785db673e9b582483261a24c36cfec8d3  slop-debian-13-riscv64.ext4.zst
EOF
)
zstd -dq --sparse --rm "build/linux/${image##*/}.zst" -o "$image"

# Read the rootfs builder's install line as data. Expand only its one glob.
spec=$(sed -n '/^install -o 1000 .*debian\/examples/,/examples\/"$/p' scripts/build_debian_rootfs.sh |
       sed 's/\\$//' | tr -d '\n')
read -r -a fields <<< "$spec"
n=${#fields[@]}
# shellcheck disable=SC2016 # The destination contains a literal $ROOT.
[[ $n -ge 9 && ${fields[*]:0:8} == 'install -o 1000 -g 1000 -m 644 sw/linux/debian/examples/*' &&
   ${fields[n-1]} == '"$ROOT/home/slop/examples/"' ]] || fail "unexpected examples install command"
files=(sw/linux/debian/examples/* "${fields[@]:8:n-9}")
dir=/home/slop/examples
debugfs -R "ls -p $dir" "$image" >build/before
for src in "${files[@]}"; do
  [[ $src =~ ^sw/[a-zA-Z0-9_./-]+$ && $src != *..* && -f $src && ! -L $src ]] || fail "invalid example: $src"
  git ls-files --error-unmatch -- "$src" >/dev/null
  dst=$dir/${src##*/}
  if grep -Fq "/${src##*/}/" build/before; then echo "rm $dst"; fi
  echo "write $src $dst"
  echo "set_inode_field $dst uid 1000"
  echo "set_inode_field $dst gid 1000"
  echo "set_inode_field $dst mode 0100644"
done >build/put-examples
debugfs -w -f build/put-examples "$image"

# debugfs can exit successfully even when an individual command failed.
# ls -p prints /inode/mode/uid/gid/name/size/. Check the regular-file bit too.
debugfs -R "ls -p $dir" "$image" >build/after
for src in "${files[@]}"; do
  name=${src##*/}
  grep -Fq "/100644/1000/1000/$name/" build/after || fail "missing or wrong metadata: $name"
  debugfs -R "cat $dir/$name" "$image" | cmp "$src" - || fail "bad readback: $name"
done
e2fsck -fn "$image"
echo "slop-ci: verified ${#files[@]} Debian example files"

make -C tools/linux-check
args=(--fresh --scale 4 --log console.log)
isa='cpu isa has no vectors'
if [[ $VECTOR == 1 ]]; then args+=(--vector); isa='cpu isa has zve64d'; fi
if ! build/linux-check/qemu_slop_check "${args[@]}" 2>&1 | tee check.log ||
   ! grep -Fq "PASS: $isa" check.log || ! grep -Fxq 'QEMU SLOP DEBIAN CHECK PASS' check.log; then
  if [[ -f console.log ]]; then tail -n 80 console.log; fi
  fail "Debian QEMU checks failed for VECTOR=$VECTOR"
fi
echo "slop-ci: PASS debian $VECTOR"
