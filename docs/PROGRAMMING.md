# Programming the Slopcore SoC

This guide covers writing bare-metal C programs for the Slopcore SoC, running
them in the RTL simulator, and running them on an AWS EC2 F2 FPGA with
the host runtime and Slopcore's public AFI. Programs use the
small SDK in `sw/sdk/`. The examples in `sw/examples/` are short,
commented templates. Each one checks its own results, so they also
serve as regression tests (`make -C sim examples`).

Everything below matches the code in this repository. Every cycle count
quoted here comes from running the examples on `soc_rtl_tb`, the
cycle-accurate Verilator model of the real SoC RTL, unless it says something
else. On F2, cycle counts depend on the image and memory latency.
For Linux (Debian with gcc and glibc) on the same
hardware, see [`LINUX.md`](LINUX.md).

## Contents

1. [What a program sees](#1-what-a-program-sees)
2. [Toolchain](#2-toolchain)
3. [Quick start](#3-quick-start)
4. [Memory map](#4-memory-map)
5. [SDK reference](#5-sdk-reference)
6. [Pass/fail convention](#6-passfail-convention)
7. [Running in simulation](#7-running-in-simulation)
8. [Running on AWS F2](#8-running-on-aws-f2) — [the F2 memory map: 64 GiB DDR4 and 16 GiB HBM](#81-the-f2-memory-map-64-gib-ddr4-and-16-gib-hbm)
9. [Cryptography](#9-cryptography) — [ready-made functions](#91-ready-made-functions), [the instructions](#92-the-instructions)
10. [Interrupts and the timer](#10-interrupts-and-the-timer)
11. [Vector code](#11-vector-code)
12. [Floating point](#12-floating-point)
13. [Performance counters](#13-performance-counters)
14. [Limits and gotchas](#14-limits-and-gotchas)
15. [Examples](#15-examples)

## 1. What a program sees

- **One hart, machine mode, no OS.** Your program is the only software
  running. It is linked at `0x8000_0000`. After reset, the boot ROM at
  `0x1000` jumps there. The core implements M/S/U modes and Sv39, but the
  SDK stays in M-mode with translation off.
- **ISA:** RV64GC (IMAFDC, Zicsr, Zifencei), B (Zba/Zbb/Zbs), Zbc, Zcb,
  Zicond and scalar crypto Zbkb/Zbkx/Zkne/Zknd/Zknh. A core that was
  built with the vector unit also has RVV 1.0 with VLEN = 512 and
  ELEN = 64 ([section 11](#11-vector-code)). `misa` says which one it is:
  `0x8000_0000_0014_112F` (RV64 ABCDFIMSU), or `0x8000_0000_0034_112F`
  with V. See `docs/CORE.md`.
- **Memory:** RAM from `0x8000_0000`, the only cacheable region: 128
  MiB in the simulators and in the SDK's link script; on the F2, 64 GiB
  of DDR4 and 16 GiB of HBM ([section 8.1](#81-the-f2-memory-map-64-gib-ddr4-and-16-gib-hbm)).
  The core has an L1 I$ of 64 KiB and a write-back L1 D$ of 32 KiB.
  Devices (CLINT, PLIC, UART) are uncached, and each access is a
  single bus transaction.
- **Startup** (`sw/sdk/lib/crt0.S`): sets gp and sp, turns on the FPU and,
  if there is one, the vector unit (`mstatus.FS`/`VS` = Initial; both reset
  to Off, and FP or vector instructions trap while they are Off), installs the SDK trap
  vector, clears `.bss`, calls `main()`, and passes its return value to
  `slop_exit()`.

## 2. Toolchain

You need a RISC-V bare-metal GCC and, to simulate, Verilator.

**macOS (Homebrew):**

```sh
brew install riscv64-elf-gcc verilator
```

This gives `riscv64-elf-gcc`. Homebrew's GCC 16.2 is the toolchain
every example was built and run with.

**Ubuntu / Debian:**

```sh
./scripts/install_deps.sh          # apt packages incl. verilator and
                                   # gcc-riscv64-unknown-elf, SoftFloat, riscv-tests
./scripts/install_deps.sh --gcc15  # optional: pinned GCC 15+ RISC-V toolchain (x86_64)
source deps/env.sh                 # every shell: puts the toolchain in deps/ first on PATH
```

`scripts/install_deps.sh` also supports macOS: it uses Homebrew and
installs the same packages as above.

The SDK finds `riscv64-unknown-elf-gcc` first and falls back to
`riscv64-elf-gcc`. Override the choice with `RISCV_PREFIX=...`.
Ubuntu 24.04's packaged `gcc-riscv64-unknown-elf` is GCC 13. CI builds
and runs the examples with it every night. The vector
intrinsics (`vector_dot`) need GCC 13 or newer.

Compiler flags (`sw/sdk/sdk.mk`):

```text
-march=rv64gc_zba_zbb_zbc_zbs_zcb_zicond_zbkb_zbkx_zkne_zknd_zknh
-mabi=lp64d -mcmodel=medany -mstrict-align -O2
-ffreestanding -fno-math-errno -ffunction-sections -fdata-sections
-nostdlib -nostartfiles -T sw/sdk/link.ld -Wl,--gc-sections -lgcc
```

The flags do the following:

- `-march`: no vectors, so the program runs on every Slopcore. With
  `make VECTOR=1` it is `rv64gcv_...` ([section 11](#11-vector-code)).
- `-mstrict-align`: misaligned accesses trap on this core.
- `-fno-math-errno`: lets `__builtin_sqrt` compile to `fsqrt.d`
  without a libm call.
- `-mcmodel=medany`: the image runs at `0x8000_0000`.

## 3. Quick start

Build and run an example on the RTL simulator. The first `make run`
also builds the simulator, `build/sim/soc_rtl_tb`, from the RTL.

```sh
make -C sw/examples/hello run
```

Output:

```text
Hello from Slopcore!
misa = 0x800000000034112f: RV64ABCDFIMSUV
vector unit: yes
loop of 1000 iterations: 2002 instructions, 2016 cycles
5000-cycle delay: mtime +5071, mcycle +5071, time CSR 30687
total: 40523 cycles, 8724 instructions retired
SLOP TEST PASS hello
SOC RTL TB PASS (exit string at 51569 cycles)
```

To write your own program, copy the template:

```sh
cp -r sw/sdk/template sw/myprog
$EDITOR sw/myprog/main.c
make -C sw/myprog          # build/myprog.elf, .bin (flat image), .dis (disassembly)
make -C sw/myprog run      # run on soc_rtl_tb to its PASS/FAIL line
```

The template's `Makefile` uses the folder name as the program name. It
finds `sw/sdk` when the folder is in `sw/` or at the repository root.
From anywhere else, run `make SLOP_SDK=/path/to/slopcore/sw/sdk`. A
minimal Makefile:

```make
PROG      := myprog            # image and test name
SRCS      := myprog.c util.c   # optional; default: every *.c and *.S in the folder
SLOP_SDK := ../sdk            # path to sw/sdk
include $(SLOP_SDK)/sdk.mk
```

Variables you can set: `OUT` (build directory), `OPT` (default `-O2`),
`VECTOR=1` (compile with V; the build directory is then `build/vector`),
`EXTRA_CFLAGS`, `STACK_SIZE` (bytes, default 64 KiB), `RISCV_PREFIX`,
`MAX_CYCLES` (default 200M for `make run`), and `SIM_ARGS` (extra
`soc_rtl_tb` arguments, e.g. `--no-cache`). The SDK is a few source
files, compiled together with your program on every build, so it has
no separate library to keep up to date.

### Build outside the checkout

Install the `slop` command, bare-metal headers, runtime sources, linker
script, template and ten examples in a new directory. Use a path without
spaces. The SDK can move as a unit after installation. The compiler and binutils from
section 2 must be on `PATH`.

```sh
bash sw/sdk/install.sh "$HOME/slop-sdk"
(cd "$HOME/slop-sdk" && sha256sum -c SHA256SUMS)  # macOS also has shasum -a 256
export PATH="$HOME/slop-sdk/bin:$PATH"
cd "$HOME"
slop new myapp --lang c
cd myapp
slop build
```

Edit `main.c` and repeat `slop build` to produce `build/f2/myapp.bin`,
the ELF and a disassembly. The command also works inside the installed
scalar examples, such as `$HOME/slop-sdk/examples/hello`. It selects
`VECTOR=0` and defaults to `SLOP_CORE_HZ=250000000`. For an offline
build at a different clock use `SLOP_CORE_HZ=266666667 slop build`
or `SLOP_CORE_HZ=300000000 slop build`. For other configurations use
`make SLOP_SDK="$HOME/slop-sdk/sdk"` with the variables above. The RTL
simulator and `make run` still require a checkout.

On an existing F2 set up with the [playground](#8-running-on-aws-f2), put
`$HOME/bin` and the installed SDK on `PATH`. From your project directory run

```sh
slop run --on f2
```

By default this rebuilds the flat image, then calls `slop-run` with the
[250 MHz image with 4 MiB L2](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-250-l2-2026-12-31)
(`agfi-0fc649bfee983c436`), enables L2 and verifies every byte loaded.
The wrapper returns the host tool's exit status. Use an idle slot 0 since
the default command can reload the FPGA and reset it.

For another image already in slot 0, set `SLOP_AGFI` explicitly. For
example, the [128 KiB data-cache release](../README.md#boot-debian-on-your-own-f2)
uses the following command.

```sh
SLOP_AGFI=agfi-0baa841917b700cf5 slop run --on f2
```

This requires the current `slop-run` and `slop_host`. The SDK checks the
loaded image, builds scalar code using its nominal `core_clk_hz` and
enables L2 when present. It checks the target again before running and
stops on a mismatch without reloading a custom image. The command leaves
the instance running. Stop it when done to end compute charges.
The existing `slop-run` and `slop-linux` commands keep their own defaults.

## 4. Memory map

The same map is used by the RTL SoC (`rtl/soc/slop_soc_top.sv`),
`sw/linux/slop.dts` and the FPGA build. Constants are in `slop.h`.

| Address | Size | Device | SDK constant |
|---|---|---|---|
| `0x0000_1000` | 4 KiB | boot ROM (jumps to `0x8000_0000`) | `SLOP_BOOTROM_BASE` |
| `0x0010_0000` | 4 KiB | test finisher (32-bit write: `0x5555` power off, `0x7777` reboot, `(code << 16) \| 0x3333` fail); on the F2 `slop_host` ends the run on power off (exit 0) or fail (exit 1); a reboot reloads the boot images and restarts (`--on-reboot rerun`, the default) or exits 5 (`--on-reboot exit`) | — |
| `0x0010_1000` | 4 KiB | RTC (`google,goldfish-rtc` registers; set to the host's wall clock by `slop_host`) | — |
| `0x0200_0000` | 64 KiB | CLINT: `msip` +0x0, `mtimecmp` +0x4000, `mtime` +0xBFF8 | `SLOP_CLINT_*` |
| `0x0C00_0000` | 64 MiB | PLIC | `SLOP_PLIC_BASE` |
| `0x1000_0000` | 256 B | 16550 UART (byte registers; THR/RBR +0, LSR +5) | `SLOP_UART_*` |
| `0x8000_0000` | 128 MiB (simulators, SDK); F2: 80 GiB, [section 8.1](#81-the-f2-memory-map-64-gib-ddr4-and-16-gib-hbm) | RAM (cacheable) | `SLOP_RAM_BASE`, `SLOP_RAM_SIZE` |

Image layout (`sw/sdk/link.ld`): `.text` (startup code first), then
`.rodata`, `.data`, `.bss`, and a 64 KiB stack. The flat `.bin` file
holds `.text` through `.data` and is loaded at `0x8000_0000`. `.bss`
and the stack take no space in the file. `slop_alloc()` hands out the
RAM between the end of the stack (`_end`) and the end of RAM.

## 5. SDK reference

Include `slop.h`; timing blocks of code, counting hardware events and
cryptography have headers of their own. The SDK sources are:

| File | Contents |
|---|---|
| `sw/sdk/include/slop.h` | the API below (documented inline) |
| `sw/sdk/include/slop_crypto_lib.h`, `sw/sdk/lib/slop_crypto_lib.c` | SHA-2, HMAC, AES and CRC-32 ([section 9.1](#91-ready-made-functions)) |
| `sw/sdk/include/slop_crypto.h` | AES, SHA, carry-less multiply and lookup instructions ([section 9.2](#92-the-instructions)) |
| `sw/sdk/include/slop_time.h`, `slop_events.h` | timer for blocks of code, event counters ([section 13](#13-performance-counters)) |
| `sw/sdk/lib/crt0.S` | `_start`, trap vector `slop_trap_entry` |
| `sw/sdk/lib/runtime.c` | UART, printf-lite, pass/fail, trap dispatch, delays, allocator, `memcpy`/`memset`/`memmove`/`memcmp`/`strlen`/`strcmp` |
| `sw/sdk/link.ld`, `sw/sdk/sdk.mk` | link script, build rules |
| `sw/sdk/template/` | starting point for a new program |

**Console:**

| Function | Notes |
|---|---|
| `slop_putc(c)`, `slop_puts(s)` | blocking UART output; `'\n'` is sent as `"\r\n"` |
| `slop_getc()` | next received byte or -1 (non-blocking) |
| `slop_printf(fmt, ...)` | `%c %s %d %i %u %x %X %p %%`, `l`/`ll`/`z` modifiers, `0` and `-` flags, width. No floating point. |
| `slop_print_fixed(x, decimals)` | prints a double in fixed-point notation |
| `slop_print_hex(buf, n)` | prints bytes as lowercase hex |

**Pass/fail and halting:** `slop_pass()`, `slop_fail(why)`,
`slop_exit(code)`, `SLOP_CHECK(cond)`, `slop_set_test_name(name)`,
`slop_halt()`. See [section 6](#6-passfail-convention).

**CSRs, counters and barriers:** `slop_csr_read(csr)`,
`slop_csr_write/set/clear(csr, v)` (names such as `mstatus`, `mie`,
`frm`, `vlenb`; `slop_csr.h` has every register's number and field
masks, listed in [CSRS.md](CSRS.md)), `slop_rdcycle()`, `slop_rdinstret()`,
`slop_rdtime()`, `SLOP_TIME_BLOCK("name") { ... }` from `slop_time.h`
([section 13](#13-performance-counters)), `slop_perf_now()` / `slop_perf_since()`,
`slop_delay_cycles(n)`, `slop_fence()`, `slop_fence_i()`,
`slop_wfi()`.

**Timer and interrupts:** `slop_mtime()`, `slop_set_mtimecmp(t)`,
`slop_timer_after(ticks)`, `slop_timer_off()`,
`slop_irq_enable(SLOP_MIE_MTIE | ...)`, `slop_irq_global_enable()`
/ `_disable()`, `slop_set_irq_handler(fn)`,
`slop_set_exc_handler(fn)`, `slop_next_pc(pc)`. See
[section 10](#10-interrupts-and-the-timer).

**Memory:** `slop_alloc(n, align)` is a bump allocator with no
free. The `SLOP_REG8/32/64(addr)` macros give volatile MMIO access.

## 6. Pass/fail convention

Every SDK program ends with exactly one of these lines on the UART:

```text
SLOP TEST PASS <name>
SLOP TEST FAIL <name>: <reason>
```

`<name>` is `PROG` from the Makefile (or `slop_set_test_name()`). The
following produce these lines:

- **Return from `main()`:** 0 prints PASS. Anything else prints
  `FAIL ...: exit code N`.
- **`slop_pass()` / `slop_fail(why)`:** call these from anywhere.
- **`SLOP_CHECK(cond)`:** prints `check failed at file.c:LINE: cond`,
  then FAIL.
- **An unhandled exception:** prints
  `SLOP TRAP mcause=0x2 (illegal instruction) mepc=0x... mtval=0x...`,
  then FAIL.
- **An interrupt with no handler installed:** prints FAIL.

The reason is also printed on a line of its own (`error: ...`) before
the FAIL line. The F2 host runtime stops reading at the marker, so
anything after it on the same line may not be shown. After the line,
the hart disables interrupts and sleeps in `wfi`.

The harnesses detect these markers:

| Harness | Pass | Fail |
|---|---|---|
| `soc_rtl_tb`, `fpga_top_tb` | `--exit-string "SLOP TEST PASS <name>"`: exit 0 | `--fail-string "SLOP TEST FAIL"`: exit 1 (after the rest of that line) |
| `slop_host` (F2) | `SLOP TEST PASS` is a default pass marker: exit 0 | its default fail marker `FAIL` matches `SLOP TEST FAIL`: exit 1 |

Neither simulator harness recognizes a halted hart, so a program that
hangs instead of printing a marker ends at the cycle limit (exit 2,
`TIMEOUT`). Don't print `FAIL` in normal output: `slop_host`'s
default fail marker is any occurrence of `FAIL`.

## 7. Running in simulation

### soc_rtl_tb (RTL SoC)

`build/sim/soc_rtl_tb` is the Verilated `slop_soc_top`. Core, caches,
fabric, boot ROM, CLINT, PLIC and UART are all RTL. The
harness provides only the RAM behind the SoC's memory port and captures
the UART. Build it with `make -C sim ../build/sim/soc_rtl_tb` (the
SDK's `make run` does this for you). `make -C sim VECTOR=1` or `VECTOR=0`
builds it with or without the vector unit, in `build/sim-v1` or
`build/sim-v0`; `make run VECTOR=1` of a program takes the first.

```sh
build/sim/soc_rtl_tb [max_cycles] --load 0x80000000=build/myprog.bin \
    --exit-string "SLOP TEST PASS myprog" --fail-string "SLOP TEST FAIL" \
    [--uart-log FILE] [--uart-in FILE] [--trace-traps] [--no-cache] \
    [--mem-lat A:B] [--mem-gap N] [--mem-ready PCT] [--mem-open N] [--mem-seed S] [--boot 0xADDR]
```

| Option | Meaning |
|---|---|
| `max_cycles` | cycle limit (default 100M), then `SOC RTL TB TIMEOUT`, exit 2 |
| `--load ADDR=FILE` | copy a flat binary into RAM (repeatable) |
| `--exit-string` / `--fail-string` | UART text that ends the run: exit 0 / 1 |
| `--uart-in FILE` | bytes fed to the UART receiver (read with `slop_getc()`) |
| `--uart-log FILE` | also write the UART output to a file |
| `--trace-traps` | log every trap the core takes (cycle, mcause, PC) to stderr, interrupts included |
| `--no-cache` | L1 caches off; every access goes to the bus |
| `--mem-lat 1:6 --mem-gap 2 --mem-ready 70` | random RAM latency, gaps and backpressure (what `make -C sim examples` uses) |
| `--boot 0xADDR` | reset PC (default `0x1000`, the boot ROM, which jumps to `0x8000_0000`) |

UART output goes to stdout as it arrives. The harness prints its own
status lines to stderr. On an Apple-silicon laptop, the simulator runs
about 0.5 million SoC cycles per second, so a 15M-cycle program
takes about 30 s.

### fpga_top_tb (FPGA top)

`build/sim/fpga_top_tb` simulates `rtl/fpga/slop_fpga_top.sv`, the
wrapper the F2 build uses. The SoC sits behind an AXI4 DDR bridge, and
the UART is a FIFO that the host drains. It takes the same `--load`,
`--exit-string` and `--fail-string` arguments, plus DDR-like AXI
timing (`--axi-lat 8:40 --axi-gap 2 --axi-ready 70`). If your program
passes here, the same `.bin` should behave the same on F2, apart from
the real DDR timing and clock.

### Regression targets

| Target | What it runs | Wall time (M-series Mac) |
|---|---|---|
| `make -C sim examples` | every example (`vector_dot` only if the core has the vector unit) on `soc_rtl_tb`, random memory latency, 60M-cycle limit each; fails on any FAIL, trap or timeout | 17 s sequential |
| `make -C sim fpgatop-examples` | every example on `fpga_top_tb` (DDR-like AXI timing) | ~22 s with `-j4` |
| `make -C sim fpgatop-f2-examples` | the F2-map examples (`hbm_touch`) on `fpga_top_tb_f2` (the F2's 80 GiB window over a sparse memory model) | 19 s run on the Linux build instance |
| `make core-test` | includes `examples`, `crypto-lib`, `fpgatop-example-hello` / `-timer_irq` and `fpgatop-f2-examples`. Needs OpenSSL's C library (`libssl-dev` and `zlib1g-dev`, on a Mac `openssl@3`) | adds ~30 s, the time of `crypto-lib` and the `hbm_touch` run to a ~34 min suite |
| `make -C sim crypto-lib` | the crypto library ([section 9.1](#security)): 1,592 cases against published answers and OpenSSL, then the checks with different secrets, on the core and on the [reference core](VERIFICATION.md#the-tests-of-the-out-of-order-core). Needs OpenSSL's C library (`libssl-dev` and `zlib1g-dev`, on a Mac `openssl@3`) | about 11 min of CPU time (estimated from its 65M cycles), in eleven parts that run side by side with `-j4` |

CI runs both every night on `main`, `examples` also on pull requests that change the SDK,
the examples or the SoC, and `crypto-lib` on those that change the SDK or the crypto units.

Logs are written to `build/examples/<name>.log`. Add a new example by
creating `sw/examples/<name>/{<name>.c,Makefile}` and adding the name
to `EXAMPLES` in `sim/Makefile` (or to `F2_EXAMPLES` if it needs the F2
memory map). `make -C sim examples-bins` builds all of them without
running them.

## 8. Running on AWS F2

The F2 build (`docs/FPGA_F2.md`) wraps the same SoC. Its RAM window is
80 GiB: all 64 GiB of the FPGA's DDR4 and its 16 GiB of HBM
([section 8.1](#81-the-f2-memory-map-64-gib-ddr4-and-16-gib-hbm)). The
UART is a virtual UART, which the host reads and writes through the OCL
register BAR. The default image, `agfi-0137d4febc74b170c`, has a two-lane
scalar core with Sv39 and a fixed **250 MHz** nominal clock. The SDK
runs in machine mode with translation off.

The quickest start is the playground setup on a new `f2.6xlarge`
(FPGA Developer AMI), which installs the SDK, a RISC-V GCC and
`slop_host`, loads the AFI and adds `slop-run`:

```sh
curl -fsSL https://raw.githubusercontent.com/bubblebabyboi/slopcore/main/fpga/scripts/f2_playground_setup.sh | bash
~/bin/slop-run ~/hello/hello.c   # build with the SDK template, run on the FPGA
~/bin/slop-run prog.bin          # or run an image you built
```

When compiling C, `slop-run` reads the loaded image's nominal Hz from
`slop_host --info` for bare-metal timers. Choose the image through
`SLOP_AGFI` before compiling. If you override the slot, image or clock
using host options, supply a prebuilt `.bin` compiled for that clock.

For RVV, explicitly select the **100 MHz** vector image. The
`--vector` flag controls compilation. Switching images resets the FPGA.

```sh
SLOP_AGFI=agfi-001832f8948ac0d11 ~/bin/slop-run --vector ~/slopcore/sw/examples/vector_dot/vector_dot.c
```

`slop-linux` defaults to `slop-linux-f2-250-2026-12-30`. To boot the
earlier vector release, select its image and boot files together.

```sh
SLOP_AGFI=agfi-001832f8948ac0d11 ~/bin/slop-linux --tag slop-linux-f2-2026-12-26
```

The host runtime is `fpga/host/slop_host.c`. Build it on the F2
instance against the aws-fpga SDK (setup steps in
[`FPGA_F2.md`](FPGA_F2.md#flash-slopcore-on-your-own-f2)):

```sh
make -C fpga/host SDK_DIR=<aws-fpga>/sdk
```

To run an SDK program:

```sh
sudo fpga-load-local-image -S 0 -I agfi-0137d4febc74b170c -H     # only if the slot does not already have this image
sudo fpga/host/slop_host --info
sudo fpga/host/slop_host --bin build/myprog.bin --timeout 30
```

What `slop_host` does:

1. Loads the AFI if you pass `--afi agfi-...`. Leave it out when the AFI
   is already loaded: every load resets the FPGA, and the next run zeroes
   DDR4 again (step 4).
2. Releases the CL resets with the image's clock settings. The 250 MHz
   image uses a fixed MMCM and rejects `--recipe-b`. The 100 MHz vector
   image uses `AWS_CLK_GEN` recipe B5.
3. Holds the SoC in reset and waits for DDR4 and HBM.
4. Zeroes all 64 GiB of DDR4 once per AFI load (about 17 s). DDR4 has
   ECC, and reading memory that was never written is an error
   ([#62](https://github.com/bubblebabyboi/slopcore/issues/62)).
5. Copies the `.bin` to DDR4 at SoC address `0x8000_0000`
   (`--bin F` = `--load 0x80000000=F`; load addresses must be 64-byte
   aligned).
6. Sets the RTC to the host's wall clock and releases reset. The boot
   ROM jumps to `0x8000_0000`.
7. Streams the UART to stdout until a pass marker (exit 0), a fail
   marker (exit 1), a test-finisher write (power off: exit 0, fail code:
   exit 1), a memory error (exit 1) or `--timeout` seconds (default 60;
   exit 2).
8. Prints the core clock, the trap counters and any memory
   error it captured.

Other useful options:

| Option | Effect |
|---|---|
| `--stdin` | forwards your terminal to the UART receiver (`slop_getc()`) |
| `--console` | interactive raw terminal (no markers, no timeout); Ctrl-] detaches (with `--save`: stops the SoC and saves) |
| `--load 0xADDR=F` | an extra image anywhere in DDR4 or HBM, e.g. input data |
| `--save 0xADDR=F:SIZE` | after the run, writes SIZE bytes (K/M/G) of memory to a file (after a memory error only if the file does not exist yet) |
| `--log F` | also writes the UART stream to a file |
| `--no-cache` | runs with the L1 caches off |
| `--l2` | switches the second-level cache on, if the image has one (none has yet) |
| `--keep-running` | leaves the SoC running when the tool exits (not with `--save`) |
| `--memtest all` | full-range DDR4 + HBM test with the FPGA's memory engine |
| `-q` | prints only the UART output |

`--ignore-mem-err` is no longer needed with this AFI (#62 is fixed by
the DDR4 zeroing); it only matters for the first public AFI,
`agfi-035116450e0a0d093` (#55, 128 MiB, no HBM), which still works with
the current `slop_host`; its core also has the walker race (#74), so
use it for bare-metal programs only.

`slop_host` recognises `SLOP TEST PASS` (and firmware markers such as
`SOC CPU PASS`) by default, and its default fail marker `FAIL`
matches `SLOP TEST FAIL`; `--exit` / `--fail` override them.

On a real `f2.6xlarge` at a measured 100 MHz, the earlier vector AFI
`agfi-001832f8948ac0d11` passed the firmware tests, all 8 SDK
examples and full memory tests of DDR4 and HBM
(2026-12-26, [`evidence/f2-100mhz-release-2026-12-26/`](evidence/f2-100mhz-release-2026-12-26/README.md)).
Before it, at 62.5 MHz, the platform AFI
`agfi-0a1fd54ef68bdc754` ran the firmware tests and all 7 SDK examples
without `--ignore-mem-err`, and full-range memory tests of DDR4 and HBM
(2026-10-22, [`evidence/f2-platform-73-2026-10-22/`](evidence/f2-platform-73-2026-10-22/SUMMARY.md)).
The AFI `agfi-0c8aa56fde1a48495` is the same CL with the core's
walker-race fix and atomic A/D update (#74); on it Debian passed 22/22 checks
(`evidence/linux-debian-73-2026-10-22/f2-boot-fixed/`);
the first AFI ran the 7 examples too
([`evidence/f2-sdk-examples-2026-10-22/`](evidence/f2-sdk-examples-2026-10-22/SUMMARY.md):
`ed25519_verify`, the slowest at 15.9M cycles, took 0.255 s). At 100
MHz, 1M cycles take 10 ms.

### 8.1 The F2 memory map: 64 GiB DDR4 and 16 GiB HBM

On the F2 the SoC's RAM is all of the FPGA's memory
([`LINUX_PLATFORM.md`](LINUX_PLATFORM.md)):

| SoC physical address | Size | Memory | Notes |
|---|---|---|---|
| `0x0_8000_0000` – `0x10_7FFF_FFFF` | 64 GiB | DDR4 | ECC; zeroed by `slop_host` once per AFI load |
| `0x10_8000_0000` – `0x14_7FFF_FFFF` | 16 GiB | HBM | no ECC; **not** zeroed (`--scrub-hbm` does it): write before you read |
| above `0x14_8000_0000` | — | none | reads return 0, writes are dropped, and `slop_host` stops with a memory error |

Both are ordinary cacheable memory: a pointer is all it takes. The SDK
uses only the first 128 MiB (`SLOP_RAM_SIZE`, `sw/sdk/link.ld`,
`slop_alloc()`), the window every simulator has, so the rest of DDR4
and all of HBM are yours to manage. The example
[`hbm_touch`](../sw/examples/hbm_touch/hbm_touch.c) does it with a
bump allocator over HBM:

```c
#define F2_HBM_BASE 0x1080000000UL
#define F2_HBM_SIZE 0x0400000000UL /* 16 GiB */

static uintptr_t hbm_next = F2_HBM_BASE;
static void *hbm_alloc(size_t n, size_t align) {    /* no free */
  uintptr_t p = (hbm_next + align - 1) & ~(uintptr_t)(align - 1);
  if (p + n > F2_HBM_BASE + F2_HBM_SIZE) return NULL;
  hbm_next = p + n;
  return (void *)p;
}

int main(void) {
  uint64_t *buf = hbm_alloc(256 * 1024, 64);                  /* 256 KiB in HBM */
  uint64_t *big = (uint64_t *)(0x80000000UL + (32UL << 30));  /* DDR4 + 32 GiB */
  /* ... */
}
```

`hbm_touch` writes and reads back 256 KiB (8 × the D$, so the reads
come from memory) at the start of HBM, at its last 256 KiB and in DDR4
at +32 GiB, checks the first buffer again (no aliasing) and prints the
cycles per 64-byte line of each pass. It passes on `fpga_top_tb_f2`
(`make -C sim fpgatop-f2-examples`; 1.63M cycles with simulated AXI
timing, which says nothing about F2 latency; built with GCC 16.2, and in
CI with Ubuntu's GCC 13.2, which `slop-run` uses). It needs the F2 map, so
it does not run on `soc_rtl_tb` or `fpga_top_tb` (128 MiB). On the F2:
`~/bin/slop-run ~/slopcore/sw/examples/hbm_touch/hbm_touch.c`; it passed
there on 2026-12-26, like the seven other SDK examples of that release
([log](evidence/f2-100mhz-release-2026-12-26/README.md)). The same kinds of
accesses from the core
(`sw/fpga-tests/f2_memtest.c`, a sparse test over all of DDR4 and HBM)
passed on the F2 with 0 errors.

Things to know:

- **Latency on the earlier 62.5 MHz F2 image.** A cold 64-byte refill
  took 45.6 cycles (729 ns) from DDR4 and 50.8 cycles (813 ns) from HBM.
  An L1 hit took about 9 cycles including `rdcycle`. That core had one
  memory request in flight and read sequentially at 77 MB/s from DDR4
  and 70 MB/s from HBM.
- **Big inputs and outputs:** put data into memory before the run and
  read results back after it, at PCIe speed (3.6 GB/s load, about
  1 GB/s save):
  `sudo fpga/host/slop_host --bin prog.bin --load 0x1080000000=input.bin --save 0x1100000000=out.bin:64M`.
- **The D$ is write-back** and the host's view of memory does not see
  dirty lines: data the program wrote reaches DDR4/HBM when the line is
  evicted or after `slop_fence_i()` (which writes back the whole D$).
  Call it before the program ends if the host will `--save` that data.
- Between AFI loads, DDR4 keeps what earlier runs wrote (it is zeroed
  only once per load); HBM is zeroed only with `--scrub-hbm`.

## 9. Cryptography

| Header | What it has |
|---|---|
| `slop_crypto_lib.h` | ready-made functions: SHA-2, HMAC, AES-CTR, AES-GCM, CRC-32 |
| `slop_crypto.h` | the CPU's instructions one by one, for anything else |

### 9.1 Ready-made functions

**Not reviewed for side channels.** Nobody independent has checked this code
or the CPU for what their timing or power use gives away. Do not protect real
secrets with it yet. What we did ourselves is [below](#security).

**Hash** a message, in one call or piece by piece:

```c
#include "slop.h"
#include "slop_crypto_lib.h"

int main(void) {
  uint8_t digest[SLOP_SHA256_SIZE];
  slop_sha256("abc", 3, digest);
  slop_print_hex(digest, sizeof digest); /* ba7816bf8f01cfea...f20015ad */
  slop_putc('\n');

  slop_sha2_t s;
  slop_sha256_init(&s); /* or slop_sha384_init, slop_sha512_init */
  slop_sha2_update(&s, "a", 1);
  slop_sha2_update(&s, "bc", 2);
  slop_sha2_final(&s, digest);
  slop_print_hex(digest, sizeof digest); /* the same */
  slop_putc('\n');
  return 0;
}
```

**Authenticate** a message: only someone with the key can compute its HMAC.

```c
#include "slop.h"
#include "slop_crypto_lib.h"

int main(void) {
  static const char key[] = "known to both sides", msg[] = "open the door";
  uint8_t sent[SLOP_SHA256_SIZE], mac[SLOP_SHA256_SIZE];
  slop_hmac_sha256(key, strlen(key), msg, strlen(msg), sent);

  /* The receiver computes it again. slop_equal takes the same time wherever
   * the difference is; memcmp would help an attacker to guess the MAC. */
  slop_hmac_sha256(key, strlen(key), msg, strlen(msg), mac);
  slop_puts(slop_equal(mac, sent, sizeof mac) ? "genuine\n" : "forged\n");
  return 0;
}
```

**Encrypt** a message, so that changes are noticed too (AES-GCM):

```c
#include "slop.h"
#include "slop_crypto_lib.h"

int main(void) {
  static const uint8_t key[32] = {1, 2, 3}; /* 32 random bytes in real life */
  uint8_t iv[12] = {0};                     /* a new one for every message */
  uint8_t msg[] = "meet me at noon", tag[16];
  slop_aes_key_t k;

  slop_aes_init(&k, key, 256);
  slop_aes_gcm_seal(&k, iv, NULL, 0, msg, sizeof msg, msg, tag); /* in place */
  /* send iv, msg and tag */
  if (!slop_aes_gcm_open(&k, iv, NULL, 0, msg, sizeof msg, tag, msg)) slop_fail("forged");
  slop_puts((const char *)msg);
  slop_putc('\n');
  slop_wipe(&k, sizeof k);
  return 0;
}
```

Using an IV twice with the same key gives both messages away and lets others
forge new ones: count up, or use random IVs and a new key long before 2^32
messages. The two `NULL, 0` are for data that is protected but not encrypted,
such as a header.

**Checksum** against accidents, as in zlib, PNG and Ethernet:

```c
#include "slop.h"
#include "slop_crypto_lib.h"

int main(void) {
  uint32_t crc = slop_crc32(0, "12345", 5);
  crc = slop_crc32(crc, "6789", 4); /* continues */
  slop_printf("%08x\n", crc);       /* cbf43926 */
  return 0;
}
```

| Functions | Standard | Notes |
|---|---|---|
| `slop_sha256`, `slop_sha384`, `slop_sha512`; `slop_sha256_init` (384, 512), `slop_sha2_update`, `slop_sha2_final` | FIPS 180-4 | `final` wipes the struct; without a new `init`, the next `final` stops the program |
| `slop_hmac_sha256` (384, 512); `slop_hmac_sha256_init` (384, 512), `slop_hmac_update`, `slop_hmac_final` | FIPS 198-1 | keys of any length; `final` as above |
| `slop_aes_init(&k, key, bits)` | FIPS 197 | 128, 192 or 256 bits; any other number stops the program |
| `slop_aes_encrypt_block`, `slop_aes_decrypt_block` | FIPS 197 | 16 bytes, to build other modes |
| `slop_aes_ctr` | SP 800-38A | any length; the counter is a 128-bit big-endian number that starts with `iv` and wraps to 0; the same call decrypts |
| `slop_aes_gcm_seal`, `slop_aes_gcm_open` | SP 800-38D | 12-byte IV, 16-byte tag, up to 2^36 - 32 bytes (with more, `seal` stops the program and `open` returns 0); no other IV lengths, because the standard recommends 12 and turns others into counters that can repeat by accident |
| `slop_crc32(crc, data, len)` | zlib, IEEE 802.3 | start with 0 |
| `slop_equal`, `slop_wipe` | | compare and erase secrets |

- Buffers may have any alignment; multiples of 8 are faster. Input and output
  must not overlap, except that the AES functions work in place (the same
  pointer for both).
- Nothing is allocated and there is no global state, so the functions also
  work in interrupt handlers, if they are compiled with `-O1` or higher. With
  `-O0`, GCC copies structs with vector instructions, and the SDK's handler does
  not save the vector registers. HMAC needs 1.3 KiB of stack, the others less
  than 1 KiB (measured, GCC 16.2).
- A program contains only the functions it calls.
- On Linux, copy `slop_crypto.h`, `slop_crypto_lib.h` and
  `sw/sdk/lib/slop_crypto_lib.c` next to your program:
  `gcc -O2 -march=rv64gc_zkn prog.c slop_crypto_lib.c`.

Examples: [`sha256`](../sw/examples/sha256/sha256.c) and
[`aes`](../sw/examples/aes/aes.c).

#### Speed

Bytes per cycle for whole calls, plain C and the library. More is better; at
100 MHz, 0.1 bytes per cycle are 10 MB/s.

| | C, 64 B | library | C, 1 KiB | library | C, 8 KiB | library | faster (8 KiB) |
|---|---:|---:|---:|---:|---:|---:|---:|
| SHA-256 | 0.021 | 0.026 | 0.048 | 0.063 | 0.052 | 0.069 | 1.3x |
| SHA-512 | 0.030 | 0.038 | 0.070 | 0.094 | 0.081 | 0.109 | 1.3x |
| HMAC-SHA-256 | 0.008 | 0.010 | 0.039 | 0.051 | 0.050 | 0.067 | 1.3x |
| AES-128-CTR | 0.034 | 0.183 | 0.037 | 0.374 | 0.038 | 0.402 | 10.7x |
| AES-256-CTR | 0.025 | 0.155 | 0.027 | 0.291 | 0.027 | 0.306 | 11.4x |
| AES-128-GCM | 0.014 | 0.089 | 0.019 | 0.248 | 0.019 | 0.276 | 14.3x |
| AES-256-GCM | 0.012 | 0.083 | 0.016 | 0.208 | 0.016 | 0.227 | 14.4x |
| CRC-32 | 0.286 | 0.688 | 0.329 | 1.482 | 0.333 | 1.580 | 4.7x |

Measured with `make -C sim perf BENCHES=crypto_lib MEM=soc` on the default core
(caches on, memory latency of 1 cycle, GCC 16.2, `-O2`).
[`sw/bench/crypto_lib`](../sw/bench/crypto_lib/README.md) says what the plain
C is. AES gains the most because C needs table lookups for it. The core has no
instructions for whole SHA-2 rounds, only for four functions inside them.

#### Security

What the library does:

- No branch, no table index and no multiplication or division depends on a
  key, a message or a tag. AES runs on the CPU's instructions, without the
  usual tables. The time of a call does show the lengths, the alignment, and
  whether `slop_aes_gcm_open` found the tag right.
- `slop_aes_gcm_open` computes the tag first and decrypts only if it is right.
  That costs a second pass over the data, but a forged message never leaves a
  trace of decrypted text in `out`. The comparison looks at all 16 bytes.
- Copies of keys, messages and hash states on the stack are overwritten before
  a function returns, if the library is compiled with `-O1` or higher. CPU
  registers are not cleared.

How it is tested every night on `main` and on pull requests that change the SDK or the
crypto units (`make -C sim crypto-lib`, and on Linux
in QEMU):

- published answers from NIST, the RFCs and the GCM specification, and random
  messages against OpenSSL (1,592 cases on the simulated core, 6,492 on QEMU);
- GCM with every byte of the tag changed, and changes in the IV, the header,
  the message and the lengths;
- each function with different secrets: the same instructions in the same
  cycles, with the same addresses (GCC 13, `-O2`), on the default core and on
  the one in the F2 image; and nothing on the stack that depends on the secrets
  (GCC 13 with `-O2`; on Linux, GCC 14 with `-O1`, `-O2`, `-O3` and `-Os`, and
  `-O2` with checks for undefined behaviour).

What nobody has looked at: power use, other programs on the same CPU, faults
injected on purpose, and what other compilers make of the C code.

### 9.2 The instructions

`slop_crypto.h` has one C function for each AES, SHA-2, carry-less
multiply and lookup instruction of the core: one call, one instruction, no
assembly. This program encrypts the example block of the AES standard:

```c
#include "slop.h"
#include "slop_crypto.h"

/* AES-128, one block. Keys and data are two 64-bit halves. */
static void aes128(const uint64_t key[2], const uint64_t in[2], uint64_t out[2]) {
  uint64_t k0 = key[0], k1 = key[1], lo = in[0] ^ k0, hi = in[1] ^ k1, t;
#define NEXT_KEY(round)                               \
  k0 = slop_aes64ks2(slop_aes64ks1i(k1, round), k0);  \
  k1 = slop_aes64ks2(k0, k1)
#define ROUND(round)                                  \
  NEXT_KEY(round);                                    \
  t = slop_aes64esm(lo, hi) ^ k0;                     \
  hi = slop_aes64esm(hi, lo) ^ k1;                    \
  lo = t
  ROUND(0); ROUND(1); ROUND(2); ROUND(3); ROUND(4);
  ROUND(5); ROUND(6); ROUND(7); ROUND(8);
  NEXT_KEY(9);
  out[0] = slop_aes64es(lo, hi) ^ k0;
  out[1] = slop_aes64es(hi, lo) ^ k1;
}

int main(void) {
  const uint64_t key[2] = {0x0706050403020100, 0x0f0e0d0c0b0a0908};
  const uint64_t text[2] = {0x7766554433221100, 0xffeeddccbbaa9988};
  uint64_t out[2];
  aes128(key, text, out);
  slop_print_hex(out, 16);  /* 69c4e0d86a7b0430d8cdb78070b4c55a */
  slop_putc('\n');
  return 0;
}
```

[`crypto_instr`](../sw/examples/crypto_instr/crypto_instr.c) uses all of
them: AES-128 and AES-256 in both directions, SHA-256 and SHA-512.

**Compiling.** With `sdk.mk` there is nothing to do. Elsewhere the compiler
has to be told that the CPU has the instructions. On Linux, copy
`slop_crypto.h` next to your program; it needs nothing else from the SDK:

```sh
gcc -O2 -march=rv64gc_zkn_zbc prog.c      # everything
gcc -O2 -march=rv64gc_zknh prog.c         # only SHA
```

If a part is missing, using one of its functions is a compile error that
names it: `add _zbc (carry-less multiply) to -march`. The header works in C
and C++, with GCC 13 and newer.

| Function | Part of `-march` | What it computes |
|---|---|---|
| `slop_aes64esm(a, b)` | `_zkne` | AES encryption round, half of the new state |
| `slop_aes64es(a, b)` | `_zkne` | last encryption round |
| `slop_aes64dsm(a, b)` | `_zknd` | AES decryption round |
| `slop_aes64ds(a, b)` | `_zknd` | last decryption round |
| `slop_aes64im(key)` | `_zknd` | turns an encryption round key into a decryption one |
| `slop_aes64ks1i(key, rnum)` | `_zkne` or `_zknd` | key schedule, first half; `rnum` is a constant: 0 to 9 for the round, 10 for the extra step of AES-256 |
| `slop_aes64ks2(a, b)` | `_zkne` or `_zknd` | key schedule, second half |
| `slop_sha256sig0(x)`, `slop_sha256sig1(x)` | `_zknh` | SHA-256 message schedule |
| `slop_sha256sum0(x)`, `slop_sha256sum1(x)` | `_zknh` | SHA-256 round |
| `slop_sha512sig0(x)`, `slop_sha512sig1(x)` | `_zknh` | SHA-512 message schedule |
| `slop_sha512sum0(x)`, `slop_sha512sum1(x)` | `_zknh` | SHA-512 round |
| `slop_clmul(a, b)` | `_zbc` or `_zbkc` | carry-less product, bits 0 to 63 (GHASH, CRC) |
| `slop_clmulh(a, b)` | `_zbc` or `_zbkc` | bits 64 to 126 |
| `slop_clmulr(a, b)` | `_zbc` | bits 63 to 126, for numbers in reversed bit order |
| `slop_brev8(x)` | `_zbkb` | reverses the bits in each byte, between GCM's bit order and that of `slop_clmul` |
| `slop_xperm4(table, index)` | `_zbkx` | 16 lookups in a table of 16 nibbles |
| `slop_xperm8(table, index)` | `_zbkx` | 8 lookups in a table of 8 bytes; 0 for an index above 7 |

The SHA-256 functions take and return `uint32_t`, everything else is
`uint64_t`. In AES, `f(lo, hi)` gives the low half of the new state and
`f(hi, lo)` the high half; XOR the round key in afterwards. For elliptic
curves, use `unsigned __int128` products: the compiler turns them into `mul`
and `mulhu`.

The CPU can start one of these instructions every cycle. An instruction that uses
the result starts 4 cycles after it (behind `slop_brev8` 1), and others go on
meanwhile. Interleaving two or more AES blocks fills
their wait: on an earlier core (commit `21be4975`, December 2026) 2 KB of AES-128-CTR
took 8,383 cycles one block at a time and 6,087 cycles two at a time. GCC does not
know about the wait and undoes the interleaving, so compile such code with
`-fno-schedule-insns -fno-schedule-insns2`.

Measured with `make -C sim socrtl` (`sw/soc-tests/cpu_soc_test.c`, GCC 16.2,
random memory latency):

| Work | Cycles |
|---|---:|
| SHA-256, two blocks (Zknh) | 6,836 |
| AES-128 key schedule and one block (Zkne) | 155 |
| X25519 key exchange (plain C, 64-bit multiplies) | 485,927 |

That is 4.9 ms per X25519 key exchange at 100 MHz. The code is test
code and has had no side-channel review.

The hash and field engine at `0x2000_0000`, with its `slop_sha256()`,
`slop_hash()`, `slop_fe_*()` and `slop_ed25519_verify()` calls, was
removed on 2026-12-26. Programs that need it still run on FPGA image
`agfi-001832f8948ac0d11` with the SDK from release
`slop-linux-f2-2026-12-26`.

## 10. Interrupts and the timer

The CLINT's `mtime` counts **one tick per core clock**. That gives
250 ticks per microsecond on the default F2 image and 100 on the
earlier vector image at their nominal clocks. The `time` CSR
reads the same counter. The machine timer interrupt is pending while
`mtime >= mtimecmp`. `mtimecmp` resets to 0, so it is pending from
reset; enabling `MTIE` without first setting `mtimecmp` interrupts
immediately.

```c
static void on_irq(uint64_t irq) {          /* mcause without bit 63 */
  if (irq == SLOP_IRQ_M_TIMER) slop_timer_after(1000);   /* re-arm = clear */
}

slop_set_irq_handler(on_irq);
slop_timer_after(1000);
slop_irq_enable(SLOP_MIE_MTIE);
slop_irq_global_enable();
while (!done) slop_wfi();
```

How the trap vector behaves:

- It saves every integer register, the caller-saved FP registers and
  `fcsr`, so handlers are plain C functions.
- It does **not** save vector state. Do not use vector instructions in
  a handler, and that includes loops GCC may auto-vectorize. Mark the
  handler `__attribute__((optimize("no-tree-vectorize")))` if in doubt.
- A handler must clear its source before it returns: move `mtimecmp`,
  write 0 to `msip`, or claim/complete at the PLIC.
- Interrupts are taken only between instructions. A long vector
  instruction delays them by at most its own length (up to ~5k cycles,
  `docs/CORE.md`).

Measured in `timer_irq`: from the deadline to the handler's first
instruction takes up to 212 cycles, mostly the register save and the CSR reads. For
software interrupts, write 1 to `SLOP_CLINT_MSIP` and enable
`SLOP_MIE_MSIE`.

Exceptions call `slop_set_exc_handler(fn)` if one is set. Return the
PC to resume at: `slop_next_pc(mepc)` skips the faulting instruction,
which may be 2 or 4 bytes because of the C extension. Return 0 to fall
back to the default, which prints `SLOP TRAP ...` and fails. The
external interrupt (PLIC, `SLOP_MIE_MEIE`) is wired, but the SDK has
no PLIC helpers yet. The register layout is the standard RISC-V PLIC
at `0x0C00_0000`.

## 11. Vector code

The vector unit is an [option of the build](CORE.md#with-or-without-the-vector-unit), so
the SDK compiles without vectors, and the program runs on every Slopcore. For a program with
vectors:

```sh
make VECTOR=1              # -march=rv64gcv_...; the result is in build/vector
make VECTOR=1 run          # on a simulator that has the vector unit
```

- A program that cannot do without vectors says `NEEDS_VECTOR := 1` in its Makefile, before it
  includes `sdk.mk`. `make` without `VECTOR=1` then ends with a message.
- A program built with `VECTOR=1` looks at `misa` before `main()` starts. On a core without the
  vector unit it prints `SLOP TEST FAIL <name>: built for vectors (VECTOR=1), but this core has
  no vector unit` and ends.
- A program built without `VECTOR=1` has no vector instruction: GCC also makes them from plain
  C, so the SDK looks at every program after linking (`sw/sdk/no_vector.sh`) and stops if it
  finds one.
- `slop_has_vector()` tells a program which core it is on.

With `VECTOR=1` you can write vector code in three ways:

- **Intrinsics** (`#include <riscv_vector.h>`): the recommended way;
  see `sw/examples/vector_dot`.
- **Inline assembly.**
- **GCC auto-vectorization:** on by default at `-O2` with
  `VECTOR=1`. Add `-fno-tree-vectorize` to `EXTRA_CFLAGS` to turn it off.

Write strip-mined loops with `vsetvl`. They don't depend on VLEN, but
on this core VLEN is 512 bits: `vlenb` = 64, and an `e32,m1` register
holds 16 elements.

The vector unit is **element-serial**. It processes one element per
cycle for simple ops, integer multiplies and FP add, multiply and
multiply-add, and needs more for divides and the other FP ops. Loads and
stores of consecutive elements move up to 8 bytes per access
(`docs/CORE.md`, "Vector unit"). Vector code needs far fewer
instructions, but it is not always faster. Measured in
`vector_dot`:

| Work | Vector | Scalar |
|---|---|---|
| int32 dot product, n = 1000 (`vwmacc` into 64-bit lanes) | 3,482 cycles, 146 instructions | 3,923 cycles, 7,012 instructions |
| copy 4096 bytes | 2,164 cycles (`vle8`/`vse8`) | 1,338 cycles (SDK `memcpy`, 8 bytes per `ld`/`sd`) |

## 12. Floating point

F and D are enabled at startup, and the ABI is `lp64d`. The FPU
implements IEEE 754 with all rounding modes, verified with the ACT F/D
suites (`docs/CORE.md`). Latencies: `fadd`/`fmul`
5 cycles, `fmadd` 7, `fdiv.d`/`fsqrt.d` 32. There is no libm. Use
`__builtin_sqrt`, `__builtin_fma` and `__builtin_fabs`, which compile
to single instructions. Write anything else (exp, sin, ...) yourself;
`fp_math` computes e from its series.

GCC does not treat `frm` or `fflags` as inputs or outputs of FP
instructions. It may move an FP operation across a `csrw frm` or a
`csrr fflags`. When rounding mode or flags matter, do the operation in
`asm volatile`, as `fp_math` does with `fdiv_ordered()`.

## 13. Performance counters

### Timing a block of code

`slop_time.h` measures the wall time of a block with the core's hardware
timer. The same header works on bare metal and on Linux, in C and C++:

```c
#include "slop_time.h"

SLOP_TIME_BLOCK("sha256") { sha256(msg, len, out); }
// sha256: 12,340 ns (1,234 cycles)

SLOP_TIME_REPEAT("sha256", 20) { sha256(msg, len, out); }
// sha256: min 12,340 ns, median 12,350 ns, max 12,900 ns (20 runs)

slop_timer_t t = slop_timer_start();
work();
slop_time_t r = slop_timer_stop(t);   // r.ns, r.cycles, r.interrupts, r.traps
```

**What it measures.** The timer counts core clock cycles from reset. A
read takes effect after every older instruction, also behind a cache miss
or a divide (a cached store counts as finished once it is in the data
cache), and always costs the same, which `slop_timer_stop` subtracts. In
[`block_timer`](../sw/examples/block_timer/block_timer.c) an empty block
takes exactly 0 cycles, and 1, 10, 100 and 1000 dependent additions take
exactly 1, 10, 100 and 1000.

**Getting a good number:**

- Use `SLOP_TIME_REPEAT` and take the minimum or the median. The first
  runs include cache misses; time them on purpose if a cold start is what
  you want to know.
- `disturbed: 2 interrupts, 1 traps` means that other work ran inside
  the block (a timer tick, a page fault, a system call): repeat it.
  `SLOP_TIME_REPEAT` leaves such runs out when it can.
- The compiler may move arithmetic that touches no memory across a timer
  read, or drop it when the result is unused. Pass such values through
  `SLOP_KEEP(x)`.
- Printing happens after the block. An outer timer includes the
  printing of an inner `SLOP_TIME_BLOCK`; use `slop_timer_start` and
  `slop_timer_stop` for nested blocks.

**Process time and context switches on Linux.** For longer blocks, include
[`slop_process_time.h`](../sw/sdk/include/slop_process_time.h) alongside
`slop_time.h`. Keep the two `getrusage(RUSAGE_SELF)` calls outside the
hardware interval so the calls themselves do not add traps to the block.

```c
(void)slop_time_hz();
(void)slop_timer_cost();
slop_process_time_t before = slop_process_sample();
slop_timer_t start = slop_timer_start();
work();
slop_time_t wall = slop_timer_stop(start);
slop_process_time_t p = slop_process_delta(before, slop_process_sample());
if (p.valid)
    printf("%llu ns elapsed, %llu us process CPU, %llu voluntary and %llu involuntary switches\n",
           (unsigned long long)wall.ns, (unsigned long long)p.cpu_us,
           (unsigned long long)p.voluntary, (unsigned long long)p.involuntary);
if (slop_process_disturbed(p, wall.interrupts, wall.traps))
    puts("Repeat this sample");
```

The outer interval includes the timer bookkeeping and may count a switch
just outside the block. CPU time sums user and system time across all
threads, in microseconds. Concurrent threads can make this exceed elapsed
time. Use one thread for a per-block comparison. Missing or decreasing
counters invalidate a sample. A clean result cannot rule out every delay.
The original timer macros still read only the hardware counters.

For a deliberate sleep on Slopcore Linux, copy
[`timer_process.c`](../sw/sdk/tests/timer_process.c) and the two headers
into one directory, then run `cc -O2 -DSLOP_PROCESS_CSR timer_process.c -o timer_process && ./timer_process`.
Omit the define on machines without the Slopcore timer registers.

**Clock selection.** On bare metal, `slop_time.h` assumes 100 MHz unless
you supply a frequency. For the 250 MHz image, build with
`SLOP_CORE_HZ=250000000` or call
`slop_time_set_hz(250000000)` before timing. Linux reads the timebase
from the device tree.

Build the platform test payload for the **nominal** rate reported by
`slop_host --info` in `core_clk_hz`. The platform check rejects a timer
built for a different image. For the 250 MHz scalar release use

```sh
make -C sim examples-bins VECTOR=0 SLOP_CORE_HZ=250000000
```

Changing this flag rebuilds the examples even in the same output directory.
The platform check uses the image rate so the binaries can be reused.
For a calibrated measurement on a particular board, use the measured
frequency as described below.

**Compare bare metal and Linux.** Build the same
[`timer_pair.c`](../sw/sdk/tests/timer_pair.c) for each environment.
The test warms each dependent chain four times, takes 20 samples and
reports how many hit the expected count. An interrupt or trap disqualifies
that sample. For each length the fastest clean sample must match the number
of additions. The empty case must report zero. Check that both programs
print the same `hz` before comparing their nanoseconds.

```sh
# On the build machine, from the repository root
make -C sw/sdk/tests -f ../sdk.mk PROG=timer_pair SRCS=timer_pair.c \
  SLOP_SDK=.. SLOP_CORE_HZ=250000000 VECTOR=0 OUT="$PWD/build/timer-pair"
# On a dedicated F2 with the matching image loaded
sudo ./fpga/host/slop_host --verify --bin build/timer-pair/timer_pair.bin \
  --exit "SLOP TEST PASS timer_pair"
# In Debian, beside copies of timer_pair.c and sw/sdk/include/slop_time.h
gcc -O2 -Wall -Wextra -I. timer_pair.c -o timer_pair
./timer_pair
```

**Error.** The resolution is one cycle (4 ns at 250 MHz, 10 ns at 100 MHz).
For long blocks the clock's real frequency matters. The 100 MHz clock ran
about 4 parts per million off in our trials, which is 4 us per second.
When booting Linux, `slop_host --calibrate 600` measures the frequency
before the program starts and sets the device tree timebase to the nearest
whole hertz. Linux may also slew its clock when it runs a time service.
On bare metal, use the same rate with `-DSLOP_CORE_HZ=<Hz>` or
`slop_time_set_hz()`.

To save a calibration for programs on the host, use the current host tool
with the image already loaded. The guest can keep running with its current
timebase. Give this command exclusive access to the slot's host-side cycle
registers during calibration. `--info` takes no slot lock. Reading the low
word snapshots the high word, so a second host reader crossing a rollover
can introduce an error of 2³² ticks. Guest reads of the timer CSR are safe.

```sh
sudo ./fpga/host/slop_host --info --calibrate 600 > clock.txt
```

In the key-value output, `core_clk_hz` is the rounded rate.
`core_clk_cycles` and `core_clk_interval_ns` give the measured interval.
`core_clk_error_ppb` is an upper bound in parts per billion for that
rate and for time converted with it. It includes both counter read windows,
one tick of counter quantization and rounding to whole hertz.

At each endpoint the host keeps the tightest of 200 counter reads.
Each timestamp bracketing that read comes with its own maximum error,
precision and timestamp resolution from Linux
[`adjtimex`](https://man7.org/linux/man-pages/man2/adjtimex.2.html).
The calculation allows the larger error on either side. If the selected
read needs a wall-clock fallback, the result is `unknown`, with no bound.
The bound assumes the time service covers each returned timestamp,
a synchronized clock without steps, and an uninterrupted FPGA counter.
It covers the calibration interval only. Recalibrate after a clock change
or reload. Later drift and the cost of timing a block need separate
allowances.

The [250 MHz measurements](evidence/f2-250mhz-timer-2026-12-30/) used an
earlier host tool. Its 600 s reading reported 11.958 ppm of uncertainty.
The record lacks the individual endpoint errors needed to recompute the
bound above. A ten-minute run alone cannot guarantee 1 ppm.
In simulation the clock is ideal: 1 cycle = 10 ns.

**The registers** are two read-only custom CSRs. Like `time`, they need
the TM bit of `mcounteren` in S mode and also that of `scounteren` in U
mode, which Linux sets.

| CSR | Contents |
|---|---|
| `0xCC0` (`sloptime`) | clock cycles since reset; unlike `mcycle` and `mtime` it cannot be written or stopped |
| `0xCC1` (`sloptraps`) | bits 31:0 interrupts taken, bits 63:32 exceptions taken, since reset, in every privilege mode |

FPGA images built before these registers existed raise an
illegal-instruction exception.

### Counting cycles and instructions

`slop_rdcycle()` and `slop_rdinstret()` read the 64-bit `mcycle` and
`minstret` counters, which count from reset. Measure a region like
this:

```c
slop_perf_t p = slop_perf_now();
work();
slop_perf_t t = slop_perf_since(p);   /* t.cycles, t.instret */
```

Reading `instret` doesn't count the reading instruction itself. In
`hello`, a 2-instruction loop of N iterations between two reads gives
exactly 2N + 2.

**Why is it slow?** `slop_events.h` counts what the hardware does, eight
events at a time: cache misses, wrong branch guesses, cycles spent
waiting for memory, and so on. It works in simulation. The published FPGA image
is older than these counters and counts nothing.

```c
static const uint8_t kEvents[] = {SLOP_MHPMEVENT_EVENT_DCACHEMISS,
                                  SLOP_MHPMEVENT_EVENT_BRANCHMISS};
slop_events_t e;
slop_events_start(&e, kEvents, 2);
work();
slop_events_stop(&e);                 /* e.count[0], e.count[1] */
```

All 25 events are listed under [`mhpmevent`](CSRS.md#mhpmevent). Data cache misses count
every line that is fetched, also for a load behind a wrong guess. So a loop over an array can
count a few lines behind its end. On
Linux, `perf stat -e branches,branch-misses,cache-misses ./program` uses
the same counters; `-e r14` picks an event by its number (hexadecimal:
20, data cache misses). There is no overflow interrupt, so `perf record`
cannot sample on them. Example: `sw/examples/event_counters`.

For a benchmark, use `slop_perf_begin()` / `slop_perf_end()` instead.
They read the same counters, print
`SLOP PERF region=0 cycles=<n> instret=<n>`, and also mark the region
for the simulation-only event counters. The markers are writes to
`mhpmevent31`, which the core ignores. In simulation those counters
break every cycle of the region down by cause (fetch, branches, D$,
multi-cycle units, ...). The performance harness (`make -C sim perf`,
benchmarks in `sw/bench/`) runs and validates such programs; see
[`docs/PERFORMANCE.md`](PERFORMANCE.md).

## 14. Limits and gotchas

- **No OS services.** The SDK provides only what is in `slop.h`: no
  libc beyond `mem*`/`strlen`/`strcmp`, no `malloc`/`free` (use
  `slop_alloc`), no files, no libm, no C++ runtime (constructors are
  not run).
- **Memory:** 128 MiB of RAM in the SDK (on the F2, the rest of DDR4
  and the HBM are there too: [section 8.1](#81-the-f2-memory-map-64-gib-ddr4-and-16-gib-hbm)),
  64 KiB of stack by default (`STACK_SIZE=`). Nothing detects a stack overflow: it silently
  overwrites `.bss`. Large buffers belong in static storage or
  `slop_alloc`, not on the stack.
- **Misaligned loads and stores trap** (cause 4 or 6). The SDK builds
  with `-mstrict-align`. Pointer casts (`*(uint32_t *)p` on a byte
  buffer) are still your responsibility.
- **Self-modifying or loaded code:** the D$ is write-back and the I$
  doesn't snoop. After writing instructions, run `slop_fence_i()`
  before executing them. The fence writes back the whole D$ (64+
  cycles) and invalidates the I$.
- **Devices are uncached and slow next to the core:** each MMIO access
  is a single bus round trip. No device has DMA, so cache coherence is
  never an issue.
- **Clock on F2.** Divide cycles by the loaded image's clock in Hz
  for seconds. At the default nominal 250 MHz, one million cycles take
  4 ms. Use `slop_host --info` to check the image and `--calibrate 600` to
  measure the clock. Memory latency in core cycles varies with the
  clock and the memory device.
- **One hart, M-mode only** in the SDK. Supervisor and user mode and
  Sv39 exist in the core, but using them means writing your own trap and
  page-table setup (as OpenSBI and Linux do; see `docs/CORE.md`).
- **Timeouts:** the simulators stop at the cycle limit (default 100M
  for `soc_rtl_tb`, 200M with `make run`) and `slop_host` at
  `--timeout` seconds. Raise them for long programs.

## 15. Examples

All examples are in `sw/examples/<name>/<name>.c`. Each checks known
answers or compares two independent computations, and ends with
`SLOP TEST PASS <name>`. Cycle counts are from `make -C sim examples`
(`soc_rtl_tb`, random memory latency). The last column is the cycle at
which PASS was printed, including startup and UART output.

| Example | What it shows and checks | Key numbers | Total cycles |
|---|---|---|---|
| [`hello`](../sw/examples/hello/hello.c) | UART, `misa` (RV64 IMAFDC present), whether there is a vector unit, exact `instret` of a known loop (2N+2), at most two instructions per cycle, `mtime` tracks `mcycle` | 1000-iteration loop: 2,002 instructions, 2,028 cycles | 52k |
| [`timer_irq`](../sw/examples/timer_irq/timer_irq.c) | CLINT timer: pending but not taken while masked, exactly 10 periodic interrupts while sleeping in `wfi`, none after `slop_timer_off()`, one `msip` software interrupt | latency up to 212 cycles, 10 ticks in 18,270 cycles (9 × 2000 period) | 51k |
| [`block_timer`](../sw/examples/block_timer/block_timer.c) | `slop_time.h`: named, repeated and nested blocks; an empty block takes 0 cycles, n dependent additions take n; an interrupt inside a block is reported; writes to `mtime` and `mcycle` do not disturb the timer | exact to the cycle | 71k |
| [`sha256`](../sw/examples/sha256/sha256.c) | SHA-256 with the crypto library, in one call and in pieces, and in textbook C: FIPS vectors, 55 and 200 bytes vs hashlib, cycle counts | 1 KiB: C 33,029 / library 16,359 cycles | 138k |
| [`aes`](../sw/examples/aes/aes.c) | the crypto library's AES-256-GCM and AES-128-CTR against published answers; a changed message is refused | 1 KiB with AES-128: CTR 2,751 cycles, GCM 4,204 | 50k |
| [`crypto_instr`](../sw/examples/crypto_instr/crypto_instr.c) | every function of `slop_crypto.h`: AES-128 and AES-256 both ways (FIPS 197), SHA-256 and SHA-512 (FIPS 180-4), carry-less products and an S-box from the literature, and all 21 functions against plain C on 2,064 pairs of values | — | 3.24M |
| [`vector_dot`](../sw/examples/vector_dot/vector_dot.c) | **`VECTOR=1` only.** RVV intrinsics: VLEN = 512, int32 dot product == scalar for lengths 0..100 and 1000, vector byte copy at unaligned offsets with guard bytes intact | see [section 11](#11-vector-code) | 201k |
| [`hbm_touch`](../sw/examples/hbm_touch/hbm_touch.c) | **F2 memory map only** ([section 8.1](#81-the-f2-memory-map-64-gib-ddr4-and-16-gib-hbm)): a bump allocator over HBM, 256 KiB written and read back at the start and end of HBM and in DDR4 at +32 GiB, no aliasing | `fpga_top_tb_f2`: 36 cycles per line written, 68 read (simulated AXI timing, not F2 latency) | 1.63M (`fpga_top_tb_f2`) |
| [`fp_math`](../sw/examples/fp_math/fp_math.c) | correctly rounded `fsqrt.d`/`fsqrt.s`, Newton sqrt(2) within 1 ulp in ≤ 6 steps (takes 5), e from its series within 2 ulp, exact dot product, `fmadd` rounds once, `frm` round-up and the NX flag, conversions | 100-element dot: 836 cycles | 38k |

The starting point for your own code is `sw/sdk/template/`. For lower-level
references, see `sw/soc-tests/cpu_soc_test.c` (SHA-256, AES-128 and X25519;
of the SDK it uses only `slop_crypto.h`).
