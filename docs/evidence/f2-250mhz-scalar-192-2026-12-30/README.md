# Scalar instruction costs on a 250 MHz F2

On 2026-12-30, three runs of each bare-metal program passed on the [250 MHz release](../f2-250mhz-release-2026-12-30/README.md) (`agfi-0137d4febc74b170c`, [hardware revision](https://github.com/bubblebabyboi/slopcore/tree/690a525eb5625c6b1488d08124267525d718f7cb)). The two-lane core ran with L1 caches enabled, L2 off and vectors off. The host verified all nine binary loads by readback.

For [#192](https://github.com/bubblebabyboi/slopcore/issues/192), independent double-precision adds took **6.123 cycles per operation** versus **6.329** for a dependent chain. These timings include the call and loop overhead. They cannot establish [instruction ordering](../../OOO_DESIGN.md#commit) or isolate hardware latency. In-order comparisons across the full benchmark set, vector results and architecture tests remain outside this measurement.

## Floating point, CSRs and fences

Each entry gives the median and observed range of the three UART `cycles/op` values, after a warm-up call. All 18 [micro_units](../../../sw/bench/micro_units) regions and 26 [micro_pipe](../../../sw/bench/micro_pipe) regions passed their self-checks on every run. The selected regions below use 1,024 and 4,096 operations respectively.

| Region | Cycles/op | Min–max |
|---|---:|---:|
| `fadd_d_dep` | 6.329 | 6.294–6.351 |
| `fadd_d_indep` | 6.123 | 6.114–6.175 |
| `fmul_d_dep` | 6.110 | 6.056–6.110 |
| `fmadd_d_dep` | 8.089 | 8.086–8.102 |
| `fdiv_d_dep` | 37.063 | 37.056–37.063 |
| `fsqrt_d_dep` | 37.048 | 37.048–37.048 |
| `rdcycle` | 10.019 | 10.019–10.035 |
| `rdtime` | 2.511 | 2.511–2.527 |
| `csrr` (mscratch) | 2.524 | 2.524–2.530 |
| `csrw` (mscratch) | 2.525 | 2.525–2.525 |
| `csrrw` (mscratch) | 7.011 | 7.009–7.013 |
| `fence` (iorw, iorw) | 4.009 | 4.009–4.023 |

## Supervisor operations with Sv39

[micro_kernel](../../../sw/bench/micro_kernel) times 512 repetitions alone or 256 interleaved with a 16-instruction block touching four data pages. The last column is the median of each run's change relative to the same block with a NOP (`adds4` divided by 1,000). A negative difference means the mixed loop ran slightly faster than that control. The LR/SC row includes its increment and retry branch.

| Operation | Median alone | Min–max alone | Extra cycles per mixed block |
|---|---:|---:|---:|
| `amoadd.d` | 5.072 | 5.072–5.072 | 2.402 |
| LR/SC sequence | 16.115 | 16.092–16.115 | 9.067 |
| `fence rw, rw` | 0.656 | 0.656–0.656 | −0.199 |
| `fence.i` | 226.477 | 226.475–226.912 | 327.023 |
| `sfence.vma` one address | 22.516 | 22.516–22.516 | 60.360 |
| `sfence.vma` all addresses | 31.537 | 31.537–31.537 | 146.961 |

## Reproduction and raw UART

The three benchmark directories, common harness and SDK match the payload checkout `e9b025e2bcd9a27c03ac5738a6a332792d9d7cfd`. From the repository root with bare-metal GCC 16.2.0 and the [F2 host utility](../../FPGA_F2.md) built on a board with the image already loaded, compare [binary hashes](binaries.sha256) and run each program three times.

```sh
for p in micro_pipe micro_units micro_kernel; do
    gmake -C sw/bench/"$p" OUT="$PWD/build/board/$p" RISCV_PREFIX=riscv64-elf- all
    sha256sum "build/board/$p/$p.bin"
done
for rep in 1 2 3; do
    for p in micro_pipe micro_units micro_kernel; do
        sudo fpga/host/slop_host --bin "build/board/$p/$p.bin" --verify --on-reboot exit \
            --timeout 40 --exit "SLOP TEST PASS $p"
    done
done
```

| UART capture | Run 1 | Run 2 | Run 3 |
|---|---|---|---|
| micro_pipe | [1](micro_pipe-1.uart) | [2](micro_pipe-2.uart) | [3](micro_pipe-3.uart) |
| micro_units | [1](micro_units-1.uart) | [2](micro_units-2.uart) | [3](micro_units-3.uart) |
| micro_kernel | [1](micro_kernel-1.uart) | [2](micro_kernel-2.uart) | [3](micro_kernel-3.uart) |
