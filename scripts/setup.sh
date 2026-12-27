#!/usr/bin/env bash
# Slopcore environment setup. Reports missing host tools, then fetches
# the pinned third-party sources (not committed) on request.
#   ./scripts/setup.sh             # report only
#   ./scripts/setup.sh --fetch-act # riscv-arch-test + matching Sail binary
#   ./scripts/setup.sh --fetch     # the same: these are all the sources today
set -euo pipefail
cd "$(dirname "$0")/.."

echo "== Host tools =="
for t in verilator python3 docker make git yosys; do
  if command -v "$t" >/dev/null; then echo "  ok       $t"; else
    echo "  MISSING  $t"; fi
done
if command -v riscv64-elf-gcc >/dev/null; then
  echo "  ok       riscv64-elf-gcc"
elif command -v riscv64-unknown-elf-gcc >/dev/null; then
  echo "  ok       riscv64-unknown-elf-gcc"
else
  echo "  MISSING  riscv64-elf-gcc or riscv64-unknown-elf-gcc"
fi
cat <<'EOF'
Install on macOS (Linux: use your distro equivalents):
  brew install verilator yosys riscv64-elf-gcc gh openssl@3
  # Ubuntu CI: apt-get install verilator yosys \
  #   gcc-riscv64-unknown-elf curl git make python3 libssl-dev zlib1g-dev
  # Only for the official tests that have to be generated: mise
  # (scripts/generate_act_tests.sh)

Pinned third-party sources (Phase 1, not needed for `make test`):
  riscv-arch-test 6af53584adc8b944fdc34c361988674870146d91
  sail-riscv      0.15 release (sail-riscv-Mac-arm64 on macOS)
ACT4 harness:    ./scripts/run_compliance.sh
EOF

fetch_act=0
case "${1:-}" in
  --fetch|--fetch-act) fetch_act=1 ;;
  "") ;;
  *) echo "unknown option: $1 (use --fetch or --fetch-act)" >&2; exit 2 ;;
esac

if [ "$fetch_act" = 1 ]; then
  clone_pin() { # dir url commit
    if [ ! -d "$1/.git" ]; then git clone "$2" "$1"; fi
    git -C "$1" checkout "$3"
    echo "pinned $1 @ $3"
  }
  mkdir -p third_party
  clone_pin third_party/riscv-arch-test \
    https://github.com/riscv-non-isa/riscv-arch-test.git \
    6af53584adc8b944fdc34c361988674870146d91
  if [ ! -x third_party/sail/bin/sail_riscv_sim ]; then
    case "$(uname -s)-$(uname -m)" in
      Darwin-arm64) sail_asset=sail-riscv-Mac-arm64.tar.gz
        sail_sha=be025dbf8226de49b89719b14b7a59aa15baef01ce41ddcd50f5fd85c2204ebc ;;
      Linux-x86_64) sail_asset=sail-riscv-Linux-x86_64.tar.gz
        sail_sha=8bb3626a6ce5d45c1d1fa7b907f9d9602cc23270883e470db5d6401f26a2e143 ;;
      Linux-aarch64|Linux-arm64) sail_asset=sail-riscv-Linux-aarch64.tar.gz
        sail_sha=52980f9afb50f2468c61589522d28ac97d74db36ad3fdcdb63b335f5c4286202 ;;
      *) echo "no prebuilt Sail 0.15 asset for $(uname -s)-$(uname -m)" >&2; exit 1 ;;
    esac
    mkdir -p third_party/sail
    curl -fsSL --retry 5 -o "third_party/$sail_asset" \
      "https://github.com/riscv/sail-riscv/releases/download/0.15/$sail_asset"
    echo "$sail_sha  third_party/$sail_asset" | shasum -a 256 -c -
    tar xzf "third_party/$sail_asset" -C third_party/sail --strip-components=1
    rm "third_party/$sail_asset"
  fi
fi
echo "Baseline check: run 'make test && make lint'"
