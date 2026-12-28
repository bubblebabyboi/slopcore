# In-house core (issue #18)

Our own RV64 core, written from scratch in SystemVerilog. Target ISA:
**RV64GCV**, built and verified in stages.
Each stage lands only with its own C++ Verilator testbenches green and
coverage reported; ACT (riscv-arch-test) and Spike tandem runs — which
take far longer — are stage gates, not per-commit checks.

This page describes the in-order core, `slop_core.sv`: two instructions per cycle,
started in program order. Since #370 the default is the out-of-order core (#185),
which has a page of its own, [OOO_DESIGN.md](OOO_DESIGN.md). `+define+SLOP_INORDER`
picks the in-order one. It is the core of the F2 image and of the chip layouts, and the
reference of the other one's tests. Both have the same instruction set, CSRs, MMU,
units and I$, and everything outside of `slop_cpu` in common.

## Verification strategy

- **Per-module C++ Verilator testbenches** (`tb/cpp/`) with C++ golden
  models and randomized stimulus are the fast inner loop. Every new
  module ships with one; `sim/Makefile` builds with
  `--coverage-line --coverage-toggle` and reports merged coverage
  under `build/sim/coverage/`. Line coverage of `rtl/core/` from the
  committed tests is reported in evidence, never asserted by eye.
- **CSR description** ([CSRS.md](CSRS.md)): `csr_desc_tb` compares
  `slop_csr.sv` with `regs/slop_csrs.rdl` for every CSR number, in every
  privilege mode.
- **Directed self-checking assembly** (`sw/core-tests/`, riscv-tests
  style: nonzero exit = failing test number) runs on the core harness
  for end-to-end ISA semantics per stage.
- **Upstream suites as stage gates**: riscv-tests and ACT4 with a
  Slopcore DUT config, Spike tandem once the core retires instructions
  observably.

## Stages

| Stage | Scope | Gate | Status |
|---|---|---|---|
| 1 | RV64I base integer, single-cycle, Harvard SRAM ports | unit TBs (ALU, decoder via directed asm), directed RV64I asm, coverage report | done |
| 2 | M extension + 5-stage pipeline (hazards, forwarding) behind the stage-1 module boundaries | directed M asm (incl. div/rem edges), stage-1 directed suite still green on the pipelined core | done |
| 3 | Privileged M/S/U, CSRs, traps/interrupts, Sv39+Svnapot MMU, PMP | riscv-tests `rv64ui/um` (needs CSR/trap state), ACT I/M + priv suites, Linux boot attempt | Done (riscv-tests 64/64, ACT 180/181 with 1 waiver; OpenSBI/Linux attempt blocked on A — needs stage 4, see evidence log) |
| 4 | A, F/D (IEEE-754, all rounding modes), Zba/Zbb/Zbc/Zbs, Zcb, Zicond, Zkn | ACT suites per extension, TestFloat vectors (flow exists) | **Done**: A + F/D + B/Zicond/Zkn (ACT 494/495). Zcb needs C (stage 5) |
| 5 | C (Zca/Zcb/Zcd) — fetch realignment | ACT C suites, misaligned-fetch probes | **Done**: decompressor + fetch realignment/page-straddle, IALIGN=16 (riscv-tests 123/123, ACT 543/544 with the same 1 waiver) |
| 6 | Linux/OpenSBI boot bring-up — harness CLINT/PLIC/UART/DTB models, OpenSBI + kernel boot (no new CPU extension; S-mode/Sv39 already verified) [#21](https://github.com/bubblebabyboi/slopcore/issues/21) | Boot log to init/shell recorded in `docs/evidence/`; riscv-tests + ACT gates stay green | **Done**: OpenSBI v1.9 + Linux 6.6 to embedded `/init` (`SOC TB PASS`, 508,905,040 cycles); riscv-tests 123/123 and ACT 543/544 stay green |
| 7 | H hypervisor — VS-mode, hypervisor CSRs, two-stage Sv39x4 translation [#22](https://github.com/bubblebabyboi/slopcore/issues/22) | Own Verilator TBs + directed guest tests; KVM guest smoke | Done on 2026-10-14, **removed** on 2026-12-26 ([#206](https://github.com/bubblebabyboi/slopcore/issues/206)): single-level Linux does not need it. The tag `last-with-hypervisor` has it |
| 8 | Integer V (RVV 1.0 Zve32x/Zve64x), VLEN 512, ELEN 64 [#23](https://github.com/bubblebabyboi/slopcore/issues/23) | ACT vector suites via `sw/act4-core` (`scripts/build_act4_core.sh`) | **Done** (integer subset): ACT Vx/Vls 1872/1872 self-checking ELFs pass (43 tests not generated/selected, documented in evidence); FP vector (Zve32f/64f/64d) added in stage 9 (#29, Vf32/Vf64 162/162). Reworked element-serial for synthesis/timing (#32, see "Vector unit" below) |

Note on terminology: **V is the Vector (SIMD) extension; H
is the Hypervisor extension.** A normal OS needs neither —
it needs S-mode + Sv39, which stages 3–5 provide with ACT
evidence. The CLINT/PLIC/UART/DTB
+ OpenSBI work is part of stage 6 (the platform Linux boots
on), not a step after it.

Single-cycle in stage 1 was deliberate: ISA semantics (decoder,
ALU, load/store datapath) got verified with zero hazard noise, and
stage 2 reused the same modules inside a classic 5-stage pipeline
— full forwarding to EX (EX/MEM and MEM/WB) plus a WB→ID bypass,
one load-use bubble, all control transfers resolved in EX
(predict not-taken at first; IF predicts them since #57, see
"Branch prediction" below), and exceptions carried to
WB so a trapping instruction and everything younger perform no
writes. The M-unit divider was combinational in stage 2 (a
correctness vehicle); the multi-cycle `slop_muldiv_mc` with
an EX stall has since replaced it (see "M unit" below).
Pipeline performance
beyond correctness is not yet a goal at this stage.

## EX-stage multi-cycle units (fpu-multicycle)

The scalar FPU (`rtl/core/slop_fpu.sv`) is a multi-cycle
unit: the FP instruction stays in EX until the unit completes.
The handshake is generic so other EX units (the multi-cycle M
unit, see "M unit" below) reuse it unchanged:

| Signal | Driver | Meaning |
|---|---|---|
| `req_i` | core | level: the instruction in EX uses this unit and is not already excepting (`idex_valid && uses_unit && !idex_exc && !ex_illegal`) |
| `done_o` | unit | `result_o`/`flags_o` valid this cycle; may be in the issue cycle (fast ops) |
| `ack_i` | core | `ex_advance`: EX moves to EX/MEM this cycle (`!trap_take && !freeze && !mem_stall && !ex_hold`), consuming the result |
| `kill_i` | core | `trap_take`; dropping `req_i` also squashes |

Core side (`slop_core.sv`):

- `ex_mc_busy = OR over units of (req && !done)`; `ex_hold =
  vec_wb_stall || ex_mc_busy`. While `ex_hold`, PC, IF/ID and
  ID/EX keep their contents, a bubble enters EX/MEM, and the
  older instructions in MEM/WB drain normally. `irq_inject` is
  suppressed, so an interrupt is taken on the next instruction
  boundary after the held op completes (precise, never mid-op).
- Held-EX operand refresh: every held cycle copies the
  forwarded `ex_rs1/rs2/frs1-3` back into ID/EX, because the
  producers keep draining through MEM/WB and would otherwise
  fall out of the forwarding window. (This also fixed a latent
  stale-operand bug on the pre-existing `vec_wb_stall` hold:
  `fp_stall_directed.S` test 4 fails on the previous core.)
- Side effects of the EX instruction (fflags accrual, FS dirty)
  commit only in its `done` cycle under the usual
  `!trap_fire && !mem_exc && !mem_stall` gating, so a squashed
  op leaves no architectural trace.
- The unit samples its operands and the resolved rounding mode
  when it accepts the op (idle and `req_i`), so later changes
  of the forwarding network or of `frm` cannot affect it; a
  `done` without `ack` (e.g. `mem_stall` from an older vector
  load) parks the result in a HOLD state until EX advances.
- Adding a unit: compute its `req`, OR `req && !done` into
  `ex_mc_busy`, drive `ack_i` from `ex_advance` and `kill_i`
  from `trap_take`, select its result into `ex_result`, and
  gate any EX-committed side effect with its `done`.

FPU structure: every operation is a chain of stage functions in
`slop_fpu_ops.svh` (unpack, special cases, align, add,
normalise, round; radix-2 restoring divide/sqrt steps; float/int
conversions). `slop_fpu` puts a register after each stage
and runs `FPU_DS_BITS` (= 2) divide/sqrt steps per cycle. The
vector unit runs its FP elements on the same FPU instance (see
the vector unit below). `fp_eval` chains the very same
functions combinationally; it is the simulation reference:
every FPU completion, scalar or vector, is asserted against it.
Normalisation counts the leading zeros two bits at a time and shifts as soon as a pair is
known; there are no data-dependent loops. On its own `slop_fpu` has 13 LUT levels between two
registers (Yosys): aligning, normalising and rounding take as many each.

Latency (cycles the instruction occupies EX; 1 = no stall):

| Operation | Cycles |
|---|---|
| `fsgnj*`, `fmv.x.*`, `fmv.*.x` | 1 |
| `feq/flt/fle`, `fmin/fmax`, `fclass`, any special-operand shortcut (NaN/Inf, 0×Inf, x/0, 0/x, √±0, √−x) | 2 |
| `fcvt.int.fp`, `fcvt.fp.int`, `fcvt.s.d`/`fcvt.d.s` | 3 |
| `fadd`/`fsub`/`fmul` (S and D) | 5 |
| `fmadd`/`fmsub`/`fnmsub`/`fnmadd` | 7 |
| `fdiv.s`/`fsqrt.s` | 17 |
| `fdiv.d`/`fsqrt.d` | 32 |

## Requirements learned from other cores

Before this core existed, the test suites ran on the third-party cores
CVA6 and Ara. These are measured deviations the in-house core must not
repeat; each needs a directed test before the corresponding stage is
called done:

1. `vfirst.m`/`vpopc.m` examine only active elements (index < `vl`),
   and mask-result tails follow `vma` (`mu` = undisturbed). Ara
   violates both at small `vl`
   (`docs/evidence/act-vector-vfirst-probe-2026-10-13.log`).
2. LR/SC and AMO fault causes use the load-side cause class the
   privileged spec requires; CVA6 reports store-side causes for LR
   (waived in the merged evidence, issue #20). Met: the in-house
   core takes LR faults through the load path (causes 4/5/13), as
   Sail does; ACT Zalrsc/ExceptionsSvZalrsc* pass on the core.
3. PMP `pmpcfg` readback does not silently set bits the software
   cleared (CVA6 G=1 readback waiver, issue #20). Met: the in-house
   core has PMP grain G=0 and `pmpaddr` reads back the stored
   `[53:0]` verbatim (`rtl/core/slop_csr.sv`).
4. Misaligned scalar accesses: decide trap-vs-emulate before stage 3
   and test the declared behavior (stage 1 traps; Zicclsm is not
   claimed).

## Memory interface and L1 caches

The stage-1..9 core read memory combinationally (same-cycle
`imem_rdata_i`/`dmem_rdata_i`). That contract is retired: the
core now has two latency-tolerant request/response ports, and
`rtl/core/slop_cpu.sv` wraps it with a blocking L1 I$, a
blocking write-back L1 D$ and a two-master bus arbiter behind
one memory-bus master port. Synchronous SRAM/BRAM and DDR can
now sit behind the caches (#32 F2 gap 2, #11, #4).

```text
 slop_cpu
 +-------------------------------------------------------------------------+
 | slop_core                                                               |
 |   IF --ireq/irsp--> slop_icache -------+                                |
 |   MEM/PTW --dreq/drsp--> slop_dcache --+-> slop_bus_arb --> mbus master |
 |   FENCE.I --icache_inval--> I$                                          |
 +-------------------------------------------------------------------------+
```

### Core ports (core <-> L1)

Instruction port: `ireq_valid_o`, `ireq_ready_i`, `ireq_addr_o`
(PA of an aligned 32-bit word), `irsp_valid_i`,
`irsp_rdata_i[63:0]` (the aligned doubleword around it),
`irsp_wide_i` (both words are valid; an uncached fetch returns
only the requested one), plus `icache_inval_o` (FENCE.I pulse).
Data port: `dreq_valid_o`, `dreq_ready_i`, `dreq_addr_o` (exact
byte PA), `dreq_op_o` (`DOP_LOAD`/`DOP_STORE`/`DOP_CLEAN` of `slop_cache_pkg`),
`dreq_wdata_o` (lane-replicated store data), `dreq_be_o` (accessed lanes, for loads too),
`drsp_valid_i`, `drsp_rdata_i` (the aligned 64-bit word). Two
qualifiers go with a request: `dreq_may_o` (one may be presented this
cycle; from registered state, before its permission checks) and
`dreq_fast_o` (it may be answered in this cycle: MEM's requests, never
the walker's). The look-ahead `dpre_valid_o`, `dpre_load_o`,
`dpre_addr_o[11:0]` names the access MEM is expected to make in the
next cycle.

Rules: at most one request in flight per port; a request is
accepted in the cycle `valid && ready`; every accepted request
gets exactly one response, no earlier than the next cycle, except that
the D$ answers a look-ahead hit in the accept cycle. The core may
change or withdraw a request that has not been accepted (e.g. a
fetch whose PC was just redirected), so an L1
must decide acceptance in the cycle itself (the caches accept
whenever idle; the I$ also in the cycle of a hit).

Pipeline behaviour:

- **IF** (`slop_fetch`) holds `pc_q` until its fetch word is in the fetch buffer
  (`fetch_stall`). The buffer (`fb_q`) has two doubleword slots:
  the one `pc_q` is in and the next one. While IF has its word or
  is waiting for it, the next doubleword is prefetched if it is in the
  same page, the current one came from cacheable memory, and the PMP
  allows the whole page. A taken jump stops that, unless its own second half
  is there. The I$ accepts a request in the cycle it
  answers the previous one with a hit, so sequential code gets 8 bytes
  per cycle (#58). The page's PMP verdict is kept (`pgv_*`) until fetch
  leaves the page or the target buffer is emptied; code in a page that
  the PMP splits is fetched word by word. The buffer only supplies data: every word IF
  consumes is translated and PMP-checked in that cycle, so faults
  do not depend on what was prefetched. A 32-bit instruction that
  crosses a word boundary takes one cycle when both halves are
  buffered and allowed, else two. A flush or trap empties the
  buffer and marks an outstanding fetch stale (`ifq_drop_q`).
- **Changes of the translation context.** The next instruction can be
  at the very address IF was already fetching: behind an xRET or a
  `csrw satp` in the last word of a page (#231). So a fetch page fault
  counts only for the VA, privilege and ASID its walk was made for. A
  CSR write to `satp` or the PMP flushes the instructions fetched behind
  it, like SFENCE, and stops a running walk, because the new root can
  come with the same ASID (`vm_fetch_directed.S`, tests 11 to 15).
- **Branch prediction** (#57). When IF hands an instruction to ID, it
  also picks the next `pc_q`:
  - a conditional branch follows the [direction predictor](#direction-predictor)
    (`slop_bpred`), a `jal` is always taken; the target comes from the
    instruction itself;
  - a return (`jalr` from `x1`/`x5` that does not link) goes to the top
    of a return stack of 8 entries, which calls push;
  - any other indirect jump goes where the [jump predictor](#jump-predictor)
    (`slop_jpred`) thinks, if it knows the jump. If not, fetch goes on
    behind it.

  The fetch after a predicted jump has no empty cycle if the target
  buffer (#138) holds the target: 16 entries, direct-mapped by
  `pc[6:3]`, each with the doubleword at a recent target and its whole
  virtual address as tag. A hit fills buffer slot 0 in the target's
  first cycle, while the I$ fetches the doubleword after it. Only
  cacheable doublewords in pages that the PMP allows as a whole are stored. The
  word consumed is still translated and PMP-checked, and a trap, any
  flush not caused by a jump or branch (xRET, `sfence`, `fence.i`,
  a CSR write to `satp` or the PMP) or I$ invalidation empties the
  target buffer (`target_buffer_directed.S`).

  EX compares the guess with the outcome (`ex_mispredict`) and flushes
  IF/ID and ID/EX if it was wrong, the same two slots as before. The
  direction predictor and the stack are hints only and need no
  invalidation.
- **Second lane** (#58). Up to two instructions issue per cycle. IF hands
  over a second instruction when its bytes are buffered, it lies in the
  same, wholly allowed page, and the first one is neither a jump nor
  predicted taken; it is predicted like the first. IF/ID is a queue of
  two (`ifid_*`, then `ifid1_*`), so an instruction left behind can pair
  with the next one fetched.

  Lane 0 is the full pipeline. Lane 1 (`idex1_*`, `exmem1_*`,
  `memwb1_*`) has one ALU and takes only `OP`, `OP-IMM` (and their
  32-bit forms), `LUI` and `AUIPC` instructions that the ALU executes,
  rotates and `bext` included. It cannot trap, redirect
  or stall, so every exception, memory access, CSR access and redirect
  is still in lane 0. ID issues a pair (`pair`) when:
  - one of the two is such an ALU instruction and the other is an ALU,
    B-extension, multiply, scalar load/store, branch or jump
    instruction;
  - the younger neither reads nor writes the older one's destination,
    and does not wait for a load, a multiply or a crypto result;
  - no interrupt is pending.

  Everything else (CSR, system, fence, atomic, divide, FP arithmetic,
  vector) issues alone. If the older of a pair is the ALU instruction it
  takes lane 1 and the younger one lane 0 (`id_swap`; `idex1_old_q`
  keeps the order). When lane 0 redirects or traps, a younger lane 1
  instruction is dropped and an older one completes and counts. Both
  lanes forward to both, and the register file has four read and two
  write ports (on the FPGA two LUT RAM copies and a last-writer bit per
  register). `minstret` counts up to two per cycle; the commit trace
  writes a pair as two lines with the same cycle, in program order.
  `+define+SLOP_SINGLE_ISSUE` builds the core without lane 1
  (`make -C sim core-single`). Tests: `pair_directed.S`.
- **Event counters** (#161). `mhpmcounter3-10` count one of 25 events
  each, chosen by `mhpmevent3-10`; `hpmcounter3-10` are the user copies.
  The events are registered where they happen (`ev[]` in `slop_core.sv`,
  misses in the caches), so nothing in the pipeline waits for them and a
  count is a few cycles old when read. In simulation `slop_perf.svh`
  compares every pulse with its own, separately derived counters. No
  overflow interrupt (Sscofpmf).
  In the out-of-order core (`slop_ooo_core.sv`) events 12 to 15 are the cycles in
  which nothing retires because the oldest instruction is a load, a multiply or
  divide, an FP or a vector instruction.
  Two loads that retire in the same cycle count as two there (`ev_two_i` of
  `slop_csr.sv`), and so do stores, branches, jumps, FP and vector instructions.
- **Block timer** (#115). Two read-only custom CSRs: `0xCC0` counts clock
  cycles since reset, `0xCC1` counts traps taken (interrupts in bits
  31:0, exceptions in 63:32). Neither can be written or stopped, and the
  TM bits of `mcounteren`/`hcounteren`/`scounteren` gate them like
  `time`. A read returns the cycle in which it leaves EX. It issues
  alone, and a busy unit or a pending memory access of an older
  instruction holds it in EX, so two reads differ by exactly the cycles
  the code between them took plus one. `time` is no longer a counter of
  the core: it is the CLINT's `mtime`, one cycle late (input `time_i`).
  C interface: `slop_time.h` ([PROGRAMMING.md](PROGRAMMING.md#13-performance-counters)).
  Tests: `block_timer_directed.S`, `sw/examples/block_timer`.
- **PMP verdicts from a table** (#151, #327, `FPGA_TIMING` only; `slop_pmp`).
  Fetch, data accesses and the page-table walker each have a small table
  of verdicts for four blocks of memory. A block is as large as the PMP
  allows, from one word to all of memory: the largest aligned one around
  an access that no bound of a PMP entry cuts. The PMP treats all of it
  alike, so its entry holds the permissions of M mode and of S and U mode.
  A verdict that is not there is worked out by a checker the three share.
  It goes through the PMP entries that are on, from the first to the one
  that covers the access, one bound per cycle. That takes 4 to 34 cycles, 2 if
  all are off, and the core waits as for a translation. A write to a PMP
  register empties the tables. Every verdict is compared with the direct
  check in simulation, and with a model of the specification in `csr_tb`,
  which checks these waiting times, too.
  Sizes and speed: [below](#pmp-tables-of-the-f2-build).
- **Uncached fetches are never speculative** (#131). `ireq_spec_o`
  is high while any older instruction is in the pipeline, and the I$
  does not accept an uncached fetch until it is low. So a wrong path,
  or the instructions behind one that will trap, cannot reach a device
  mapped as executable. Cached fetches ignore it.
- **MEM** issues its access only when no older instruction is
  trapping (`!trap_fire`), so a MEM access is never abandoned;
  the whole pipeline holds (`mem_stall`) until the final
  response. A D$ hit normally responds in the access's first MEM
  cycle, so it does not hold the pipeline at all. Stores, SC and AMO write phases are therefore
  non-speculative when they reach the D$. A failing SC makes
  no access. AMOs are a LOAD then a STORE of the combined
  value, with the port held by MEM in between (single hart:
  atomic). LR/SC reservations stay physical-address based in
  the core and survive D$ evictions.
- **Look-ahead** (#110). EX sends the page offset of its load or store
  to the D$ (`dpre_*`), which reads its arrays while the instruction
  moves to MEM. Translation, PMP and the tag compare then share the
  first MEM cycle. While MEM keeps the pipeline for itself the
  look-ahead names MEM's own next access: the vector access about to
  be made (two cycles per access on a hit) or an AMO's write
  phase. It is only a hint: a wrong, lost or repeated one costs a
  cycle and changes no result, so flushes and traps ignore it.
- **Page-table walker** requests share the data port and go
  through the D$ (coherent with PTE stores by construction;
  A/D updates are D$ stores). MEM has priority; an MMU
  flush/abort (SFENCE.VMA, trap, `satp` or PMP write) while a walker
  request is out drops its response, and so does a walk the MMU
  abandons itself (`walk_abandon_o`: a data-TLB miss preempting a
  fetch walk), including a read issued in the abandoning cycle (issue
  #73; `ptw_preempt*_directed.S`). The A/D update is atomic: from
  the read of a leaf PTE that needs A/D to its write-back the
  walker keeps the port (`walk_lock_o`), so an older store to
  that PTE cannot land in between and be overwritten by the
  stale PTE with A set (`ptw_ad_store_race_directed.S`,
  `ptw_svadu_race_directed.S`).
  PMP-denied PTE accesses complete without a memory access.
  Simulation checks: the walker takes only its own response
  (`a_walk_rsp`), and a live walker request always belongs to
  the walk in progress (`a_walk_live`).
- **FENCE.I** (MISC-MEM funct3=001) serializes in EX like
  SFENCE (redirect to pc+4, younger instructions flushed), then
  in MEM issues `DOP_CLEAN` (D$ writes back every dirty line)
  and, on its response, pulses `icache_inval_o`. Fetch is
  blocked while FENCE.I is in MEM. A refill in flight when the
  I$ is invalidated does not leave its line valid.
- **SFENCE.VMA** needs nothing from the caches: both are
  physically indexed and tagged, so TLB invalidation is the
  whole job, in [both levels of the TLB](#second-level-tlb).
- Misaligned accesses still trap in EX and never reach a port.
  Vector loads/stores issue one access per response.
- The vector load/store sequencer in MEM issues one D$
  request per element group (see "Packing" below) or per active
  element (or segment field) and completes it only on its response
  (`slop_vls` waits for `mem_port_done`); MEM is frozen while
  it waits. Vector accesses to I/O addresses go out as single
  uncached beats per element, like scalar ones.
- Front-end holds: IF consumes its word only when ID can
  accept it (`!stall && !ex_hold` and no MEM stall), so a word
  that arrives while EX is held stays buffered. `ex_hold` is
  the generic EX hold (vector unit and every multi-cycle EX
  unit: FPU, M unit), so a new unit on that handshake is
  covered automatically.

### PMP tables of the F2 build

Linux needs few permissions but much memory. Its firmware sets seven PMP entries, and most
of the memory lies in one large region. So it pays to let an entry of the table cover more,
not to have more entries (#327). Python on the simulated F2, 8 million instructions, before
the second level of the TLB was there:

| Table for each of code, data and page walks | Answers missing per 1,000 instructions | Instructions per cycle | LUTs | Registers |
|---|---:|---:|---:|---:|
| 4 blocks of 4 KiB or 2 MiB, before #327 | 58.6 | 0.563 | 4,220 | 1,028 |
| the same with 8 blocks | 28.8 | 0.596 | 5,570 | 1,655 |
| the same with 16 blocks | 5.7 | 0.625 | 7,764 | 2,906 |
| **4 blocks of any size** | **0.5** | **0.630** | **1,404** | **1,604** |
| every answer known at once | 0 | 0.632 | | |

Tables looked up by page, like a cache with one way, were only counted, with the addresses of
the same run: 9.0 missing answers per 1,000 instructions with 256 pages for each port, 2.1 with
1,024. The new table is smaller because the checker compares one bound per cycle, not all of
them at once. The other programs are in
[PERFORMANCE.md](PERFORMANCE.md#sizes-for-real-programs): with the second level of the TLB
they lose 0 to 1.7% to the tables, before 5 to 13%.

The speed in the fourth row was measured before the checker left out entries that are off,
which only shortens a miss; its size is the final one.

Levels of LUTs and size of the whole core in the F2 build, with the old and the new tables on
main 9d8d617. The result depends a little on how dear the mapping tool counts a wire, so here
are four settings of it (`ooo_levels` uses 3,000):

| Weight of a wire | Longest path before | now | LUTs before | now |
|---:|---:|---:|---:|---:|
| 2,000 | 30 | 29 | 55,207 | 53,609 |
| 2,500 | 30 | 30 | 56,167 | 53,364 |
| 3,000 | 30 | 31 | 56,102 | 53,707 |
| 3,500 | 29 | 30 | 56,197 | 54,021 |

The longest path starts in the FPU each time and does not touch the tables. The core needs
about 2,200 LUTs less and 573 registers more (19,704). Paths through the translated data
address are 1 or 2 levels shorter (25 to 27). The longest path through the tables had 26
levels and now has 26 to 28: it is the checker's compare over the 54 address bits, which the
tool leaves as a chain because the FPU's path is longer. On its own the module has 9 levels,
like the old one. If this chain shows up after place and route, it can be written as a tree.

### Caches

| | I$ | D$ |
|---|---|---|
| Default geometry (#176) | 64 sets x 8 ways x 64 B = 32 KiB | 64 sets x 8 ways x 64 B = 32 KiB |
| nangate45 SoC config | 2 ways = 8 KiB | 4 ways = 16 KiB |
| sky130hd SoC config | 1 way = 4 KiB | 1 way = 4 KiB |
| Policy | read-only, blocking | write-back + write-allocate, blocking |
| Replacement | first empty way, else one that was not used lately ([below](#which-line-has-to-go)) | same |
| Arrays (per way) | data 512 x 64 b, tag 64 x 44 b | data 512 x 64 b (8 byte lanes), tag 64 x 44 b |
| Flops | valid bits | valid bits, 1-line write-back buffer |
| Small RAMs (LUTs on an FPGA, flops on an ASIC) | used bits | used and dirty bits |

Parameters on `slop_cpu`: `IC_SETS`, `IC_WAYS`, `DC_SETS`,
`DC_WAYS`, `LINE_BYTES` (power of two, 16..2048), and the
cacheable windows below. `slop_soc_top` passes its own
`IC_SETS/IC_WAYS/DC_SETS/DC_WAYS` (same defaults) through; the
ASIC flows and their simulation builds set smaller caches
(`SLOP_SOC_PARAMS_SKY130` and `SLOP_SOC_PARAMS_NANGATE45` in
`rtl/slop_soc_files.mk`; see `docs/SOC_AREA.md`). Arrays are
`slop_sram_sp` instances: single-port, synchronous read, per-lane
write mask, no read-during-write forwarding needed — i.e. an SRAM
macro or a BRAM in NO_CHANGE mode (the D$'s data ways: READ_FIRST mode,
see the write-back buffer below). Read latency is one cycle, or two
with registered SRAM outputs (`slop_cache_pkg::SRAM_OREG`: always
on for the sky130 macro build, `+define+SLOP_SRAM_OREG` elsewhere;
off by default). Hit latency is one cycle after acceptance (two with
`SRAM_OREG`: an `S_RD` wait state before the lookup), or the accept
cycle itself for a D$ look-ahead hit; a miss adds a
line refill (one burst) and a one-cycle replay. A dirty victim is
written back (one burst) after that, while the program goes on.
Uncached responses are registered in the cache (one extra
cycle), so no bus input reaches the core combinationally: the
core sees only cache state and SRAM outputs.

Write-back was chosen over write-through because every store
would otherwise be a bus transaction (and, with blocking
caches, a pipeline stall of a full DDR round trip on F2); the
costs are a dirty-victim buffer and a clean-all walk on
FENCE.I: it looks at all ways of a set at once (64 cycles if
nothing is dirty) and adds a line write-back burst per
dirty line; Linux issues FENCE.I when it maps new executable
pages.

### 32 KiB at the same clock

A cache grows by ways, not by sets: 64 sets of 64 bytes are one 4 KiB page,
so the arrays can be read before the address is translated. Eight ways mean
eight tags to compare and eight words to choose from in the same cycle, and
the longest path of the D$ already led through the compares to the store
buffer. Four changes keep it short (#176):

- **Nothing waits for the number of the way.** Each way's word passes only if
  its own compare says so, and an OR joins them. Before, the compares were
  first turned into a way number, which then steered a selector.
- **The store buffer has a tag of its own** and is compared like one more way.
  Before, the D$ had to know which way hit to know whether the buffered
  store belongs to it.
- **Valid, dirty and used bits are looked up with a register** (`da_q`), at the
  same time as the tags are compared, not after the request's address is there.
- **What a hit does not need no longer waits for it:** the registers of the
  store buffer and of the victim load every time, and only a valid bit says
  whether they count.

Each cache alone between registers, F2 build (Yosys; place and route was not run):

| Ways, size | I$ before: levels, LUTs + as RAM | I$ now | D$ before | D$ now | Block RAMs of 18 Kb |
|---|---:|---:|---:|---:|---:|
| 2, 8 KiB | 6, 495 + 88 | 6, 433 + 90 | 8, 2,000 + 88 | 7, 1,336 + 92 | 4 |
| 4, 16 KiB | 7, 866 + 176 | 7, 803 + 180 | 10, 4,011 + 176 | 8, 1,849 + 184 | 8 |
| 8, 32 KiB | 7, 1,687 + 352 | **7, 1,500 + 360** | 12, 7,237 + 352 | **9, 2,995 + 368** | 16 |

The whole core, same tool:

| F2 build | Caches of 8 and 16 KiB | 32 KiB each, old circuit | 32 KiB each, now |
|---|---:|---:|---:|
| Logic levels, longest path | 28 | 29 | 30 |
| through the I$, through the D$ | 26, 26 | 27, 25 | 28, 26 |
| LUTs + as RAM | 54,950 + 952 | 59,448 + 1,392 | 55,339 + 1,416 |
| Registers | 17,757 | 19,101 | 18,623 |
| Block RAMs of 18 Kb | 32 | 52 | 52 |

The 30 levels, and the 29, are in the floating-point unit, which is the same in all
three. The tool maps it in another way each time, so one or two levels between two
cores say little. The paths through the I$ go on through the fetch unit. They are
two levels longer than before, as long as the longest path of the core was then.

FENCE.I takes 81 cycles if nothing is dirty (273 before) and 20 for each dirty
line, as before, so 10,321 instead of 5,393 when all of the D$ is dirty (memory
that answers after 1 cycle; 59 for each line after 40 cycles).

### Which line has to go

A miss takes the first empty way of the set. If there is none, it takes the
first one whose *used* bit is 0. Every hit sets the bit of its line. A miss
that finds all bits of the set at 1 clears them and takes way 0. So a line
that was used since the last clearing stays.

Before, one counter for all sets named the next way. That is good enough for
2 or 4 ways and gives away part of 8. Misses per 1,000 instructions, mean of
five recorded programs (Linux boot, gcc, Python, gzip, ssh; 250 million
instructions each, traces of #284):

| | I$ 8 KiB, 2 ways | I$ 32 KiB, 8 ways | D$ 16 KiB, 4 ways | D$ 32 KiB, 8 ways |
|---|---:|---:|---:|---:|
| one counter for all sets | 18.62 | 6.39 | 29.95 | 19.65 |
| **used bits** | | **5.87** | | **17.83** |
| true LRU | | 5.91 | | 17.69 |

True LRU would take 28 bits for each set and a write to them for each hit.
The used bits are 8.

### D$ look-ahead and store buffer

- The look-ahead needs the set index inside the 4 KiB page offset
  (`DC_SETS * LINE_BYTES <= 4096`, true for every shipped geometry) and
  a one-cycle array read. Otherwise, and with `SRAM_OREG`, the D$ keeps
  the two-cycle path for every access and has no store buffer.
- The D$ remembers the set and doubleword it read ahead (`da_q`) and
  compares them with the request, so it never relies on the core's
  pipeline to know whether the look-ahead was for this access.
- The arrays have one port. A store hit therefore marks its line dirty
  and parks its byte lanes in a one-entry buffer, which is written into
  the array in the first cycle without a look-ahead load. If the buffer
  is full and another store arrives, the buffer is written at once and
  a load behind that store loses its look-ahead (one cycle).
- Every lookup, including the page-table walker's, takes the buffered
  lanes in place of the array's, so the buffer is not visible outside
  the D$. It is empty before a victim line is read, a line is filled or
  FENCE.I writes a line back.
- Still two cycles: walker accesses, an access that waited for its
  translation, and an AMO/SC or load whose look-ahead lost the port.

Tests: `dcache_tb` (right, wrong, stale and missing look-ahead) and
`store_buffer_directed.S` (every store size and offset against every
load in the doubleword, evictions with the buffer full, AMO, LR/SC and
FENCE.I straight after a store).

### D$ write-back buffer

A miss often replaces a line that was written to (a dirty victim). The D$
asks for the new line at once and keeps the old one in a buffer of one line
until the new one is there. Then it writes it back. The access that missed
does not wait for that (#275).

- **Out of the array.** The refill's beats cannot be held back, and the
  array has one port. So the block RAMs run in READ_FIRST mode: the access
  that writes a word of the new line also reads the old word at that place,
  which goes into the buffer. This costs no cycle. The ASIC macros cannot
  do it (`slop_cache_pkg::SRAM_SWAP = 0`, also with `SRAM_OREG`): there the
  D$ first reads the whole old line, 9 or 10 cycles, and then asks for the
  new one.
- **Order.** Whatever needs the bus or an up-to-date memory waits until
  memory has acknowledged the write-back: the next refill, a device access
  and FENCE.I. An access to the old line itself misses, waits like any other
  miss and reads the line back from memory, so the buffer is never searched.
  Hits do not wait. Stores, page walks, vector accesses and the two phases
  of AMO, LR and SC are ordinary requests here and need no rule of their own.
- **On the bus** the write-back follows the refill without a gap, so no
  other transaction gets between the two. The memory bus carries one
  transaction at a time, so a read cannot overtake the write-back.
- **Bus errors** do not reach the D$: the AXI bridge records them and
  answers normally. The old line is written back whatever the refill brought.
- A reset drops the buffer, like every dirty line.
- **Size** when it came (Yosys, 16 KiB): the D$ grew from 2,879 to 2,996 LUTs and
  from 1,571 to 1,623 registers, with `SLOP_FPGA_TIMING` from 2,858 to 3,011
  LUTs. The number of block RAMs stays the same.

Tests: `dcache_tb` compares every bus transaction with a model of the tags
and fails if one of the cases above never happened;
`write_back_buffer_directed.S` uses a line right after it was replaced with
every kind of access; and the proof ([VERIFICATION.md](VERIFICATION.md#formal-proofs)).

### Cacheability (PMA)

A PA is cacheable iff `cache_en_i` (a strap; 0 makes every
access uncached) and it lies in `[C0_BASE, C0_BASE+C0_SIZE)` or
`[C1_BASE, C1_BASE+C1_SIZE)` (size 0 disables a window).
Defaults: C0 = `0x8000_0000..0xFFFF_FFFF`, C1 off, so the
`soc_tb`/DT boot ROM (`0x1000`), CLINT, PLIC and UART are I/O.

**Make a window exactly as large as the memory behind it.** The core
reads cacheable addresses on a guess: it fetches behind a wrongly
predicted jump or return, and the out-of-order core also loads. Such a
read outside the memory would be reported as a bus error although the
program did nothing wrong (#276). The windows of our builds, all from
`0x8000_0000`:

| Build | Memory | Cacheable |
|---|---|---|
| F2 (`cl_slop.sv`) | 80 GiB: DDR4 and HBM | the same, `RAM_SIZE` of `slop_fpga_top` |
| `fpga_top_tb*`, `fpga_ocl_tb` | 128 MiB (`_f2`: 80 GiB) | the same, `RAM_SIZE` |
| `soc_rtl_tb*`, `oops_soc_rtl_tb*`, `soc_tb` | 128 MiB | the same, `SOC_RAM` in `sim/Makefile` |
| `core_tb` | every address, made on first use | 2 GiB |
| ASIC flows | none | 2 GiB, the default |

`RAM_SIZE` is one number for the caches, the second-level cache and the
AXI bridge. `ram_range_test` (`make -C sim fpgatop-ram-range
socrtl-ram-range`) checks the first and the last byte and the bytes next
to them.

`core_tb` adds C1 = `[0, 0x1000_0000)` for the directed tests
at PA 0, leaving the exit address `0x1000_0000` and the test
device at `0x2000_0000` uncached. Uncached accesses are single
bus beats with the exact byte address and lanes, issued once,
in program order (device side effects happen exactly once);
uncached instruction fetches are also single beats.

### Memory bus (mbus)

One master port; one transaction on the bus at a time.
Request channel (valid/ready; the master never withdraws a
presented beat): `req_addr`, `req_write`, `req_len` (beats-1),
`req_wdata`, `req_be`, `req_last`, `req_inst` (instruction
fetch, like AXI `ARPROT[2]`). A read is one request beat
answered by `len+1` response beats; a write is `len+1` request
beats (each with its own address) answered by one response
beat. Response channel: `rsp_valid` (no ready — the master is
always waiting), `rsp_rdata`, `rsp_last`. Line transfers are
`LINE_BYTES/8` incrementing 64-bit beats from the line base.
This maps 1:1 onto AXI4 (AR/R; AW+W/B with RREADY=BREADY=1) or
directly onto a BRAM controller; there is no error response
yet (no bus-fault pin on the core, as before). So below 2^56 an access to
an address without memory does not trap: it reads 0, or the write is lost.
A fetch there is an illegal instruction (0), a page walk a page fault
(PTE 0). An access fault comes only from the PMP and from 2^56 upwards
(`pa56_trap_directed`). On the FPGA the bridge records an access behind
the RAM for the host (`docs/FPGA_F2.md`, `ERR_ADDR`). Holes below
`0x8000_0000` belong to the device port and leave no record.

### SoC integration

`rtl/soc/slop_soc_top.sv` instantiates `slop_cpu`.
`slop_soc_fabric` sends RAM-window requests (PA >=
`0x8000_0000`, the only cacheable window) unchanged to the
SoC's external memory-bus port and turns every other request
into one device access: the access is presented to the
selected device (boot ROM, CLINT, PLIC, UART)
for one cycle, with the read-enable/byte-enables asserted exactly once, and
the captured data is returned as a single response beat one
cycle later. Boot-ROM instruction fetches use the same path
without a read-enable. The core's former `dmem_stall_i` input
is gone; the request/response data port covers it. `rst_ni` reaches the SoC through a two-flop
reset synchronizer in `slop_soc_top` (asynchronous assert,
release two rising edges after `rst_ni` rises). For FPGA builds
`rtl/fpga/slop_fpga_top.sv` wraps the SoC and serves the external
memory bus from an AXI4 master (`slop_mbus_axi4`: single beats as
narrow 8-byte transfers, line bursts as INCR bursts of 64- to 512-bit
beats); see `docs/FPGA_F2.md` (F1).

### Second-level cache

`rtl/fpga/slop_l2cache.sv` (#160) sits on the memory bus between the SoC
and the bridge, so both L1 caches are in front of it and the core does
not know about it. `slop_fpga_top` builds it only if `L2_KIB` is not 0;
the default is 0, and no F2 image has it yet. The host switches it on
(`slop_host --l2`; `docs/FPGA_F2.md` "Second-level cache"). The plan for the
F2 is 4 MiB, 8 ways.

| | |
|---|---|
| Size | `SIZE_KIB`, a power of two, 1 MiB by default; tested from 1 KiB to 8 MiB |
| Ways | `WAYS`, a power of two, 8 by default; the victim is an empty way, else pseudo-LRU |
| Policy | write-back, write-allocate, 64-byte lines, physical addresses |
| Hit | first beat 5 + `DATA_LAT` cycles after the request (7 for 1 MiB), then a beat per cycle |
| Miss | 5 cycles more than without the cache; a dirty victim leaves after the answer |
| Uncached access | uses a cached line if there is one, never brings one in |

The tags of a set are read first and then only the way that matches, a
whole line at once. All array outputs are registers, and long UltraRAM
columns get more of them with `DATA_LAT`. After `rst_ni` a counter clears
the tags one set per cycle; until then no request is taken.

`flush_i` writes everything back and empties the cache; `flushed_o` says
that memory is up to date. `slop_fpga_top` uses it for every SoC reset.
`en_i = 0` does the same and then lets the bus pass straight through.
`fence.i` only writes back the L1 and does not reach this cache: the
instruction cache reads through it too, so code is always up to date.

Simulated on the F2 build, 1 MiB and 8 ways, in cycles. The memory answers
after 24 cycles (the harness's default) or after 38, which gives the 52
cycles per L1 miss that are close to the F2 at 100 MHz:

| | no L2, 24 | L2, 24 | no L2, 38 | L2, 38 |
|---|---:|---:|---:|---:|
| load, chain over 4 KiB | 2.0 | 2.0 | 2.0 | 2.0 |
| load, chain over 16 KiB | 2.1 | 2.0 | 2.1 | 2.0 |
| load, chain over 64 KiB | 37.5 | 18.8 | 51.4 | 18.8 |
| load, chain over 256 KiB | 38.0 | 19.0 | 52.0 | 19.0 |
| load, chain over 2 MiB | 38.0 | 43.3 | 52.0 | 57.4 |
| copy, per 8 bytes, buffers of 256 KiB together | 17.9 | 8.8 | 23.2 | 8.8 |
| copy, per 8 bytes, buffers of 2 MiB together | 18.3 | 18.9 | 23.7 | 24.1 |

CoreMark, which fits into the L1, stays the same (251 of 5.1 million
cycles more). The two rows beyond 1 MiB show the price: every miss looks
into the cache first. Switched off, the cache costs no cycle.

With the planned 4 MiB (memory after 38 cycles, L1 data cache still 16 KiB) a
load takes 20.0 cycles in the chains over 256 KiB and over 2 MiB, 52.1 without
the cache. Linux on the simulated F2 board, from reset to power-off, with 48
files (3.7 MB) written to its disk:

| | cycles | |
|---|---:|---:|
| no L2 | 279,964,006 | |
| 1 MiB | 204,514,864 | -27% |
| 4 MiB | 198,587,974 | -29% |

    make -C sim perf MEM=axi CONFIG=fpga BENCHES="micro_dmem coremark" \
        [L2_KIB=1024] [PERF_AXI_ARGS="--axi-lat 38:38 --axi-gap 0 --axi-ready 100 --uart-pop 100"]

Yosys maps the data to UltraRAM and the tags to block RAM. It uses 29
UltraRAMs for 1 MiB, because it also puts data into the parity bits; plan
with 32. The cache alone, with the F2's 80 GiB window (Vivado has not been
run):

| Size | LUTs | Registers | Block RAMs (18 Kbit) | UltraRAMs |
|---|---:|---:|---:|---:|
| 1 MiB, 8 ways | 2,433 | 1,540 | 25 | 29 |
| 2 MiB, 8 ways | 3,785 | 2,045 | 50 | 57 |
| 4 MiB, 8 ways | 5,665 | 2,034 | 82 | 114 |
| 8 MiB, 16 ways | 12,876 | 2,721 | 164 | 228 |

Tests: `make -C sim l2cache` (random traffic against a memory and a model
that knows which lines are cached, so every transaction, victim and
counter is checked) and `make -C sim fpgatop-l2` (the SoC tests with the
cache on, and `slop-host-sim`: `slop_host` with a disk larger than the cache
that is written, saved after the power-off, compared and booted again).

**How the interface will grow.** Today one request is in flight. None of
this is built, but nothing here has to be undone for it:

- *Several open requests* (prefetching, #178; two misses at once from the
  out-of-order core, #191). The memory bus gets a small number, `req_id`,
  that comes back as `rsp_id`; the beats of one line stay together, but
  answers may change places. With one possible value it is today's bus.
- *Inside the cache*, `S_REQ` and `S_FILL` move out of the state machine
  into a few miss registers: address, way, number, and which beats have
  come. Hits are then answered while a miss waits. A request for a line
  that is being fetched or written back waits for it; that comparison is
  the only new ordering rule. Uncached accesses stay in order.
- *The arrays already fit.* A line needs one access to the data array and
  eight cycles on the bus, so the array is free seven cycles of eight. An
  UltraRAM has a second port that fills can use.
- *The bridge* passes the number on as the AXI ID.
- *More cores and devices that write memory* (#60) become further masters
  in front of this cache. Whatever goes through it sees the same data;
  keeping the L1 caches coherent is a separate matter. The host's DMA goes
  around it, which is why the host may only touch memory after a flush.

### Performance expectations

Both caches are blocking. An I$ hit costs two cycles (request,
response; three with `SRAM_OREG`, i.e. on sky130). A fetch returns 64
bits, so straight-line 32-bit code can run at one instruction per cycle
(two per three cycles on sky130). A load or store that hits the D$ does
not hold the pipeline (two or three cycles in MEM on sky130); a load
still costs one bubble if the next instruction uses its result. Misses
add the bus latency plus an 8-beat burst. A dirty victim is written back
after that, which delays only what needs the bus next, and FENCE.I (see
[D$ write-back buffer](#d-write-back-buffer)). Obvious next steps:
critical-word-first refills and more than one outstanding miss. Recorded
cycle counts are in `docs/evidence/`.

### Test harness

`core_tb` and `soc_tb` instantiate `slop_cpu` and model the
bus slave (`tb/cpp/mbus_model.h`) with seeded random latency,
inter-beat gaps and request backpressure (`--mem-lat A:B`,
`--mem-gap N`, `--mem-ready PCT`, `--mem-seed S`) and can turn
the caches off (`--no-cache`). `core_tb` observes stores at the
core's data port (`dbg_st_*`) for the exit/HTIF protocol,
because `tohost` is cacheable and may never be written back.
`make core-test` runs every directed test with caches on and
random latency, and again uncached.

Unchanged from stage 1: the reset PC is `boot_pc_i` (`0` for
the directed binaries, the ELF entry in HTIF mode); `trap_o`
pulses with `trap_cause_o`/`trap_pc_o` when a trap is taken,
and `trap_halt_i` freezes on the first trap for the
`--expect-trap` tests. Directed tests run from PA 0 and end
with a store to `0x1000_0000` (0 = pass, nonzero = failing
test number).

## Second-level TLB

`slop_tlb2.sv` (#177): 2,048 pages behind the 32 entries of `slop_mmu`. Real
programs miss the 32 entries 8 to 35 times per 1,000 instructions, and each
page walk is up to three loads. The MMU now looks here first and walks only if the
page is not here, either.

**The 32 entries stay as they are.** What the second level finds goes into them,
and only they answer the pipeline. So all checks at each use (address space,
global, U, SUM, MXR, R, W, X, A and D) are the ones from before, at the same place.

No two of the 32 match one address: a page that comes in removes all that overlap it. That
happens only when a page got another size and no SFENCE.VMA has followed yet, or when one
address space calls it global and another one does not. So with `FPGA_TIMING` the lookup joins
all entries that match, and need not pick one.

**Table.** 512 sets of 4 pages (`TLB2_SETS` in `slop_cache_pkg.sv`), in 12 block
RAMs of 18 Kb; 256 sets would take as many. An entry is the leaf PTE with its page
number, size and address space. Pages of 4 KiB, 64 KiB and 2 MiB each pick the set
by the lowest bits of their own page number, and a lookup reads one set for each
size. 1 GiB pages stay in the 32 entries alone; Linux has none on this system.

| Cycle | What happens |
|---|---|
| 0 | the 32 entries miss; the block RAM reads the 4 KiB set |
| 1 | the data goes into the output register; the 2 MiB set is read |
| 2 | compare for 4 KiB: **a hit fills one of the 32 entries**; the 64 KiB set is read |
| 3 | compare for 2 MiB; the access goes on after a 4 KiB hit |
| 4 | compare for 64 KiB; if there is no hit either, the walk starts |

So a page of 4 KiB costs 3 cycles, one of 2 MiB 4 and one of 64 KiB 5. With
`FPGA_TIMING` it is one more, as after a walk. A page that is not here is found out in
4 cycles, before its walk. Every compare starts at the output register of the block RAM
and ends in a register.

**What goes in** is what a walk has found, in the cycle in which it fills one of the 32
entries. A walk that ends in a fault puts in nothing. A store that finds a page
without D drops it and walks: the walker sets the bit in memory and the page comes back
with it. So no D is ever set here that is not in memory.

**Not while MEM uses its translation.** Its access may be on its way, and a page that comes
in could throw out just the entry it uses. A walk has no data port then, but a lookup needs
none. So a page for fetch that is found just then does not come in, and fetch asks again.

**SFENCE.VMA** empties the 32 entries as before and stops a lookup or a walk.

- With an address (`rs1`) the second level clears the three sets in which the address
  can be, one per cycle. That is up to 12 pages, of any address space; `rs2` is not looked
  at. A miss waits for these 3 cycles, nothing else does.
- Without one it clears all sets, one per cycle, 512 cycles. Nothing waits: until it
  is done every lookup misses at once and no page comes in.

This way it needs no compare, no list of valid bits and no counter of flushes. 2,048 valid
bits would be registers with as wide a multiplexer behind them. Why it is worth looking at
`rs1`: nearly every SFENCE.VMA of Linux names an address (in the recorded Debian boot 940
of 942 within 10 million instructions). Walks per 1,000 instructions, mean of 25 recorded
parts of a Debian boot, gcc, Python, gzip and an SSH login, 10 million instructions each,
in a model of the TLB alone:

| Pages in the second level | everything goes | as built: the sets of the address | only the page itself |
|---|---:|---:|---:|
| 1,024 | 0.87 | 0.22 | 0.20 |
| **2,048** | 0.85 | **0.15** | 0.13 |
| 4,096 | 0.85 | 0.13 | 0.11 |
| 2,048, without pages of 2 MiB and 64 KiB | 0.97 | 0.43 | 0.30 |

(The 32 entries alone: 17.3.) A cache for the upper levels of the page tables would not pay:
with so few walks left it saves at most about 0.3 loads per 1,000 instructions.

**A write to `satp`**, SUM, MXR or a PMP register, a trap and an xRET stop a lookup, as they
stop a walk, and leave the pages where they are. Entries carry their address space.

**Cost** in the F2 build, whole core, Yosys: 436 LUTs (55,666 to 56,102), 508 registers and the
12 block RAMs. The longest path stays at 30 levels, those through the caches at 26 and 27.
Real programs gain [3 to 12%](PERFORMANCE.md#sizes-for-real-programs).

**Not in the ASIC builds.** They have no memory macro for it; `TLB2_SETS` is 0 there and
the MMU is the one from before.

**Seeing it work.** Event 25 counts misses of the 32 entries that were found here; events 21
and 22 count all misses. In simulation `tlb2_hit`, `walk` and `walk_read` are counters of
[the measurement](PERFORMANCE.md#event-counters).

Tests: `make -C sim tlb2` (the unit against page tables that change at random),
`mmu-random` (both levels and the walker against page tables in memory, with traps, late
answers and refused reads in between, and pages that get another size without SFENCE.VMA),
`mmu`; `tlb2_directed.S`; a
[proof](VERIFICATION.md#formal-proofs) that a hit is always what the last walk of this page
found, with no SFENCE.VMA for it since.

## Direction predictor

`slop_bpred.sv` (#180) guesses whether a branch is taken from the directions
of the branches before it. An example:

```c
if (a) x = 1;
if (b) y = 1;
if (a && b) ...    // the first two directions say it all
```

A counter per address only learns how often each branch is taken. The
predictor learns which branch follows which directions.

**Tables.** Two tables of 2,048 entries in block RAM. The last 11 directions
pick the entry in table 0, the last 64 the one in table 1, always mixed with
the address. An entry has 8 tag bits (is it for this branch and this
history?), a 3-bit counter for the direction, the direction of the branch
before (`after`) and a bit that says whether its last guess was right
(`useful`). The table with the longer history wins. If no entry knows the
branch, one of 64 two-bit counters picked by `pc[6:1]` guesses, as before
#180. Tagged tables with several history lengths are the idea of TAGE
(Seznec and Michaud, "A case for (partially) tagged geometric history length
branch prediction", 2006).

**Looked up early.** IF needs the guess in the cycle in which it has the
branch, but a block RAM answers one cycle later and the tag compare takes
another one. Correcting a fast guess one cycle later is no way out: a wrong
guess costs only about three cycles here, and in the core model 0.7% instead
of 4.4% was left on CoreMark. So the lookup starts two branches ahead (ahead
pipelining: Seznec and Fraboulet, "Effective ahead pipelining of instruction
block address generation", 2003). Say branches A, B and C follow each other:

| When | What happens for C |
|---|---|
| A has left IF; the code from A to B starts | its address and the history up to A pick C's entries, the block RAM reads |
| B has left IF; the code from B to C starts | its address and the history up to B must match the entries' tags. The result is stored for both directions B can have |
| IF has C | the direction of B picks the result |

So the next `pc_q` waits for a small LUT RAM and two LUTs, not for a table. If
branches follow so closely that the lookup is not done, the 64 counters guess.

**Learning.** When a branch leaves MEM, nothing can throw it away any more.
Then the entry that knew it moves its counter. If the guess was wrong, a
table with a longer history gets a new entry, in place of one that was not
useful.

**History after a flush.** Branches are numbered modulo 8, and everything
that was looked up is stored by number. A wrong guess, a trap, xRET, FENCE.I
or any other restart of fetch takes the numbers back to the instructions that
stay. In the next cycle the history comes back from a copy that holds only
the branches that have left MEM (a wrongly guessed one is then added with its
real direction), and the block RAM reads again what the wrong path had pushed
out. So no branch carries a snapshot of the history. The 64 directions are
kept folded into 11 and 8 bits, one step per branch (`fi`, `ft`).

A wrong history would show in no result, only in more wrong guesses. So
every simulation compares it with the directions themselves in every cycle,
and checks that no branch stays behind when the pipeline is empty.

**What it brings** (`soc` memory, before and after):

| | Cycles before | Cycles after | Wrong guesses before | after | Model |
|---|---:|---:|---:|---:|---:|
| CoreMark, 20 iterations | 5,312,743 | 5,095,855 | 83,222 | 9,115 | 9,106 |
| Dhrystone, 2,000 runs | 978,220 | 954,253 | 6,009 | 17 | 17 |
| `sort` | 632,051 | 621,519 | 42,519 | 37,545 | 37,497 |
| `tree` | 854,267 | 855,193 | 8,031 | 8,494 | 8,495 |
| `interp` | 1,643,747 | 1,639,201 | 4,424 | 2,150 | 2,150 |
| `lz` | 342,677 | 340,287 | 5,903 | 4,596 | 4,634 |
| `hash` | 95,314 | 94,113 | 1,946 | 1,469 | 1,465 |

`tree` gets 0.1% slower: its branches depend on random data, and the counters
guess those a little better. The model
([`tools/core-model/bpred.h`](../tools/core-model/bpred.h)) is the same
predictor in C++. `make -C sim bpred` compares it with the RTL in every cycle.

**Size.** The ASIC builds have no memory macro for the tables and get 32
entries, made of flip-flops (`BPRED_IW` in `slop_cache_pkg.sv`).

Tests: `bpred_tb.cpp`, `bpred_directed.S` (branches with traps, interrupts,
FENCE.I and faults between them; it counts the wrong guesses) and
`bpred_irq_directed.S` (an interrupt at every place in a run of branches).

### With 16 branches in any order

The [front end](OOO_DESIGN.md#front-end) of the out-of-order core uses the same
`slop_bpred` and `slop_jpred` with `ANY_ORDER = 1` (#295). Up to
16 branches and `jalr` are on their way there (`BRANCHES`), and a wrong guess can
come to light while older ones are still open. The in-order core is built with
`ANY_ORDER = 0`.

- **Numbers.** Fetch gives each branch and `jalr` a number from 0 to 15,
  at most one per cycle, because rename also takes only one. In the core model that
  costs nothing. While all 16 are in use, fetch waits.
- **An indirect jump waits for its table.** The guess is there in the third cycle
  of a block. A jump that comes sooner waits these one or two cycles, for a wrong
  guess costs many more. In the in-order core few jumps come so soon.
- **Going back.** Each number has a row in small LUT RAMs: the history and the
  number of indirect jumps before it, and which entry of the return stack was the
  newest behind it. A wrong guess reads the row of its number, a trap that of the
  oldest one that has not committed.
- **Return stack** (#326). A wrong path can be long here: it returns twice and then
  calls. In a simple stack that call writes over an entry that is still needed. So
  every call gets a new place, in a ring of 32, and keeps the number of the entry
  below it (Jourdan et al., "The effects of mispredicted-path execution on branch
  prediction structures", 1996). A return only goes down to that one. Nothing is
  written over, so to go back it is enough to know which entry was the newest:

  | Code | Newest entry | What the ring holds, with the one below |
  |---|---|---|
  | `main` calls `f`, `f` calls `g` | 1 | 0: back to `main`; 1: back to `f`, below it 0 |
  | wrong path: return, return, call | 2 | the same, and 2: below it nothing |
  | the wrong guess is found | 1 | the same: `g` returns to `f`, `f` to `main` |

  Once a call has committed, its entry moves to a stack of 8, one per cycle, and its
  place in the ring is free again. A program can be deeper than 8, then the oldest
  callers are lost, as in the in-order core.
- **Direct calls** (`jal` that writes `ra` or `t0`) have no number, but they push,
  too. A trap can throw away some that no row knows about. So the core reports those that
  commit (`calls_i`), and after a trap the return stack is the one behind the last
  instruction that has committed.
- **Learning** happens when an instruction commits, one per cycle: `commit_i`,
  and `commit_wrong_i` if the guess was wrong.

| By Yosys, `make -C sim ooo-levels` | Levels | LUTs, with those used as RAM | Registers |
|---|---:|---:|---:|
| `slop_bpred` in order / with 16 | 5 / 6 | 252 / 298 | 156 / 138 |
| `slop_jpred` in order / with 16 | 3 / 6 | 263 / 423 | 231 / 192 |
| all of `slop_fetch` | 17 to 19 | | 723 |

So the predictors stay within the 8 levels of the design. `slop_fetch` as a whole does
not: it finds, expands and guesses two instructions in one cycle. The front end of the
out-of-order core does. It gives the predictors 16 more marks, for jumps that have no
number.

Tests: `make -C sim bpred_16 jpred_16` compares each predictor with its C++ model, on
random branches, wrong guesses inside wrong guesses and traps (`ooo_window.h` plays the
core behind fetch). In the model of the return stack
([`returns.h`](../tools/core-model/returns.h)) every instruction keeps a copy of the whole
stack, so going back is exact there; `jpred_16` also runs every wrong path of up to eight
calls and returns, and a ring that is full. The front end around them has a
[testbench of its own](OOO_CIRCUITS.md#front-end).

## Jump predictor

`slop_jpred.sv` (#182) guesses where an indirect jump goes, that is a `jalr`:
its target is in a register, and IF needs it long before EX has read that
register. Returns come from a stack, all others from tables. An example is the
main loop of an interpreter:

```c
for (;;)
  switch (*code++) {    // one indirect jump, every time to another place
    case ADD:  ... break;
    case LOAD: ... break;
  }
```

"The same place as last time" is nearly always wrong here. But the program
being interpreted repeats itself, so the cases that ran before say which one
comes next.

**Block and path.** After every jump or taken branch a new block starts at the
address where the code goes on. From there to the next jump the code is a
straight line, so the start of a block names the jump at its end before IF has
got there. The path is made of the starts of the last 16 blocks: 8 bits of
each, one bit further left with every block, 16 bits in all (path history:
Nair, "Dynamic path-based branch correlation", 1995; for indirect jumps:
Chang, Hao and Patt, "Target prediction for indirect jumps", 1997).

**Tables.** Three tables of 512 entries in block RAM, each entry with an 8-bit
tag and 38 bits of the target (all that Sv39 needs). The block picks the
entry in table 0; the block and the path together pick one in tables 1 and 2.
If one of these two knows the jump, its target wins. A jump first gets an
entry in table 0. Only when that one was wrong, so the jump has several
targets, it gets one in table 1 or 2 too, in turns. So the many jumps with a
single target do not push out the few that need the path (a cascade: Driesen and Hölzle,
"The cascaded predictor", 1998; tagged tables: ITTAGE, Seznec, 2011).

| Cycle | What happens |
|---|---|
| 1st of a block | the address and the path pick the entries, the block RAM reads |
| 2nd | the tags are compared |
| from the 3rd | the guess waits in a register for the jump |

So the next `pc_q` waits for a register, not for a table. If the jump comes
earlier and IF can hand it over at once, there is no guess. EX compares the
whole 64-bit target. A wrong or missing guess costs 2 cycles, as before, and
is learned in the cycle after.

**Return stack.** A wrong path can contain returns and calls. A return takes
the newest entry, and a call after it writes over that entry. So a redirect
takes back the pointer, and also the entry that the last return took (Skadron
et al., "Improving prediction for procedure returns with
return-address-stack repair mechanisms", 1998). At most two instructions wait
behind a wrong guess, so one saved entry is enough. Two rare cases still lose
an entry, which costs one wrong return later: a trap with a return, a call
and another return behind it, and a call on a wrong path that would be the
ninth one deep.

**After a flush.** The path, the stack pointer and the number of jumps exist
three times: behind IF, behind EX and behind MEM. A redirect from EX takes IF
back to EX's copy, a trap takes both back to MEM's. What the tables said is
stored by jump number (modulo 4) until the jump has left EX. When nothing waits
between IF and EX, the first two copies must be equal; every simulation checks
that.

**A target is only a hint.** Whatever a table or the stack holds, no result
depends on it:

- IF translates and PMP-checks a guessed address like any other, with the
  page tables, privilege and PMP of that moment. The tables store no
  permission. A fault counts only if the instruction reaches WB.
- A device is never read on a guess: an uncached fetch waits until all older
  instructions are certain (#131).
- So FENCE.I, SFENCE.VMA and writes to `satp` or the PMP do not empty the
  tables or the stack. An old target can then name a page that is gone, or a
  device; the rules above cover both (`spec_fetch_io_directed.S`, case 8).
  The tables hold addresses, no instructions, so changed code cannot make
  them wrong.
- Random contents after power-on, or after a reset that damaged a block RAM
  (#233), cost time and nothing else.

**Not isolated.** All programs, the kernel and M-mode share the tables, the
path and the stack:

- A program can plant a target, so that the kernel or another program starts
  to fetch at an address that the attacker picks, among those that the victim
  itself may execute. This is how Spectre variant 2 begins. It ends early
  here: the jump is checked in EX, and nothing behind it can have reached MEM
  by then, so no load or store runs on a wrong guess. What stays is the fetch
  itself: a line in the instruction cache, or a page walk.
- A program can time its own jumps and find out that another one has replaced
  an entry, so something about the jumps the other one made. Code with secrets
  must not jump to addresses that depend on them; that was already so because
  of the caches.
- The out-of-order core (#185) runs loads on wrong paths. There the first
  point becomes a real attack, and the tables have to be emptied or tagged when
  the privilege or the process changes ([OOO_DESIGN.md](OOO_DESIGN.md#rules)).

**What it brings** (`soc` memory, before and after; wrong are the returns and
other indirect jumps that EX had to correct):

| | Cycles before | Cycles after | Wrong before | after |
|---|---:|---:|---:|---:|
| CoreMark, 20 iterations | 5,095,855 | 5,082,976 | 6,488 | 40 |
| Dhrystone, 2,000 runs | 954,253 | 954,253 | 0 | 0 |
| `sort` | 621,519 | 621,435 | 42 | 0 |
| `tree` | 855,193 | 855,193 | 0 | 0 |
| `interp` | 1,639,201 | 1,366,127 | 107,683 | 59 |
| `lz` | 340,287 | 340,285 | 0 | 0 |
| `hash` | 94,113 | 94,122 | 0 | 0 |

The interpreter gets 1.20x as fast; the others hardly use such jumps.
[`CORE_MODEL.md`](CORE_MODEL.md#branch-predictors) says what other sizes
bring. The model ([`tools/core-model/jpred.h`](../tools/core-model/jpred.h))
is the same predictor in C++. `make -C sim jpred` compares it with the RTL in
every cycle.

**Size.** 216 LUTs, 231 registers and three block RAMs, by Yosys for the
F2's FPGA family. The core grows by 182 LUTs (0.3%) and has 29 registers fewer,
because the old return stack was made of registers. From the predictor's
registers to the next `pc_q` it is 7 LUT levels. The ASIC builds have no
memory macro for the tables and leave them out (`JPRED_IW` in
`slop_cache_pkg.sv`); they only have the return stack.

Tests: `jpred_tb.cpp`; `return_stack_directed.S` (calls 8 deep without one
wrong guess, deeper calls, functions left without a return) and
`jpred_directed.S` (an interpreter and a switch), both with traps, interrupts
and FENCE.I in between; `spec_fetch_io_directed.S`. `make -C sim core-xinit`
starts the tables with random entries.

## Shifter in `slop_alu`

Each of the two ALUs has one shifter (#211) for all shifts and rotates,
`slli.uw` and `bext`, 64 and 32 bits wide:

- **Rotate.** The operand is rotated right by `n`: the amount, or minus
  the amount for a shift or rotate to the left. A 32-bit operation
  rotates two copies of its word and uses the lower half.
- **Mask.** `n` bits have come round to the top. A right shift
  overwrites them with zeros or the sign, a left shift overwrites all
  others, a rotate keeps everything. `bext` keeps only bit 0.

The rotates cost no extra logic in the ALU, so they are in both lanes
and pair like shifts. `bset`, `bclr` and `binv` stay in `slop_bext`: from
this mask they would cost about 490 LUTs more in each ALU and save 104
there. A funnel shifter was larger (1,151 against 804 LUTs for the whole
ALU, Yosys).

Tests: `alu_tb.cpp` (every amount, against plain C++ shifts),
`shift_directed.S` (both lanes, against additions and logic).

## Bit manipulation and crypto: `slop_bext` and `slop_crypto_pipe`

`rtl/core/slop_bext.sv` does the other short bit-manipulation instructions
in EX, next to the ALU. The rest are in `rtl/core/slop_crypto_pipe.sv`
(#207), which works like the multiplier below: it samples the operands
as the instruction leaves EX and moves with the pipeline registers. A
new instruction can start every cycle, except behind a carry-less
multiply, and none takes longer for some operands than for others.

| instructions | result ready | instructions that read it wait |
|---|---|---|
| `sha256*`, `sha512*`, `xperm4/8`, `clz*`, `ctz*`, `cpop*` | end of MEM, like MUL | 1 cycle |
| `aes64*` (`slop_aes`) | WB, like MULH | 2 cycles |
| `clmul*` (`slop_clmul`) | end of MEM, where it stays for five cycles | 5 cycles, all others behind it 4 |

- **Waiting.** `cry_stall` is the wait in ID. No instruction in EX reads
  a result that is still in the unit (`a_mul_fwd`, `a_lane1_mul`).
- **Changing a stage.** `bop_pipe` and `bop_wb` in `slop_bext_pkg.sv` say
  which instructions the unit does and which of them are ready in WB. The
  core follows them.
- **AES S-box.** `slop_aes` has two versions, chosen by `FPGA_TIMING`.
  Chips and the default simulation compute the S-box in MEM. The FPGA
  looks it up in block RAM (#208): four 18 Kb blocks, each for two bytes
  per cycle. A block samples its address at the end of EX and loads its
  output register at the end of MEM, so both versions have the same
  timing and the core does not know which one it has. Yosys counts 395
  LUTs and the four blocks, against 1,381 LUTs for the logic version. Not
  checked in Vivado yet (#233). The table is filled from `aes_sbox_fi`,
  the function of the other version, and is only read for an AES
  instruction.
- **Carry-less multiply** (#209) has one multiplier, for the low half of
  a 32x32-bit product, and uses it four times. That is enough, because
  only the half of the 128-bit product that is asked for is computed,
  and `clmulh` and `clmulr` are `clmul` with the bits of the operands and
  of the result in reversed order. The steps are listed in
  `slop_clmul.sv`. Meanwhile `busy_o`, a register, holds the pipeline
  through `mem_stall`, also for instructions that do not need the
  result. A trap ends the multiply at once.
  In Yosys the FPGA version of the crypto unit has 2,112 LUTs with it. It
  had 3,963 with a multiplier that takes one cycle. Two steps (two such
  multipliers) or three (one full 32x32-bit multiplier, Karatsuba) save
  about 300 LUTs less.
- **SHA** is eight separate XORs, 435 LUTs in Yosys. Sharing the
  rotations between the instructions (#210) was tried in three forms:
  407, 445 and 691 LUTs. The best one saves 28 LUTs, needs one more
  level, and is larger once the FPGA's wide multiplexers are used.
- **Unused parts keep still.** The registers of AES and of the rest are
  only written for an instruction of their own. `clmul` has its operands
  in the registers of `xperm` and bit counting.
- **Tests:** `crypto_pipe_tb.cpp` (results and latency of both versions,
  against a golden model), `crypto_pipe_directed.S`, `crypto_irq_directed.S`.

### What the leaner core changed

Epic #205 took the hypervisor out and made the crypto unit smaller. The whole
`slop_cpu` with its caches in the F2 build, counted by Yosys
(`make -C sim ooo-levels_cpu`), and CoreMark with 20 rounds in simulation:

| | Before, 2026-12-26 | After | Out-of-order core, 2026-12-28 |
|---|---:|---:|---:|
| LUTs, without those used as RAM (5,472 in the last column) | 65,571 | 53,139 | 63,798 |
| Registers | 18,209 | 15,790 | 30,269 |
| CoreMark, cycles | 5,200,507 | 5,312,731 | 3,652,347 |
| CoreMark/MHz | 3.85 | 3.76 | 5.48 |

The first two columns are the core of that day, which ran in order. How fast AES and
SHA are is in [`PROGRAMMING.md`](PROGRAMMING.md#speed). The clock of these units is not
measured yet (#233).

## M unit: `slop_mul_pipe` and `slop_muldiv_mc`

Multiplies (#135) do not hold EX. `rtl/core/slop_mul_pipe.sv` samples
the operands as the multiply leaves EX and moves with the pipeline
registers, so a new multiply can start every cycle and traps and
squashes need no handling of their own:

| op | result ready | instructions that read it wait |
|---|---|---|
| MUL, MULW | end of MEM, like a load | 1 cycle |
| MULH, MULHSU, MULHU | WB (`wb_result`) | 2 cycles, in ID; WB-to-ID bypass |

`mul_stall` is that wait. A high half is never forwarded to EX
(`a_mul_fwd`). The multiplier is 65×65 signed (per-op sign/zero
extension) as four 33×33 signed partial products: 2×2 DSP48 tiles on
FPGA, Booth arrays on ASIC. With `+define+SLOP_MULDIV_COMB` multiplies
stay in the single-cycle unit. The rest of this section is the divider.

`rtl/core/slop_muldiv_mc.sv` is the divider in EX
(`u_muldiv`), on the generic multi-cycle handshake above:
`muldiv_req = idex_valid && muldiv && !idex_mul && !idex_exc && !ex_illegal`,
its `req && !done` term is ORed into `ex_mc_busy`, `ack =
ex_advance`, `kill = trap_take`. Operands are sampled in the
issue cycle, so later forwarding changes are ignored;
`done_o`/`result_o` come only from unit registers. The unit
returns to IDLE on ack, kill or a dropped `req`, and nothing is
registered in a done state, so a done result can never be seen
by the next op (which always starts from IDLE). The M unit and
the FPU are asserted (simulation) never to be in flight together,
and an M op never shares EX with an FP or vector op. Vector
integer mul/div (in `slop_vec`) are unaffected. An interrupt
waits for a held M op like any EX hold
(it is injected on a younger instruction). An older instruction's
exception kills it (`kill = trap_take`) and it re-executes after
the handler returns. That kill can come at any cycle of the op: an
older access parked in MEM by `mem_stall` (a page-table walk, or a
vector load/store that faults on a later element) keeps the M op
running in EX for as long as the stall lasts. A result finished
during the stall is acked in the cycle the stall ends with the
fault and then flushed from EX/MEM by the trap; a trap firing in
the done cycle itself kills the unit in its done state. Covered by
`md_kill_directed.S` (vector load faulting on element 8 behind
long divides, multiplies and x/0; x/0 behind a misaligned load)
and `md_irq_directed.S`.

| op | cycles in EX, default `COMB=0` (minimum 2: every divide stalls EX) |
|----|------------------------------------------------------------------|
| DIV/REM(U)(W) by zero, signed overflow | 2 |
| other DIV/REM(U)(W) | 3 + n, n = max(0, ceil((clz\|b\| − clz\|a\| + 1)/2)) |

n is 0..32 (0..16 for W forms): |a| < |b| with a different MSB
position takes 3 cycles, a full 64-bit quotient 35 (the unit's
`done` is in cycle 1 / 2 + n counting the issue cycle as 0). The core
builds the unit with `MUL=0`; its own three-cycle multiplier remains for
the unit test. Divider: radix-4 restoring recurrence on
magnitudes (compare against d, 2d, 3d in parallel), normalized by
leading-zero counts (taken in the issue cycle) so only significant quotient digits iterate;
FIX applies signs and the W sign extension. `COMB=1` keeps the legacy
single-cycle behaviour behind the same handshake (`done_o = req_i`);
the core selects it with `+define+SLOP_MULDIV_COMB`
(`make -C sim core-mdcomb` runs the directed suite on that build).
Simulation builds cross-check every completion against
`slop_muldiv`.

Verification (`make -C sim muldiv_mc`, `tb/cpp/muldiv_mc_tb.cpp`,
golden `tb/cpp/muldiv_golden.h`): edge-operand cross product and
exhaustive −20..20 operands for every op and W form, every divider
step count, and 1M randomized ops with handshake stress (done held
without ack, operands scrambled while busy, ack noise, back-to-back
issue, kill / req drop / asynchronous reset at every cycle of an
operation including the done hold); exact latency is checked on
every op. Verilator line and toggle coverage of
`slop_muldiv_mc.sv` is 100% (COMB=0 and COMB=1 builds merged).

Block synthesis (`scripts/synth_unit_nangate45.sh`, Yosys `synth
-booth` + ABC, OpenSTA at 10 ns, no placement/buffering; evidence in
`docs/evidence/muldiv-multicycle-upstream-2026-10-16.log`):

| unit | cell area | flops | worst path |
|------|-----------|-------|------------|
| `slop_muldiv` (combinational) | 49,787 µm² | 0 | 115.8 ns in→out (1,758 cells) |
| `slop_muldiv_mc` | 28,566 µm² | 274 | 4.69 ns reg→reg (MUL1 partial products, 70 cells); 4.25 ns reg→`result_o` (MUL2 sum); divider ITER step 3.3 ns |

Reset PC is the `boot_pc_i` input (`0x0000_0000` for the directed
binaries, the ELF entry point in HTIF mode). Traps assert `trap_o` with
`trap_cause_o` (RISC-V mcause encoding) and freeze the PC; full trap
handling state arrives in stage 3. The core harness
(`tb/cpp/core_tb.cpp`) maps RAM at 0 and treats a store to
`0x1000_0000` as test exit (value 0 = pass, nonzero = failing test
number), matching the `sw/core-tests/` convention.

## Vector unit (element-serial, #32)

The original vector unit evaluated whole register groups
combinationally (up to 64 elements, each with its own adder,
multiplier, divider and `fp_eval`, over 4096-bit group ports
from a 32x512 flop VRF). It is now element-serial over a
64-bit datapath, so its logic does not grow with VLEN and it
can close timing.

**VRF read latency.** One cycle by default; two with
`slop_cache_pkg::SRAM_OREG` (sky130), where each read port has an
output register after its replica, loaded under the consumer's
`ld_*` enable. The vector unit then inserts a stage **R** between S0
and S1 (the slot whose reads are in flight; R and S1 stall together,
the output registers load only when S1 takes R's slot), a
`vrgather.vv` vs2 read waits one extra S1 cycle, and the MEM
sequencer spends a `VLS_RW` cycle between an element's VRF read and
its access. Element results and the write-combining rules are
unchanged (the old-vd currency flag is also cleared by writes while
the slot is in R).

**VRF** (`slop_vregfile.sv`): 32 x 512 bits stored as 256
64-bit words (`{reg, word}` addressing). Three identical 1R1W
256x64 RAM replicas with byte-write enables and *synchronous*
read (address sampled when `re` is high, output held while
low), one per read port: A (vs2 / index), B (vs1), C (old vd
/ store data); every write goes to all three. Each replica
maps to one SDP BRAM (or LUTRAM) on FPGA or a 1R1W
byte-masked SRAM macro on ASIC. A replica never sees a read
of the word written in the same cycle (SRAM macros leave it
undefined): a read that collides with a full-word write is
served from the write data (one-cycle write-first bypass), and
a read that would collide with a partial write is illegal
(asserted in simulation). The vector unit's S3 write combining
makes almost every element write full-word, and S0/gather
retry a read that would hit a partial write one cycle later
(see docs/SOC_AREA.md). v0 is mirrored in a 512-bit shadow register so any
element's mask bit is available without a read port. The
port mux gives the MEM vector load/store sequencer the ports
while a vector memory op is in MEM, the vector unit
otherwise (they never overlap).

**Vector unit pipeline** (`slop_vec.sv`), one element
per cycle in steady state:

| Stage | Work |
|---|---|
| S0 | slot sequencer over `[vstart, vl)` (plus a seed and a final-write slot for reductions, one word per slot for `vmv<nr>r`); issues the three word reads, samples `v0[i]`; slide/gather-by-scalar source indices are computed here |
| S1 | extracts each operand element from its word (byte shift + width mask), and extends, swaps and inverts it for the adder and the shifter of S2; `vrgather.vv`/`vrgatherei16` spend a second S1 cycle turning the vs1 element into a vs2 read |
| S2 | single-cycle integer ALU, compares/mask bits, fixed-point rounding (`vxrm`) and whether the result fits (`vxsat`), reduction/iota/compress/cpop/first accumulators; or a multi-cycle sub-unit (below); mask-destination ops accumulate 64 bits in a word register seeded from the old vd word |
| S3 | write-back register: puts in the largest or smallest value if the result did not fit, places the element in its word with byte enables (or writes a whole word) |

What an operation does in these stages is decoded once, when it starts (`int_ctl`,
`vec_class`, `fp_step_of`).

Multi-cycle elements hold S2 and back-pressure S1/S0:
radix-2 restoring divider (prep, SEW iterations, sign/special
cases), and FP elements as one or more FP sub-steps
(widening forms: convert vs2, convert vs1, operate;
`vfwred*`: convert, fold). Each sub-step is one operation on
the core's scalar `slop_fpu` (the vector unit drives its
ports while busy: no scalar FP op can be in EX then, so
sharing costs a 2:1 operand mux instead of a second FPU), or
for `vfrec7`/`vfrsqrt7` a two-cycle estimate in the vector
unit (`unpack`, register, `fp_est_fin`). Every sub-step result
is registered before use, so the FP datapath never chains
into the vector write-back. A sub-step takes the scalar
latency of that operation plus one cycle (e.g. `vfdiv.vv`/`vfsqrt.v` 18 (e32) /
33 (e64), `vfwmacc` 16, estimates 3); inactive (masked-off)
elements skip the FPU. Simulation asserts each sub-step result
against `fp_eval`/`fp_estimate` on the issued operands.

Streaming (#112): `vfadd`, `vfsub`, `vfrsub`, `vfmul` and the
single-width `vfmacc` family do not hold S2. All elements of an
instruction run the same operation, so they follow each other
through the FPU's stage registers, one per cycle (`fpu_strm_o`),
and come out in order after the scalar latency (`fpu_sdone_i`) into the register that the
sub-steps use as well.
A small queue (`sf_q`) keeps their write addresses, and `done`
waits until it is empty. Integer multiplies (all widths,
widening, MAC, `vsmul`) stream the same way through the core's
`slop_mul_pipe`: MEM and WB have drained by then, so its stages are
free; their addend waits in `sa_q`. Compares, min/max, conversions, divide,
square root, widening forms and reductions still take sub-steps.

Read-ahead safety: S0 reads up to three elements ahead of
the write in S3 (four with the `SRAM_OREG` stage R). For every source/destination overlap RVV
allows (identical groups, widening into the high half,
narrowing or mask results into the low part) destination
element j only overwrites source elements <= j, which have
already been read, so in-order processing is exact; the
randomized TB exercises each allowed overlap. Prestart,
tail and masked-off elements are never written (agnostic =
undisturbed).

**Core integration** (`slop_core.sv`): a vector
arithmetic op holds EX (IF/ID frozen, bubbles into EX/MEM)
from the cycle it reaches EX until `done`. It *starts* only
when no older instruction can still trap (`!trap_fire`,
`!mem_exc`, `!mem_stall`) and no vector load/store is in
MEM, so its element writes are precise; its CSR side effects
(`vxsat`, `fflags`, VS/FS dirty, `vstart := 0`) commit in the
cycle it leaves EX. Interrupts are injected in ID and so are
taken at the instruction boundary after the op (latency
bound = the op's cycle count, at most 5,124 cycles for
`vdiv` e8 m8 vl=512). The MEM sequencer (`slop_vls`) steps one element group,
element or segment field at a time through the MMU/PMP/data port: RD cycle (VRF
reads for index and store data), ACC cycle (held across TLB
misses), load elements written to the VRF as they complete
(gated by `!trap_fire`); segment loads buffer one element's
fields and write them after the last field, so a fault never
leaves a partial segment. A fault sets `vstart` to the
element index (earlier elements committed); fault-only-first
trims `vl` for a fault on any element other than element 0
(only an element-0 fault traps). Whole-register loads/stores
and `vmv<nr>r.v` honor `vstart` (in elements of the encoded
EEW, resp. SEW). A CSR access or vset in EX is held for as
long as a vector load/store is in MEM (the pipeline is
frozen by `mem_stall` for all but its last cycle anyway), so
it observes that instruction's `vstart`/`vl` updates.

Packing (#111): in a consecutive access (unit-stride, whole-register,
mask and fault-only-first, no segments) all elements that share a
64-bit memory word and a 64-bit register word form one group and move
in one access, with a byte lane per active element. If memory and
register offsets differ, a word takes two accesses. A group without an active
element is passed in one cycle. In others the first elements may be
inactive: a fault is reported for the first active one (`low_o` has the
lowest bits of its address). A
group must lie in cacheable memory and pass the PMP as a whole 8-byte
word. If it does not, nothing is accessed and the rest of the
instruction goes one element at a time: device registers see each
element once at its own width, and a PMP boundary inside a word faults
on the exact element. `vls_pack_directed.S` compares every offset,
width, `vl`, `vstart` and mask with a scalar model.

Interrupt latency: a vector arithmetic op delays an
interrupt by at most its own cycle count (max 5,124 cycles,
`vdiv` e8 m8 vl=512). A vector load/store in MEM also blocks
interrupt injection while it runs: 2 cycles per active
element, element group or segment field (3 with `SRAM_OREG` when it reads the
VRF: stores and indexed accesses), 1 per skipped element or group, *nf* per
segment element for write-out, plus page-table walks on TLB
misses. Without misses the worst case is 1,537 cycles (a
segment load moving 512 fields: 2 cycles per field plus 1
write-out cycle per field, plus the final cycle; 1,793 for an
indexed one with two fields and `SRAM_OREG`); an aligned
unmasked `vle8.v` with vl=512 takes 129 from cacheable memory.

**Cycle counts** (vector unit, from `start` to `done`
inclusive; `vec_tb` prints these probes; N = elements in
`[vstart, vl)`):

| Op class | Cycles |
|---|---|
| integer ALU, compare, mask, fixed-point, shift, slide, merge, gather .vx/.vi, iota, id, compress, cpop/first | N + 4 (e.g. `vadd.vv` e8 m8 vl=512: 516; e64 m1 vl=8: 12) |
| `vrgather.vv` / `vrgatherei16` | 2N + 4 (e32 m1 vl=16: 36) |
| reductions | N + 6 (e32 m1 vl=16: 22) |
| multiply family (incl. widening, MAC, `vsmul`) | N + 7 (#112) |
| divide/remainder | (SEW+2)N + 4 (e8 vl=64: 644; e64 vl=8: 532) |
| `vfadd`, `vfsub`, `vfrsub`, `vfmul` / single-width `vfmacc` family | N + 8 / N + 10 (#112) |
| other FP | per element, the sum of its sub-steps (above) |
| `vmv<nr>r.v` | 8*nr + 4 (68 for nr=8) |
| `vmv.x.s`, `vfmv.f.s` | 4 |
| masked-off element | 1 (no sub-unit) |

The core adds no further cycles: the op occupies EX for
exactly these cycles. MEM vector loads/stores take 2 cycles
per active element, element group or field, 1 per skipped
(masked-off or below `vstart`) element or group, plus *nf* write-out cycles per
element for segment loads and 1 final cycle.
