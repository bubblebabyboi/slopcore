#!/bin/bash
# Setup of a Slopcore F2 playground on an f2.6xlarge (FPGA Developer AMI):
# aws-fpga runtime SDK, a bare-metal RISC-V GCC, ~/slopcore with slop_host, the
# Slopcore AFI, and ~/bin/slop-run (bare-metal programs, docs/PROGRAMMING.md) and
# ~/bin/slop-linux (Debian, docs/LINUX.md section 4). Rerun it to update
# ~/slopcore, slop_host and the helpers.
# Default: 250 MHz scalar. Set SLOP_AGFI=agfi-001832f8948ac0d11 for 100 MHz with vectors.
set -euo pipefail
AGFI=${SLOP_AGFI-agfi-0137d4febc74b170c}
[[ $AGFI =~ ^agfi-[0-9a-f]{17}$ ]] || { echo "Invalid SLOP_AGFI" >&2; exit 2; }
cd ~
[ -d aws-fpga ] || git clone -q -b v2.3.5 --depth 1 https://github.com/aws/aws-fpga.git aws-fpga
# shellcheck disable=SC1091  # aws-fpga's setup script
(cd aws-fpga && source sdk_setup.sh > ~/sdk_setup.log 2>&1)
sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq gcc-riscv64-unknown-elf make zstd tmux > /dev/null
if [ -d slopcore ]; then git -C slopcore pull -q --ff-only; else git clone -q https://github.com/bubblebabyboi/slopcore.git slopcore; fi
make -s -C slopcore/fpga/host SDK_DIR="$HOME/aws-fpga/sdk"

# Keep an explicit choice for later shells too, without putting it in .bashrc or
# the checkout. Both helpers must understand the override before installing either.
mkdir -p ~/bin
stage=$(mktemp -d "$HOME/bin/.slop-setup.XXXXXX")
trap 'rm -rf "$stage"' EXIT
for s in slop-run slop-linux; do
  src=slopcore/fpga/scripts/$s
  if [[ -n ${SLOP_AGFI-} ]]; then
    sed -E "/^AGFI=/s/agfi-[0-9a-f]{17}/$AGFI/" "$src" > "$stage/$s"
    grep -Fxq "AGFI=\${SLOP_AGFI-$AGFI}" "$stage/$s" ||
      { echo "$s does not support SLOP_AGFI in this checkout" >&2; exit 1; }
  else
    cp "$src" "$stage/$s"
  fi
  chmod +x "$stage/$s"
done
mv -f "$stage/slop-run" "$stage/slop-linux" ~/bin/
# shellcheck disable=SC2016  # $HOME expands in .bashrc
grep -q 'HOME/bin' ~/.bashrc || echo 'export PATH=$HOME/bin:$PATH' >> ~/.bashrc

mkdir -p ~/hello
[ -e ~/hello/hello.c ] || cat > ~/hello/hello.c <<'EOS'
#include "slop.h"

int main(void) {
  slop_printf("Hello, world! from the Slopcore RISC-V SoC on an AWS F2 FPGA\n");
  slop_printf("misa = 0x%lx, cycle = %lu\n", slop_csr_read(misa), slop_rdcycle());
  return 0;   /* prints "SLOP TEST PASS hello" and halts */
}
EOS
# Load the AFI unless the FPGA already has it (a load resets the FPGA).
loaded() {
  awk -v id="$AGFI" '$1=="AFI" && $2=="0" && $3==id && $4=="loaded" {ok=1} END {exit !ok}' <<< "$1"
}
slot=$(sudo fpga-describe-local-image -S 0 -H)
if ! loaded "$slot"; then
  sudo fpga-load-local-image -S 0 -I "$AGFI" -H > /dev/null
  slot=$(sudo fpga-describe-local-image -S 0 -H)
  loaded "$slot" || { echo "Slot 0 did not load $AGFI" >&2; exit 1; }
fi
echo SETUP_DONE
