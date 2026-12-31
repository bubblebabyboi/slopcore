# 250 MHz F2 write-path placement experiment

The first route of [d75fbde8](https://github.com/bubblebabyboi/slopcore/commit/d75fbde88df64f3dbc24f4701df27317ed479962) [met timing](timing.md) but [failed register writes on the board](board.md). This page describes a separate implementation of the same source. **The second implementation passed [physical F2 acceptance](README.md).** The earlier release in this comparison is the December 30 build at 690a525e.

## Placement change

On the December 30 image, all 42 address and data registers on the destination side of the AXI-Lite clock converter were in SLR2 with the register bank. The first build of d75fbde8 placed all 42 in SLR1. We asked Vivado to put these registers in SLR2 before placement. The implemented design has all ten address bits and 32 data bits in SLR2. All 42 source registers are in SLR1.

The following numbers are the worst slack in ns on each synchronous path from the converter destination into the register bank. Each row covers all the indicated bits. The clock period is 4.000 ns.

| Path | Dec 30 setup | First setup | Second setup | Dec 30 hold | First hold | Second hold |
|---|---:|---:|---:|---:|---:|---:|
| Write address [11:2] | 2.432 | 1.552 | 2.357 | 0.436 | 0.027 | 0.490 |
| Write data [31:0] | 2.447 | 1.162 | 2.982 | 0.307 | 0.131 | 0.146 |

The converter's 8 ns limit across the asynchronous boundary is separate. Its worst data-path slack in this build was 7.139 ns for the address and 7.129 ns for the data. The timing limits and exceptions are unchanged. All three routes met the timing requirements. A fresh build also changes placement elsewhere, so the results cannot identify the cause of the failed writes by themselves.

## Full implementation

The [first build settings](timing.md#implementation-and-hashes) apply here as well. The two-lane scalar core includes Sv39, both translation caches and the page walker. We added the 42 destination cells to the existing `pblock_CL_SLR2` before `place_design`. For reproduction, select the `dest_hsdata_ff_reg` cells under the `clock_conv_lite_fwd_aw/handshake` and `clock_conv_lite_fwd_w/handshake` hierarchies of `WRAPPER/CL/OCL_CDC`. Check that the exact bit sets match before placement, then check the site of every bit after routing.

| Check | Worst slack | Passing checks |
|---|---:|---:|
| Setup | +0.004 ns | 365,744 / 365,744 |
| Hold | +0.009 ns | 364,720 / 364,720 |
| Pulse width | 0.000 ns | 138,900 / 138,900 |
| Bus skew | +2.400 ns | 43 / 43 |

Vivado reopened the packaged design and verified the route. The slowest setup path goes from the data cache to an operand register. The clock-crossing reports contain the same 35 findings as the December 30 image, including the two critical reset findings and the status warning [described here](timing.md#diagnostics). The design-rule counts by category also match that release.

| Routed hierarchy | LUTs | Flip-flops | RAMB36 | RAMB18 | DSP |
|---|---:|---:|---:|---:|---:|
| Customer logic | 106,562 | 112,989 | 121 | 19 | 24 |
| SoC and host registers | 57,388 | 32,485 | 55 | 16 | 21 |
| Core | 50,877 | 27,774 | 39 | 16 | 21 |

The rows are nested. The core uses 239 fewer LUTs and 29 more flip-flops than the December 30 build.

## SHA-256 checksums

| File | SHA-256 |
|---|---|
| Source archive of `rtl` and `fpga` | `df2eb408a72675b09d5fb38c9d55f2d999b1e22b8802475e4fcddf23d70f4554` |
| Optimized HDK checkpoint | `2ca40322f6168ebe22524cfccb5ccc55a37c33146c9667da179aa7f17711b804` |
| Placement and routing Tcl | `c1eed27be11eaf210e50605105d6a136891686a69f892eb0387207111d1a4012` |
| Qualification Tcl | `4c4715088a259f805f962a88bf78612553e6ab0f417d253c9f7f083becf57c07` |
| `2026_12_31-032059.SH_CL_routed.dcp` | `41c5bf7b71bf1a0b5e5ded47b534739c730e5894caac5aef861e325bb70c009b` |
| `2026_12_31-032059.Developer_CL.tar` | `1d1e22c2f37f5f404243ee00471910306e20c89c94f042f641a3aa5bf21e09e2` |
