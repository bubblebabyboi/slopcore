# In-house core (issue #18)

This directory holds the units of Slopcore's own RV64 core, and
`slop_cpu.sv`, which joins the core with its instruction cache. The core
itself, out of order, is in [`rtl/ooo`](../ooo). Design, interface contract and
requirements: [`docs/CORE.md`](../../docs/CORE.md) and
[`docs/OOO_DESIGN.md`](../../docs/OOO_DESIGN.md). The units have C++ Verilator
testbenches (`tb/cpp/`), and directed self-checking assembly
(`sw/core-tests/`) runs on the whole core.

FPU (fpu-multicycle): `slop_fpu.sv` is a multi-cycle,
synthesizable F/D unit behind the generic EX-stage
req/done/ack/kill handshake (`docs/CORE.md`, "EX-stage
multi-cycle units"). Its arithmetic lives in
`slop_fpu_ops.svh`, which is `include`d both by the module
(registered stage by stage) and by `slop_fpu_pkg.sv`
(`fp_eval`, the combinational chain used as the simulation
reference). The vector unit runs its FP element sub-steps on
the same FPU instance, so scalar and vector FP share one
definition and one datapath. Build with
`-I rtl/core` (the Makefiles do). Synthesis check:
`scripts/synth_fpu.sh` (sv2v + Yosys + OpenSTA, Nangate45).

M unit: `slop_mul_pipe.sv` is the multiplier, which takes a new
multiply every cycle (#135). `slop_muldiv_mc.sv` is
the multi-cycle divider on the same handshake as the FPU (radix-4,
early-terminating). The
combinational `slop_muldiv.sv` stays as its `COMB=1` mode and
as the simulation cross-check reference. Block synthesis:
`scripts/synth_unit_nangate45.sh`.

Crypto: `slop_crypto_pipe.sv` has AES (`slop_aes.sv`), SHA,
carry-less multiply (`slop_clmul.sv`), `xperm` and bit counting; it
is built like the multiplier (#207).

Direction predictor: `slop_bpred.sv` guesses branches from the directions of
the branches before them, with four tables of 8,192 entries and 32,768 counters in block RAM
(#180, #328, #171, `docs/CORE.md`, "Direction predictor"). `tools/core-model/bpred.h` is the
same predictor in C++.

Jump predictor: `slop_jpred.sv` guesses where returns go, with a stack of 8
entries, and where other indirect jumps go, with three tables in block RAM
(#182, `docs/CORE.md`, "Jump predictor"). Each privilege level gets only guesses
that it made itself since `satp` was written (#400). `tools/core-model/jpred.h` is the
same predictor in C++.

Both predictors have 16 branches on their way that may turn out wrong in any
order (`ANY_ORDER = 1`, #295; `docs/CORE.md`, "With 16 branches in any order").

Three smaller parts have files of their own (#274): `slop_vlegal.sv` (which vector
instructions are illegal), `slop_vls.sv` (vector loads and stores, one access at a
time) and `slop_amo.sv` (AMOs, and the reservation of LR and SC).

The [reference core](../../docs/VERIFICATION.md#the-tests-of-the-out-of-order-core) of
the tests is here too: `slop_core.sv`, picked with `+define+SLOP_INORDER`. It
uses the units above, and these files are its own: `slop_fetch.sv`, `slop_dcache.sv`,
`slop_alu.sv`, `slop_bext.sv`, `slop_regfile.sv` and `slop_fpregfile.sv`.

L1 caches: the integration top is
`slop_cpu` = `slop_ooo_core`, which has its data cache inside (32 KiB, 8-way,
write-back + write-allocate), + `slop_icache` (64 KiB, 8-way) + `slop_bus_arb`,
exposing one memory-bus master port. With the reference core `slop_dcache` stands beside
it. The fetch port is request/response (one request in flight, response no
earlier than the next cycle). The arrays of `slop_icache` and `slop_dcache` are
`slop_sram_sp` single-port synchronous SRAMs (macro/BRAM friendly), and
`slop_cache_pkg` holds the data-port opcodes, the
cacheability (PMA) function and `SRAM_OREG` (registered SRAM read
outputs: two-cycle cache and VRF reads; on for the sky130 macro
build). The sky130hd SoC builds 4 KiB direct-mapped caches, the
nangate45 SoC 8 KiB (2-way) and 16 KiB (4-way). Protocol, cacheable windows and
FENCE.I/SFENCE.VMA/atomics/walker rules:
[`docs/CORE.md`](../../docs/CORE.md#memory-interface-and-l1-caches).
Unit TBs: `tb/cpp/icache_tb.cpp`, `tb/cpp/dcache_tb.cpp`; bus
slave model: `tb/cpp/mbus_model.h`; synthesis check:
`scripts/synth_caches.sh`.
