#!/usr/bin/env bash
# One full-regression.yml Linux boot per disposable CodeBuild worker.
set -euo pipefail
if [[ -z ${CODEBUILD_BUILD_ID:-} || $EUID != 0 ]]; then
  echo "slop-ci: use a disposable CodeBuild worker" >&2
  exit 1
fi
# shellcheck source=scripts/aws-ci/run.sh disable=SC1091
source /tmp/slopcore-ci.sh
[[ $# == 2 && ($1 == 0 || $1 == 1) ]] || fail "expected VECTOR (0 or 1) and CORE"
case $2 in
  default)  tb=soc_rtl_tb;          threads=2 ;;
  inorder)  tb=soc_rtl_tb_inorder;  threads=2 ;;
  fpga)     tb=soc_rtl_tb_fpga;     threads=1 ;;
  ooo-fpga) tb=soc_rtl_tb_ooo_fpga; threads=1 ;;
  *) fail "expected default, inorder, fpga or ooo-fpga" ;;
esac
[[ -f sim/Makefile && -f rtl/core/slop_pkg.sv && $(git rev-parse --show-toplevel) == "$PWD" ]] ||
  fail "run from the Slopcore checkout root"
[[ ${CODEBUILD_RESOLVED_SOURCE_VERSION:-} =~ ^[0-9a-f]{40}$ &&
   $(git rev-parse HEAD) == "$CODEBUILD_RESOLVED_SOURCE_VERSION" ]] || fail "wrong checkout"

unset MMU MAX_CYCLES COMPILER VERILATOR_ROOT
export VECTOR=$1 DEBIAN_FRONTEND=noninteractive
work=$(mktemp -d /tmp/slop-linux.XXXXXXXX)
git worktree add --quiet --detach "$work" "$CODEBUILD_RESOLVED_SOURCE_VERSION"
cd "$work"
bash sim/test_run_linux_boot.sh
packages=(verilator build-essential clang device-tree-compiler)
apt=(apt-get -o Acquire::Retries=3 -o Acquire::http::Timeout=45 -o Acquire::https::Timeout=45)
"${apt[@]}" update -qq
"${apt[@]}" install -y --no-install-recommends "${packages[@]}"
dpkg-query -W "${packages[@]}"
guard_python

bash scripts/build_dtbs.sh
(
  cd build/linux
  release=https://github.com/bubblebabyboi/slopcore/releases/download/slop-linux-f2-2026-12-26
  for file in fw_jump.bin Image-initramfs; do
    curl -fsSL --proto '=https' --retry 5 --connect-timeout 20 --max-time 180 -o "$file" "$release/$file"
  done
  sha256sum -c --strict <<'EOF'
d98908b4ce2187b3a7e26b27f78747b03eb9bd2ee457e4e974d05a49649cacbf  fw_jump.bin
2e55185b25b8abb67318d24f86f455ad2ae259a22528f478303072e148d03aac  Image-initramfs
EOF
)

sim=build/sim-v$VECTOR/$tb
make -C sim BJOBS=4 "../$sim" \
  VERILATOR="verilator --threads $threads -Wno-UNOPTTHREADS --compiler clang -MAKEFLAGS CXX=clang++ -MAKEFLAGS LINK=clang++"

# Stream the actual UART to CloudWatch even if CodeBuild times out. The
# harness flushes every byte. Keep the boot checker's exit status separately.
uart=linux-boot-uart.log
echo "slop-ci: booting $sim"
bash sim/run_linux_boot.sh "$sim" build/linux "$uart" >boot.log 2>&1 &
pid=$!
while [[ ! -f $uart ]] && kill -0 "$pid" 2>/dev/null; do sleep 1; done
if [[ -f $uart ]]; then tail -n +1 -f --pid="$pid" "$uart"; fi
status=0
wait "$pid" || status=$?
printf '\n'
cat boot.log
dtb=slop-sim.dtb
if [[ $VECTOR == 1 ]]; then dtb=slop-sim-v.dtb; fi
if [[ $status != 0 ]] || ! grep -aFq SLOP_LINUX_BOOT_OK "$uart" ||
   ! grep -Fq "LINUX BOOT PASS with $dtb: SOC RTL TB PASS (exit string at " boot.log; then
  if [[ -f $uart.stdout ]]; then tail -n 60 "$uart.stdout"; fi
  fail "Linux boot failed on $sim"
fi
echo "slop-ci: PASS linux $VECTOR $2"
