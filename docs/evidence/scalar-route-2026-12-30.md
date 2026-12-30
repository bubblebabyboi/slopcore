# Scalar FPGA timing at 3.75 ns, 30 December 2026 UTC

**The routed SoC missed the 266.7 MHz constraint by 0.177 ns.** At this
placement the estimated period is 3.927 ns, or **254.6 MHz**. The estimate
uses `1000 / (3.750 − WNS)` in MHz. Hold and pulse width passed.

Vivado 2025.2 routed [e3dac3a0](https://github.com/bubblebabyboi/slopcore/commit/e3dac3a06c9c304887ca4eaabe8313ef8b09d126)
out of context for `xcvu47p-fsvh2892-2-e` in 17 minutes 58 seconds.
The two-lane out-of-order CPU had vectors disabled and Sv39, the walker
and both TLBs enabled. This is the normal-effort scalar run for #430.
The older [248.8 MHz estimate](https://github.com/bubblebabyboi/slopcore/issues/430)
used a different snapshot, vector removal and constraint. The 5.8 MHz
difference cannot be attributed to a particular change. The F2 Shell and
the 322.265625 MHz MMCM were outside this build. Hardware frequency and
the target in #149 remain unverified.

## Routed checks

| Check | Worst slack (ns) | Total negative slack (ns) | Failing / total endpoints |
|---|---:|---:|---:|
| Setup | −0.177 | −46.283 | 1,105 / 117,980 |
| Hold | +0.019 | 0 | 0 / 117,980 |
| Pulse width | +1.333 | 0 | 0 / 36,420 |

The timing report found zero unconstrained internal endpoints. Vivado
reported 106 warnings, no critical warnings and no errors. The design
rule report flags DSP input and product registers and nets without
routable loads. A completed route can still miss setup.

| Hierarchy, including children | Total LUTs | FFs | RAMB36 | RAMB18 | DSPs |
|---|---:|---:|---:|---:|---:|
| SoC | 55,084 | 29,106 | 55 | 16 | 21 |
| CPU core | 51,288 | 27,379 | 39 | 16 | 21 |
| MMU | 4,992 | 4,050 | 4 | 4 | 0 |
| Second-level TLB | 551 | 230 | 4 | 4 | 0 |

## Where the delay is

The worst setup path starts at
`u_dcache/g_ram[1].u_ram/amo_rdata_q[0]_i_5_psbram_1/C` and ends at
`u_mmu/tlb_q_reg[15][valid]/D`, both under `u_cpu/u_core`. Its 3.907 ns
data delay consists of 1.017 ns in 11 logic levels and 2.890 ns in wiring.
The path has −0.009 ns of clock skew and 0.035 ns of clock uncertainty.

- 657 failing endpoints belong to the MMU. Of those, 564 end at the
  first-level TLB, 535 on clock enables and 29 on data inputs. Their
  reported sources are 549 cache RAM outputs and 15 bank selections.
  This makes the data path feeding page table walks the first candidate
  for #150. The number of failures that a change eliminates must be
  measured on a new route.
- 197 failing endpoints belong to execution. Of those, 187 end at operand
  registers. Another 44 belong to the FPU, including 21 at multiply
  partial products. Its worst path misses by 0.173 ns, only 0.004 ns
  better than the worst overall. No failing endpoint in this run ends
  at `u_fpu/f2i_q`. This is evidence for choosing the next path in #158.
- The PLIC has 75 failing endpoints. Its worst path starts at the UART
  receive count and ends at a claimed interrupt bit.

The table uses the worst setup path per failing endpoint. A single
path can pass through several units. This explains why the table below
can show a worse slack than the paths ending inside the same unit.
The net share is the wiring delay divided by the data path delay.

| Unit on path | Worst slack (ns) | Logic levels | Net share |
|---|---:|---:|---:|
| `u_dcache` | -0.177 | 11 | 74.0% |
| `u_mmu` | -0.177 | 11 | 74.0% |
| `u_exec` | -0.173 | 8 | 81.3% |
| `u_fpu` | -0.173 | 8 | 81.3% |
| `u_mem` | -0.171 | 13 | 78.1% |
| `u_iq` | -0.169 | 5 | 91.4% |
| `u_head` | -0.164 | 8 | 79.7% |
| `u_fabric` | -0.162 | 15 | 59.6% |
| `u_plic` | -0.162 | 15 | 59.6% |
| `u_uart` | -0.162 | 15 | 59.6% |
| `u_fetch` | -0.100 | 7 | 83.4% |
| `u_slow` | -0.098 | 10 | 77.6% |
| `u_core` | -0.092 | 13 | 67.5% |
| `u_csr` | -0.092 | 13 | 67.5% |
| `u_pages` | -0.090 | 8 | 74.1% |
| `u_arb` | -0.072 | 12 | 80.6% |
| `u_sq` | -0.071 | 8 | 76.7% |
| `u_icache` | -0.063 | 10 | 70.4% |
| `u_rob` | -0.051 | 5 | 80.7% |
| `u_decode` | -0.044 | 7 | 77.7% |
| `u_rename` | -0.044 | 7 | 77.7% |

## Reproduction

From the recorded commit with Vivado 2025.2, run in an empty output
directory. The `iter` strategy reads the clock before synthesis.

```sh
mkdir iter-v0
F0_STRATEGY=iter vivado -mode batch -nojournal -log iter-v0/vivado.log \
  -source fpga/f0/f0_ooc.tcl -tclargs iter-v0 3.75 SLOP_VECTOR=0
cd iter-v0
awk -v strategy=iter -v vector=0 -f ../fpga/f0/vector_reports.awk \
  vivado.log impl_util_hier.rpt impl_timing.rpt impl_fail_endpoints.tsv
awk -F '\t' '$7 ~ /u_mmu\/tlb_q_reg/ { n++; if ($7 ~ /\/CE$/) ce++ }
  END {print n, ce, n-ce}' impl_fail_endpoints.tsv
```

SHA-256 digests identify the original reports and the checkpoint
retained on the builder. The full four-run comparison is still open.

```text
8dcb6833a36ad3940a006d31b10690a8ebee5236869d77f92f7e1f94ee79d6cc  impl_timing.rpt
cec7338ca633aef9fa1405f2c639ed1bf0207853ff8ee5d3b12ea2424b2f6957  impl_util_hier.rpt
281fabc2162ee31474b363cc47d666a1c0a7125948c1c73bd5319ef39722f8e6  impl_fail_endpoints.tsv
4411b08e7048fd586119352c6528807fd0d864c69b9da3c06ef8d90d74ff7109  post_route.dcp
```
