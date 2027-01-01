<p align="center">
  <img src="docs/assets/slop-logo.png" alt="Slopcore — open RV64GC system-on-chip" width="820">
</p>

<p align="center">
  <a href="https://d2d52grn2tqbsv.cloudfront.net/#rtl"><img alt="RTL regression" src="https://d2d52grn2tqbsv.cloudfront.net/rtl.svg"></a>
  <a href="https://d2d52grn2tqbsv.cloudfront.net/#core"><img alt="In-house core regression" src="https://d2d52grn2tqbsv.cloudfront.net/core.svg"></a>
  <a href="https://d2d52grn2tqbsv.cloudfront.net/#isa"><img alt="RISC-V ISA tests" src="https://d2d52grn2tqbsv.cloudfront.net/isa.svg"></a>
  <a href="https://d2d52grn2tqbsv.cloudfront.net/#act"><img alt="Architecture tests and waivers" src="https://d2d52grn2tqbsv.cloudfront.net/act.svg"></a>
  <a href="https://d2d52grn2tqbsv.cloudfront.net/#f2"><img alt="Debian evidence for the December 30 AWS F2 release" src="https://d2d52grn2tqbsv.cloudfront.net/f2.svg"></a>
  <a href="https://d2d52grn2tqbsv.cloudfront.net/#license"><img alt="Project licence" src="https://d2d52grn2tqbsv.cloudfront.net/license.svg"></a>
</p>

# Slopcore

Slopcore is an open, from-scratch RISC-V system-on-chip for the AWS F2 FPGA.
It has an in-house 64-bit application core and boots Debian. You can
[simulate the current core](#1-in-simulation-any-linux-or-macos-machine)
or [boot Debian on an F2](#boot-debian-on-your-own-f2) with the public FPGA image.

## Results

As of 2027-01-01.

| What | Result | Source |
|---|---|---|
| **CoreMark on AWS F2** | **6.268471 CoreMark/MHz** and **1,567.12 CoreMark/s** at 250 MHz with the 4 MiB L2 enabled. GCC 16.2.0 `-O3` with profile-guided optimization, 25,000 iterations on one scalar core. | [Measurements](docs/evidence/f2-250mhz-f79d7c66/README.md#coremark) · [Binaries and checksums](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-250-d128-2027-01-01) |
| **riscv-tests** | 123 of 123, with the normal and with the F2 settings | [`COMPLIANCE.md`](docs/COMPLIANCE.md) |
| **RISC-V ACT** (official architecture tests) | 665 of 670, and 2,720 of 2,729 with the vector unit, with the normal and with the F2 settings. The others are [explained](sw/act4-core/waivers.txt), none is a known bug | [run](https://github.com/bubblebabyboi/slopcore/actions/runs/52463479606), [`COMPLIANCE.md`](docs/COMPLIANCE.md) |
| **Directed out-of-order core tests** | 980 of 980 passed with vectors off and 1,027 of 1,027 with vectors on in each configuration (`ooo-open`, `ooo-alone`, `ooo-fpga`). | [AWS checks](docs/evidence/f2-250mhz-f79d7c66/README.md#regression-checks) |
| **Linux 6.12 in simulation** | With vectors off, the out-of-order core booted in 65.4 million cycles, or 65.7 million with F2 settings. Both boots passed without kernel errors or warnings. | [CI boot counts](docs/evidence/f2-250mhz-f79d7c66/ci.tsv) |
| **Debian 13 on AWS F2** | All 23 guest checks passed with L2 enabled. A file written by the guest survived shutdown, disk save and reboot. | [Boot and disk checks](docs/evidence/f2-250mhz-f79d7c66/README.md#hardware-checks) |
| **FPGA image for AWS F2** | **250 MHz** measured on F2. The design uses 111,278 customer LUTs and 128 UltraRAM blocks. | [Timing and area](docs/evidence/f2-250mhz-f79d7c66/timing.md) · [Load the image](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-250-d128-2027-01-01) |

### Debian performance on F2

With the 4 MiB L2 enabled, gzip took **27.7% less time** on the new image. Its L1 data misses fell from 25.02 to 3.30 per thousand retired instructions. The table compares elapsed time across the December 31 and January 1 images. The last column shows the new image with L2 bypassed.

| Workload | Previous 32 KiB, L2 on | 128 KiB, L2 on | Time change | 128 KiB, L2 off |
|---|---:|---:|---:|---:|
| Debian login | 34.9 s | 32.9 s | -5.73% | 36.8 s |
| GCC | 6.086 s | 5.779 s | -5.05% | 9.641 s |
| Python | 2.589 s | 2.499 s | -3.44% | 3.418 s |
| gzip | 4.091 s | 2.957 s | -27.71% | 3.796 s |
| SSH | 1.261 s | 1.191 s | -5.54% | 1.554 s |

We measured three boots per mode and three runs of each program per boot. The table shows medians. The observed ranges for Python and SSH overlapped across images. The [detailed results](docs/evidence/f2-250mhz-f79d7c66/README.md#debian-workloads) include the first pass, timing ranges and counters. CoreMark ran bare metal with address translation inactive.

The [250 MHz release](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-250-d128-2027-01-01) runs the two-lane out-of-order core with Sv39, both translation caches, branch prediction, event counters and the block timer.
It has no vector unit. Rebuild programs that use vector instructions for RV64GC or use the [earlier 100 MHz vector image](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-2026-12-26).

## The design

| Part | |
|---|---|
| Instruction set | RV64GC, bit manipulation (B), Zicond, AES and SHA-2 instructions (Zbk\*, Zkn\*); vectors as an option |
| Core | Out of order: up to two instructions per cycle from a window of 32. Loads start their users early, the data cache goes on behind a miss, fetch runs ahead of the instruction cache. Tested on F2 |
| Branch prediction | learns from the branches before, guesses indirect jumps, return stack |
| First-level caches | 64 KiB for code and 128 KiB for data on this F2 image. The default RTL build uses 32 KiB for data. |
| Second-level cache | 4 MiB on the current F2 image. Pass `--l2` to enable it. The host bypasses it by default. |
| Address translation | Sv39, 32 pages, behind them 2,048 more in block RAM |
| Privilege | M, S and U mode, physical memory protection (PMP), no hypervisor |
| Vectors | [an option of the build](docs/CORE.md#with-or-without-the-vector-unit), off by default. RVV 1.0 (Zve64d): 512-bit registers, integers and floating point up to 64 bits, no FP16 |
| System | one core, timer, interrupt controller, UART, boot ROM |

```text
 +-----------------------------------------------------------------------+
 | slop_soc_top                                                          |
 |                                                                       |
 |  +-----------------------------------------------------------------+  |
 |  | slop_cpu                                                        |  |
 |  |  out-of-order core, window of 32, branch prediction             |  |
 |  |  RV64IMAFDC B Zicond Zbk*/Zkn*                                  |  |
 |  |  option: RVV 1.0 (Zve64d, VLEN 512), shares the FPU             |  |
 |  |  Sv39 MMU, PMP, CSRs, traps                                     |  |
 |  |  L1 I$ + D$ (write-back)                                        |  |
 |  +---------------------+-------------------------------------------+  |
 |                        | memory bus                                   |
 |  +---------------------v-------------------------------------------+  |
 |  | fabric: boot ROM 0x1000 | CLINT 0x0200_0000 | PLIC 0x0C00_0000  |  |
 |  | UART 16550 0x1000_0000 | RAM 0x8000_0000 (external)             |  |
 |  +-----------------------------------------------------------------+  |
 +-----------------------------------------------------------------------+
                  |                                  |
        Verilator simulation                AWS F2 FPGA (VU47P)
        soc_rtl_tb, core_tb                 CL wrapper, DDR4 + HBM,
                                            virtual UART, host tool
```

Key files: [`rtl/ooo/slop_ooo_core.sv`](rtl/ooo/slop_ooo_core.sv),
[`rtl/core/slop_cpu.sv`](rtl/core/slop_cpu.sv),
[`rtl/soc/slop_soc_top.sv`](rtl/soc/slop_soc_top.sv),
[`rtl/fpga/slop_fpga_top.sv`](rtl/fpga/slop_fpga_top.sv),
[`fpga/cl_slop/`](fpga/cl_slop/). Design records:
[`docs/CORE.md`](docs/CORE.md) · [`docs/SPEC.md`](docs/SPEC.md) ·
[`docs/FPGA_F2.md`](docs/FPGA_F2.md) · [FPGA timing comparison](fpga/f0/README.md) ·
[`docs/PERFORMANCE.md`](docs/PERFORMANCE.md) ·
[`docs/CORE_MODEL.md`](docs/CORE_MODEL.md) ·
[`docs/OOO_CIRCUITS.md`](docs/OOO_CIRCUITS.md) ·
[`docs/OOO_DESIGN.md`](docs/OOO_DESIGN.md).

## Run it yourself

### 1. In simulation (any Linux or macOS machine)

You need Verilator (5.020 or newer) and a bare-metal RISC-V GCC, 13 or
newer (`riscv64-elf-gcc` or `riscv64-unknown-elf-gcc`). `make test` also
needs `tclsh`, which macOS has, and `make core-test` OpenSSL's C library, zlib
and the Berkeley SoftFloat sources.
`./scripts/install_deps.sh` installs them (Homebrew on macOS, apt on
Ubuntu 24.04 or newer and Debian 13).

```sh
git clone https://github.com/bubblebabyboi/slopcore.git
cd slopcore
./scripts/install_deps.sh          # once; then in every shell: source deps/env.sh

make lint                          # Verilator lint of all RTL
make test                          # quick unit and host-tool tests
make -C sim examples               # build the example C programs and run each on the RTL SoC
make core-test                     # full core + SoC regression (long)
```

Run SHA-256, AES-128 and X25519 on the full RTL SoC:

```sh
make -C sim socrtl                 # known answers -> "SOC CPU PASS"
```

Upstream compliance and the Linux boot are longer runs:
[`sim/run_riscv_tests.sh`](sim/run_riscv_tests.sh),
[`sw/act4-core/README.md`](sw/act4-core/README.md) (ACT), and
[`sw/linux/README.md`](sw/linux/README.md) (Linux 6.12 on `soc_rtl_tb`).

Both cores include the Sv39 MMU by default. Keep it enabled for Linux.
For firmware that uses physical addresses only, run
`make -C sim MMU=0 VECTOR=0 nommu` or pass `--no-mmu` when building an F2 image.
The [physical-address build](docs/CORE.md#physical-address-build) keeps memory
protection and removes both translation caches and the page-table walker.

### 2. On a real FPGA (AWS EC2 F2)

The whole SoC is published as a public Amazon FPGA Image. On an
`f2.6xlarge` (us-east-1, ~$2/h — stop it when done):

```sh
# AWS FPGA runtime SDK
git clone -b v2.3.5 https://github.com/aws/aws-fpga ~/aws-fpga
cd ~/aws-fpga && source sdk_setup.sh

# load Slopcore onto the FPGA
sudo fpga-load-local-image -S 0 -I agfi-0baa841917b700cf5 -H

# build the host tool and run a program
git clone https://github.com/bubblebabyboi/slopcore ~/slopcore && cd ~/slopcore
make -C fpga/host SDK_DIR=$HOME/aws-fpga/sdk
sudo fpga/host/slop_host --bin path/to/program.bin --l2
```

`slop_host` loads your image into the FPGA's DDR4, releases the SoC,
streams its UART to your terminal (`--stdin` sends your keyboard to it),
stops on a pass/fail marker, and reports the **measured core clock**.
`--load` / `--save` move data into and out of any of the 64 GiB of DDR4
and 16 GiB of HBM. Full walkthrough:
[`docs/FPGA_F2.md` → Flash Slopcore on your own F2](docs/FPGA_F2.md#flash-slopcore-on-your-own-f2).

## Boot Debian on your own F2

A real Debian 13 with gcc, on Slopcore, on an FPGA in your own AWS account.

Launch an `f2.6xlarge` in us-east-1 from the AWS **FPGA Developer AMI**,
log in as `ubuntu` and use the image ID and tag together. On a fresh instance, run

```sh
export SLOP_AGFI=agfi-0baa841917b700cf5
curl -fsSL https://raw.githubusercontent.com/bubblebabyboi/slopcore/9137ae7ce8b8faa9ad2c768de70c78f239351edb/fpga/scripts/f2_playground_setup.sh | bash
tmux
~/bin/slop-linux --tag slop-linux-f2-250-d128-2027-01-01 --disk "$HOME/slop-disk-f79d7c66.ext4" -- --l2
```

Log in as `slop` with password `slop`. Use `sudo poweroff` to save your disk.
The system has no network. The host scrubs DDR4 and loads the 8 GiB disk
before OpenSBI starts Linux 6.12. See the [Linux guide](docs/LINUX.md)
for compiling programs, using HBM and moving files.

Keep `-- --l2` to enable the 4 MiB cache. Omit it to run the same image with L2 bypassed.
The command names a separate disk to preserve earlier installations. The
[launcher defaults](fpga/scripts/slop-linux) and the AWS F2 badge still point to the
[December 30 release](docs/evidence/f2-250mhz-release-2026-12-30/README.md).

## Write code for Slopcore

Slopcore comes with a small bare-metal SDK ([`sw/sdk/`](sw/sdk/)): startup
code, a header (`slop.h`) with the memory map, UART `printf`, timers
and interrupts and cycle counters, ready-made AES, SHA-2, HMAC and CRC-32
functions (not reviewed for side channels yet), and C functions for the
instructions behind them. The [earlier 250 MHz image](docs/evidence/f2-250mhz-d75fbde8/README.md#linux-and-memory) ran all nine scalar examples, including
`event_counters` and `block_timer`. The `hbm_touch` example requires the F2
memory map. The `vector_dot` example requires a vector build.

```sh
cp -r sw/sdk/template myprog && cd myprog   # main.c + Makefile
make            # -> build/myprog.elf, .bin (flat image), .dis (disassembly)
make run        # run on the RTL SoC simulator
```

```c
#include "slop.h"
#include "slop_crypto_lib.h"

int main(void) {
  uint8_t digest[32];
  uint64_t t0 = slop_rdcycle();
  slop_sha256("hello", 5, digest);
  slop_printf("SHA-256 took %lu cycles: ", slop_rdcycle() - t0);
  slop_print_hex(digest, 32);
  slop_putc('\n');
  return 0;                     // prints "SLOP TEST PASS <name>"
}
```

Worked examples ([`sw/examples/`](sw/examples/), each self-checking and
part of the regression):

| Example | Shows |
|---|---|
| `hello` | UART output, `misa`, cycle/instret counters |
| `timer_irq` | CLINT timer + software interrupts, `wfi` |
| `sha256` | SHA-256 with the SDK's crypto library vs plain C |
| `aes` | encrypting a message with AES-GCM and AES-CTR |
| `crypto_instr` | every AES, SHA and carry-less multiply instruction from C |
| `vector_dot` | RVV 1.0 vector code vs scalar, requires the optional vector unit |
| `fp_math` | IEEE-754 double precision, rounding modes, FMA |
| `event_counters` | branches, wrong guesses and cache misses while a block of C code runs |
| `block_timer` | how long a block of C code takes, to the cycle |
| `hbm_touch` | F2 only: the 16 GiB of HBM and DDR4 beyond 128 MiB from bare-metal C ([`docs/PROGRAMMING.md` §8.1](docs/PROGRAMMING.md#81-the-f2-memory-map-64-gib-ddr4-and-16-gib-hbm)) |

The programmer's guide — toolchain, memory map, SDK API, running in
simulation and on F2, cryptography, interrupts, vector, performance counters
and gotchas — is [`docs/PROGRAMMING.md`](docs/PROGRAMMING.md). Every control
and status register is listed in [`docs/CSRS.md`](docs/CSRS.md).

## Repository layout

```text
rtl/ooo/       The RV64GC core: out of order, two instructions per cycle
rtl/core/      Its units: FPU, vector unit, MMU, instruction cache, predictors, and more
rtl/soc/       SoC top, fabric, CLINT, PLIC, UART, boot ROM
rtl/fpga/      FPGA top, memory-bus -> AXI4 bridge, OCL registers
fpga/          AWS F2 Custom Logic (cl_slop), build scripts, host runtime (slop_host)
sw/sdk/        Bare-metal SDK (slop.h, startup, drivers, template)
sw/examples/   Self-checking example programs
sw/            Firmware tests, Linux/OpenSBI inputs, ACT configs
tb/            Verilator C++ testbenches and SV harnesses
sim/           Simulation targets and suite runners
tools/         C++ tools: core model, test generators, benchmark runner
regs/          Control and status registers in SystemRDL
scripts/       Setup, builds, synthesis helpers
docs/          Specs, guides, plans, and evidence/
```

## Licence

Original Slopcore code and documentation are licensed under the **GNU
General Public License v3.0** — see [LICENSE](LICENSE). External cores and
tools under `third_party/` keep their own licences.

The Slopcore logo is an original project mark, not an official RISC-V logo.
Its lettering is based on Varela Round (SIL Open Font License 1.1).
"RISC-V" is used descriptively for the instruction-set target.
