# AWS EC2 F2 FPGA bring-up plan

Goal: run real code on the in-house core on an
AWS EC2 F2 FPGA at a core clock of **100 MHz or higher**,
with evidence captured from the host runtime (not just a
synthesis timing report). End state: baremetal tests, then
OpenSBI + Linux to `SLOP_LINUX_BOOT_OK`, using the same
payloads already proven in `soc_tb` / QEMU (`docs/QEMU.md`).

## Feasibility check (2026-10-21, research only — nothing launched)

Verdict: **the whole SoC (core + vector unit + L1s + crypto engine +
peripherals) fits comfortably; reaching 100 MHz is the open risk.**

- **Resources** (Yosys `synth_xilinx -family xcup`, whole `slop_soc_top`,
  `fpga-yosys-estimate-32-2026-10-21.log`):
  ~110k LUTs (109,339 logic + ~544 LUTRAM), 31,652 FFs, 32 DSP48E2,
  9 RAMB36 — about 8–9% of the VU47P's ~1.3M LUTs (2,851,800 logic
  cells / 162,960 CLBs × 8 LUTs; derived, confirm in DS890), <2% of FFs
  and DSPs. This is a Yosys estimate (20,281 separate INV cells that
  Vivado folds into LUTs); it excludes the AWS Shell, DDR4 controller,
  CL wrapper, virtual UART and AXI bridge. F0 replaces it with Vivado
  numbers.
- **Readiness gaps 1–3 above are closed on `main`:** synthesizable SoC
  (`rtl/soc/slop_soc_top.sv`, #4), L1 I$/D$ with a latency-tolerant
  bus (#44), multi-cycle FPU and M unit (#41/#43), element-serial
  vector unit with a banked sync-read VRF (#38), vector FP on the
  shared FPU (#47). Gap 4 (Vivado elaboration) remains F0.
- **Fmax expectation:** a first build may land around 50–80 MHz.
  Reaching 100 MHz likely needs a few vector /
  FPU paths pipelined. A labelled lower-clock interim bitstream is an
  acceptable first step.
- **Tooling:** the AWS F2 HDK supports the Small Shell only (no built-in
  DMA; CL gets the full top SLR), base clocks 250 MHz `clk_main_a0` and
  100 MHz `clk_hbm_ref`, other frequencies via `AWS_CLK_GEN` recipes.
  Supported Vivado per the HDK docs: 2024.2 / 2025.1 / 2025.2 (2025.2
  ships on the current Developer AMI). The `vivado_rnd` host has Vivado
  2026.1 with `virtexuplusHBM` device files but **no license**, and the
  VU47P is not a free-edition device — F0 must run on the AWS FPGA
  Developer AMI (license included on EC2), on a non-F2 compute instance.
- **Work still to build for F3:** ~~core bus → AXI4 bridge to Shell
  DDR4~~ (done in F1, below), ~~OCL AXI-Lite mapping of the virtual UART +
  control/reset/cycle counter that `slop_fpga_top` exposes, host loader
  for OpenSBI/Image/DTB~~ (done in F3, below).
- **Cost:** `f2.6xlarge` ≈ $1.98/h On-Demand in us-east-1/us-west-2
  (third-party price trackers; spot seen ≈ $0.67/h). Account F-instance
  quota (128 vCPUs) covers one. Builds (30–90 min) run off-F2.

## F0 result (2026-10-21, #51)

Vivado 2025.2 (F2 Developer AMI 1.19.2) out-of-context synthesis + full
implementation of the whole `slop_soc_top` for `xcvu47p-fsvh2892-2-e`
(F2 Small Shell part, aws-fpga HDK v2.3.5), 100 MHz constraint, script
`fpga/f0/f0_ooc.tcl`, on an r7iz.8xlarge build instance: **27 min wall**
(synth 2:49, place 7:56, route 13:05). Reports:
`evidence/fpga-f0-2026-10-21/`.

| Resource | Used | VU47P | % |
|---|---:|---:|---:|
| CLB LUTs | 78,699 | 1,303,680 | 6.04 |
| CLB registers | 32,463 | 2,607,360 | 1.25 |
| RAMB36 | 9 | 2,016 | 0.45 |
| DSP48E2 | 29 | 9,024 | 0.32 |
| URAM | 0 | 960 | 0 |

- Timing at 10 ns: setup WNS **−4.703 ns** (TNS −48,526 ns, 19,765 failing
  endpoints), hold WHS +0.042 ns → about **68 MHz** today.
- Worst path: vector register file BRAM read (`u_vregfile ... mem_q_reg`,
  no BRAM output register) → 63 logic levels (17 CARRY8) → core
  `exmem_result_q`. 65% of the delay is routing.
- Portability: one fix needed for Vivado (`slop_alu` `input var` for
  the enum-typed port under `default_nettype none`).
- Next (#53): register the VRF BRAM outputs (free BRAM DOB_REG, FPGA build
  only), then pipeline the vector datapath into EX/MEM; re-run F0 after
  each step.
- #53 step 1 done (2026-10-21): `SLOP_VRF_OREG` → WNS −4.226 ns (≈70.3 MHz).
  The FPGA build should define it. Next limit: the MEM-stage translate /
  PMP / trap-cause path (68 levels) into `exmem_result_q`.
- #53 done (2026-10-24): with `SLOP_FPGA_TIMING` as well and timing-driven synthesis
  (`F0_STRATEGY=iter`) → WNS **+0.782 ns** (≈108.5 MHz), no failing endpoint, hold +0.019 ns
  ([evidence](evidence/README.md#100-mhz-integration-relative-path-root-cause-pmp-port-proof-gates-2026-10-24-branch-53-100mhz-afi)).

These F0 results cover `slop_core`, the
[reference core](VERIFICATION.md#the-tests-of-the-out-of-order-core)
used in the 100 MHz vector image. For the two-lane out-of-order core,
see the [250 MHz full-Shell route](#250-mhz-build-target-149).

## F1 status (2026-10-21, #52): FPGA SoC top + AXI4 DDR bridge

What exists now (Verilator-proven, not yet synthesized in Vivado):

- `rtl/fpga/slop_fpga_top.sv` — the unit the F2 CL wrapper (#54)
  instantiates: the unchanged `slop_soc_top` (core + L1s + boot ROM +
  CLINT + PLIC + 16550 + crypto; same memory map and
  `sw/linux/slop.dts`, RAM 128 MiB at `0x8000_0000`), its external-RAM
  memory bus bridged to an AXI4 master, plus boot/control and
  virtual-UART ports.
- `rtl/fpga/slop_mbus_axi4.sv` — mbus → AXI4 master bridge.
  `AXI_DATA_W` 64/128/256/512 (`AXI_ID_W`, `AXI_ADDR_W`, `AXI_ID`
  parameters; one fixed ID, so answers come in order). Up to 4 writes and 4 line
  reads are open at once ([CORE.md](CORE.md#soc-integration)). Single-beat
  accesses (uncached, 8 bytes) become narrow `AxSIZE=3`, `AxLEN=0`
  transfers with `WSTRB` on the addressed lane; L1 line refills and
  write-backs (64-byte, line-aligned, 8 × 64-bit beats) become INCR
  bursts of `64/(AXI_DATA_W/8)` wide beats — **one 512-bit beat at the
  Shell DDR4 width**, so no separate width converter is needed. Write
  beats are packed into wide W beats; wide R beats are unpacked into
  64-bit mbus beats (RREADY drops only while unpacking). All AXI
  outputs are registered; AW and W are issued independently; B and R
  are always accepted when a response is expected. xRESP errors and
  unexpected IDs set a sticky `mem_err_o` (the mbus has no error
  response). `ARPROT[2]` = instruction fetch, `AxCACHE=0011`.
- `rtl/fpga/slop_fifo.sv` — small FWFT FIFO for the virtual UART.
- `slop_uart16550` / `slop_soc_top` gained `rx_ready_o` /
  `uart_rx_ready_o` (high when a byte on the parallel RX port is
  accepted) so host RX bytes are never dropped.

Clocking choice: **one clock domain.** `clk_i` clocks the SoC, the
bridge and the AXI master; CDC is out of scope for F1. #54 either runs
the core on `clk_main_a0` (250 MHz, unlikely to close) or, more likely,
on an `AWS_CLK_GEN` clock with an AXI clock converter between the
bridge and the Shell DDR4 port, and does its own OCL-side CDC.

Interface for #54 (`slop_fpga_top` ports, all on `clk_i`):

| Port | Dir | Meaning |
|---|---|---|
| `clk_i`, `rst_ni` | in | core clock; Shell reset for that domain (active low, synchronized inside) |
| `soc_reset_req_i` | in | 1 = hold the SoC in reset. Map to an OCL control bit that **resets to 1**; the host loads DDR, then writes 0. Asserting it while running quiesces the bridge (no new requests), waits until nothing is open to DDR4 any more, then resets the SoC — the AXI side never sees a torn burst. With a second-level cache it is also written back first |
| `soc_in_reset_o` | out | SoC is held in reset |
| `boot_pc_i[63:0]` | in | reset PC (`0x1000` = boot ROM → OpenSBI at `0x8000_0000`, DTB `0x8300_0000`) |
| `cache_en_i` | in | L1 strap, sampled during reset (1 for normal runs) |
| `l2_en_i`, `l2_hits_o`, `l2_misses_o`, `l2_wbacks_o` | | second-level cache: switch and counters (no effect and 0 with `L2_KIB = 0`) |
| `l2_prefetched_o`, `l2_used_o`, `l2_late_o` | out | 64-bit counters for the optional next-line prefetcher |
| `cycle_count_o[63:0]` | out | free-running `clk_i` count since `rst_ni` release — read twice over OCL against host wall time to measure the runtime clock |
| `mem_err_o` | out | sticky AXI error |
| `trap_o`, `trap_cause_o`, `trap_pc_o` | out | core trap pulse (debug) |
| `uart_tx_data_o[7:0]`, `uart_tx_valid_o`, `uart_tx_pop_i`, `uart_tx_count_o`, `uart_tx_overflow_o` | | SoC → host byte FIFO (FWFT, `UART_TX_DEPTH`=1024); overflow is sticky until the next SoC reset; never flushed |
| `uart_rx_data_i[7:0]`, `uart_rx_push_i`, `uart_rx_full_o`, `uart_rx_count_o` | | host → SoC byte FIFO (`UART_RX_DEPTH`=64), fed into the 16550 whenever it has room; flushed when a running SoC is reset |
| `m_axi_*` | | AXI4 master (AW/W/B/AR/R incl. `id`, `len`, `size`, `burst`, `lock`, `cache`, `prot`, `qos`) → Shell DDR4 |

Parameters: `AXI_DATA_W` (set 512 for the Shell DDR4), `AXI_ID_W`,
`AXI_ADDR_W` (64), `AXI_ID`, `DDR_BASE` (DDR offset of SoC RAM, default
0), `RAM_SIZE` (128 MiB, must match the DTS), FIFO depths, `L2_KIB` and
`L2_WAYS` (second-level cache, default 0 = none), and the L1 geometry
passed through to `slop_soc_top`.

Verilator proof (`evidence`):
`tb/cpp/axi4_slave_model.h` stands in for the Shell DDR4 (seeded
latency, R gaps, AW/W/AR backpressure; checks VALID/payload stability,
WLAST, burst shape, 4 KiB, WSTRB lanes). A write gets into its memory at a
random time up to its B, and half of the read beats show the memory only when they are
offered, so whoever reads too early gets old data. `make -C sim axibridge` (in
core-test) runs the bridge alone against a reference memory at 64,
128, 256 and 512 bits; `make -C sim fpgatop-quick` (in core-test) and
`fpgatop` run firmware through `slop_fpga_top` at 64- and 512-bit AXI
with DDR-like latency (8–40 cycles): a D$-thrashing memory test with
partial stores + a 170-byte virtual-UART RX line, mid-traffic SoC reset
and rerun, `SOC HASH PASS`, both crypto images (`SOC CRYPTO PASS`);
`fpgatop-rvtests` runs the upstream riscv-tests uncached through the
AXI path; `fpgatop-hello` boots OpenSBI + `s_hello`.

Not done in F1: Vivado elaboration/synthesis of the FPGA top (F0/#51),
any CDC, BRAM-only bring-up variant (unneeded: the AXI path works at
every width), AXI-Lite/OCL register map (#54).

## F3 status (2026-10-21, #54): AWS CL wrapper, virtual UART, host runtime

Pinned toolchain: **aws-fpga HDK v2.3.5** (tag `v2.3.5`, commit
`c34f88e97eaf8a9b6ea7a3516ab65ee64690ab82`), **Small Shell
`0x10212415`**, part `xcvu47p-fsvh2892-2-e`, Vivado 2025.2 on the F2
Developer AMI 1.19.2. Everything is built unencrypted (`--no-encrypt`)
so the AFI can be published and rebuilt from this repository.

### CL architecture (`fpga/cl_slop/`, HDK CL layout)

```
Shell SDA ──────────────────────────────> AWS_CLK_GEN (all 4 MMCM groups)
                                             └─ clk_extra_b1 = default core clock
Shell clk_main_a0 ─> local MMCM ─> BUFG ─> core clock for --mmcm-* builds
Shell OCL (AXI-Lite, clk_main_a0) ─> OCL_CDC (AXI-Lite clock converter)
   ─> SLOP = slop_fpga_ocl (core clock)
        slop_ocl_regs (OCL register map below)
        slop_fpga_top (SoC + mbus→AXI4 bridge @512 bit + UART FIFOs)
            m_axi ─> DDR_CDC (AXI4 clock converter, 512 b) ─> SmartConnect "ATG" ─┐
Shell PCIS (host loads DDR) ─> PCIS_SLC (register slice) ─> SmartConnect "XDMA" ─┤
            SmartConnect 2x2 (HDK cl_axi_sc_2x2, clk_main_a0):                  │
              DDRA 0x0..64 GiB ─> SH_DDR (sh_ddr, Shell DDR4 controller)  <─────┘
              DDRB 64 GiB..    ─> DDRB_DECERR (slop_axi_decerr)
```

- `design/cl_slop.sv` — CL top: AWS_CLK_GEN (named `AWS_CLK_GEN`
  in the CL top as the HDK requires, SDA wired straight to it), the
  two Xilinx clock converters (HDK IP `cl_axi_clock_converter`,
  `cl_axi_clock_converter_light`), PCIS register slice
  (`axi_register_slice`), SmartConnect (`cl_axi_sc_2x2` block design),
  `sh_ddr` with the stat bus piped like the HDK examples, FLR
  handshake, PCIe IDs (`cl_id_defines.vh`: `0xF054/0x1D0F`,
  subsystem `0x5160/0x1D0F`), CL_TEMPLATE tie-offs for PCIM, IRQs,
  virtual JTAG, HBM APB and the PCIe pass-through pins. Virtual LEDs:
  bit 0 SoC held in reset, bit 1 AXI error, bit 2 DDR calibrated.
- `rtl/fpga/slop_fpga_ocl.sv` + `rtl/fpga/slop_ocl_regs.sv` — the
  core-clock half (no Xilinx primitives; Verilator-linted).
  `rtl/fpga/slop_axi_decerr.sv` — DECERR responder.
- Resets: `sh_ddr` gets `rst_main_n` only (HDK rule); the main-clock
  fabric uses AWS_CLK_GEN `cl_rst_main_n`; the core domain and both
  clock-converter sides use `cl_rst_b1_n AND cl_rst_main_n` (XPM
  synchronizers into each clock), so both converter sides reset
  together. `cl_rst_b1_n` stays asserted after AFI load until the host
  calls `aws_clkgen_deassert_resets()` / `aws_clkgen_set_recipe()`.
  The SoC is additionally held by OCL `CTRL.soc_reset_req` (resets
  to 1).
- Resets and the AES tables (#233): registers with an asynchronous reset,
  like the core's, can damage the contents of a block RAM that they
  address, even when nothing is written
  ([UG573](https://docs.amd.com/r/en-US/ug573-ultrascale-memory-resources/Block-RAM-Summary)),
  and by default Vivado does not time what follows a reset pin
  ([UG835](https://docs.amd.com/r/en-US/ug835-vivado-tcl-commands/config_timing_analysis)).
  The SoC's caches, register files and FIFOs start empty or undefined
  after a reset anyway, but the AES tables are only filled when the FPGA is
  loaded. So `slop_fpga_top` disables them one clock cycle before every SoC
  reset; any other table that Vivado puts in block RAM needs the same, unless
  wrong contents do no harm (those of the direction and jump predictors are only hints). While the core clock stands still the reset waits:
  assert it before changing the clock, as the AWS SDK does.
  `make -C sim fpgatop-aes-reset` tests the order, with either core, not the
  electrical effect.
- Clock-domain crossings: only the two AXI clock converters and XPM
  CDC cells (`xpm_cdc_async_rst`, `xpm_cdc_single`,
  `xpm_cdc_array_single`).
- Placement: `small_shell_cl_pnr_user.xdc` keeps `SLOP`, `DDR_CDC`
  and `SH_DDR` in SLR2 (clock regions X0Y8:X7Y11, wholly CL, where
  the HDK `cl_mem_perf` example also places `SH_DDR`).
- DDR map: SoC RAM `0x8000_0000 + x` (128 MiB, `sw/linux/slop.dts`)
  = DDR / PCIS (AppPF BAR4) offset `x` (bridge `DDR_BASE = 0`,
  `MEM_MASK = 0x07FF_FFFF`). OpenSBI `fw_jump.bin` → PCIS `0x0`,
  Linux `Image` → `0x20_0000`, DTB → `0x300_0000`.

### Core clock recipe

By default the core runs on AWS_CLK_GEN **group B, `clk_extra_b1`**. Recipe is a
build parameter (`fpga/scripts/build_cl_slop.sh --recipe-b`), also
settable at run time (`slop_host --recipe-b N` →
`aws_clkgen_set_recipe`):

| Recipe | clk_extra_b1 | Use |
|---|---:|---|
| **B1** (default) | **62.5 MHz** | **interim label for the first AFI** — F0 closed ~68 MHz OOC; the CL build closes 16 ns with +0.147 ns |
| B4 | 75 MHz | after partial #53 progress |
| **B5** | **100 MHz** | #53, the [2026-12-26 vector image](#flash-slopcore-on-your-own-f2) with the reference core, +0.133 ns at 10 ns |

All four groups remain available to the SDK. A and C use A1 and C0.
HBM uses H0 (250 MHz) by default. The host reports the nominal clock
from OCL `CLK_KHZ` and compares it with the measured rate.

#### 250 MHz build target (#149)

Run `fpga/scripts/build_cl_slop.sh --mmcm-250 --no-vector --mmu` for the
two-lane scalar core with Sv39. Use `--vector` in place of `--no-vector`
for the vector build. The build selects `SLOP_MMCM_250`. The local
`MMCME4_BASE` takes the Shell's 250 MHz clock with an input divider of 1,
multiplies by 5 for a 1250 MHz VCO and divides by 5 for a 4 ns core period.
A BUFG distributes this clock. Both AXI clock converters stay in the
design even though the nominal core and Shell frequencies match.

Add `--timing-placement` to try Vivado's `ExtraTimingOpt` placement
directive. The default remains `SSI_SpreadLogic_high`. Both runs use
`AggressiveExplore` for physical optimization and routing and apply the
same timing checks before packaging. The build records the placement
directive in `<TAG>.slop_source.txt`. Use a fresh tag for each run.

The full F2 Small Shell route for the scalar build at `690a525e` (#503)
met timing in Vivado 2025.2 on the XCVU47P. The worst slacks were
+0.019 ns for setup (WNS), +0.007 ns for hold (WHS) and 0.000 ns for
pulse width (WPWS). The customer logic used 106,578 LUTs, including
51,116 for the CPU. The [250 MHz release record](evidence/f2-250mhz-release-2026-12-30/README.md)
includes the physical clock measurements, Linux checks and benchmark.
To reproduce the winning route, use the additional floorplan and
physical optimization steps from its `slop-f2-250-route.tcl` asset.

`slop_host --info` reports `core_clk_khz=250000` and
`core_clk_hz=250000000`. The RTC advances by 4 ns per cycle.
Use `slop-f2-250.dtb` for Linux or `slop-f2-250-v.dtb` for a vector
build. Both set `timebase-frequency` to 250000000 Hz.

#### 254.6 MHz build target (#149)

Run `fpga/scripts/build_cl_slop.sh --mmcm-254 --no-vector --mmu` for the
two-lane scalar design with Sv39. The F2 Shell supplies 250 MHz. The
MMCME4 divides by 19, multiplies by 96.75 and divides by 5, giving
9675/38 MHz (about 254.605263 MHz). The VCO runs at about 1273 MHz.
See [AMD UG572](https://docs.amd.com/r/en-US/ug572-ultrascale-clocking/MMCM-Attributes)
and [DS923](https://docs.amd.com/r/en-US/ds923-virtex-ultrascale-plus/MMCM-Switching-Characteristics).
The host reports `core_clk_khz=254605` and `core_clk_hz=254605263`.
Linux uses `slop-f2-254.dtb` or `slop-f2-254-v.dtb` for vector builds.

The [earlier 254.6 MHz estimate](evidence/scalar-route-2026-12-30.md)
covers only a standalone design.

#### Intermediate F2 clock targets (#486 and #487)

Use one of the following switches with `fpga/scripts/build_cl_slop.sh`.
For comparisons with the 250 MHz image, keep `--no-vector --mmu
--dcache-kib 128 --l2-kib 4096 --timing-placement` and the same
implementation directives. These switches select a build target.
A new hardware result requires a clean full Shell route and a measured
clock on F2.

| Switch | Core MHz | MMCM input divider, multiplier, output divider | Period (ns) | OCL kHz | RTC and Linux Hz | Scalar DTB |
|---|---:|---|---:|---:|---:|---|
| `--mmcm-266` | 800/3 | 3, 16, 5 | 3.750 | 266667 | 266666667 | `slop-f2-266.dtb` |
| `--mmcm-300` | 300 | 5, 24, 4 | 10/3 | 300000 | 300000000 | `slop-f2-300.dtb` |

Both use the 250 MHz Shell input. The kHz and Hz fields round the
derived frequency independently. The host picks the matching `-v.dtb`
for vector builds. The synthesis log must show the local MMCM frequency
and the matching `SLOP_CORE_CLK_KHZ` value before comparing slack.

#### Verifying the Small Shell reports

Every fixed profile requires a fresh full Shell route. Each keeps
group B at B1 and rejects `--recipe-b` at build time and in the host.
Before packaging, Vivado reopens the routed checkpoint and verifies
the derived clock. The build requires a complete timing
summary with no setup, hold or pulse width failures. Inspect
`<tag>.fixed_timing.rpt` in the checkpoint directory, review clock
crossings, then test a private AFI and measure the core clock on F2
before publishing any hardware result.

On Vivado 2025.2 build 6299465, the [released 100 MHz F2
checkpoint](evidence/f2-100mhz-release-2026-12-26/README.md) has 35
unclocked PCIe pins and one pulse-width diagnostic outside the customer
logic. The two PCIe clock roots account for 34 pins and one pin. The
customer logic contains 11 endpoints on constant clocks inside the AWS
DDR calibration debug arbiter. The Slopcore SoC itself has none of these
diagnostics.

The build checks the full routed design, then independently checks
`WRAPPER/CL` and `WRAPPER/CL/SLOP`. It retains the three reports and
the bus skew report together. `fpga/scripts/check_fixed_reports.sh`
compares the complete timing diagnostic sections with SHA-256 digests
from the released checkpoint. The comparison includes pin names, every
count, all 12 checks and all detail lines. A difference needs review.
All 43 bus skew checks and the global setup, hold and pulse width
checks must pass. Each skew constraint needs its own passing result.
These checks add no timing exceptions.

To reproduce the reference, verify the release archive against the
checksum in the linked release record. Open the extracted `2026_12_26-002337.SH_CL_routed.dcp`
in Vivado 2025.2 and run

```tcl
set r reference.rpt
report_timing_summary -delay_type min_max -check_timing_verbose -file $r
foreach {label name} {cl WRAPPER/CL soc WRAPPER/CL/SLOP} {
  check_timing -verbose -cells [get_cells -quiet $name] -file $r.$label
}
report_bus_skew -file $r.skew
```

Run `bash fpga/scripts/check_fixed_reports.sh reference.rpt` from the
repository. The released route reports setup +0.133 ns, hold +0.010 ns
and pulse width 0.000 ns. Each new build still requires a separate
check of its actual MMCM period, routing and core paths on the same DCP.

#### Experimental 322.265625 MHz core clock (#149)

`fpga/scripts/build_cl_slop.sh --mmcm-322 --no-vector` requests a fixed
core clock. Use `--vector` for the vector build. This profile has no routed
timing result or published AFI. Keep the two-lane core and inspect the
[standalone timing reports](../fpga/f0/README.md) before paying for a CL build.

The [F2 clock guide](https://awsdocs-fpga-f2.readthedocs-hosted.com/latest/hdk/docs/Clock-Recipes-User-Guide.html)
allows an additional MMCM. The 250 MHz Shell input divided by 4, multiplied
by 20.625 and divided by 4 gives 322.265625 MHz. A BUFG distributes the
clock. The SDK still controls reset and group B stays at B1. Lock loss
asserts reset on both sides of the converters and restarts the MMCM.
Each domain releases reset on its own clock.

The fixed profile rejects `--recipe-b` at build time and in the host.
Use a fresh tag and run synthesis with the build. The script checks the
derived clock period after synthesis and refuses to package the fixed
profile after a Vivado error or a timing violation. Verify setup, hold
and all clock crossings on the routed CL before using the image.

`slop_host --info` reports `core_clk_khz=322266` for the rounded OCL
register and `core_clk_hz=322265625` for the exact nominal rate. The RTC
and Linux timer use the exact rate. A 32-bit encoded link carrying
10.3125 Gb/s has this word rate. A 32-bit 10 Gb/s payload interface runs
at 312.5 MHz. See [AMD PG157](https://docs.amd.com/api/khub/documents/RxRADz7rWG0_0scZyMHuzg/content#page=91).
A separate transceiver clock still needs a safe crossing. This build
does not add a MAC or PCS.

### OCL register map (AppPF BAR0, 32-bit accesses)

All registers live in the core-clock domain behind the AXI-Lite clock
converter. Unmapped reads return `0xBAAD_DEC0`; registers alias every
4 KiB.

| Offset | Name | Access | Reset | Meaning |
|---|---|---|---|---|
| 0x000 | ID | RO | `0x534C_4F50` | "SLOP" |
| 0x004 | VERSION | RO | `0x0003_0001` | F3, revision 1 |
| 0x008 | CTRL | RW | `0x3` | bit 0 `soc_reset_req` (1 = hold SoC in reset; a running SoC is quiesced first, see F1), bit 1 `cache_en` (L1 strap, sampled in reset) |
| 0x00C | STATUS | RO | | bit 0 `soc_in_reset`, 1 `mem_err` (sticky AXI error), 2 `tx_overflow` (sticky until SoC reset), 3 `rx_full`, 4 trap seen since release, 5 TX data available, 6 DDR calibrated |
| 0x010 / 0x014 | BOOT_PC_LO / HI | RW | `0x1000` | reset PC (`0x1000` = boot ROM, which jumps to `0x8000_0000` with the DTB at `0x8300_0000`) |
| 0x018 | CYCLE_LO | RO, side effect | | core-clock cycles since CL reset, low half; **reading it snapshots the high half** |
| 0x01C | CYCLE_HI | RO | | high half captured by the last CYCLE_LO read (read LO then HI = atomic 64-bit value) |
| 0x020 | TRAP_COUNT | RO | 0 | core traps since release (cleared while held) |
| 0x024 | CLK_KHZ | RO | build | nominal core clock of the build recipe (62500 for B1, 100000 for B5) |
| 0x028 / 0x02C | TRAP_CAUSE_LO / HI | RO | | cause of the last trap (`trap_cause_o`) |
| 0x030 / 0x034 | TRAP_PC_LO / HI | RO | | PC of the last trap |
| 0x03C | SCRATCH | RW | 0 | host scratch |
| 0x040 | UART_TX_DATA | RO, pops | | bit 31 valid, bits 7:0 byte; a read with bit 31 set **pops** the TX FIFO (1024 B, SoC → host) |
| 0x044 | UART_TX_STATUS | RO | | bit 31 overflow, bits 15:0 bytes waiting |
| 0x048 | UART_RX_DATA | WO, pushes | | bits 7:0 pushed into the RX FIFO (64 B, host → SoC); dropped when full |
| 0x04C | UART_RX_STATUS | RO | | bit 31 full, bits 15:0 bytes queued |

### Building the DCP

```
# on the F2 Developer AMI (Vivado 2025.2), aws-fpga v2.3.5 at
# $AWS_FPGA_REPO_DIR (default ~/src/project_data/aws-fpga)
fpga/scripts/build_cl_slop.sh --recipe-b B1 [--vector|--no-vector] [--mmu|--no-mmu] [--reference-core] \
    [--dcache-kib 32|128] [--l2-kib 0|1024|4096] [--tag NAME]
```

The build uses the out-of-order core by default. `--reference-core` selects
the core used in the 100 MHz vector image.
Both get the structures that the FPGA needs for its clock (`SLOP_FPGA_TIMING`,
`SLOP_VRF_OREG`).

**The L1 data cache** defaults to 32 KiB. For the out-of-order core only,
`--dcache-kib 128` selects the experimental 128 KiB design (`SLOP_DCACHE_128`).
The instruction cache stays at 64 KiB. Choose the size at synthesis.
`<tag>.slop_source.txt` records `dcache_kib=32`, `dcache_kib=128` or
`dcache_kib=from-checkpoint` for implementation-only runs. To target 250 MHz
with Sv39 and the [4 MiB L2](#second-level-cache), use

```sh
fpga/scripts/build_cl_slop.sh --mmcm-250 --no-vector --mmu --dcache-kib 128 --l2-kib 4096
```

Check timing for this new layout before submitting an AFI.

**The MMU** is on by default on both cores (`--mmu`, `SLOP_MMU=1`). Keep it on
for the Linux image. For firmware that uses physical addresses only, build with
`--no-mmu` (`SLOP_MMU=0`) to omit the shared MMU and its TLBs. Choose at synthesis
with one of these switches. The script rejects `--define SLOP_MMU=...`.
`<tag>.slop_source.txt` records `mmu=1` or `mmu=0`. An implementation-only run
uses the synthesized design and records `mmu=from-checkpoint`.

**The vector unit** is an [option](CORE.md#with-or-without-the-vector-unit): `--vector` puts it
into the image (the define `SLOP_VECTOR=1`), `--no-vector` leaves it out (`SLOP_VECTOR=0`).
With neither, the line in `rtl/core/slop_pkg.sv` decides, and it says without. `<tag>.slop_source.txt` next to the
checkpoint records `vector=1` or `vector=0` for every build. On an image without the unit,
programs with vector instructions stop with an illegal instruction, under Linux with `SIGILL`.
All other programs run as before.

An image tells what it has: `slop_host` prints it on every run, and `slop_host --info` has the
line `vector_bits=512` or `vector_bits=0`. For an image from before `VERSION` `0x0004_0002`,
which cannot tell, it assumes 512 bits and warns. `slop_host --linux` ends with exit status 3
before Linux starts if the device tree names vectors and the image has none.

The script starts Vivado with the HDK's `build_all.tcl` for the Small Shell, not
encrypted, with the clock recipes A1, B1, C0 and H0 (`--recipe-hbm` for
another one), as the HDK's own `aws_build_dcp_from_cl.py` would. The HDK
scripts are linked into `fpga/cl_slop/build/scripts/`; `synth_cl_slop.tcl`
there reads the SoC RTL straight from `rtl/` (`fpga/scripts/rtl_files.tcl` has the
list). Then it packs `fpga/cl_slop/build/checkpoints/<tag>.Developer_CL.tar` (routed DCP +
manifest: the `create-fpga-image` input for #55). Reports are in
`fpga/cl_slop/build/reports/`.

#### What a build takes

Vivado runs on the FPGA Developer AMI, on an instance without an FPGA. All recorded runs are of
the reference core:

| Run | Machine | Time | Source |
|---|---|---:|---|
| Image, B1, 2026-10-21 | r7iz.8xlarge (32 vCPUs) | 1 h 07 to 1 h 09 min | below |
| Image, B1, 2026-10-22 | r7iz.8xlarge | 1 h 03 min | [`f2-platform-73`](evidence/f2-platform-73-2026-10-22/SUMMARY.md) |
| Image, B5, two builds, 2026-10-22 | not recorded | 48 and 51 min | [`f2-100mhz-cl`](evidence/f2-100mhz-cl-2026-10-22/README.md) |
| Image, B5, vector release, 2026-12-26 | not recorded | 52 min 30 s | [`f2-100mhz-release`](evidence/f2-100mhz-release-2026-12-26/README.md) |
| AWS makes the AFI from it (`create-fpga-image`) | none of ours | 26 and 23 min | created and available times in the two files above |
| Clock run, whole SoC alone (`fpga/f0/f0_ooc.tcl`), older flow, 2026-10-21 and 2026-10-22 | r7iz.8xlarge | 27 and 33 min | [F0](#f0-result-2026-10-21-51), [`fpga-timing-53-baseline`](evidence/fpga-timing-53-baseline-2026-10-22.md) |
| Clock run, the hard circuits alone (`fpga/scripts/ooo_clock.tcl`) | | never run | |

The out-of-order core is larger ([sizes](OOO_DESIGN.md#size-and-longest-paths)), so a build can
take longer; how much is not known. Everything on the core clock, with its files and defines from
the build script, has 70,326 LUTs and 6,200 more as RAM in Yosys, about a sixth of one of the
three dies of the VU47P. The longest path, 18 LUT levels, is in the memory engine, which the
public image has as well. Amazon's
[price list](https://b0.p.awsstatic.com/pricing/2.0/meteredUnitMaps/ec2/USD/current/ec2-ondemand-without-sec-sel/US%20East%20(N.%20Virginia)/Linux/index.json)
of 2026-12-28 has $2.976 per hour for an r7iz.8xlarge and $1.98 for an f2.6xlarge (On-Demand,
Linux, us-east-1), without disks and data transfer.

The shortest run that answers for the whole core is this one. It needs no F2 and makes no image:

```
vivado -mode batch -source fpga/f0/f0_ooc.tcl -tclargs build/f0 10.0
```

Append `SLOP_VECTOR=0` to measure the SoC without the vector unit. Append
`SLOP_MMU=0` to omit address translation, or `SLOP_MMU=1` for the default.

It prints the worst slack at 100 MHz. The numbers to compare it with are those of the reference
core with the same flow and settings: [+0.782 ns](#f0-result-2026-10-21-51), which is 108.5 MHz,
and +0.133 ns in the [100 MHz image](evidence/f2-100mhz-release-2026-12-26/README.md). Both are
from before the hypervisor extension was removed from that core.

No time is recorded for this flow. The two clock runs in the table are of the older one
(`F0_STRATEGY=base`), which defines the clock only after synthesis. The first had none of the
FPGA settings and came to about 68 MHz, the second had only `SLOP_VRF_OREG` and came to about
70 MHz.


#### Checking the build without Vivado

`bash fpga/test/build_test.sh --launcher-only` checks the working directory, environment
and arguments for `BuildAll`, `SynthCL` and `ImplCL` against the HDK 2.3.5 conventions.
It compares the complete manifest, checkpoint hash, archive contents and optional probes
using stand-ins for the HDK and Vivado. This subset needs no Verilator or AWS account.

`bash fpga/test/build_test.sh` (20 seconds, part of `make test`) runs the build script, the HDK
steps and the clock scripts with `fpga/test/vivado`, which stands in for Vivado. It checks the
arguments, that every file exists, the defines, which core comes out, the cells that the
constraints name, the archive, the parameters in `cl_slop.sv`, and that the simulation in XSIM
has the same files and takes the core that its options name. Verilator checks
the elaborated design. The out-of-order core must have the vector modules only
with vectors enabled. Both cores must have `slop_mmu` and `slop_tlb2` by default
and neither module with `--no-mmu`. With an aws-fpga
checkout as its argument it runs the Tcl files of the real HDK, and Verilator reads `cl_slop.sv`,
too, if it knows the option `MODMISSING` (5.020 of Ubuntu 24.04 does not). Then Verilator reads
the files as synthesis gets them. `make -C sim fpga-image` compiles the same list with the same defines
and boots two test programs on it; `VECTOR=1` or `VECTOR=0` takes the image of `--vector` or
`--no-vector`. Then the tests of the F2 memory map run on the same core
and structures.

#### The first image

Result (2026-10-21, recipe B1, r7iz.8xlarge F2 Developer AMI 1.19.2,
Vivado 2025.2; reports in
`evidence/fpga-cl-54-2026-10-21/`):
the full `BuildAll` flow (synthesis, link into the Small Shell
`cl_bb_routed` checkpoint, place, phys_opt, route) completes in
**1 h 07–1 h 09 min**; **"SUCCESS: Design has no negative slack path"**,
so the HDK writes `post_route.dcp` (not `.VIOLATED`) and the
`Developer_CL.tar` (manifest: PCIe `0xF054/0x1D0F`, subsystem
`0x5160/0x1D0F`, shell `0x10212415`, hdk 2.3.5, tool v2025.2, recipes
A1/B1/C0/H2). Three builds (commits `9ed857b`, `77373eb`, `4058108`;
the RTL between them changed only in simulation-only code) gave
identical timing and utilization. **Candidate for #55:**
`2026_10_21-092135.Developer_CL.tar` from `4058108` (sha256
`9a8ecf4a5c8f594d1086942e7e33d4de63fe58f81e986d32d948a1a092cbc112`,
manifest `dcp_hash=b7e54d4f2c059be6adbe2db9bc2d36f189c4c75385e76b1177feeb14bbffbf7d`),
kept on the build instance under
`~/cl-sigil-build3/fpga/cl_slop/build/checkpoints/`. (Pass `--tag` only
in the HDK's `YYYY_MM_DD-HHMMSS` form: it becomes the manifest `date`.)

| Clock (period) | Setup WNS | Hold WHS | Endpoints |
|---|---:|---:|---:|
| core `clk_extra_b1` = `clk_out2_clk_mmcm_b` (16 ns, B1 62.5 MHz) | **+0.147 ns** | +0.010 ns | 84,473 |
| `clk_main_a0` (4 ns, 250 MHz: SmartConnect, PCIS slice, converters' main side) | +0.197 ns | +0.011 ns | 78,905 |
| DDR4 controller `mmcm_clkout0` | +0.213 ns | +0.010 ns | 64,317 |
| core ↔ main crossings (clock converters, XPM) | +3.577 / +3.958 ns | | 72 / 52 |
| whole design (incl. `async_default` recovery in `clk_main_a0`) | +0.070 ns | +0.010 ns | 275,923 |

The core path closes 16 ns with 0.147 ns to spare (≈63.1 MHz Fmax
estimate), the same picture as F0's 68 MHz OOC result once the Shell,
pblock and DDR placement are in: worst path is again the vector
register file BRAM read (`u_vregfile ... mem_q_reg`, no output
register) → 43 logic levels (13 CARRY8) → D$ data RAM enable, 70%
routing. B1 therefore has no margin to spare; 75 MHz (B4) or
100 MHz (B5) needs #53's pipelining first.

Utilization of the CL partition (`WRAPPER/CL`, post-route):

| Block | LUTs | FFs | RAMB36 | RAMB18 | DSP |
|---|---:|---:|---:|---:|---:|
| **CL total** | **122,329 (9.4%)** | **95,551 (3.7%)** | **71** | **3** | **32** |
| SLOP (SoC + bridge + OCL regs) | 80,529 | 34,572 | 9 | 0 | 29 |
| SH_DDR (DDR4 controller) | 23,638 | 31,544 | 26 | 1 | 3 |
| DDR_XBAR (SmartConnect 2x2) | 8,495 | 15,338 | 36 | 2 | 0 |
| AWS_CLK_GEN (4 MMCMs + regs) | 5,636 | 7,699 | 0 | 0 | 0 |
| DDR_CDC / OCL_CDC / PCIS_SLC | 889 / 42 / 672 | 2,816 / 282 / 2,647 | 0 | 0 | 0 |

(Percentages of the VU47P; 5 MMCMs incl. the DDR controller's.)

### Simulating (HDK XSIM)

```
# firmware from the dev machine: make -C sim build/soc-tests/*.bin
fpga/scripts/sim_cl_slop.sh [--reference-core] [--vector|--no-vector] [--mmu|--no-mmu] \
    [--dcache-kib 32|128] <fw_dir> test_slop_regs test_slop_hash ...
```

simulates the CL with the core and the settings of the image. It uses the HDK testbench (Shell BFM on OCL/PCIS/SDA/stat bus) with the
HDK fast AXI memory model behind `sh_ddr` (`AXI_MEMORY_MODEL=1`:
DDR4 calibration and DRAM timing are not simulated; the
PCIS/SoC → SmartConnect → `sh_ddr` AXI path is). Tests in
`fpga/cl_slop/verif/tests/` do what the host does: program
AWS_CLK_GEN group B to B1 over SDA and release its resets, Shell DDR
init over the stat bus, hold the SoC, load the image over PCIS (with
read-back), set the boot PC, release, drain the virtual UART over OCL
(feeding RX bytes when given) until the pass string.
`test_slop_host_cosim` instead runs **`fpga/host/slop_host.c`
itself** against the simulated CL (DPI shim
`fpga/host/cosim/slop_host_cosim.c` maps the SDK calls onto the BFM).

Results (2026-10-21, reference core, Vivado 2025.2 XSIM, aws-fpga v2.3.5 testbench,
fast AXI memory model; evidence log
`fpga-cl-54-2026-10-21.log`):

| Test | Core clock | Result |
|---|---|---|
| `test_slop_regs` | B1 62.5 MHz | PASS — ID/VERSION/CLK_KHZ, CTRL/STATUS/BOOT_PC reset values, scratch + boot-PC read/write, unmapped `0xBAAD_DEC0`, TX empty, RX FIFO count with the SoC held, PCIS write/read at DDR `0x0` and `0x7FF_FFC0`; **measured 62.475–62.525 MHz** (cycle counter over 20.28 µs) |
| `test_slop_hash` | B1 | PASS — boot ROM → sochash `SOC HASH PASS` after 104,734 core cycles (1.68 ms simulated), measured 62.499 MHz |
| `test_slop_host_cosim` | B1 | PASS — **`fpga/host/slop_host.c` unchanged** (`--recipe-b 1 --bin hash_soc_test.bin`): clock recipe, ID check, hold, PCIS load + read-back, release, UART drain → `SOC HASH PASS` after 113,156 cycles; host-reported measured clock 62.500 MHz |
| `test_slop_smoke` | B5 100 MHz (sim speed) | PASS — boot ROM → FPGA smoke firmware: D$-thrashing memory test over the SmartConnect/DDR path, then the 170-byte line pushed through `UART_RX_DATA` → `FPGA SMOKE PASS` after 11,740,850 core cycles (5 h 02 min wall) |
| `test_slop_crypto` | B5 | PASS — socrtl `crypto_soc_test` (SHA-256, field mul, secp256k1 ECDSA verify + tamper reject on the accelerator) → `SOC CRYPTO PASS` after 27,690,806 core cycles (12 h 13 min wall) |
| `test_slop_ed25519` | B5 | PASS — socrtl `ed25519_soc_test` (RFC 8032 verify, tampered/non-canonical S rejected) → `SOC CRYPTO PASS` after 28,617,201 core cycles (12 h 21 min wall) |
| `test_slop_hello` | B5 | PASS — boot ROM → **OpenSBI v1.9** `fw_jump` (279 KB over PCIS) + DTB at `0x8300_0000` → S-mode `s_hello` → `HELLO FROM S-MODE` after 11,451,667 core cycles (4 h 59 min wall; full OpenSBI banner in the log). DTB: the build of the same DTS from before the rename commit `95b02da` (same nodes, only the name strings differ; no `dtc` on the build hosts) |

XSIM speed: about 400 core cycles per second at B1 and ~800 at B5
(r7iz.8xlarge, one simulator process per test), so a full Linux boot
(~509M cycles in Verilator) would take about a week in XSIM and is
**not attempted**; Linux is left to the F2 hardware run (#55). The
same images run through the core-clock half in Verilator through the
OCL registers (`make -C sim fpgaocl`, below) in minutes.

Two XSIM-specific fixes were needed: `slop_mbus_axi4`'s simulation-only
`a_wbeat_addr` assertion made Vivado 2025.2 `xelab` segfault (the
width cast moved out of the property; Verilator unaffected), and the
test bench's image loader works around an XSIM quirk with
`queue.push_back(byte'(c))`.

Verilator (`make -C sim fpgaocl`; `fpgaocl-quick` is in `core-test`):
`tb/cpp/fpga_ocl_tb.cpp` drives `slop_fpga_ocl` (OCL register block +
FPGA top, 512-bit AXI to the DDR model with 8–40-cycle latency and
backpressure) only through AXI-Lite register accesses, like the host:
register reset values, scratch/boot-PC, cycle-counter delta = harness
cycles, then `SOC HASH PASS` (105,056 cycles), `FPGA SMOKE PASS`
(11,791,881; the 170-byte RX line pushed through `UART_RX_DATA`) and
`SOC CRYPTO PASS` (27,690,936), re-hold with the AXI side idle — PASS.


### Host runtime (`fpga/host/`)

`make -C fpga/host SDK_DIR=<aws-fpga>/sdk` (after building the SDK
once: `sdk/userspace/mkall_fpga_mgmt_tools.sh`, or `source
sdk_setup.sh`); links `libfpga_mgmt.a` statically. Run as root on the
F2 instance. Image paths may be relative to the working directory;
every image is opened, and every `--save`/`--log` directory checked,
before the FPGA is touched, and a path error names the directory a
relative path was resolved against. `make -C fpga/host test` (also
part of `make test`) runs the host flow without an FPGA or the SDK:
`slop_host.c` against a mock of the SDK and the CL
(`fpga/host/test/`), the F2 Linux invocation with relative, `../` and
absolute paths, scrub, loads, release, finisher and `--save`, also when the
SoC takes long to stop or never does, after a memory error, and when the FPGA
no longer answers.

```
sudo ./slop_host --afi agfi-0137d4febc74b170c --bin cpu_soc_test.bin    # baremetal
sudo ./slop_host --linux --fw fw_jump.bin --image Image-initramfs --dtb slop-f2-250.dtb \
                  --timeout 300 --stdin --log boot.log                 # initramfs smoke test
sudo ./slop_host --no-cache --tohost 0x80001000 --bin rv64ui-p-add.bin  # riscv-tests (HTIF)
```

Flow: optional AFI load (`fpga_mgmt_load_local_image_sync`) →
`aws_clkgen_deassert_resets` (or `aws_clkgen_set_recipe` with
`--recipe-b`) → check `ID` → hold the SoC (`CTRL`) and drain stale
UART bytes → wait for DDR → copy the images through PCIS
(`fpga_pci_write_burst` on AppPF BAR4, then head/tail or full
`--verify` read-back) → `BOOT_PC` → release → loop: pop
`UART_TX_STATUS.count` bytes to stdout (and `--log`), push stdin to
`UART_RX_DATA` with `--stdin`, poll `tohost` with `--tohost`, check
`STATUS` for AXI errors/overflow → stop on an exit marker (defaults
`SLOP_LINUX_BOOT_OK`, `SOC CPU PASS`, `FPGA SMOKE
PASS`, `HELLO FROM S-MODE`), a fail marker (`FAIL`, `Kernel panic`)
or `--timeout` → print **measured core clock = Δ`CYCLE` / Δwall time**
next to the build recipe, trap count / last trap, and hold the SoC
again (unless `--keep-running`). Exit status 0 pass, 1 fail, 2
timeout, 3 setup error or the FPGA does not answer.

### Verify a candidate on F2

Use a dedicated F2 slot. Running the platform script reloads the FPGA,
resets the SoC and overwrites DDR4 and HBM. Build `slop_host` from the
same revision as the image. Prepare the firmware, examples and Linux
payload listed in [the session script](../fpga/scripts/f2_platform_tests.sh).
Leave 12 GiB free in `TMPDIR` for the transfer tests.

For a release, supply the device tree filename as the fourth argument.
The script requires the SDK examples, a Linux kernel, a boot marker and a device tree
whose timer rate already agrees with the hardware. Without that argument,
the script chooses the tree from the host report and skips Linux if the
kernel is absent.

```sh
fpga/scripts/f2_platform_tests.sh "$AGFI" "$payload" "$fresh_output" "$dtb_filename"
```

Check the exit status and retain the entire output directory. Compare the
nominal clock in `image.txt` with the measured clock and its uncertainty in
`clock.host`. A host with an unsynchronized clock cannot establish a tight
frequency bound. Keep the Vivado setup, hold and clock crossing reports
for the same build.

To run other programs against a candidate, export `SLOP_AGFI` in the shell
that runs `slop-run` or `slop-linux`. Running `f2_playground_setup.sh` with
this variable set also installs that image as the default for both helpers.
A later explicit selection overrides it. Running setup with the variable
unset restores the public default. The setup script itself can reload slot 0.

For the 250 MHz scalar image use `slop-f2-250.dtb` from
`slop-linux-f2-250-2026-12-30`. The trees in `slop-linux-f2-2026-12-26`
require vectors, including the unsuffixed trees.
Use a matching release with its own `SHA256SUMS` and `SLOP_LINUX_TAG`
(and `SLOP_LINUX_URL` if hosted elsewhere), or supply a locally built
DTB directly to `slop_host --linux`. Linux requires the MMU.

The tests in `fpga/test/platform_test.sh` and `fpga/test/playground_test.sh`
use simulated SDK and host commands. They exercise both successful and
failed sessions on a development machine.

## Linux platform: 64 GiB DDR4 + 16 GiB HBM, devices, console (#65 #66 #67 #62 #63)

The platform the Linux epic (#73) builds against; the memory map and
devices are the contract in [`LINUX_PLATFORM.md`](LINUX_PLATFORM.md).

### Memory (#65, #66)

| SoC physical address | AXI / PCIS (BAR4) offset | Backing |
|---|---|---|
| `0x0_8000_0000` – `0x10_7FFF_FFFF` | `0x00_0000_0000` – `0x0F_FFFF_FFFF` | DDR4 64 GiB (`sh_ddr`, SLR2) |
| `0x10_8000_0000` – `0x14_7FFF_FFFF` | `0x10_0000_0000` – `0x13_FFFF_FFFF` | HBM 16 GiB (two stacks, SLR0) |
| other RAM space (PA ≥ `0x14_8000_0000`) | — | error response, no AXI transaction |

- `slop_mbus_axi4` maps the window `[MEM_BASE, MEM_BASE + MEM_SIZE)` to
  `AXI_BASE + (PA − MEM_BASE)` (no aliasing; the old `MEM_MASK` is gone).
  The F2 CL sets `RAM_SIZE` = 80 GiB, so AXI = PA − `0x8000_0000` for both
  memories and the SmartConnect's DDRA / DDRB segments (0 / `0x10_0000_0000`)
  route them. Simulation builds keep a 128 MiB window by default.
  A request outside the window gets a local response (read data zero,
  write dropped) and is recorded as an error.
- `slop_soc_top` gained `RAM_CACHE_SIZE` (the core's cacheable window from
  `0x8000_0000`, `slop_cpu` `C0_SIZE`); `slop_fpga_top` passes `RAM_SIZE`,
  so all 80 GiB are cached and nothing behind them. The device tree
  (`slop-f2.dts`: 48 GiB of DDR4, 16 GiB pmem disk, 16 GiB of HBM) covers
  exactly the same range.
- HBM (`fpga/cl_slop/design/cl_slop_hbm.sv`): SmartConnect DDRB → AXI
  register slices in SLR2, SLR1, SLR0 → HDK `cl_axi_sc_1x1` (AXI4 512 b
  `clk_main_a0` → AXI3 256 b `clk_hbm_axi`) → AXI3 register slice → HDK
  `cl_mem_hbm_wrapper` (the `cl_hbm` IP: 16 GiB, both stacks, switch on =
  global addressing, so AXI port 0 reaches all 32 pseudo channels; ECC off;
  the IP's "Customer Address Map" option stays **disabled**, AWS ERRATA:
  address aliasing in 16 GB mode). `clk_hbm_axi` = AWS_CLK_GEN HBM group,
  recipe **H0 = 250 MHz** (`build_cl_slop.sh --recipe-hbm`): the HDK
  default H2 (450 MHz) missed timing by 0.92 ns post-place on the HBM
  port → AXI3 slice `WREADY` → payload-register CE path, and one port at
  32 B × 250 MHz = 8 GB/s was twice what the original core-clock memory
  engine could use. OCL `CAPS[7:4]` identifies the build's HBM recipe.
  `slop_host --recipe-b` preserves that recipe on images with an adjustable
  core clock. The Shell HBM monitor APB ports are
  connected. STATUS bit 7 = both stacks initialized.
- PCIS also crosses SLR1 → SLR2 through two register slices (PCIS enters the
  CL in SLR1); the SmartConnect, DDR4 controller, SoC and its clock
  converter stay in SLR2 so the SoC → DDR4 path never leaves SLR2.

### #62 root cause and fix: DDR4 ECC on never-written memory

The Shell DDR4 controller has ECC, and "uncorrectable ECC errors are
signaled with RRESP" (AWS Shell Interface Specification). After an AFI
load the DIMM holds garbage with mismatching check bits, so the first L1
refill of any line the host never wrote (on the first AFI: the stack below
`0x8010_0000`, written-before-read by the program, hence correct results)
returned SLVERR and set the sticky `mem_err`. XSIM's fast memory model has no
ECC, which is why it never showed up there.

- First-error capture in the bridge, readable over OCL (`ERR_ADDR`,
  `ERR_INFO` = valid, write, out-of-window, ID mismatch, xRESP, request
  length, response ID; `ERR_COUNT`), cleared by `CTRL` bit 3; `slop_host`
  prints it decoded.
- Fix: the CL memory engine (`rtl/fpga/slop_axi_memeng.sv`, core clock,
  full-width 4 KiB INCR bursts, up to 8 in flight, muxed with the SoC bridge
  while the SoC is held) fills DDR4 with zeros; `slop_host` does it once
  per AFI load (`--scrub auto`, recorded in OCL `HOST_FLAGS`, which only a CL
  reset clears). The same engine writes / checks address patterns for the
  full-range memory test (`slop_host --memtest all`).
- Note for the OS side: the engine and PCIS are not coherent with the L1
  D$ (write-back, no Zicbom). Data the SoC wrote is in DDR4/HBM only once
  the line is evicted or `FENCE.I` (cleans every dirty D$ line) ran, so
  power-off / reboot paths that must preserve memory (the pmem disk) need a
  `FENCE.I` before the finisher write. A second-level cache is written back
  when the host holds the SoC, see below.

### Second-level cache

`slop_fpga_top` can have a second-level cache in UltraRAM (`L2_KIB`,
`docs/CORE.md` "Second-level cache"). It covers DDR4 and HBM. The default
build omits the cache. The [250 MHz L2 release](evidence/f2-250mhz-db4b6aa0/README.md)
includes 4 MiB. Choose 1 MiB or 4 MiB at synthesis. For the release layout, run

```sh
fpga/scripts/build_cl_slop.sh --mmcm-250 --no-vector --mmu --l2-kib 4096
```

`--l2-kib 0` produces the default design. The build records `l2_kib` in
`<TAG>.slop_source.txt`. An implementation-only run inherits the size from
its checkpoint. Check timing on each new design before creating the AFI.
On F2, confirm `l2_kib` with `slop_host --info` and compare runs with and
without `--l2` on the same image. For a custom image, use
`SLOP_AGFI="$my_agfi" slop-linux --disk "$test_disk" -- --l2` on a
disposable disk. Restore the same disk contents before each comparison.

In an image that has it, it is off until the host switches it on:
`slop_host --l2` sets `CTRL.l2_en`, which is 0 after every CL reset. An old
`slop_host` never sets the bit. `CAPS` says whether there is a cache and how
large it is; without one, `--l2` ends with exit status 3 before the SoC runs.
At the end `slop_host` prints the hits, misses and lines written back.

With `SLOP_L2_PREFETCH` and a second-level cache, `CAPS[2]` is set.
`slop_host --l2` then also reports prefetch reads accepted by memory,
how many of those lines were used and how many of the uses were late.
These are differences over the run, including any guest reboots.
Older images leave bit 2 clear, so the host skips the extra reads.

**When memory is valid.** The Linux disk lies in memory, and the host reads
it after the run. `FENCE.I` before the finisher writes back only the L1, so
the newest data may still be in the second-level cache. That is written back
when the host holds the SoC (`CTRL.soc_reset_req`), and only then
`STATUS.soc_in_reset` is set. This bit is the only sign that memory is valid:

- Power-off, fail code, reboot, marker, timeout: `slop_host` holds the SoC,
  waits for the bit, and only then saves, or loads the images again. What is
  only in the L1 at that moment is lost, with or without a second-level cache.
- If the bit does not come within 10 s, `slop_host` ends with exit status 1
  and does not touch the `--save` files. At 62.5 MHz, the slowest core clock,
  a full cache of 4 MiB needs about 0.014 s and the largest one, 8 MiB, 0.03 s
  (13.4 cycles per line, simulated with 1 MiB; the memory answers after 38 cycles,
  about as on the F2).
- If memory answered any access since the release with an error, these last
  writes included, `slop_host` ends with exit status 1 and never writes over an
  existing `--save` file. A file that does not exist yet gets what is in
  memory, with a warning. `slop-linux` keeps that as `.unclean`.
  `--ignore-mem-err` switches this off.
- An FPGA that no longer answers reads as all ones, `soc_in_reset` included.
  `slop_host` sees that and ends with exit status 3; nothing is saved.
- `--save` with `--keep-running` is refused (exit status 3). Ctrl-] with
  `--save` holds the SoC first.
- `--tohost` reads memory during the run, so it is refused with `--l2`.

`make -C sim slop-host-sim L2_KIB=1024` runs `slop_host.c` itself on the
simulated FPGA: a program writes a disk larger than the cache, the disk
is saved, compared and booted again, also after a reboot, with the switch off,
with the switch changing during the run, and with memory errors.

Still to do before an image has the cache (#160): a Vivado build that holds
100 MHz with the planned 4 MiB (`L2_KIB = 4096`), and on the board the same disk
test with Linux.

### #63 root cause and fix: 16550 without a TX FIFO

`sw/linux/slop.dts` describes the UART as `ns16550a` (16-byte TX FIFO), but
`slop_uart16550` had a single holding register. Linux's 8250 driver writes
up to 16 bytes per THRE without re-reading LSR — in `serial8250_tx_chars`
and, once a tty has the console open, in the printk console path
(`serial8250_console_fifo_write`) — so every byte written while the THR was
full was dropped. That is exactly what the #55 log shows: clean until init
opens `/dev/console`, then `Freengunse krne iag` for "Freeing unused kernel
image" (the drop rate depends on how fast the CPU issues the 16 stores
relative to the 160-cycle serial frame). Not the CL FIFO (no overflow) and
not the host.

- `slop_uart16550` now has a 16-byte TX FIFO (LSR.THRE = FIFO empty,
  LSR.TEMT = FIFO empty and shifter idle, THRE interrupt when the FIFO runs
  empty, FCR bit 2 clears it), as a real 16550A.
- The virtual UART takes each byte as it enters the shifter and
  back-pressures it (`uart_tx_stall_i`) while the CL's 1 KiB TX FIFO is
  full, so a slow host can no longer lose bytes either (`CTRL.tx_drop` = 1
  restores drop-and-flag behaviour; `slop_host` sets it when it leaves a
  SoC running).
- Host drain: `UART_TX_DATA3` pops up to three bytes per OCL read; no
  200 µs sleep while data flows.

### Platform devices (#67)

- Test finisher at `0x0010_0000` (`slop_test_finisher`, QEMU `virt` /
  `sifive,test1` semantics): `0x5555` power off, `0x7777` reboot,
  `(code << 16) | 0x3333` fail; other values ignored, reads 0. The FPGA top
  latches the event (OCL `FIN_STATUS` / `FIN_VALUE`, cleared at the next
  release); `slop_host` ends the run: power off → exit 0, fail → exit 1
  with the code printed, reboot → reload the images and release again
  (`--on-reboot rerun`, default) or exit 5.
- RTC at `0x0010_1000` (`slop_rtc_goldfish`, `google,goldfish-rtc`
  registers incl. alarm; interrupt = **PLIC source 11**, as QEMU `virt`).
  Time = a nanosecond time base kept by the FPGA top outside the SoC reset
  domain (advances `RTC_INC` ns per core cycle, Q8.24, default from the
  build clock) + a guest-written offset. `slop_host` sets the time base to
  the host's wall clock before every release (`--rtc-ns` to override).
- Device tree for the OS side: `test@100000 { compatible = "sifive,test1",
  "sifive,test0", "syscon"; reg = <0x0 0x100000 0x0 0x1000>; }` with
  `syscon-poweroff` (offset 0, value `0x5555`) and `syscon-reboot` (value
  `0x7777`); `rtc@101000 { compatible = "google,goldfish-rtc"; reg = <0x0
  0x101000 0x0 0x1000>; interrupt-parent = <&plic>; interrupts = <11>; }`
  (the Linux goldfish driver requires the interrupt).

### OCL register map, version 4 (`VERSION` = `0x0004_0002`)

Registers `0x000`–`0x04C` as in F3, with these additions/changes:

| Offset | Name | Access | Meaning |
|---|---|---|---|
| 0x008 | CTRL | RW | bit 0 `soc_reset_req`, 1 `cache_en`, 2 `tx_drop` (drop instead of back-pressure when the TX FIFO is full), 3 `err_clr` (write 1: clear `mem_err` and the capture), 4 `l2_en` (second-level cache on; stays 0 without one) |
| 0x00C | STATUS | RO | bits 0–6 as F3, 7 HBM ready, 8 memory engine busy, 9 engine done, 10 engine failed, 11 finisher event |
| 0x038 | HOST_FLAGS | RW | host bookkeeping, cleared only by a CL reset (`slop_host`: bit 0 DDR4 scrubbed, bit 1 HBM scrubbed) |
| 0x050 | UART_TX_DATA3 | RO, pops | bits 25:24 = n (0–3) bytes popped, bytes in 7:0, 15:8, 23:16; bit 31 = n ≠ 0 |
| 0x054 | RAM_SIZE_MB | RO | SoC RAM window (81920 = 80 GiB) |
| 0x058 | CAPS | RO | bit 0 HBM present, 1 second-level cache present, 2 L2 prefetch counters present, bits 7:4 HBM clock recipe + 1 (`0x11` = H0), 15:8 bytes of a vector register (the CSR `vlenb`: 64 for 512 bits, 0 without the vector unit; from `VERSION` `0x0004_0002`), 31:16 size of the second-level cache in KiB |
| 0x060 / 0x064 | ERR_ADDR_LO / HI | RO | SoC address of the first memory error since clear |
| 0x068 | ERR_INFO | RO | 31 valid, 30 write, 29 out of window, 28 ID mismatch, 27:26 xRESP, 23:16 request length, 15:0 response ID |
| 0x06C | ERR_COUNT | RO | memory errors since clear |
| 0x070 / 0x074 | FIN_STATUS / FIN_VALUE | RO | bit 0 finisher written since release / the value |
| 0x080 / 0x084 | RTC_LO / RTC_HI | RW | read: time base (LO snapshots HI); write LO then HI (HI commits) |
| 0x088 | RTC_INC | RW | ns per core cycle, Q8.24 (`0x1000_0000` = 16 ns, 62.5 MHz) |
| 0x0A0 | MEM_CTRL | W / R | write bit 0 start, bits 5:4 mode (0 fill seed, 1 write address pattern, 2 check fill, 3 check pattern; only while the SoC is held); read bit 0 busy, 1 done, 2 failed, 5:4 mode |
| 0x0A4–0x0B8 | MEM_BASE / SIZE / SEED (LO, HI) | RW | AXI range (4 KiB multiples) and seed; pattern word at AXI address A = A ⊕ seed |
| 0x0BC | MEM_MISM | RO | mismatching 64-bit words |
| 0x0C0 / 0x0C4 | MEM_FADDR_LO / HI | RO | AXI address of the first mismatch |
| 0x0C8 / 0x0CC | MEM_CYC_LO / HI | RO | core cycles the last run took |
| 0x0D0 | MEM_RERR | RO | AXI error responses in the last run |
| 0x0D8 / 0x0DC | L2_HITS_LO / HI | RO | second-level cache: hits (LO snapshots HI; 0 without a cache) |
| 0x0E0 / 0x0E4 | L2_MISSES_LO / HI | RO | misses, the same way |
| 0x0E8 / 0x0EC | L2_WBACKS_LO / HI | RO | lines written back, the same way |
| 0x0F0 / 0x0F4 | L2_PREFETCHED_LO / HI | RO | prefetch reads accepted by memory |
| 0x0F8 / 0x0FC | L2_USED_LO / HI | RO | first demand line-read hit on each prefetched line |
| 0x100 / 0x104 | L2_LATE_LO / HI | RO | subset of L2_USED where the fill was still pending in `S_ACT` |

Read each L2 counter low word first, then its high word before reading another
counter. All six share one register for the high word.

### Host runtime (`slop_host`, `fpga/host/`)

```sh
sudo fpga/host/slop_host --bin prog.bin                   # baremetal (scrubs DDR4 once per AFI load)
sudo fpga/host/slop_host --linux --fw fw_jump.bin --image Image --dtb slop.dtb \
     --load 0xC80000000=rootfs.ext4 --console               # interactive shell, Ctrl-] detaches
sudo fpga/host/slop_host --load 0xC80000000=rootfs.ext4 ... \
     --save 0xC80000000=rootfs.ext4:16G                       # after power-off: pull the pmem disk back
sudo fpga/host/slop_host --memtest all                      # full-range DDR4 + HBM test (engine)
```

- Images anywhere in the 80 GiB window (`--load 0xADDR=FILE`, 64-byte
  aligned; HBM at `0x10_8000_0000`); `--save 0xADDR=FILE:SIZE` after the run.
  Bulk copies go through the mmap'd write-combining BAR4 with AVX2
  non-temporal stores / streaming loads on `--threads N` threads (default 8);
  the rate is printed.
- `--console`: raw terminal, keystrokes to the UART RX FIFO, Ctrl-] detaches
  (exit 4; the SoC keeps running with the UART in drop mode, but with `--save`
  it is held and its memory saved). `--stdin` forwards a pipe.
- `--l2`: switches the second-level cache on, if the image has one (see
  above).
- Ends on the finisher, an exit/fail marker (off with `--no-markers` and in
  console mode), `--tohost`, or `--timeout` (0 = none). Waits for DDR4 and HBM
  ready, prints the measured clock, traps and the decoded error capture.
- Finisher reboot with `--on-reboot rerun`: the boot images (OpenSBI,
  kernel, DTB, initrd, `--bin`) are reloaded, images in the pmem window
  (`0xC_8000_0000`–`0x10_7FFF_FFFF`) are not, so the disk keeps what the
  guest wrote. A `/chosen/rng-seed` property in the `--dtb` is filled with
  fresh random bytes on every load. The RTC is set to the host's wall clock
  before every release.
- `--ignore-mem-err` still exists but is no longer needed (#62).
- Exit status: 0 pass, 1 fail, 2 timeout, 3 setup error or the FPGA does not
  answer, 4 detached, 5 reboot requested (`--on-reboot exit`), 128 + N ended by
  signal N.
- Ctrl-C, SIGTERM, SIGHUP and a closed output pipe end the run cleanly:
  the SoC is held in reset (or left in drop mode with `--keep-running`)
  and nothing is saved. A second signal kills at once.
- Only one `slop_host` runs per slot (lock in `/run`). Two would each
  read part of the console output.

### Verification

- Verilator: `make -C sim fpgatop-f2-quick` (in `core-test`): `fpga_top_tb_f2`
  = `slop_fpga_top` with the F2 window (`RAM_SIZE` 80 GiB, 512-bit AXI) over
  a sparse AXI model of DDR4 at AXI 0 and HBM at AXI 64 GiB: memory engine
  across 4 GiB and across the DDR4/HBM boundary (fill, pattern, check, an
  injected mismatch); `sw/fpga-tests/f2_platform_test.c` (RTC, lines at the
  window edges of both memories incl. DDR4 end / HBM start, 16-byte UART
  bursts drained at 3 %/cycle so the back-pressure path runs — every byte
  checked —, finisher power off / fail code 42 / reboot, out-of-window read
  with the error capture checked); sochash on the 80 GiB window;
  `ram_range_test.c` (first and last byte of the RAM and the bytes next to
  them; `fpgatop-ram-range` runs it on 128 MiB).
  `axibridge` adds out-of-window requests and error clears at each
  width; `fpgaocl-quick` checks the v4 registers, drives the engine over OCL
  and drains the UART through `UART_TX_DATA3`.
- XSIM (HDK testbench; the HBM IP needs VCS/Questa, so XSIM uses a
  behavioural memory for the HBM stack below the SLR slices,
  `SLOP_HBM_BFM`): `test_slop_regs` (PCIS at both windows),
  `test_slop_platform` (engine over OCL across 4 GiB and the DDR4/HBM
  boundary, `f2_platform_test` from the boot ROM through the real CL,
  finisher, error capture, PCIS read-back of the core's DDR4/HBM lines),
  `test_slop_hash`, `test_slop_host_cosim`.

## Flash Slopcore on your own F2

For the **250 MHz scalar image**, pair `agfi-0137d4febc74b170c` with
`slop-linux-f2-250-2026-12-30`. This build uses the two-lane out-of-order
core with the Sv39 MMU and no vector unit, 64 GiB DDR4 and 16 GiB HBM.
See the [routed timing](#250-mhz-build-target-149) for the fixed MMCM
clock. Leave `--recipe-b` unset.

For Debian, follow the [setup and boot instructions](LINUX.md#41-one-command-slop-linux).
They also show how to switch back to the 100 MHz image for vector programs.
For bare-metal programs see [PROGRAMMING.md](PROGRAMMING.md#8-running-on-aws-f2).

**Earlier 100 MHz vector image.** The hardware results below apply to
`slop-linux-f2-2026-12-26` (#53, #32). Debian 13 reached the login
prompt in 3 min 58 s and passed 25 of 25 acceptance checks plus a
save/reload of its disk. The AFI passed all 23 hardware tests
([evidence](evidence/f2-100mhz-release-2026-12-26/README.md)).

| | |
|---|---|
| AGFI | **`agfi-001832f8948ac0d11`** (AFI `afi-01de4c95d3a179598`, us-east-1) |
| Shell / PCI | Small Shell `0x10212415` / `0x1D0F:0xF054` |
| Core clock | 100 MHz (AWS_CLK_GEN B5); HBM AXI 250 MHz (H0) |
| Memory | DDR4 64 GiB at PA `0x8000_0000`, HBM 16 GiB at PA `0x10_8000_0000` ([`LINUX_PLATFORM.md`](LINUX_PLATFORM.md)) |
| Built from | commit `6d9bb6b` with `--recipe-b B5 --recipe-hbm H0 --fpga-timing`, aws-fpga v2.3.5, Vivado 2025.2, unencrypted DCP (release asset `slop_f2_linux_cl_dcp_6d9bb6b.Developer_CL.tar`, sha256 `c5de4485a6fe4920c9a639e15205fdbf15e2c11f7cedeff18110694437541fa1`) |
| Timing, size | all constraints met: core clock +0.133 ns at 10 ns, HBM AXI +0.347 ns at 4 ns, hold +0.010 ns; 131,424 LUTs (10.10% of the VU47P) for the CL, 82,553 for the SoC + OCL block ([`evidence/f2-100mhz-release-2026-12-26/`](evidence/f2-100mhz-release-2026-12-26/README.md)) |
| Vector unit | yes, 512 bits (the image is from before the register that says so) |
| Linux device tree | `slop-f2-100.dtb` of its release (`timebase-frequency` 100000000, with vectors) |

Earlier AFIs, kept as history:

- `agfi-0c8aa56fde1a48495` (`afi-059766f9a85c6d39a`, commit `31a1568`,
  2026-10-22, release `sigil-linux-f2-2026-10-22`): the same platform at
  62.5 MHz. Boots Debian (5 min 48 s, 22/22 checks), but has the core
  bugs fixed since (#76–#82, #127).
- `agfi-0a1fd54ef68bdc754` (`afi-035809e576d7ea8d5`, commit `e641930`,
  2026-10-22): the first 64 GiB + 16 GiB platform build. **Superseded;
  do not use it for Linux**: its core has the MMU walker race (#74), and
  Debian oopses on it 35–130 s into systemd startup.
- `agfi-035116450e0a0d093` (#55, the first public AFI: 128 MiB, needs
  `--ignore-mem-err`): still works with the current `slop_host`; its
  core also has the walker race (#74), so use it for bare-metal
  programs only.

### Load and check the 250 MHz scalar image

1. Launch an **`f2.6xlarge`** in **us-east-1** (zones a–d offer F2) from the
   AWS **FPGA Developer AMI** (Ubuntu, 1.19.x). About $2/h On-Demand —
   stop or terminate it when you are done (tip: `sudo shutdown -h +120`
   as a cost guard).
2. Install the runtime SDK (as the login user, in your home directory):
   ```sh
   git clone -b v2.3.5 https://github.com/aws/aws-fpga ~/aws-fpga
   cd ~/aws-fpga && source sdk_setup.sh
   ```
   Source `sdk_setup.sh` from inside the `aws-fpga` checkout: it finds
   the checkout with `git rev-parse` in the current directory, so
   sourced from anywhere else it fails after `cd`-ing into the checkout
   and leaves the shell there. A script that sources it and then passes
   relative image paths to `slop_host` names files in `~/aws-fpga`
   (#75); in scripts use a subshell, `(cd ~/aws-fpga && source
   sdk_setup.sh)`.
3. Load the scalar image and check slot 0.
   ```sh
   sudo fpga-load-local-image -S 0 -I agfi-0137d4febc74b170c -H
   sudo fpga-describe-local-image -S 0 -H     # status 'loaded', 0x1d0f:0xf054
   ```
4. Build the host runtime and your payloads:
   ```sh
   git clone https://github.com/bubblebabyboi/slopcore ~/slopcore && cd ~/slopcore
   make -C fpga/host SDK_DIR=$HOME/aws-fpga/sdk
   sudo fpga/host/slop_host --info
   ```
   Check for `core_clk_hz=250000000`, `vector_bits=0` and
   `dtb=slop-f2-250.dtb`.
   Baremetal programs: see [`PROGRAMMING.md`](PROGRAMMING.md) (any program
   linked at `0x8000_0000` that talks to the 16550 UART works). The test
   firmware used for the evidence builds with `make -C sim` (e.g.
   `build/soc-tests/cpu_soc_test.bin`).
5. Run:
   ```sh
   # baremetal: load at 0x8000_0000, release reset, stream the UART
   sudo fpga/host/slop_host --bin build/soc-tests/cpu_soc_test.bin
   # Linux: OpenSBI fw_jump + kernel Image + DTB (+ disk in the pmem window)
   sudo fpga/host/slop_host --linux --fw fw_jump.bin --image Image --dtb slop-f2-250.dtb \
        --load 0xC80000000=slop-debian-13-riscv64.ext4 --save 0xC80000000=disk-saved.ext4:8G --console
   ```
   The host streams the UART and reports the nominal clock. Use
   `--info --calibrate 5` to measure the clock. The first run after an
   AFI load zeroes all DDR4 once (DDR4 has ECC, #62). The Linux
   files are assets of the release `slop-linux-f2-250-2026-12-30`. The full
   Linux command, the disk and what a power-off saves are in
   [`LINUX.md` §4.2](LINUX.md#42-by-hand-the-slop_host-command-reference).

**One-command playground:** on a fresh `f2.6xlarge` (FPGA Developer AMI),
`curl -fsSL https://raw.githubusercontent.com/bubblebabyboi/slopcore/main/fpga/scripts/f2_playground_setup.sh | SLOP_AGFI=agfi-0137d4febc74b170c bash`
installs the SDK, a RISC-V compiler, `zstd` and `tmux`, clones Slopcore,
builds `slop_host`, loads the AFI and installs two helpers in `~/bin`:
[`slop-run`](../fpga/scripts/slop-run) (`slop-run ~/hello/hello.c`
compiles a program with the SDK and runs it on the FPGA) and
[`slop-linux`](../fpga/scripts/slop-linux) (boots Debian with a
persistent disk, [`LINUX.md` §4.1](LINUX.md#41-one-command-slop-linux)).
Run `~/bin/slop-linux --tag slop-linux-f2-250-2026-12-30` to boot Debian.
Rerun the one-liner to update `~/slopcore`, `slop_host` and the helpers.

To rebuild this configuration, follow the [250 MHz build instructions](#250-mhz-build-target-149)
on a non-F2 FPGA Developer AMI, then see the F3 section for packaging.

## Platform facts (verified 2026-10-14)

- F2 FPGA: AMD/Xilinx Virtex UltraScale+ **VU47P**
  (2.85M system logic cells, 9,024 DSP slices), per FPGA
  16 GiB HBM + 64 GiB DDR4. Confirmed two ways: the AWS
  F2 launch blog, and `aws ec2 describe-instance-types`
  from this account (`f2.6xlarge` = 1× VU47P, 24 vCPU,
  256 GiB host RAM; `f2.12xlarge` = 2; `f2.48xlarge` = 8).
  This account's Running On-Demand F-instance quota is
  128 vCPUs (checked 2026-10-14), so an `f2.6xlarge`
  (24 vCPUs) fits without a quota request.
- Flow (aws/aws-fpga HDK): write Custom Logic (CL) to the
  Shell spec → Vivado build on the FPGA Developer AMI →
  encrypted DCP → S3 + `create-fpga-image` → AFI → load
  on an F2 instance with the FPGA management tools.
  Builds do **not** need an F2 instance; run them on a
  cheaper compute instance with the Developer AMI and
  rent F2 only to load/test. Vivado is not available on
  this Mac (Linux AMI only).
- There is no board UART/LED for the CPU console. Host
  communication is PCIe: OCL AXI-Lite BAR registers, DMA,
  and virtual DIP switches / LEDs / JTAG. The CPU UART
  therefore becomes a **virtual UART**: TX/RX FIFOs in
  the CL, exposed over the OCL BAR and polled/drained by
  the host runtime program.

## Readiness gaps in the current RTL (must close first)

1. **No synthesizable SoC.** `rtl/soc/slop_soc_top.sv`
   instantiates only the crypto macro; the machine that
   boots Linux (boot ROM 0x1000, CLINT 0x0200_0000,
   PLIC 0x0C00_0000, 16550 at 0x1000_0000, 128 MiB RAM at
   0x8000_0000) exists only as the C++ model in
   `tb/cpp/soc_tb.cpp` (issue #4, deferred). FPGA work
   un-defers the synthesizable subset of #4, keeping the
   exact memory map / DTS (`sw/linux/slop.dts`) so
   the proven OpenSBI/Linux payloads are reused.
2. **Combinational Harvard memory ports.** The core
   expects same-cycle `imem_rdata_i` (32b) and
   `dmem_rdata_i` (64b) (`rtl/core/slop_core.sv`).
   FPGA BRAM reads are synchronous (1 cycle) and DDR/HBM
   via the Shell AXI is tens of cycles. Needs an
   I/D cache or BRAM adapter plus a real stall/ready
   handshake; a first milestone can use LUTRAM/registered
   BRAM with an IF-stage fetch-latency fix.
3. **Single-cycle FP and whole-vector datapaths will not
   close 10 ns as-is.** The scalar `slop_fpu` is now
   multi-cycle behind a generic EX stall handshake,
   but the vector FP path still calls the combinational
   `fp_eval` per element, and `slop_vec`
   evaluates up to `512/SEW` elements combinationally
   fed by three 4096-bit register-group read ports from a
   flop-array VRF (32×512). Closing ≥100 MHz needs:
   iterative/pipelined FP div/sqrt/FMA with EX stall,
   element-serial vector execution over a narrow (e.g.
   64-bit) datapath, and a banked BRAM/LUTRAM VRF. ISA
   semantics must not change: riscv-tests, ACT and the
   unit TBs re-run after every such refactor.
4. **Synthesis portability is unproven for the core.**
   The core has only been Verilated. The FPU uses packed
   structs only and synthesizes (sv2v + Yosys). Vivado handles much more
   SystemVerilog, but elaboration of the full core in
   Vivado is itself milestone F0, not an assumption.

## Stages

- **F0 — Vivado out-of-context baseline (no F2 spend).**
  Developer AMI on a compute instance; synthesize
  `slop_core` and `slop_crypto_top` for the VU47P
  part/speed grade named by the pinned HDK shell at a
  100 MHz constraint. File LUT/FF/DSP/BRAM/WNS and the
  top critical paths under `docs/evidence/`. Gate:
  elaborates; we have real numbers, not guesses.
- **F1 — Synthesizable FPGA SoC.** (Done 2026-10-21 as
  `rtl/fpga/slop_fpga_top.sv` around `slop_soc_top` with RAM over
  AXI4 instead of BRAM; see "F1 status" above.) Original plan:
  `rtl/soc/slop_fpga_soc.sv`: core + boot ROM +
  CLINT + PLIC subset + 16550-compatible UART RTL +
  BRAM RAM (size what fits; DDR in F3) at the `soc_tb`
  addresses, timer/external IRQs wired. Extend the
  Verilator harness so the *RTL* platform (not the C++
  model) boots `s_hello` and baremetal directed tests.
  Gate: Verilator Linux-smoke path still works on the
  C++ platform, RTL SoC passes baremetal in Verilator.
- **F2 — Timing closure to ≥100 MHz.** Do the FPU/vector/
  memory refactors from gap 2–3 above, driven by F0's
  critical paths. An interim "lite" configuration (e.g.
  scalar-only) is allowed to de-risk Shell/DDR bring-up,
  but any boot claim must name its exact configuration;
  the final Linux claim is for the full RV64GC + Zve*
  configuration already verified, or is explicitly
  labelled otherwise. Gate: Vivado post-route WNS ≥ 0
  at 100 MHz (report filed), unit/ACT gates re-run.
- **F3 — AWS CL wrapper + host runtime.** (Done 2026-10-21, see
  "F3 status" above: aws-fpga v2.3.5, Small Shell 0x10212415.) Pin the
  aws-fpga HDK commit and shell version in this doc when
  chosen. CL wraps the SoC: Shell clocks → 100 MHz core
  clock (HDK clock recipe), OCL AXI-Lite control/status
  + virtual-UART FIFOs + reset/load doorbells, Shell
  DDR4 AXI for RAM ≥128 MiB (HBM optional later). Host
  C runtime: load AFI, write OpenSBI/Image/DTB, release
  reset, drain UART, assert exit markers. Include a
  free-running cycle counter readable over OCL so the
  *runtime* clock rate is measured (counter delta vs
  host wall time), not inferred from the build report.
- **F4 — AFI build and F2 run.** Build DCP on the
  Developer AMI compute instance, create the AFI via
  S3, run on `f2.6xlarge` (single FPGA, cheapest).
  Evidence log: AFI id, shell/HDK versions, Vivado
  timing summary, host runtime UART capture.
- **F5 — Real code.** In order: (1) baremetal hello +
  directed tests + a CoreMark/Dhrystone-class benchmark
  with cycle counts; (2) crypto KATs through the
  accelerator once it is on the SoC fabric; (3)
  OpenSBI + Linux to `SLOP_LINUX_BOOT_OK` (Verilator
  needed ~509M cycles, so expect single-digit seconds
  at 100 MHz before DDR stalls); (4) a static user
  binary printing its marker. Each with a dated log
  under `docs/evidence/`.

## Cost and safety guardrails

- Check F2 On-Demand quota and region availability
  before scheduling F4; F2 is not in every region.
- Never leave an F2 instance running idle: builds on
  compute AMIs, F2 only for load/test, stop/terminate
  in the same script that starts it, and list live
  instances before reporting anything as "running".
- Budget decision needed from the owner before F4:
  region, and a cap on F2 hours. Default recommendation:
  `f2.6xlarge`, F0–F3 completed before the first F2 hour
  is spent.
