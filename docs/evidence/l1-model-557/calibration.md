# Load latency on the released FPGA

On January 1, 2027 UTC, the [250 MHz F2 release](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-250-l2-2026-12-31) ran the same binary six times, with L2 off, on, on, off, off and on. All 22 regions passed on each run. The 256 KiB random chain took **24.014 cycles per load** with L2 and **97.451** with bypass. Each median covers three runs and includes loop and measurement overhead.

These measurements use the released 64 KiB instruction and 32 KiB data caches. The 128 KiB row below is a program working set. No larger cache has been implemented or flashed.

| Random chain | Bypassed, cycles/load | L2 enabled, cycles/load |
|---|---:|---:|
| 16 KiB | 3.020 | 3.008 |
| 32 KiB | 3.099 | 3.022 |
| 64 KiB | 97.453 | 24.016 |
| 128 KiB | 97.435 | 24.014 |
| 256 KiB | 97.451 | 24.014 |
| 2 MiB | 97.498 | 24.008 |

## How the hardware run worked

The [DDR4 benchmark](../../../sw/bench/micro_dmem/main.c) uses one pointer per 64-byte line. It validates the permutation, warms it, follows 4,096 dependent loads and checks the ending node. The [loop](../../../sw/bench/micro_dmem/kernels.S) unrolls 64 loads per branch. These are bare-metal measurements on a two-lane scalar image built with Sv39 and both translation caches. Linux application timings are in the [release comparison](../f2-250mhz-db4b6aa0/README.md).

The image was `agfi-0fc649bfee983c436`, routed at `db4b6aa0` (the same source tree as `dd64013d`). The [30-second clock reading](board/clock.txt) was 250,000,419.3 Hz. The host verified each binary after loading it. The scratch marker stayed intact, all runs had zero traps, and L2 reported nonzero hits, misses and write-backs on the enabled runs. See [selected host lines](board/host.txt), [serial output](board/) with CR removed and [binary hashes](board/binaries.sha256).

The installed SDK from [f2096cf7](https://github.com/bubblebabyboi/slopcore/commit/f2096cf741c518899f12aa87fe209ca2a8ed9da5) created and built a C project outside the SDK with `slop new l2probe --lang c` and `slop build`. Its [binary ran on F2](board/sdk.uart) and returned 5,050. The board harness invoked the host directly. The CLI transport itself was tested separately with a stand-in.

The release's GCC 16.2.0 `-O3` profile-guided [CoreMark kit](https://github.com/bubblebabyboi/slopcore/releases/download/slop-linux-f2-250-l2-2026-12-31/coremark-250-o3-pgo.tar.gz) passed validation and performance again with L2 on. The [repeat](board/report.txt) measured 6.269258 CoreMark/MHz, 1,567.317016 iterations/s. It differs from the release by only 0.0094%. Keep the original score attached to that release.

## Model comparison

The 256 KiB test sets the two latency parameters. The modeled three-cycle dependent load adds ten cycles for the request, eight beats and replay on a miss. The nearest integer fits are `lat=84` and `l2lat=11`. These are effective settings for serial loads. Bus contention and pipelined traffic can behave differently.

At 2 MiB these settings alone predict 103.109 cycles with bypass and 30.109 with L2. The old model charged eight extra cycles on a small translation cache miss, even for a bare address covered by the hardware's larger table. [The MMU](../../../rtl/core/slop_mmu.sv) flags bare accesses as large mappings. [The load pipeline](../../../rtl/ooo/slop_ooo_mem.sv) checks a [32-entry table](../../../rtl/ooo/slop_ooo_pkg.sv) in parallel. With `utlb2m=32` the model predicts 97 and 24 cycles for the 2 MiB chain. This case helped diagnose the model and is not an independent accuracy test.

[The synthetic loop](chase.cpp) replays the address permutation and dependency chain at an aligned synthetic base. It measures between corresponding load retirements after warm-up. It omits setup, timer reads and the rest of the firmware. [All model rows](chase.tsv) include the previous latency assumptions.

From the repository root, with riscv64-elf GCC 16.2.0 and a C++17 compiler, run the following in Bash.

```bash
set -eu
d=docs/evidence/l1-model-557
mkdir -p build/557
make -C sw/bench/micro_dmem RISCV_PREFIX=riscv64-elf- VECTOR=0 \
  SLOP_CORE_HZ=250000000 OUT="$PWD/build/557/micro"
shasum -a 256 build/557/micro/micro_dmem.bin
c++ -std=c++17 -Wall -Wextra -O2 -Itools/core-model "$d/chase.cpp" \
  tools/core-model/{config,trace,predictor,inorder,ooo}.cpp -o build/557/chase
build/557/chase | cmp - "$d/chase.tsv"
```

On a dedicated F2 with the released image already loaded, check slot 0, 250 MHz, scalar mode and 4,096 KiB L2 with `slop_host --info`. Run the command below with `--l2` for enabled trials and omit it for controls.

```bash
sudo fpga/host/slop_host --bin build/557/micro/micro_dmem.bin --l2 \
  --verify --on-reboot exit --timeout 50 --exit 'SLOP TEST PASS micro_dmem'
```
