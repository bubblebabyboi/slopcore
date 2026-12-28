# In-house core (issue #18)

This directory holds Slopcore's own RV64 core, written in
SystemVerilog and developed in verified stages (design, staging
plan, interface contract, and requirements:
[`docs/CORE.md`](../../docs/CORE.md)).

Stage 1 (landed on the #18 branch): single-cycle RV64I
(`slop_pkg`, `slop_regfile`, `slop_alu`,
`slop_decoder`, `slop_core`) verified by C++ Verilator
unit testbenches per module plus directed self-checking assembly
(`tb/cpp/`, `sw/core-tests/`, run via `make core-test`).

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

M unit: `slop_mul_pipe.sv` is the multiplier, which moves with
the pipeline and does not hold EX (#135). `slop_muldiv_mc.sv` is
the multi-cycle divider on the same handshake as the FPU (radix-4,
early-terminating). The
combinational `slop_muldiv.sv` stays as its `COMB=1` mode and
as the simulation cross-check reference. Block synthesis:
`scripts/synth_unit_nangate45.sh`.

Bit manipulation and crypto: `slop_alu.sv` has the rotates and `bext`,
which share its shifter (#211), and `slop_bext.sv` the other one-cycle
instructions. `slop_crypto_pipe.sv` has AES (`slop_aes.sv`), SHA,
carry-less multiply (`slop_clmul.sv`), `xperm` and bit counting; it
moves with the pipeline like the multiplier (#207).

Direction predictor: `slop_bpred.sv` guesses branches from the directions of
the branches before them, with two tables in block RAM (#180,
`docs/CORE.md`, "Direction predictor"). `tools/core-model/bpred.h` is the
same predictor in C++.

Jump predictor: `slop_jpred.sv` guesses where returns go, with a stack of 8
entries, and where other indirect jumps go, with three tables in block RAM
(#182, `docs/CORE.md`, "Jump predictor"). `tools/core-model/jpred.h` is the
same predictor in C++.

Both predictors also fit the out-of-order core, with 16
branches on their way that may turn out wrong in any order (`ANY_ORDER = 1`, #295;
`docs/CORE.md`, "With 16 branches in any order").

`slop_core.sv` is the pipeline of the in-order core (`+define+SLOP_INORDER`); the
default, the out-of-order core, is in [`rtl/ooo`](../ooo). Four parts of it have files of their own:
`slop_fetch.sv` (PC, fetch buffer, target buffer, predictors, up to two expanded
instructions per cycle), and three that the out-of-order core (#185) uses
too (#274): `slop_vlegal.sv` (which vector instructions are
illegal), `slop_vls.sv` (vector loads and stores, one access at a time) and
`slop_amo.sv` (AMOs, and the reservation of LR and SC).

L1 caches (memory-interface stage): the core's memory ports are
request/response (one request in flight per port, response no
earlier than the next cycle). The integration top is
`slop_cpu` = `slop_core` + `slop_icache` (32 KiB,
8-way) + `slop_dcache` (32 KiB, 8-way, write-back +
write-allocate) + `slop_bus_arb`, or `slop_ooo_core`, which has its data
cache inside, + `slop_icache` + `slop_bus_arb`, exposing one memory-bus
master port; the arrays are `slop_sram_sp` single-port
synchronous SRAMs (macro/BRAM friendly) and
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
