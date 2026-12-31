# In-house core (issue #18)

Our own RV64 core, written from scratch in SystemVerilog: **RV64GC**, two instructions
per cycle, out of order, with [vectors](#with-or-without-the-vector-unit) as an option. How it works as a whole is in [OOO_DESIGN.md](OOO_DESIGN.md), and
its hard circuits are in [OOO_CIRCUITS.md](OOO_CIRCUITS.md).

This page describes the units that it is built from, in `rtl/core`: FPU, multiplier and
divider, crypto unit, vector unit, both predictors, MMU, PMP and event counters. It also
describes what is around the core: the first-level caches, the memory bus and the
second-level cache.

`rtl/core` has one more core, `slop_core.sv`. It is the
[reference core](VERIFICATION.md#the-tests-of-the-out-of-order-core) of the tests, and uses
the same units.

## Measured clock on AWS F2

| FPGA release | Issue width | Sv39 | Vector unit | Full-shell setup / hold slack | Core clock |
|---|---:|---|---|---|---:|
| [2026-12-30](evidence/f2-250mhz-release-2026-12-30/README.md) | 2 | on | off | +0.019 / +0.007 ns | 250 MHz |

The SoC used 54,229 LUTs, including 51,116 for the CPU. The whole
customer design used 106,578 LUTs. A 120 s measurement on the FPGA
gave 250,000,150.4 Hz, with host uncertainty below 7.792 ppm.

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

In these stages the instruction set and the units were built in October 2026, on an
earlier core. The results in the table are from then; those of today are in
[COMPLIANCE.md](COMPLIANCE.md). Each stage landed only with its own C++ Verilator
testbenches green and coverage reported; ACT (riscv-arch-test) and Spike tandem runs were
stage gates, not per-commit checks.

| Stage | Scope | Gate | Status |
|---|---|---|---|
| 1 | RV64I base integer | unit TBs (ALU, decoder via directed asm), directed RV64I asm, coverage report | done |
| 2 | M extension | directed M asm (incl. div/rem edges), stage-1 directed suite still green | done |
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

## EX-stage multi-cycle units (fpu-multicycle)

The FPU (`rtl/core/slop_fpu.sv`) and the divider (`slop_muldiv_mc.sv`, see
"M unit" below) need several cycles for an operation. Both have the same
handshake. "EX" in their comments is the stage of the core in which a unit
works:

| Signal | Driver | Meaning |
|---|---|---|
| `req_i` | core | level: an instruction uses this unit, and it is legal |
| `done_o` | unit | `result_o`/`flags_o` valid this cycle; may be in the first cycle (fast ops) |
| `ack_i` | core | the core takes the result in this cycle. Until then the unit keeps it |
| `kill_i` | core | the instruction was removed; dropping `req_i` also squashes |
| `late_o` | FPU | `result_o` once more, one cycle after it was taken, from registers |

- The unit samples its operands and the resolved rounding mode
  when it accepts the op (idle and `req_i`), so later changes
  of the operands or of `frm` cannot affect it.
- **The FPU runs at the head** of the window
  ([Floating point and vector](OOO_DESIGN.md#floating-point-and-vector)): an FP
  instruction starts when nothing older can fail, so it is never killed.
- **The divider is one of the [slow units](OOO_CIRCUITS.md#slow-units).** Its
  instruction may be on a wrong path, so a flush kills it.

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
known; there are no data-dependent loops. Rounding gives two numbers, and which of them is
right is known last. So both go into registers with that choice, and the head and the vector
unit read the result there one cycle later (`late_o`). On its own `slop_fpu` has 10 LUT levels
between two registers (Yosys, `make -C sim ooo-levels_fpu`): aligning takes the most, rounding
one less.

Latency (cycles in the unit, the first and the last one included):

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

`rtl/core/slop_cpu.sv` puts the core, an L1 I$ and a two-master bus arbiter
behind one memory-bus master port. The L1 D$ is inside the core
(`slop_ooo_dcache.sv`), because loads, stores and page walks reach it in
different stages. Synchronous SRAM/BRAM and DDR can sit behind the caches.

```text
 slop_cpu
 +-------------------------------------------------------------------------+
 | slop_ooo_core                                                           |
 |   fetch --ireq/irsp--> slop_icache ----+                                |
 |   loads, stores, head, page walks      +-> slop_bus_arb --> mbus master |
 |       --> slop_ooo_dcache --dbus-------+                                |
 |   FENCE.I --icache_inval--> I$                                          |
 +-------------------------------------------------------------------------+
```

### Core ports (core <-> L1)

Instruction port: `ireq_valid_o`, `ireq_ready_i`, `ireq_addr_o`
(PA of an aligned 32-bit word), `irsp_valid_i`,
`irsp_rdata_i[63:0]` (the aligned doubleword around it),
`irsp_wide_i` (both words are valid; an uncached fetch returns
only the requested one), plus `icache_inval_o` (FENCE.I pulse).
Data port: `dbus_*`, the [memory bus](#memory-bus-mbus) of the D$.

Rules of the instruction port: at most one request in flight; a request is
accepted in the cycle `valid && ready`; every accepted request
gets exactly one response, no earlier than the next cycle. The core may
change or withdraw a request that has not been accepted (e.g. a
fetch whose PC was just redirected), so the I$
must decide acceptance in the cycle itself (it accepts
whenever idle, and also in the cycle of a hit: 8 bytes of code per cycle).

What the units and caches do:

- **Event counters** (#161). `mhpmcounter3-10` count one of 25 events
  each, chosen by `mhpmevent3-10`; `hpmcounter3-10` are the user copies.
  The events are registered where they happen (`ev[]` in `slop_ooo_core.sv`,
  misses in the caches), so nothing in the pipeline waits for them and a
  count is a few cycles old when read. No overflow interrupt (Sscofpmf).
  Events 12 to 15 are the cycles in which nothing retires because the oldest
  instruction is a load, a multiply or divide, an FP or a vector instruction.
  Two loads that retire in the same cycle count as two (`ev_two_i` of
  `slop_csr.sv`), and so do stores, branches, jumps, FP and vector instructions.
- **Block timer** (#115). Two read-only custom CSRs: `0xCC0` counts clock
  cycles since reset, `0xCC1` counts traps taken (interrupts in bits
  31:0, exceptions in 63:32). Neither can be written or stopped, and the
  TM bits of `mcounteren`/`scounteren` gate them like
  `time`. A read waits until everything before it is over, and nothing
  behind it starts before it is done ([Commit](OOO_DESIGN.md#commit)). So
  two reads measure all of the code between them. `time` is no counter of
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
  is high while any older instruction is in the core, and the I$
  does not accept an uncached fetch until it is low. So a wrong path,
  or the instructions behind one that will trap, cannot reach a device
  mapped as executable. Cached fetches ignore it. A page walk for fetch
  waits in the same way before it reads a page table in uncached memory
  (#345). In the reference core it does not.
- **Atomics** (`slop_amo`). An AMO is a load and then a store of the combined
  value, and the D$ takes no store between the two. A failing SC makes no access.
  The reservation of LR and SC goes by physical address, and an eviction from
  the D$ does not end it.
- **Page-table walker** requests go
  through the D$ (coherent with PTE stores by construction;
  A/D updates are D$ stores). They share a port with the head, which has
  priority. An MMU flush/abort (SFENCE.VMA, trap, `satp` or PMP write) while a walker
  request is out drops its response, and so does a walk the MMU
  abandons itself (`walk_abandon_o`: a data-TLB miss preempting a
  fetch walk), including a read issued in the abandoning cycle (issue
  #73; `ptw_preempt*_directed.S`). The A/D update is atomic: from
  the read of a leaf PTE that needs A/D to its write-back the
  D$ takes no store (`walk_lock_o`), so an older store to
  that PTE cannot land in between and be overwritten by the
  stale PTE with A set (`ptw_ad_store_race_directed.S`,
  `ptw_svadu_race_directed.S`).
  PMP-denied PTE accesses complete without a memory access.
  Which instruction may start a walk is in
  [OOO_DESIGN.md](OOO_DESIGN.md#memory).
- **Changes of the translation context.** The next instruction can be
  at the very address that fetch was already asking for: behind an xRET or a
  `csrw satp` in the last word of a page (#231). So a fetch page fault
  counts only for the VA, privilege and ASID its walk was made for. A
  CSR write to `satp` or the PMP removes the instructions fetched behind
  it, like SFENCE, and stops a running walk, because the new root can
  come with the same ASID (`vm_fetch_directed.S`, tests 11 to 15).
- **FENCE.I** (MISC-MEM funct3=001) runs at the head, when nothing older
  is left. The D$ writes back every dirty line (`DOP_CLEAN`), then
  `icache_inval_o` empties the I$, and fetch, which was blocked meanwhile,
  starts again behind the FENCE.I. A refill in flight when the
  I$ is invalidated does not leave its line valid.
- **SFENCE.VMA** needs nothing from the caches: both are
  physically indexed and tagged, so TLB invalidation is the
  whole job, in [both levels of the TLB](#second-level-tlb).
- Misaligned accesses trap and never reach memory.
- The vector load/store sequencer issues one D$
  request per element group (see "Packing" below) or per active
  element (or segment field) and completes it only on its response.
  Vector accesses to I/O addresses go out as single
  uncached beats per element, like scalar ones.

### Physical-address build

Both cores default to `MMU=1` (Sv39). For bare-metal firmware, `MMU=0` removes
the shared 32-entry translation lookaside buffer (TLB), its 2,048-entry
[second level](#second-level-tlb) and the page-table walker at elaboration.
Instruction fetches and data accesses use physical addresses directly.
Physical memory protection (PMP), cached PMP decisions, address range checks
and the instruction and data caches remain. Linux and the virtual memory
tests require the default build. With `MMU=0`, the upstream `riscv-tests`
runner reports `rv64si-p-dirty` and `rv64si-p-icache-alias` as skipped.
Both install Sv39 page tables and run in the default suite.

In this configuration `satp` reads as zero and ignores writes. `SUM` and
`menvcfg.ADUE` stay zero. The privilege checks on `satp` and `SFENCE.VMA`,
including TVM, still apply. The TLB miss and second-level hit events
(21, 22 and 25) stay inactive.

```sh
make -C sim MMU=0 VECTOR=0 nommu   # both cores, standard and FPGA timing
make -C sim MMU=0 VECTOR=1 nommu   # also exercise vector memory protection
make -C sim MMU=0 socrtl          # run the physical-address SoC
```

The simulator adds `-nommu` to the build directory for `MMU=0`. With a custom
RTL file list, set `SLOP_MMU=0` as a Verilog define. On [F2](FPGA_F2.md),
select `--no-mmu` at synthesis. Omit the switch or use `--mmu` for Sv39.

To compare CoreMark with the same firmware, run

```sh
for m in 1 0; do
  make -C sim MMU=$m VECTOR=0 perf BENCHES=coremark VARIANTS=scalar \
    CONFIG=default MEM=soc REPEAT=2
done
```

The short scalar SoC run uses physical addresses even with the MMU present.
Both builds took 3,501,077 timed cycles for 20 iterations (5.71 CoreMark/MHz)
in each repeat, with final CRC `0x4983`. This simulation measures work per
clock. Maximum frequency needs a routed FPGA timing report.

### PMP tables of the F2 build

Linux needs few permissions but much memory. Its firmware sets seven PMP entries, and most
of the memory lies in one large region. So it pays to let an entry of the table cover more,
not to have more entries (#327). Python on the simulated F2, 8 million instructions, before
the second level of the TLB was there. These numbers and all others in this section are of
the reference core in the December 26, 2026 vector image.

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

Levels of LUTs and size of the whole reference core in the F2 build, with the old and the new
tables on main 9d8d617. The result depends a little on how dear the mapping tool counts a
wire, so here are four settings of it (`ooo_levels` uses 3,000):

| Weight of a wire | Longest path before | now | LUTs before | now |
|---:|---:|---:|---:|---:|
| 2,000 | 30 | 29 | 55,207 | 53,609 |
| 2,500 | 30 | 30 | 56,167 | 53,364 |
| 3,000 | 30 | 31 | 56,102 | 53,707 |
| 3,500 | 29 | 30 | 56,197 | 54,021 |

The longest path starts in the FPU each time and does not touch the tables. That core needs
about 2,200 LUTs less and 573 registers more (19,704). Paths through the translated data
address are 1 or 2 levels shorter (25 to 27). The longest path through the tables had 26
levels and now has 26 to 28: it is the checker's compare over the 54 address bits, which the
tool leaves as a chain because the FPU's path is longer. On its own the module has 9 levels,
like the old one. If this chain shows up after place and route, it can be written as a tree.

### Caches

| | I$ (`slop_icache`) | D$ (`slop_ooo_dcache`) |
|---|---|---|
| Geometry | 128 sets x 8 ways x 64 B = 64 KiB (#171) | 64 sets x 8 ways x 64 B = 32 KiB (#176) |
| Policy | read-only, blocking | write-back + write-allocate; hits go on behind a miss and while an old line leaves |
| Replacement | first empty way, else one that was not used lately ([below](#which-line-has-to-go)) | the same, but first the line whose tag has the same 8 bits that pick the way |
| Arrays | per way: data 1,024 x 64 b, tag 128 x 43 b | 8 RAMs of 512 x 64 b with 8 byte lanes; tags in LUT RAM |

The reference core has its own data cache, `slop_dcache`.
`slop_ooo_dcache` needs as many ways as there are words in a line.

Parameters on `slop_cpu`: `IC_SETS`, `IC_WAYS`, `DC_SETS`,
`DC_WAYS`, `LINE_BYTES` (power of two, 16..2048), and the
cacheable windows below. `slop_soc_top` passes its own
`IC_SETS/IC_WAYS/DC_SETS/DC_WAYS` (same defaults) through.

**I$.** Its arrays are
`slop_sram_sp` instances: single-port, synchronous read, per-lane
write mask, no read-during-write forwarding needed. A BRAM in NO_CHANGE
mode fits. Read latency is one cycle, or two with registered SRAM outputs
(`+define+SLOP_SRAM_OREG` sets `slop_cache_pkg::SRAM_OREG`, off by default).
Hit latency is one cycle after acceptance (two with
`SRAM_OREG`: an `S_RD` wait state before the lookup); a miss adds a
line refill (one burst) and a one-cycle replay.
The cache writes the replacement tag while requesting the line and
clears the way's valid bit at the same time. Replay reads the completed
line and sets the valid bit unless a fence interrupted the fill. This
keeps the bus response off the tag and validity write enables without
adding a cycle.
Uncached responses are registered in the cache (one extra
cycle), so no bus input reaches the core combinationally: the
core sees only cache state and SRAM outputs.

**D$.** [OOO_CIRCUITS.md](OOO_CIRCUITS.md#data-cache) explains how it works. It is write-back,
because every store would otherwise be a bus transaction. The costs are a register for an old
line that was written to, and a walk over all sets on
FENCE.I, which looks at all ways of a set at once and writes back each
dirty line; Linux issues FENCE.I when it maps new executable
pages.

### Larger caches at the same clock

**The D$ grows by ways, not by sets.** 64 sets of 64 bytes are one 4 KiB page,
so the arrays can be read before the address is translated. Eight ways mean
eight tags to compare and eight words to choose from in the same cycle.

**The I$ has ways of 8 KiB** (#171). Fetch translates first: its
[table of pages](OOO_DESIGN.md#front-end) gives the physical address, and only that goes to
the I$. In the reference core it is the same. So bit 12, which the page table can change, is
right when it picks the set. A line has one place, whatever virtual addresses lead to it, and
a new translation needs nothing from the I$. Sixteen ways would also make 64 KiB, but with
one LUT level more.

In the I$ **nothing waits for the number of the way** (#176). Each way's word passes only if
its own compare says so, and an OR joins them. Before, the compares were
first turned into a way number, which then steered a selector.

The I$ alone between registers, F2 build (Yosys; place and route was not run). At the time of
#176 it had 64 sets, and a register for each valid bit:

| Ways, size | Before: levels, LUTs + as RAM | Now | Block RAMs of 18 Kb |
|---|---:|---:|---:|
| 2, 8 KiB | 6, 495 + 88 | 6, 433 + 90 | 4 |
| 4, 16 KiB | 7, 866 + 176 | 7, 803 + 180 | 8 |
| 8, 32 KiB | 7, 1,687 + 352 | **7, 1,500 + 360** | 16 |

**The valid bits are rows of a LUT RAM**, one for each set. FENCE.I has to clear all of them in
one cycle, which a RAM cannot do. So one register for each set says whether its row counts.
FENCE.I clears these registers, and the next line that comes into the set writes its row anew.
So a larger I$ does not make FENCE.I slower: its time is the walk over the D$.
Counted with `scripts/ooo_levels.cpp` and `-DSLOP_FPGA_TIMING`:

| Sets x ways, size | Valid bits | Levels | LUTs + as RAM | Registers | Block RAMs of 18 Kb |
|---|---|---:|---:|---:|---:|
| 64 x 8, 32 KiB, as before #171 | registers | 6 | 1,751 + 360 | 1,016 | 16 |
| 128 x 8, 64 KiB | registers | 6 | 3,184 + 704 | 1,520 | 32 |
| 64 x 16, 64 KiB | rows | 7 | 2,164 + 736 | 929 | 32 |
| **128 x 8, 64 KiB** | **rows** | **6** | **944 + 720** | **624** | **32** |

Fetch with the I$ behind it has 8 levels, and 5 into the address pins of the block RAMs, both
as before.

The D$ picks the way by 8 bits of the tag instead
([OOO_CIRCUITS.md](OOO_CIRCUITS.md#data-cache)).

### Which line has to go

A miss takes the first empty way of the set. If there is none, it takes the
first one whose *used* bit is 0. Every hit sets the bit of its line. A miss
that finds all bits of the set at 1 clears them and takes way 0. So a line
that was used since the last clearing stays. In the D$ a line with the same 8 tag bits
that pick the way goes before all others.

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

### Cacheability (PMA)

A PA is cacheable iff `cache_en_i` (a strap; 0 makes every
access uncached) and it lies in `[C0_BASE, C0_BASE+C0_SIZE)` or
`[C1_BASE, C1_BASE+C1_SIZE)` (size 0 disables a window).
Defaults: C0 = `0x8000_0000..0xFFFF_FFFF`, C1 off, so the
`soc_tb`/DT boot ROM (`0x1000`), CLINT, PLIC and UART are I/O.

**Make a window exactly as large as the memory behind it.** The core
reads cacheable addresses on a guess: it fetches behind a wrongly
predicted branch, jump or return, and the loads there ask memory, too (`LINES_EARLY = 1`
in `slop_ooo_pkg.sv`). Such a read outside the memory would be reported as a bus
error although the program did nothing wrong (#276). The windows of our builds, all from
`0x8000_0000`:

| Build | Memory | Cacheable |
|---|---|---|
| F2 (`cl_slop.sv`) | 80 GiB: DDR4 and HBM | the same, `RAM_SIZE` of `slop_fpga_top` |
| `fpga_top_tb*`, `fpga_ocl_tb` | 128 MiB (`_f2`: 80 GiB) | the same, `RAM_SIZE` |
| `soc_rtl_tb*`, `oops_soc_rtl_tb*`, `soc_tb` | 128 MiB | the same, `SOC_RAM` in `sim/Makefile` |
| `core_tb` | every address, made on first use | 2 GiB |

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

One master port. Request channel (valid/ready; the master never withdraws a
presented beat): `req_addr`, `req_write`, `req_len` (beats-1),
`req_wdata`, `req_be`, `req_last`, `req_inst` (instruction
fetch, like AXI `ARPROT[2]`). A read is one request beat
answered by `len+1` response beats; a write is `len+1` request
beats (each with its own address). A written single beat is
answered by one response beat, a written line not at all: it is
over for the master when its last beat is taken (#178).
Response channel: `rsp_valid` (no ready — the master is
always waiting), `rsp_rdata`, `rsp_last`. Line transfers are
`LINE_BYTES/8` incrementing 64-bit beats from the line base.

Up to 4 line reads may wait for their answers, which come in the order of the
requests; a slave may take fewer at a time. `slop_bus_arb` keeps a queue of who asked,
the I$ or the D$. Written lines may go beside them. A single beat is alone: it is
offered only when no answer is owed, and nothing else before its own answer, so
devices are accessed in order. Memory performs requests in the order in which it
takes them. So a read behind a written line gets the new data; one that was taken before
it may get old or new words. Only the I$ can meet that, and FENCE.I drops what it
is reading. Each cache asks for one line at a time today.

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
without a read-enable. `rst_ni` reaches the SoC through a two-flop
reset synchronizer in `slop_soc_top` (asynchronous assert,
release two rising edges after `rst_ni` rises). For FPGA builds
`rtl/fpga/slop_fpga_top.sv` wraps the SoC and serves the external
memory bus from an AXI4 master (`slop_mbus_axi4`: single beats as
narrow 8-byte transfers, line bursts as INCR bursts of 64- to 512-bit
beats); see `docs/FPGA_F2.md` (F1).

The bridge takes the next request while a written line is on its way to DDR4 (#178).
Up to 4 writes may be open there. AXI keeps the order of
writes among themselves, but not that of a write and a read, so a read of a line
whose write is open waits until DDR4 has answered it. A single uncached beat waits for
all writes before it, and a written one is answered only when it is there.
Up to 4 line reads may be open there, too. Their answers come in the order of the
requests, without a gap between two lines. A line may be written meanwhile, too.
`idle_o` of the bridge, which a SoC reset waits for, comes when no read and no write is
open: only then may the host read the memory.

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
| Hit, uncontended | first beat 5 + `DATA_LAT` cycles after the request (7 for 1 MiB), then a beat per cycle |
| Miss, uncontended | request to memory after 5 cycles. A dirty victim leaves after the answer |
| Uncached access | uses a cached line if there is one, never brings one in |

The cache reads the tags of a set first, then reads the matching way a
whole line at once. With `DATA_LAT` of three or four, the first stage
registers the command, address, byte enables and write data before the
UltraRAM chain. Reads and writes enter in order, one per cycle. The
remaining stages return the line and hold it until the next read completes.
For the three-cycle array, `slop_l2_ram` keeps the net between the UltraRAM
read and its final 512-bit register. This separates the memory cascade from
the logic that picks the first 64-bit word. The 4 MiB cache still returns
that word in eight cycles on an uncontended hit. Two-cycle arrays use a
direct input.
After `rst_ni` a counter clears the tags one set per cycle before the cache
accepts requests.

**Overlapping reads (#178).** Up to four line reads can miss in different
sets and wait for memory together when the victim ways are clean or empty.
Each miss reserves its tag and way before asking memory. A four-entry FIFO
holds the set and way of each outstanding read. The bridge returns the lines
in order. Each demand beat goes straight to the L1 and into a shared line buffer.
On the cycle after the last beat, that buffer issues the data array write,
even if the next answer has already started.

The next tag lookup can run while those reads are pending. A read hit on
a different set can read the data array and hold its result until the older
answers have passed. This also works for a single uncached beat in the L2
unit test. In the SoC the [bus arbiter](#memory-bus-mbus) offers such a
beat only when no answer is owed. Another access to a reserved set waits
through the fill, so it cannot read stale data or fetch the same line twice.
Writes, dirty replacements and uncached read misses wait for pending reads.
The data array still has one port. A fill has priority over a read.

**Optional next-line prefetch (#178).** The default is off. Defining
`SLOP_L2_PREFETCH` in a build of `slop_fpga_top` with an L2 enables the
experiment. A demand read of a whole line that misses, or first uses a
prefetched line, suggests reading the following 64 bytes. The entire new
line must lie in RAM and in the same 4 KiB page. Single-beat requests and
writes never start a stream.

Only an idle cache starts the tag lookup. A demand arriving through the
decision cycle takes priority. A hit, a full queue, a reserved set, a dirty
victim or a flush cancels the hint. Once the read is offered, it stays on
the bus until accepted. Its data follows the normal fill path, with no
reply to L1. A demand for that line waits for installation and hits.

`prefetched_o` counts reads accepted by memory. `used_o` counts the first
demand line read of each prefetched line. `late_o` counts the subset that
had to wait for that line to finish filling. An unrelated fill of the same
set can add a delay without counting as a late prefetch. The usual hit and
miss counters count demand accesses only.

`flush_i` drains the reads, writes dirty lines back and empties the cache.
`flushed_o` means the cache is empty. The bridge may still have writes in
flight, so `slop_fpga_top` waits for both `flushed_o` and the bridge's
`idle_o` before releasing memory to the host on a SoC reset.
`en_i = 0` does the same and then lets the bus pass straight through.
`fence.i` only writes back the L1 and does not reach this cache: the
instruction cache reads through it too, so code is always up to date.

Measured before overlapping reads, on the simulated F2 with the reference core, 1 MiB and 8 ways, in cycles. So the
numbers here are not those of the out-of-order core. The memory answers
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
with 32. These figures for the cache alone with the F2's 80 GiB window
predate overlapping reads.

| Size | LUTs | Registers | Block RAMs (18 Kbit) | UltraRAMs |
|---|---:|---:|---:|---:|
| 1 MiB, 8 ways | 2,433 | 1,540 | 25 | 29 |
| 2 MiB, 8 ways | 3,785 | 2,045 | 50 | 57 |
| 4 MiB, 8 ways | 5,665 | 2,034 | 82 | 114 |
| 8 MiB, 16 ways | 12,876 | 2,721 | 164 | 228 |

Mapping both versions of the 1 MiB cache again with Yosys 0.69
(`synth_xilinx -family xcup -uram -flatten -noiopad -noclkbuf`), the
four-entry queue and fill path bring the total from 2,465 to 3,119 LUTs
and from 1,542 to 2,134 registers. Both use 25 block RAMs of 18 Kbit and
29 UltraRAMs. These are synthesis counts. The board clock was not measured.

Tests: `make -C sim l2cache` (random traffic against a memory and a model
that knows which lines are cached, so every transaction, victim and
counter is checked) and `make -C sim fpgatop-l2` (the SoC tests with the
cache on, and `slop-host-sim`: `slop_host` with a disk larger than the cache
that is written, saved after the power-off, compared and booted again).

**Further work.**

- A separate write-back buffer could allow a dirty victim to leave
  while later requests proceed. A read of the evicted line would have
  to wait for that write-back.
- *The arrays already fit.* A line needs one access to the data array and
  eight cycles on the bus, so the array is free seven cycles of eight. An
  UltraRAM has a second port that fills can use.
- *More cores and devices that write memory* (#60) become further masters
  in front of this cache. Whatever goes through it sees the same data;
  keeping the L1 caches coherent is a separate matter. The host's DMA goes
  around it, which is why the host may only touch memory after a flush.

### Test harness

`core_tb`, `core_tb_ooo` and `soc_tb` instantiate `slop_cpu` and model the
bus slave (`tb/cpp/mbus_model.h`) with seeded random latency,
inter-beat gaps and request backpressure (`--mem-lat A:B`,
`--mem-gap N`, `--mem-ready PCT`, `--mem-seed S`), with fewer than 4 line reads
at a time (`--mem-open N`), and can turn the caches off (`--no-cache`). It stops at a request
that breaks the rules above. `core_tb` observes the stores of the
core (`dbg_st_*`) for the exit/HTIF protocol,
because `tohost` is cacheable and may never be written back.
`make core-test` runs every directed test on the reference core with caches
on and random latency, and again uncached.

The reset PC is `boot_pc_i` (`0` for
the directed binaries, the ELF entry in HTIF mode). Keep it stable through the first
PC update after reset on the reference core. `trap_o`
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
and only they answer the core. So all checks at each use (address space,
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
| 1 | compare the 4 KiB tags and address spaces while reading the 2 MiB set |
| 2 | **a 4 KiB hit fills one of the 32 entries**. In parallel, compare the 2 MiB set and read the 64 KiB set |
| 3 | a 2 MiB hit fills an entry while the 64 KiB set is compared |
| 4 | a 64 KiB hit fills an entry. A miss starts the walk |

So a page of 4 KiB costs 3 cycles, one of 2 MiB 4 and one of 64 KiB 5. With
`FPGA_TIMING` it is one more, as after a walk. A page that is not here is found out in
4 cycles, before its walk. Each way registers its tag and address-space comparisons
alongside the page data. The next cycle checks validity, size, the global bit and the
dirty bit before choosing a way. This keeps both wide comparisons off the write
enables of the 32 entries.

**What goes in** is what a walk has found, in the cycle in which it fills one of the 32
entries. A walk that ends in a fault puts in nothing. A store that finds a page
without D drops it and walks: the walker sets the bit in memory and the page comes back
with it. So no D is ever set here that is not in memory.

**Not while a data access uses its translation.** The access may be on its way, and a page
that comes in could throw out just the entry it uses. A walk has no data port then, but a
lookup needs none. So a page for fetch that is found just then does not come in, and fetch
asks again.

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

**Cost** in the F2 build, Yosys: 436 LUTs, 508 registers and the 12 block RAMs, and no level
more in the longest path. Real programs gain
[3 to 12%](PERFORMANCE.md#sizes-for-real-programs). Both were measured with the reference core.

**Seeing it work.** Event 25 counts misses of the 32 entries that were found here; events 21
and 22 count all misses. In simulation `tlb2_hit` is a counter of
[the measurement](PERFORMANCE.md#event-counters), with the reference core also `walk` and
`walk_read`.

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

**Tables.** Four tables of 8,192 entries in block RAM (#171). The last 6 directions
pick the entry in table 0, the last 17 the one in table 1, the last 47 and the last 130
those in tables 2 and 3, always mixed with the address. An entry has 10 tag bits (is it
for this branch and this history?), a 3-bit counter for the direction, the direction of
the branch before (`after`) and a bit that says whether its last guess was right
(`useful`). The table with the longest history that knows the branch wins. If no entry
knows it, a [counter](#counters-for-large-programs) guesses. Tagged tables
with several history lengths are the idea of TAGE (Seznec and Michaud, "A case for
(partially) tagged geometric history length branch prediction", 2006).

**Looked up early.** Fetch needs the guess in the cycle in which it has the
branch, but a block RAM answers one cycle later and the tag compare takes
another one. So the lookup starts two branches ahead (ahead
pipelining: Seznec and Fraboulet, "Effective ahead pipelining of instruction
block address generation", 2003). Say branches A, B and C follow each other:

| When | What happens for C |
|---|---|
| The code in front of A starts | its address and the history before A pick C's entries, the block RAM reads |
| Fetch has handed on A; the code from A to B starts | its address and the history up to A must match the entries' tags. The result is stored for both directions B can have |
| Fetch has C | the direction of B picks the result |

So the next address waits for a small LUT RAM and two LUTs, not for a table.

**Learning.** When a branch commits, nothing can throw it away any more.
Then the entry that knew it moves its counter. If the guess was wrong, the next
table with a longer history gets a new entry, in place of one that was not
useful. If all of theirs were useful, they are no longer protected the next time.

**History after a wrong guess.** Branches are numbered, and everything
that was looked up is stored by number. A wrong guess, a trap, xRET, FENCE.I
or any other restart of fetch takes the numbers back to the instructions that
stay. In the next cycle the history comes back from a small RAM that holds it by
number, and the block RAM reads again what the wrong path had pushed out. The 47 and
the 130 directions are kept folded into 13 bits each, and the last 32 into 10 for the
tags, one step per branch (`fi`, `ft`).

A wrong history would show in no result, only in more wrong guesses. So
every simulation compares it with the directions themselves in every cycle.

**What it brought** on an earlier core (#180, December 2026; `soc` memory, before and after):

| | Cycles before | Cycles after | Wrong guesses before | after | Model |
|---|---:|---:|---:|---:|---:|
| CoreMark, 20 iterations | 5,312,743 | 5,095,855 | 83,222 | 9,115 | 9,106 |
| Dhrystone, 2,000 runs | 978,220 | 954,253 | 6,009 | 17 | 17 |
| `sort` | 632,051 | 621,519 | 42,519 | 37,545 | 37,497 |
| `tree` | 854,267 | 855,193 | 8,031 | 8,494 | 8,495 |
| `interp` | 1,643,747 | 1,639,201 | 4,424 | 2,150 | 2,150 |
| `lz` | 342,677 | 340,287 | 5,903 | 4,596 | 4,634 |
| `hash` | 95,314 | 94,113 | 1,946 | 1,469 | 1,465 |

`tree` got 0.1% slower: its branches depend on random data, and the counters
guess those a little better. The model
([`tools/core-model/bpred.h`](../tools/core-model/bpred.h)) is the same
predictor in C++. `make -C sim bpred` compares it with the RTL in every cycle.

**Why these histories.** Wrong guesses per 1,000 instructions in the core model, for one piece
each of the five [real programs](CORE_MODEL.md#real-programs) and for CoreMark:

| | Real programs, mean | CoreMark |
|---|---:|---:|
| 2 tables of 8,192 entries, 11 and 64 directions | 5.52 | 1.69 |
| 2 tables of 16,384 | 5.19 | 1.97 |
| 4 tables of 4,096, 6 to 130 directions | 5.43 | 1.60 |
| **4 tables of 8,192** | 4.98 | 1.08 |

So more than half of what real programs gain comes from the entries, the rest from the
histories. How far the longest one reaches hardly matters to them: 4.96 to 4.99 with 64 to 200
directions. For CoreMark it does matter, and not evenly: 1.03 to 1.12 with 80 to 90 and with 128
to 170 directions, but 1.25 to 1.80 with those in between, below and above. So a part of
CoreMark's gain belongs to CoreMark alone.

**A weakness.** Two directions cancel in a folded history if a multiple of 13 branches lies
between them. Then different places in a program can look the same, and the tags do not tell
them apart, because they cover only the last 32 directions.

Tests: `bpred_tb.cpp` (full and small predictor configurations), `bpred_directed.S`
(branches with traps, interrupts, FENCE.I and faults between them; it counts the wrong
guesses), `bpred_long_directed.S` (loops of 10, 40 and 100 rounds, of which each needs a table
with a longer history to guess its last round) and `bpred_irq_directed.S` (an interrupt at
every place in a run of branches).

### Counters for large programs

A large program has many more branches than the tables have entries. For those there are
32,768 two-bit counters in block RAM (#328, #171), 8,192 rows of four. They are looked up
early, like the tables. So the address of the branch cannot pick them, because nobody
knows it yet. The way that leads to the branch does. If A, B and C follow each other:

- the address where the code in front of A starts picks the row for C;
- the directions of A and B pick one of its four counters.

A branch has a counter for each way that leads to it. So it takes more of them than if
its address picked one.

A counter counts from 0 to 3, up if the branch is taken and down if not. 0 guesses not
taken and 3 taken. In the middle, where all of them start, it does not know yet. Then
one of 64 counters guesses that the address of the branch picks (`pc[6:1]`). The reference
core also uses these counters if branches follow so closely that the lookup is still running.

A counter learns if the tables have no entry for its branch. By then up to 16 other
branches may have changed the row, so it is read once more, from a second copy of the
block RAM, and written in the next cycle.

Wrong guesses per 1,000 instructions of [real programs](CORE_MODEL.md#real-programs), all
from the core model:

| | Boot | gcc | Python | gzip | SSH | Mean |
|---|---:|---:|---:|---:|---:|---:|
| Tables of 2,048, only the 64 counters | 5.72 | 18.3 | 7.16 | 9.64 | 7.71 | 9.71 |
| and 8,192 counters (#328) | 3.68 | 10.0 | 4.47 | 8.92 | 4.74 | 6.37 |
| Tables of 8,192 and 32,768 counters (#171) | 3.05 | 7.38 | 3.72 | 8.76 | 3.57 | 5.30 |
| **four tables of 8,192 (#171)** | 2.75 | 6.59 | 3.15 | 8.44 | 3.16 | **4.82** |
| Tables of 2,048 and 4,096 counters picked by the address, if block RAM could answer at once | 3.62 | 9.51 | 4.30 | 9.05 | 4.61 | 6.22 |

In the model the first step (#328) makes them 3.2% faster, gcc 7.9% (preset `design` with the
[chosen sizes](PERFORMANCE.md) of all caches and tables). The small programs have few
different branches and gain little. In the RTL (`make -C sim perf MEM=soc`, scalar):

| | Cycles before #328 | 8,192 counters | Tables and counters four times as large (#171) | Four tables (#171) | |
|---|---:|---:|---:|---:|---:|
| CoreMark, 20 iterations | 3,582,591 | 3,558,518 | 3,548,317 | 3,502,505 | -1.3% |
| Dhrystone, 2,000 runs | 612,468 | 612,454 | 612,459 | 612,566 | 0.0% |
| `sort` | 754,489 | 763,763 | 763,281 | 765,738 | +0.3% |
| `tree` | 813,769 | 811,951 | 806,422 | 766,486 | -5.0% |
| `interp` | 772,965 | 766,337 | 766,821 | 762,876 | -0.5% |
| `lz` | 355,108 | 351,957 | 337,515 | 311,921 | -7.6% |
| `hash` | 83,240 | 82,883 | 81,368 | 82,176 | +1.0% |

The last column is the last step alone. `sort`, whose branches depend on random data,
lost 1.2% with the first one.

### With 16 branches in any order

The [front end](OOO_DESIGN.md#front-end) uses `slop_bpred` and the
[jump predictor](#jump-predictor) with `ANY_ORDER = 1` (#295). Up to
16 branches and `jalr` are on their way (`BRANCHES`), and a wrong guess can
come to light while older ones are still open. (`ANY_ORDER = 0` is for the reference
core, where they turn out wrong one after the other.)

- **Numbers.** Fetch gives each branch and `jalr` a number from 0 to 15,
  at most one per cycle, because rename also takes only one. In the core model that
  costs nothing. While all 16 are in use, fetch waits.
- **A branch can wait one cycle after a redirect.** Replaying the old path uses the
  table read port. If fetch finds a branch in that cycle, two blocks need a lookup in
  the next cycle. The older one uses its saved start address while the predictor saves
  the newer address. A second branch that arrives then waits one cycle for the result.
  Both the first fetch stage and the decoder use this rule. Other instructions can go on.
- **An indirect jump waits for its table.** The guess is there in the third cycle
  of a block. A jump that comes sooner waits these one or two cycles, for a wrong
  guess costs many more.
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
  callers are lost.
- **Direct calls** (`jal` that writes `ra` or `t0`) have no number, but they push,
  too. A trap can throw away some that no row knows about. So the core reports those that
  commit (`calls_i`), and after a trap the return stack is the one behind the last
  instruction that has committed.
- **Learning** happens when an instruction commits, one per cycle: `commit_i`,
  and `commit_wrong_i` if the guess was wrong.

| By Yosys, `make -C sim ooo-levels` | Levels | LUTs, with those used as RAM | Registers | Block RAMs of 18 Kb |
|---|---:|---:|---:|---:|
| `slop_bpred` | 6 | 608 | 257 | 40 |
| `slop_jpred` | 6 | 565 | 250 | 6 |

So the predictors stay within the 8 levels of the design. The front end gives them 16 more
marks, for jumps that have no number.

Tests: `make -C sim bpred_16 jpred_16` compares each predictor with its C++ model, on
random branches, wrong guesses inside wrong guesses and traps (`ooo_window.h` plays the
core behind fetch). In the model of the return stack
([`returns.h`](../tools/core-model/returns.h)) every instruction keeps a copy of the whole
stack, so going back is exact there; `jpred_16` also runs every wrong path of up to eight
calls and returns, and a ring that is full. The front end around them has a
[testbench of its own](OOO_CIRCUITS.md#front-end).

## Jump predictor

`slop_jpred.sv` (#182) guesses where an indirect jump goes, that is a `jalr`:
its target is in a register, and fetch needs it long before the jump has read that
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
straight line, so the start of a block names the jump at its end before fetch has
got there. The path is made of the starts of the last 16 blocks: 8 bits of
each, one bit further left with every block, 16 bits in all (path history:
Nair, "Dynamic path-based branch correlation", 1995; for indirect jumps:
Chang, Hao and Patt, "Target prediction for indirect jumps", 1997).

**Tables.** Three tables of 512 entries in block RAM, each entry with an 8-bit
tag, 38 bits of the target (all that Sv39 needs) and 6 bits that say
[whose it is](#whose-guesses-count). The block picks the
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

So the next address waits for a register, not for a table. When the jump runs, its
whole 64-bit target is compared. A wrong guess costs
[9 cycles](OOO_DESIGN.md#pipeline), and the jump is learned when it commits.

**Going back.** The path, the number of indirect jumps and the newest entry of the return
stack are kept for each branch and jump on its way
([above](#with-16-branches-in-any-order), which also explains the return stack). What the
tables said is stored by jump number until the jump commits.

**A target is only a hint.** Whatever a table or the stack holds, no result
depends on it:

- Fetch translates and PMP-checks a guessed address like any other, with the
  page tables, privilege and PMP of that moment. The tables store no
  permission. A fault counts only if the instruction becomes the oldest one.
- A device is never read on a guess: an uncached fetch waits until all older
  instructions are certain (#131).
- So FENCE.I, SFENCE.VMA and writes to the PMP do not empty the tables or the
  stack. An old target can then name a page that is gone, or a
  device; the rules above cover both (`spec_fetch_io_directed.S`, case 8).
  The tables hold addresses, no instructions, so changed code cannot make
  them wrong.

### Whose guesses count

Until a jump has been compared, the core runs the instructions at the guessed address. They
change no result, but [what they read](OOO_DESIGN.md#rules) can decide which lines come into
the I$, and another program can measure that. So nobody may choose this address for somebody
else, which is how Spectre variant 2 begins (#400):

- **Tables.** An entry counts only for the privilege level that made it, and only until
  `satp` is written. It holds the level and the number of writes to `satp` before it, modulo
  16. These 6 bits are compared together with the tag.
- **Return stack.** Each level has 8 entries of its own and keeps its place in them. A write
  to `satp` empties all of them. If the stack is empty, a return is not guessed.
- **Path.** It begins again when the level changes. Otherwise user mode could choose which of
  the kernel's own targets the kernel gets.

| What happens | Tables | Return stack |
|---|---|---|
| User mode calls the kernel or the firmware, and comes back | everyone finds their own entries | the same. A call of the last few cycles before the trap may be lost |
| The kernel changes to another process: it writes `satp` | nobody has any | empty |
| SFENCE.VMA, FENCE.I | stay | stays |

SFENCE.VMA changes which page lies at an address. The addresses are still those that the same
level in the same address space went to.

Block RAM cannot be emptied at once. So every 16th write to `satp`, when the numbers begin
again, clears all rows, one per cycle, and so does a reset. For these 512 cycles the tables
say nothing and learn nothing. An unknown jump lets fetch go on with the code behind it.

**What is still shared:**

- Programs in one address space at the same level, for instance threads, and all of M-mode.
- The rows of the tables. An entry does not count for another level, but it can take the
  place of one. A program can time its own jumps and find out that this has happened, so
  something about the jumps of the kernel. After a write to `satp` there is nothing left to
  find. Code with secrets must not jump to addresses that depend on them; that was already so
  because of the caches.
- The direction predictor. A program can make the kernel guess the other side of one of the
  kernel's own branches, but not another address. Software has to protect such places, for
  instance with `csrr` of `cycle` ([rules](OOO_DESIGN.md#rules)).
- The [table of targets](OOO_DESIGN.md#front-end) in front of the I$. It says where direct
  jumps and branches lead. The bytes themselves say that, too, and are compared before an
  instruction leaves fetch. So a wrong entry can bring a line into the I$ that the kernel may
  execute, but nothing there runs.

**What it brought** on an earlier core (#182, December 2026; `soc` memory, before and
after; wrong are the returns and other indirect jumps that were guessed wrong or not at all):

| | Cycles before | Cycles after | Wrong before | after |
|---|---:|---:|---:|---:|
| CoreMark, 20 iterations | 5,095,855 | 5,082,976 | 6,488 | 40 |
| Dhrystone, 2,000 runs | 954,253 | 954,253 | 0 | 0 |
| `sort` | 621,519 | 621,435 | 42 | 0 |
| `tree` | 855,193 | 855,193 | 0 | 0 |
| `interp` | 1,639,201 | 1,366,127 | 107,683 | 59 |
| `lz` | 340,287 | 340,285 | 0 | 0 |
| `hash` | 94,113 | 94,122 | 0 | 0 |

The interpreter got 1.20x as fast; the others hardly use such jumps.
[`CORE_MODEL.md`](CORE_MODEL.md#branch-predictors) says what other sizes
bring. The model ([`tools/core-model/jpred.h`](../tools/core-model/jpred.h))
is the same predictor in C++. `make -C sim jpred` compares it with the RTL in
every cycle.

**Size.** Three block RAMs, and the LUTs and registers
[above](#with-16-branches-in-any-order).

Tests: `jpred_tb.cpp`; `return_stack_directed.S` (calls 8 deep without one
wrong guess, deeper calls, functions left without a return) and
`jpred_directed.S` (an interpreter and a switch), both with traps, interrupts
and FENCE.I in between; `spec_fetch_io_directed.S`. `make -C sim core-xinit`
starts the tables with random entries. In `jump_level_directed.S` one level or address space
trains a jump or a return, and another one runs into the same guess: 12 pairs, and
`core_tb` counts the bus reads at the trained address, which must be 0. Without the rules
above the core fetches and runs the code there in all 12, on the same address bits and path.
A [proof](VERIFICATION.md#formal-proofs) covers every order of events in the unit, with small tables.

## Crypto, byte lookup and bit counting: `slop_crypto_pipe`

`rtl/core/slop_crypto_pipe.sv` (#207) has AES, SHA, carry-less multiply, `xperm` and bit
counting; the short bit-manipulation instructions are in the
[ALUs](OOO_CIRCUITS.md#registers-alus-and-branches). It is one of the
[slow units](OOO_CIRCUITS.md#slow-units), and works like the multiplier below: a
new instruction can start every cycle, a user of its result starts 4 cycles after it,
and none takes longer for some operands than for others.

- **Changing a stage.** `bop_pipe` and `bop_wb` in `slop_bext_pkg.sv` say
  which instructions the unit does and which of them are ready one cycle later, at
  `hi_o`: AES (`slop_aes`) and the carry-less multiply (`slop_clmul`). The
  slow units follow the second one. Which instructions go there is decided once more
  in `slop_ooo_decode.sv` (`slow`). With `LATE = 1`, as here, the others wait one cycle,
  so all are ready in the same one.
- **AES S-box.** `slop_aes` has two versions, chosen by `FPGA_TIMING`.
  The default simulation computes the S-box. The FPGA
  looks it up in block RAM (#208): four 18 Kb blocks, each for two bytes
  per cycle. A block samples its address together with the operands and loads its
  output register one cycle later, so both versions have the same
  timing and the core does not know which one it has. Yosys counts 395
  LUTs and the four blocks, against 1,381 LUTs for the logic version. Not
  checked in Vivado yet (#233). The table is filled from `aes_sbox_fi`,
  the function of the other version, and is only read for an AES
  instruction.
- **Carry-less multiply** (#240) goes through in two stages, like an integer
  multiply. Only the half of the 128-bit product that is asked for is computed:
  `clmulh` and `clmulr` are `clmul` with the bits of the operands and
  of the result in reversed order. Bit i of that half is the XOR of i + 1
  products of two bits. They are added in groups of 18 before the registers in
  the middle, and behind these a bit has four groups at most, so one LUT adds
  them and undoes the reversed order. In Yosys the FPGA version of the crypto
  unit has 3,101 LUTs with it. With one small multiplier that worked four times
  (#209) it had 2,165, but a user started 7 cycles after the multiply, and the
  next one 5.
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
`slop_cpu` of that day, which ran in order, with its caches in the F2 build, counted by
Yosys (`synth_xilinx -family xcup`), and CoreMark with 20 rounds in simulation:

| | Before, 2026-12-26 | After |
|---|---:|---:|
| LUTs | 65,571 | 53,139 |
| Registers | 18,209 | 15,790 |
| CoreMark, cycles | 5,200,507 | 5,312,731 |
| CoreMark/MHz | 3.85 | 3.76 |

The size of the out-of-order core is [counted in another way](OOO_DESIGN.md#size-and-longest-paths)
and cannot be compared with these numbers. How fast AES and SHA are is in
[`PROGRAMMING.md`](PROGRAMMING.md#speed). The clock of these units is not measured yet (#233).

## M unit: `slop_mul_pipe` and `slop_muldiv_mc`

Both are [slow units](OOO_CIRCUITS.md#slow-units) of the core. `rtl/core/slop_mul_pipe.sv`
(#135) takes a new multiply every cycle, and a user of the result starts 4 cycles after
it. It has no state of its own, so traps and flushes need no handling there. The vector unit
multiplies in it, too. The multiplier is 65×65 signed (per-op sign/zero
extension) in twelve parts, 26×17 bits and less, so that each fits into one DSP
block of the FPGA and none waits for another. The parts lie in six rows. One LUT level
counts the ones in each column, and the three numbers that this gives are added in the
next cycle. The registers in front of the DSP blocks have no reset and can be the blocks'
own. The rest of this section is the divider.

`rtl/core/slop_muldiv_mc.sv` is the divider,
on the generic multi-cycle handshake above. Operands are sampled in the
issue cycle, so later changes are ignored;
`done_o`/`result_o` come only from unit registers. The unit
returns to IDLE on ack, kill or a dropped `req`, and nothing is
registered in a done state, so a done result can never be seen
by the next op (which always starts from IDLE). A flush kills it in any
cycle of the op, also in its done state (`md_kill_directed.S`,
`md_irq_directed.S`).

| op | cycles in the unit | a user starts | the next divide starts |
|----|---:|---:|---:|
| DIV/REM(U)(W) by zero, signed overflow | 2 | 6 cycles after it | 5 |
| other DIV/REM(U)(W) | 3 + n, n = max(0, ceil((clz\|b\| − clz\|a\| + 1)/2)) | 7 + n | 6 + n |

n is 0..32 (0..16 for W forms): |a| < |b| with a different MSB
position takes 3 cycles, a full 64-bit quotient 35 (the unit's
`done` is in cycle 1 / 2 + n counting the issue cycle as 0). The core
builds the unit with `MUL=0`; its own three-cycle multiplier remains for
the unit test. Divider: radix-4 restoring recurrence on
magnitudes (compare against d, 2d, 3d in parallel), normalized by
leading-zero counts (taken in the issue cycle) so only significant quotient digits iterate;
FIX applies signs and the W sign extension. `COMB=1` keeps the legacy
single-cycle behaviour behind the same handshake (`done_o = req_i`);
only the reference core can have it (`+define+SLOP_MULDIV_COMB`,
`make -C sim core-mdcomb`).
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

## With or without the vector unit

The vector unit is an option of the build, **off by default**. The Verilog define
`SLOP_VECTOR=1` puts it in and `SLOP_VECTOR=0` leaves it out; any other value stops the build.
If the define is missing, one line in [`slop_pkg.sv`](../rtl/core/slop_pkg.sv) decides
(`localparam int unsigned VECTOR = 0`).
Everything else in the RTL looks only at `slop_pkg::HAS_V`. Software cannot switch the unit on:
what is not in the build is not there.

| What you build | With the unit | Without it |
|---|---|---|
| Simulators | `make -C sim VECTOR=1 ...`, in `build/sim-v1` | `make -C sim ...`, in `build/sim`; with `VECTOR=0` in `build/sim-v0` |
| A program with the SDK | `make VECTOR=1` ([PROGRAMMING.md](PROGRAMMING.md#11-vector-code)) | `make` |
| The F2 image | `build_cl_slop.sh --vector` ([FPGA_F2.md](FPGA_F2.md#building-the-dcp)) | `build_cl_slop.sh`, or with `--no-vector` |
| The device tree for Linux | `slop-*-v.dtb` ([LINUX.md](LINUX.md#55-vector-code-zve64d-vlen-512)) | `slop-*.dtb` |

What a program sees on a core without the unit:

- `misa` has no V: it reads `0x8000_0000_0014_112F`.
- `mstatus.VS` and `sstatus.VS` are always 0, and writes to them do nothing. `SD` follows only `FS`.
- Every vector instruction and the CSRs `vstart`, `vxsat`, `vxrm`, `vcsr`, `vl`, `vtype` and
  `vlenb` are illegal instructions, in every mode.
- Scalar programs run as before, and so do `flw`, `fld`, `fsw` and `fsd`, which share their
  opcodes with vector loads and stores.

The reference core of the tests behaves the same without the unit, but it keeps the circuits.

What the unit costs (`slop_cpu` with the settings of the F2 build, Yosys, not placed, #421):

| | With the unit | Without it | |
|---|---:|---:|---:|
| LUTs for logic | 66,949 | 56,322 | -15.9% |
| Registers | 30,601 | 26,692 | -12.8% |
| Longest path, LUT levels | 10 | 9 | |

Scalar programs take the same number of cycles with it and without it.

## Vector unit (element-serial, #32)

The original vector unit evaluated whole register groups
combinationally (up to 64 elements, each with its own adder,
multiplier, divider and `fp_eval`, over 4096-bit group ports
from a 32x512 flop VRF). It is now element-serial over a
64-bit datapath, so its logic does not grow with VLEN and it
can close timing.

**VRF read latency.** One cycle by default; two with
`slop_cache_pkg::VRF_OREG` (set by `SLOP_VRF_OREG` or `SLOP_SRAM_OREG`),
where each read port has an
output register after its replica, loaded under the consumer's
`ld_*` enable. The vector unit then inserts a stage **R** between S0
and S1 (the slot whose reads are in flight; R and S1 stall together,
the output registers load only when S1 takes R's slot), a
`vrgather.vv` vs2 read waits one extra S1 cycle, and the load/store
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
maps to one SDP BRAM (or LUTRAM) on FPGA. A replica never reads
the word written in the same cycle. A read that collides with
a full-word write is
served from the write data (one-cycle write-first bypass), and
a read that would collide with a partial write is illegal
(asserted in simulation). The vector unit's S3 write combining
makes almost every element write full-word, and S0/gather
retry a read that would hit a partial write one cycle later.
v0 is mirrored in a 512-bit shadow register so any
element's mask bit is available without a read port. The
load/store sequencer has the ports while a vector load or store
runs, the vector unit otherwise (they never overlap).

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
ports while busy: no scalar FP op can run then, so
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
`slop_mul_pipe`: while the vector unit is busy no other multiply starts,
so its stages are free; their addend waits in `sa_q`. Compares, min/max, conversions, divide,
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

**In the core** ([`slop_ooo_vec.sv`](../rtl/ooo/slop_ooo_vec.sv)): vector
instructions run at the head, one at a time and in program order
([Floating point and vector](OOO_DESIGN.md#floating-point-and-vector)). One *starts* only
when nothing older can still fail, so its element writes are precise and
nothing is ever undone. Its CSR side effects
(`vxsat`, `fflags`, VS/FS dirty, `vstart := 0`) come with its last cycle.
The sequencer (`slop_vls`) steps one element group,
element or segment field at a time through the MMU, the PMP and the head's port
of the D$: RD cycle (VRF
reads for index and store data), ACC cycle (held across TLB
misses), load elements written to the VRF as they complete;
segment loads buffer one element's
fields and write them after the last field, so a fault never
leaves a partial segment. A fault sets `vstart` to the
element index (earlier elements committed); fault-only-first
trims `vl` for a fault on any element other than element 0
(only an element-0 fault traps). Whole-register loads/stores
and `vmv<nr>r.v` honor `vstart` (in elements of the encoded
EEW, resp. SEW). The next vector instruction, and a CSR instruction that reads
`vstart` or `vl`, run behind it at the head and see its updates.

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

Interrupt latency: an interrupt is taken between two instructions, so a vector
arithmetic op delays it by up to its own cycle count (max 5,124 cycles,
`vdiv` e8 m8 vl=512), and a vector load or store by the cycles of its accesses (below) and
of page-table walks on TLB misses.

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

Vector loads/stores that hit take 2 cycles
per active element, element group or field, 1 per skipped
(masked-off or below `vstart`) element or group, plus *nf* write-out cycles per
element for segment loads and 1 final cycle. The first access of a load takes one more,
and one with an index up to one more for each element, in the F2 build more
([measured](OOO_CIRCUITS.md#data-cache)).
