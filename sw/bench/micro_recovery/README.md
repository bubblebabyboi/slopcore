# Branch recovery on the two-lane core (#189)

This standalone, scalar benchmark measures extra cycles per additional
committed direction miss on a warm, register-only loop. The [250 MHz F2
results and raw UART](../../../docs/evidence/f2-branch-recovery-2026-12-30.md)
show exactly 11 extra cycles per additional miss in all six sparse comparisons.

Build from the repository root with the bare-metal SDK.

```sh
make -C sw/bench/micro_recovery
```

On an authorized F2 with the intended image already loaded, check the
image ID, clock and `vector_bits=0` with `slop_host --info`. In the build
directory, with the matching host on PATH and device access, run

```sh
slop_host --bin micro_recovery.bin --verify --on-reboot exit --timeout 30 \
  --exit 'SLOP TEST PASS micro_recovery' >recovery.uart 2>recovery.host
```

This resets the SoC and writes RAM. Keep the L1 caches on and L2 off.
Require a successful host exit, no traps, the full PASS marker, eight raw
rows and six comparisons. Save the logs with the image ID and binary hash.

## What changes between samples

Each of 62 conditional branches ends an eight-byte fetch word. Taken and
fall-through addresses coincide. This works because
[`slop_ooo_branch`](../../../rtl/ooo/slop_ooo_branch.sv) detects a wrong
direction even when the next PC is the same. The core still redirects and
flushes. [`slop_ooo_core`](../../../rtl/ooo/slop_ooo_core.sv) counts that
flush as BranchMiss when the branch commits. Every sample executes exactly
the same instructions at the same addresses.

The zero mask gives a fixed alternating pattern. The others use a xorshift
sequence to flip pairs of opposite bits 31 positions apart, preserving 31
taken and 31 untaken branches per trip. Mask `00010000` varies only branches
16 and 47, well apart from each other and the loop boundary. Start with
that comparison. Masks `01010100` and `fffffffe` vary six and all 62 sites
to expose effects of closer misses. The second seed reverses the order of
the three masks. Each sample warms the counter window for 256 trips first.

At the default 4,096 trips each sample retires 557,059 instructions
(136 per trip plus three counter reads) and 258,048 conditional branches
(including the loop branch). The program checks these totals and rejects
instruction cache misses, exceptions and interrupts. The timer excludes
the call, return, counter setup and UART. For each seed, subtract the
zero-mask cycles and misses from each other row, then divide the two
differences. This includes any misses on the loop branch.

The ratio measures elapsed cost in this instruction stream. It includes
queue and predictor effects. The counters cannot timestamp the two issue
events in the [nine-cycle design schedule](../../../docs/OOO_DESIGN.md)
or isolate map restoration. This test does not check nested traps or
estimate the effect on applications.
