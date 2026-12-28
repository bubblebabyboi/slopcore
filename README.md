<p align="center">
  <img src="docs/assets/slop-logo.png" alt="Slopcore — open RV64GCV system-on-chip" width="820">
</p>

<p align="center">
  <a href="https://github.com/bubblebabyboi/slopcore/actions/workflows/regression.yml"><img alt="RTL regression" src="https://github.com/bubblebabyboi/slopcore/actions/workflows/regression.yml/badge.svg"></a>
  <a href="https://github.com/bubblebabyboi/slopcore/actions/workflows/core-regression.yml"><img alt="Core regression" src="https://github.com/bubblebabyboi/slopcore/actions/workflows/core-regression.yml/badge.svg"></a>
  <img alt="riscv-tests: 123/123" src="https://img.shields.io/badge/riscv--tests-123%2F123-brightgreen">
  <img alt="ACT: 2720/2729, nine waivers" src="https://img.shields.io/badge/ACT-2720%2F2729%20(9%20waivers)-yellowgreen">
  <img alt="AWS F2: Debian boots" src="https://img.shields.io/badge/AWS%20F2-Debian%20boots-brightgreen">
  <img alt="nangate45 whole-SoC GDS" src="https://img.shields.io/badge/nangate45-whole--SoC%20GDS-blue">
  <a href="LICENSE"><img alt="Licence: GPLv3" src="https://img.shields.io/badge/licence-GPLv3-57D0B8"></a>
</p>

# Slopcore

Slopcore is an open, from-scratch RISC-V system-on-chip. It is built
around an in-house 64-bit application core and boots Debian on a real
FPGA in the cloud. This page holds the current results; each one comes
from a test in this repository or from a dated log in
[`docs/evidence/`](docs/evidence/README.md).

## Results

As of 2026-12-28.

| What | Result | Source |
|---|---|---|
| **CoreMark** | **5.48 per MHz** in simulation, 3.95 with the in-order core | [`PERFORMANCE.md`](docs/PERFORMANCE.md#coremark-over-time) |
| **riscv-tests** | 123 of 123 on both cores, with the normal and with the F2 settings | [`COMPLIANCE.md`](docs/COMPLIANCE.md) |
| **RISC-V ACT** (official architecture tests) | 2,720 of 2,729 on both cores, with the normal and with the F2 settings. The other nine are [explained](sw/act4-core/waivers.txt), none is a known bug | [run](https://github.com/bubblebabyboi/slopcore/actions/runs/52258249796), [`COMPLIANCE.md`](docs/COMPLIANCE.md) |
| **Own core tests** | on the in-order core 132 programs, 815 of 815 runs pass in each of six settings; on the out-of-order core 1,014 of 1,014 runs, with the normal and with the F2 settings, compared with the in-order core | [CI](https://github.com/bubblebabyboi/slopcore/actions/workflows/core-regression.yml) |
| **Linux 6.12 in simulation** | boots without kernel errors in 74.2 million cycles, 74.6 million with the F2 settings; on the in-order core in 82.0 and 83.5 million | [run](https://github.com/bubblebabyboi/slopcore/actions/runs/52258249796), [`sw/linux`](sw/linux/README.md) |
| **Debian 13 on AWS F2** | login prompt after 3 min 58 s, 25 of 25 checks, files on the disk survive a power-off | [log](docs/evidence/f2-100mhz-release-2026-12-26/README.md) |
| **FPGA image for AWS F2** | 100 MHz measured, 64 GiB of DDR4 and 16 GiB of HBM tested without an error, 131,424 LUTs (10.1% of the chip) | [log](docs/evidence/f2-100mhz-release-2026-12-26/README.md) |
| **Chip layout** (nangate45) | 100 MHz met (up to 107.9 MHz), 0 routing errors in OpenROAD's check; KLayout's rules mark 179 places | [log](docs/evidence/README.md) |

Everything in simulation is the out-of-order core, the default, where nothing else is said.
**The FPGA image and the chip layout have the in-order core**, and they are older than the
code on `main`:

- **FPGA image:** published 2026-12-26.
- **Chip layout:** 2026-10-21. nangate45 is an open research process, and nothing
  has been made as a real chip.
- Both have an earlier version of it: one instruction per cycle, no branch prediction,
  caches of 8 and 16 KiB, address translation without the 2,048 pages in block
  RAM, no event counters and no block timer. The CoreMark above is not theirs:
  the core of that time started at 1.39 per MHz in simulation.
- Both still contain the hash engine and the hypervisor extension, which were
  removed on 2026-12-26.

## The design

| Part | |
|---|---|
| Instruction set | RV64GC, bit manipulation (B), Zicond, AES and SHA-2 instructions (Zbk\*, Zkn\*), RVV 1.0 vectors (Zve64d) |
| Out-of-order core | The default. Up to two instructions per cycle from a window of 32, loads start their users early, the data cache goes on behind a miss, fetch runs ahead of the instruction cache. Tested in simulation |
| In-order core | 5 stages, up to two instructions per cycle. Build option `+define+SLOP_INORDER`. The FPGA image and the chip layouts have it, and the tests of the other core compare with it |
| Branch prediction | learns from the branches before, guesses indirect jumps, return stack |
| First-level caches | 32 KiB for code, 32 KiB for data |
| Second-level cache | optional, off by default |
| Address translation | Sv39, 32 pages, behind them 2,048 more in block RAM |
| Privilege | M, S and U mode, physical memory protection (PMP), no hypervisor |
| Vectors | 512-bit registers, integers and floating point up to 64 bits, no FP16 |
| System | one core, timer, interrupt controller, UART, boot ROM |

```text
 +-----------------------------------------------------------------------+
 | slop_soc_top                                                          |
 |                                                                       |
 |  +-----------------------------------------------------------------+  |
 |  | slop_cpu                                                        |  |
 |  |  out-of-order core, window of 32, branch prediction             |  |
 |  |  RV64IMAFDC B Zicond Zbk*/Zkn*                                  |  |
 |  |  RVV 1.0 (Zve64d, VLEN 512) on a multi-cycle shared FPU         |  |
 |  |  Sv39 MMU, PMP, CSRs, traps                                     |  |
 |  |  L1 I$ + D$ (write-back)                                        |  |
 |  +---------------------+-------------------------------------------+  |
 |                        | memory bus                                   |
 |  +---------------------v-------------------------------------------+  |
 |  | fabric: boot ROM 0x1000 | CLINT 0x0200_0000 | PLIC 0x0C00_0000  |  |
 |  | UART 16550 0x1000_0000 | RAM 0x8000_0000 (external)             |  |
 |  +-----------------------------------------------------------------+  |
 +-----------------------------------------------------------------------+
        |                         |                          |
   Verilator sims          AWS F2 FPGA (VU47P)        OpenROAD / ORFS
   (soc_rtl_tb, core_tb)   CL wrapper, DDR4 + HBM,     nangate45 GDS
                           virtual UART, host tool
```

Key files: [`rtl/ooo/slop_ooo_core.sv`](rtl/ooo/slop_ooo_core.sv),
[`rtl/core/slop_core.sv`](rtl/core/slop_core.sv) (in-order),
[`rtl/soc/slop_soc_top.sv`](rtl/soc/slop_soc_top.sv),
[`rtl/fpga/slop_fpga_top.sv`](rtl/fpga/slop_fpga_top.sv),
[`fpga/cl_slop/`](fpga/cl_slop/). Design records:
[`docs/CORE.md`](docs/CORE.md) · [`docs/SPEC.md`](docs/SPEC.md) ·
[`docs/SOC_AREA.md`](docs/SOC_AREA.md) · [`docs/FPGA_F2.md`](docs/FPGA_F2.md) ·
[`docs/PERFORMANCE.md`](docs/PERFORMANCE.md) ·
[`docs/CORE_MODEL.md`](docs/CORE_MODEL.md) ·
[`docs/OOO_CIRCUITS.md`](docs/OOO_CIRCUITS.md) ·
[`docs/OOO_DESIGN.md`](docs/OOO_DESIGN.md).

## Run it yourself

### 1. In simulation (any Linux or macOS machine)

You need Verilator (5.044+ recommended) and a bare-metal RISC-V GCC, 13 or
newer (`riscv64-elf-gcc` or `riscv64-unknown-elf-gcc`). `make core-test` also
needs OpenSSL's C library, zlib and the Berkeley SoftFloat sources.
`./scripts/install_deps.sh` installs them (Homebrew on macOS, apt on
Ubuntu/Debian; on Linux it builds the pinned Verilator into `deps/`).

```sh
git clone https://github.com/bubblebabyboi/slopcore.git
cd slopcore
./scripts/install_deps.sh          # once; then in every shell on Linux: source deps/env.sh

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

### 2. On a real FPGA (AWS EC2 F2)

The whole SoC is published as a public Amazon FPGA Image. On an
`f2.6xlarge` (us-east-1, ~$2/h — stop it when done):

```sh
# AWS FPGA runtime SDK
git clone -b v2.3.5 https://github.com/aws/aws-fpga ~/aws-fpga
cd ~/aws-fpga && source sdk_setup.sh

# load Slopcore onto the FPGA
sudo fpga-load-local-image -S 0 -I agfi-001832f8948ac0d11 -H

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
with the Debian disk from the release `slop-linux-f2-2026-12-26`, your
terminal as the console. The login prompt comes 3 min 58 s after the SoC
starts; before that, the host zeroes the DDR4 and loads the 8 GiB disk
(about 21 s). The disk is loaded by the host, and there is no network. Using
the system — compiling on the board, DDR4 vs HBM, vector code, getting files
in and out — is in [`docs/LINUX.md`](docs/LINUX.md).

## Write code for Slopcore

Slopcore comes with a small bare-metal SDK ([`sw/sdk/`](sw/sdk/)): startup
code, a header (`slop.h`) with the memory map, UART `printf`, timers
and interrupts and cycle counters, ready-made AES, SHA-2, HMAC and CRC-32
functions (not reviewed for side channels yet), and C functions for the
instructions behind them. Programs run unchanged in simulation and on
the F2, with three exceptions: `hbm_touch` needs the F2's memory map, and
`event_counters` and `block_timer` need counters that the published FPGA image
does not have.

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
| `vector_dot` | RVV 1.0 vector code vs scalar |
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
rtl/ooo/       Out-of-order RV64GCV core, the default
rtl/core/      In-order core (+define+SLOP_INORDER), and what both use: FPU, vector unit, MMU, L1 caches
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
flow/          OpenROAD (ORFS) designs: nangate45 / sky130hd SoC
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
