#!/usr/bin/env bash
# Offline scalar F2 build. Keep the profile data and ELF audit outside kit/.
set -euo pipefail
export LC_ALL=C
recipes=(normal frost)
if [[ ${1:-} == --release ]]; then
    recipes=(frost)
    shift
fi
[[ $# == 2 ]] || { echo "usage: $0 [--release] FROST_PROFILE_DIR NEW_OUTPUT_DIR" >&2; exit 2; }
app=$(cd "$(dirname "$0")" && pwd -P)
sdk=$(cd "$app/../../sdk" && pwd -P)
src=$(cd "${COREMARK_DIR:-$app/../../../third_party/coremark}" && pwd -P)
profiles=$(cd "${1:?need the profile directory}" && pwd -P)
out=${2:?need a new output directory}
prefix=${RISCV_PREFIX:-riscv64-elf-}
make=${MAKE:-make}
[[ $("$prefix"gcc -dumpfullversion) == 16.2.0 ]] || { echo 'Need RISC-V GCC 16.2.0' >&2; exit 1; }
# Never fetch or update a shared tree. Make verifies the EEMBC files by hash.
[[ $(cat "$src/.slop-fetched") == b56889a7bd9d5624fbeff2a73ba69878e6a9c146 ]] || exit 1

# twosigma/frost b19ce5990686354afcd169d1aa1e7ee79a63bce3, sw/apps/coremark.
(cd "$profiles" && sha256sum -c - <<'SUMS'
1b47d99d28de6813a3264dbf6add21248fef6f76dc35ec82ac5f4d492c1d7572  sw.elf-core_list_join.gcda
441163df9c4fcc9d5dc2b20d5d43f8dfd9b20a059513657a9a6ac95969ecdb93  sw.elf-core_main.gcda
2b8ff4cb4117d6a9fc28e7906f4f30e914434f57a892ff5f0bd29be64f96cafa  sw.elf-core_matrix.gcda
91a2195a7a1ad5755bd0f763e53934897895badb0afe3c2a7211752c777d44be  sw.elf-core_state.gcda
e5301f479b16fa1a442120fc341fcddf51b1cf7c0cba011cdb87f22921483c06  sw.elf-core_util.gcda
SUMS
)
mkdir "$out"
cd "$out"
mkdir kit
"$prefix"gcc --version >compiler.txt
arch=rv64imafd_zicsr_zicntr_zifencei_zba_zbb_zbc_zbs_zicond_zbkb_zbkc_zihintpause
tune="-O3 -funroll-loops -fno-pie -no-pie -fno-stack-protector -fno-unwind-tables
--param max-inline-insns-auto=200 -fira-algorithm=CB -fstrict-aliasing -fselective-scheduling
-fbranch-probabilities -fprofile-correction -Wno-missing-profile -Werror=coverage-mismatch -mtune=generic-ooo"
for recipe in "${recipes[@]}"; do
    for mode in validation performance; do
        name=$recipe-$mode
        mkdir "$name"
        (
            cd "$name"
            # GCC matches both relative source paths and the ELF basename.
            ln -s "$src" coremark
            ln -s "$app"/{core_portme.c,core_portme.h,fetch_coremark.sh} .
            args=(OPT=-O2)
            if [[ $recipe == frost ]]; then
                ln -s "$profiles"/sw.elf-core_{list_join,main,matrix,state,util}.gcda .
                args=("SLOP_MARCH=$arch" "OPT=${tune//$'\n'/ }" "CC=${prefix}gcc -fdump-ipa-profile-details")
            fi
            "$make" -f "$app/Makefile" all "SLOP_SDK=$sdk" "RISCV_PREFIX=$prefix" \
                OUT=. ELF=sw.elf COREMARK_DIR=coremark "COREMARK_RUN=$mode" VECTOR=0 \
                COREMARK_CLOCK_HZ=250000000 BENCH_ITERATIONS=25000 "${args[@]}" 2>&1 | tee build.log
            if [[ $recipe == frost ]]; then
                # The SDK and port have no profiles. Demand actual edge counts
                # in each benchmark unit despite -Wno-missing-profile.
                for unit in list_join main matrix state util; do
                    grep -q '^Read edge from ' "sw.elf-core_$unit.c".*.profile ||
                        { echo "No profile read for $unit" >&2; exit 1; }
                    if grep -q 'Profile info is missing' "sw.elf-core_$unit.c".*.profile; then
                        echo "Incomplete profile for $unit" >&2; exit 1
                    fi
                done
            fi
            cp coremark.bin "../kit/$name.bin"
            "$prefix"strings coremark.bin | grep '^-march=' >"../kit/$name.flags"
            [[ $(wc -l <"../kit/$name.flags") -eq 1 ]]
        )
    done
    cmp "kit/$recipe-performance.flags" "kit/$recipe-validation.flags"
done
cp "$app/check_f2.sh" "$src/LICENSE.md" kit/
if [[ ${#recipes[@]} == 1 ]]; then
    cp "$app/RELEASE.md" kit/README.md
    cp "$app/../../../LICENSE" kit/LICENSE-SLOPCORE
fi
# kit/ is a fresh directory. Include every file in the manifest.
(cd kit && sha256sum -- * >SHA256SUMS)
