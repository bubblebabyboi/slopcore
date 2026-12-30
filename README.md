<p align="center">
  <img src="docs/assets/slop-logo.png" alt="Slopcore — open RV64GC system-on-chip" width="820">
</p>

<p align="center">
  <a href="https://github.com/bubblebabyboi/slopcore/actions/workflows/regression.yml"><img alt="RTL regression" src="https://github.com/bubblebabyboi/slopcore/actions/workflows/regression.yml/badge.svg"></a>
  <a href="https://github.com/bubblebabyboi/slopcore/actions/workflows/core-regression.yml"><img alt="Core regression" src="https://github.com/bubblebabyboi/slopcore/actions/workflows/core-regression.yml/badge.svg"></a>
  <img alt="riscv-tests: 123/123" src="https://img.shields.io/badge/riscv--tests-123%2F123-brightgreen">
  <img alt="ACT: 2720/2729, nine waivers" src="https://img.shields.io/badge/ACT-2720%2F2729%20(9%20waivers)-yellowgreen">
  <img alt="AWS F2: Debian boots" src="https://img.shields.io/badge/AWS%20F2-Debian%20boots-brightgreen">
  <a href="LICENSE"><img alt="Licence: GPLv3" src="https://img.shields.io/badge/licence-GPLv3-57D0B8"></a>
</p>

# Slopcore

Slopcore is an open, from-scratch RISC-V system-on-chip for the AWS F2 FPGA.
It has an in-house 64-bit application core and boots Debian. You can
[simulate the current core](#1-in-simulation-any-linux-or-macos-machine)
or [boot Debian on an F2](#boot-debian-on-your-own-f2) with the public FPGA image.

## Results

As of 2026-12-30.

| What | Result | Source |
|---|---|---|
| **CoreMark on AWS F2** | **6.269 per MHz** and **1,567.20 CoreMark/s** at 250 MHz. GCC 16.2.0 `-O3` with FROST profiles, 25,000 iterations on one scalar core. | [Hardware log](docs/evidence/f2-250mhz-coremark-2026-12-30/README.md) · [Release kit](https://github.com/bubblebabyboi/slopcore/releases/download/slop-linux-f2-250-2026-12-30/coremark-250-o3-frost.tar.gz) · [SHA-256](https://github.com/bubblebabyboi/slopcore/releases/download/slop-linux-f2-250-2026-12-30/coremark-250-o3-frost.tar.gz.sha256) |
| **riscv-tests** | 123 of 123, with the normal and with the F2 settings | [`COMPLIANCE.md`](docs/COMPLIANCE.md) |
| **RISC-V ACT** (official architecture tests) | 665 of 670, and 2,720 of 2,729 with the vector unit, with the normal and with the F2 settings. The others are [explained](sw/act4-core/waivers.txt), none is a known bug | [run](https://github.com/bubblebabyboi/slopcore/actions/runs/52463479606), [`COMPLIANCE.md`](docs/COMPLIANCE.md) |
| **Directed out-of-order core tests** | 979 of 979 passed with vectors off and 1,026 of 1,026 with vectors on in each configuration (`ooo-open`, `ooo-alone`, `ooo-fpga`). | [CI run](https://github.com/bubblebabyboi/slopcore/actions/runs/52815486865) |
| **Linux 6.12 in simulation** | With vectors off, the out-of-order core booted in 65.4 million cycles, or 65.7 million with F2 settings. Both boots passed without kernel errors or warnings. | [Default](https://github.com/bubblebabyboi/slopcore/actions/runs/52597463574/job/162755060950) · [F2 settings](https://github.com/bubblebabyboi/slopcore/actions/runs/52597463574/job/162755060986) |
| **Debian 13 on AWS F2** | Login prompt after about 47 s. All 23 checks passed. A second run verified reboot, disk save and reload. | [Release log](docs/evidence/f2-250mhz-release-2026-12-30/README.md) · [Persistence and OpenSSL](docs/evidence/f2-250mhz-acceptance-2026-12-30/README.md) |
| **FPGA image for AWS F2** | **250 MHz** measured. Tested 64 GiB DDR4 and 16 GiB HBM with zero errors. 106,578 LUTs including 51,116 in the CPU. | [Hardware log](docs/evidence/f2-250mhz-release-2026-12-30/README.md) |

The [release build](sw/bench/coremark/RELEASE.md) scored **8.70% higher** than the SDK default (`-O2`) in paired CoreMark runs on the same FPGA. The compiler flags, target ISA and branch profiles changed together. CoreMark runs bare metal with address translation inactive.

The [250 MHz release](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-250-2026-12-30) runs the two-lane out-of-order core with Sv39, branch prediction, event counters and the block timer. Both translation caches are enabled.
It has no vector unit. Rebuild programs that use vector instructions for RV64GC or use the [earlier 100 MHz vector image](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-2026-12-26).

## The design

| Part | |
|---|---|
| Instruction set | RV64GC, bit manipulation (B), Zicond, AES and SHA-2 instructions (Zbk\*, Zkn\*); vectors as an option |
| Core | Out of order: up to two instructions per cycle from a window of 32. Loads start their users early, the data cache goes on behind a miss, fetch runs ahead of the instruction cache. Tested on F2 |
| Branch prediction | learns from the branches before, guesses indirect jumps, return stack |
| First-level caches | 64 KiB for code, 32 KiB for data |
| Second-level cache | optional, off by default |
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
sudo fpga-load-local-image -S 0 -I agfi-0137d4febc74b170c -H

# build the host tool and run a program
git clone https://github.com/bubblebabyboi/slopcore ~/slopcore && cd ~/slopcore
make -C fpga/host SDK_DIR=$HOME/aws-fpga/sdk
sudo fpga/host/slop_host --bin path/to/program.bin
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
log in as `ubuntu`, and:

```sh
curl -fsSL https://raw.githubusercontent.com/bubblebabyboi/slopcore/main/fpga/scripts/f2_playground_setup.sh | bash
tmux                  # recommended: keeps the session alive if SSH drops
~/bin/slop-linux     # downloads the release, loads the AFI, boots to the login prompt
# log in as slop / slop; gcc, numactl --membind=1 ./prog (HBM), ...
# sudo poweroff saves your disk (~/slop-disk.ext4) for the next slop-linux
```

[`slop-linux`](fpga/scripts/slop-linux) boots OpenSBI + Linux 6.12
with the Debian disk from the release `slop-linux-f2-250-2026-12-30`. The
login prompt appeared about 47 s after the core started. Allow extra time for
the host to scrub DDR4 and load the 8 GiB disk. The system has no network.
If you already have a disk, use `~/bin/slop-linux --disk "$HOME/slop-disk-250.ext4"`
to keep it and start with the new scalar examples. See [the Linux guide](docs/LINUX.md)
for compiling programs, using HBM and moving files.

## Write code for Slopcore

Slopcore comes with a small bare-metal SDK ([`sw/sdk/`](sw/sdk/)): startup
code, a header (`slop.h`) with the memory map, UART `printf`, timers
and interrupts and cycle counters, ready-made AES, SHA-2, HMAC and CRC-32
functions (not reviewed for side channels yet), and C functions for the
instructions behind them. The 250 MHz image runs all nine scalar examples, including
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
