# Verification

How the Slopcore core is checked, and where the evidence lives. The
compliance claims (riscv-tests, ACT, TestFloat) and their evidence are
in [`COMPLIANCE.md`](COMPLIANCE.md) and [`evidence/`](evidence/README.md);
the gates are listed in [`../AGENTS.md`](../AGENTS.md) (`make test`,
`make lint`, `make core-test`, `make riscv-tests`, ACT).

| Flow | What it checks | Entry point |
|---|---|---|
| Unit and directed core tests | each RTL unit, then directed asm (`sw/core-tests`) on the [reference core](#the-tests-of-the-out-of-order-core), with coverage | `make core-test` |
| **The core against the reference core** | riscv-tests, directed asm and random programs: both must retire the same instructions | `make -C sim ooo-core` ([below](#the-tests-of-the-out-of-order-core)). See [PR selection](#what-runs-when) |
| riscv-tests | upstream rv64ui/um/ua/uf/ud/uc/mi/si `-p-`, on the reference core with random bus timing, and on the core | `make riscv-tests`; `make -C sim ooo-riscv-tests` |
| ACT (riscv-arch-test) | signatures vs the Sail reference, per extension | `scripts/build_act4_core.sh`, `sim/run_act_core_par.sh` ([`sw/act4-core`](../sw/act4-core/README.md)) |
| Linux boot | OpenSBI and Linux 6.12 to user space on the RTL SoC, no kernel error or warning and no failed driver in the log | `sim/run_linux_boot.sh` |
| **Full regression** | Linux boot and all of ACT, each on the core and on the [reference core](#the-tests-of-the-out-of-order-core), and on the FPGA version of each; the whole directed suites with the caches on and off, on the reference core and its FPGA version | [Nightly, on demand or with the `full-regression` label](#full-regression) |
| **Formal proofs** | single units, for every input and any length of time | `make -C sim formal`. [CI](#formal-proofs) includes `LARGE=1` on every selected PR and every night |
| TestFloat | the FPU against SoftFloat | `scripts/testfloat_fpu_vectors.sh` |
| **Our own random programs** | every instruction in every mode, and what is hard for an out-of-order core: the same instructions retire on the core, on three builds of the reference core and on Spike | `make -C sim random-programs` for the reference core, `ooo-random` for the core. [Nightly comparison with Spike](#our-own-random-programs) |

## With and without the vector unit

The vector unit is an [option of the build](CORE.md#with-or-without-the-vector-unit), so
there are two forms of the core to test:

```sh
make -C sim VECTOR=0 ooo-core          # without it, in build/sim-v0
make -C sim VECTOR=1 ooo-core          # with it, in build/sim-v1
VECTOR=0 SHARD=scalar scripts/build_act4_core.sh
```

Every target of `sim/Makefile` takes `VECTOR`. Without it the default in
`rtl/core/slop_pkg.sv` counts, which is without the unit, and the folder is `build/sim`. CI always says it, so a new
default changes no test.

- **Directed programs.** [`sim/vector_tests.txt`](../sim/vector_tests.txt) lists those that
  use vectors: some need the unit, others leave their vector parts out without it
  (`#if SLOP_VECTOR`). `no_vec_directed` is for the core without it: every vector
  instruction and CSR must trap, in every mode, and change nothing. A program that is not in
  the list is the same for both forms.
- **Random programs** for the core without the unit still have vector instructions and CSRs
  among the others. Each must trap, as on Spike without V.
- **ACT.** With `VECTOR=0` V is missing in the configuration of the core and in Sail's. The
  shards `vector-*` need `VECTOR=1`.
- **Unit tests.** The decoder, decode and the CSRs are tested in both forms every time.
- **Memory timing.** `make -C sim srammacro` enables the vector unit and runs the vector
  testbench, the directed programs on the reference core with random bus latency and the
  SoC firmware in three builds. `oreg` registers cache and vector register file reads,
  `vrforeg` registers only vector reads, and `fpga` adds the F2 timing options to `vrforeg`.
  The I$ and D$ unit tests also run with `oreg` and `fpga` at each tested way count.
- **Branch prediction.** `make -C sim bpred_16` includes `bpred_small` to exercise two
  tables of 32 entries in addition to the full-size predictor.
- **Page translation.** `make -C sim mmu` runs the normal and FPGA timing builds with 512
  second-level TLB sets. It also runs `mmu_tb_no_tlb2` with `TLB2_SETS=0` to test the page
  walker without a second-level TLB.

## What runs when

**[AWS CodeBuild](../scripts/aws-ci/README.md) runs the automatic PR checks.**
Every three minutes the AWS controller looks for open, ready-for-review PRs
from the repository owner with both branches in this repository. Mark a draft
ready to enter the queue. Forks and other authors' PRs are outside this
automatic path. GitHub supplies the source, proposed merge and changed files.
PR tests run independently of the GitHub Actions runner queue.

The controller tests GitHub's proposed merge commit. It reads the complete
PR file list, including both names of a renamed file. `scripts/aws-ci/native/pr_plan.hpp`
combines the tests required by all those paths. An isolated AWS reporter
posts **`AWS CodeBuild / PR`** on that merge commit after checking the current
base, head and label. A branch build cannot satisfy the merge check. A missing
build or an incomplete file list cannot produce a pass.

| Selection | Checks |
|---|---|
| Every eligible PR, including documentation | RTL and host tests, lint, synthesis and the vector unit. The vector worker runs all three parts of `ooo-vector`, including the FPGA trap replay with memory seed 197, and random programs. |
| CPU and test changes | The unit worker includes the bridge at four AXI widths. The scalar worker runs `ooo-open`, `ooo-fpga`, random programs, riscv-tests and its smoke subset. The reference worker runs both quick directed suites, MMU-off tests and random programs. Unknown paths select all three workers. |
| SDK, crypto, platform and related RTL | The relevant examples, crypto library and timing tests, FPGA image harness, second-level cache, F2 memory map and host tests. |
| CI scripts | Changes to non-Markdown files under `scripts/aws-ci/`, the core test planner or `sim/Makefile` select every standard PR group above. |
| Installer, proof or Linux inputs | A clean install and `make test`, the complete [formal run](#formal-proofs), or a [Debian boot in QEMU](../scripts/aws-ci/debian.sh) in both vector settings with updated examples and device trees, as applicable. |

The unit and CPU workers also use [`scripts/ci_plan.sh --check`](../scripts/ci_plan.sh)
to detect dependencies missing from the file rules. The FPGA testbenches
exercise the RTL in simulation. Physical F2 results are separate release evidence.

CI builds the simulators of whole cores with clang (`COMPILER=clang`), the testbenches of single
modules with GCC, both without coverage (`COV=0`), and `make -j4` shares its four processes among
all simulators of a job. The coverage report is only in `make core-test`, which CI does not run.

**Every night at 01:47 UTC**, AWS selects one `main` commit for the full
regression, clean install, large proofs, release evidence and Spike comparisons.
The CPU suites run with vectors both off and on. GitHub Actions remains
available for scheduled and manual fallback runs. Pushes and PRs do not start
Actions. The `pr_matrix` option in [core-regression.yml](../.github/workflows/core-regression.yml)
selects the shorter Actions matrix, including the seed 197 replay. It does
not shorten the [AWS builds requested by a manual dispatch](../scripts/aws-ci/README.md#triggers).

**Look at the runs of the night before the first merge of the day.** If one is red, repair or
revert the change that broke it before anything else is merged.

### What CI keeps between runs

Each AWS build starts on a fresh Ubuntu 24.04 worker. Tests within one build
can share compiled simulators and firmware. Workers have no shared writable
cache. GitHub Actions keeps its separate [package](../.github/actions/tools/action.yml)
and [compiler](../.github/actions/build-cache/action.yml) caches.
[`build-cache.yml`](../.github/workflows/build-cache.yml) can warm the latter
manually with [`ci_fill_cache.sh`](../scripts/ci_fill_cache.sh).

## Full regression

Add the `full-regression` label to an eligible PR to request the full AWS
matrix for its current and subsequent proposed merges. This includes both
vector settings of the core suites, `ooo-alone`, eight Linux boots, all ACT
shards and the full directed suites. The planner retains any additional
clean install, formal and Debian checks selected by the changed files.
A pass from the shorter plan cannot satisfy the labelled request.

For a branch, use `gh workflow run full-regression.yml --ref <branch>`.
The Actions fallback lists its job times in the final `Full regression`
job and requires all of them to pass.

| Job | Fails when |
|---|---|
| [Linux boot](../scripts/aws-ci/linux.sh) | Linux 6.12 does not reach `SLOP_LINUX_BOOT_OK` or the console shows an unexpected kernel, driver or initcall failure. [The boot checker](../sim/run_linux_boot.sh) lists the exact patterns and five expected initcall failures. Each core and its FPGA version boots the pinned kernel with the tested commit's device tree. |
| [ACT](../scripts/aws-ci/act.sh) | A test outside `waivers.txt` fails, a test did not run, or a listed suite has no test. Each shard runs on both cores and their FPGA versions. The scalar shard runs in both vector settings. The vector shards require `VECTOR=1`. |
| [Directed](../scripts/aws-ci/directed.sh) | A directed test fails. Each vector setting covers five suites, with caches on and random bus timing and with caches off on both reference builds, plus `core-xinit` with two initialization seeds. |

`sw/act4-core/suites.txt` lists the ACT suites and their shards. Each AWS
worker builds its shard's ELFs once for all four simulators. The Actions
fallback caches the ELFs across runs. 2,155 of the 2,729 tests are not files
in riscv-arch-test: our own program writes them, without Python
([`sw/act4-core`](../sw/act4-core/README.md#generated-tests)).

## Formal proofs

A test tries some inputs; a proof covers all of them. That is worth the
work for small units whose mistakes need a rare order of events: queues,
arbiters, the store path. Each unit has a harness `tb/formal/fv_<unit>.sv`
that says what must hold, and `tb/formal/run.cpp` has Yosys turn both into
formulas for a solver (no SymbiYosys, no Python):

```sh
scripts/install_formal.sh            # once, in the main checkout: pinned Yosys,
                                     # ABC, Bitwuzla; 0.7 GB download
make -C sim formal                   # all unit proofs
make -C sim formal-walk              # 32 KiB L1D with vectors off/on, F2 128 KiB with vectors off
make -C sim formal-pick              # OOO load pipe and D$ data selection
make -C sim formal-interfaces        # OOO events, optional vector unit, fetch and decode
make -C sim formal PROOFS="dcache"   # one unit; JOBS=4 for more at a time
make -C sim formal CHANGED=/a/list   # only what reads a file listed there
make -C sim formal LARGE=1           # include the large configurations used in CI
```

On selected PRs and every night the [CodeBuild worker](../scripts/aws-ci/formal.sh)
checks FPGA memory inference, runs `formal-interfaces`, then runs all unit
proofs with `LARGE=1`. `CHANGED` remains a local shortcut. The runner checks
its input files against the manifest in
[`formal.yml`](../.github/workflows/formal.yml), which also provides the
manual and scheduled fallback.

The separate `formal-walk` target uses the same pinned Yosys and Bitwuzla to
prove that every live page walk passed PMP at launch and retains the same
request, address, operation and permission through the reply. It checks the
MMU input against the original grant and PMP decision, including immediate
denials and PMP writes that abort a walk. It also proves that a live walk
cannot enter `CLEAN` and the registered reply is high exactly when a live
walk is in `DONE`. The D-cache unit proof separately tests drops before and
on the edge entering `DONE`.

The full `make -C sim formal LARGE=1` run includes all three configurations.
Use `make -C sim formal-walk` to run them alone. A `PROOFS` or `CHANGED`
filter limits the unit run and skips the integrated proof. Under
`build/formal/ooo_walk/`, `v0` and `v1` use the default 32 KiB L1D with vectors
off and on. `v0-d128` uses the scalar F2 configuration with 256 sets, eight ways,
64-byte lines and the 80 GiB DDR + HBM window. The harness instantiates
`slop_ooo_core` directly so instruction and data responses stay independent.
It therefore applies the `SLOP_DCACHE_128` override normally handled by
`slop_cpu`. An unconditional assertion checks the resulting cache geometry,
resident tag width, vector mode and walker settings.

Bus and interrupt inputs are unrestricted. Registers outside the logic read
by the assertions can take arbitrary values. The proof checks walker control
and permission through the reply. Cache data integrity is a separate unit
proof. Each `answers` file records `unsat` for the initial and inductive checks
and `sat` for a permitted TLB fill between two states satisfying the invariants.
That last check does not establish reachability from boot.

The `formal-interfaces` target checks the two-lane performance event logic with
vectors off and on. It replaces the other units with arbitrary signals and
starts from any register state, including a retiring pair across slots 31
and 0. One transition checks all 25 event bits and the extra counts for a
pair of the same kind. Cache misses arrive directly. Other events take one
cycle. An instruction translation wait counts only at the start. Each of
13 planted faults must yield a counterexample. The check assumes the current
classification table as input. It leaves the original classification and
the CSR counter selection and accumulation to other checks.

The same target checks the [shared cacheability function](../tb/formal/fv_pma.sv)
against two half-open address ranges with 65-bit upper bounds. The physical
address, enable and both window definitions are unrestricted. Four mutations
test high address bits, the lower and upper bounds, and the second window.
These package checks are separate from the out-of-order module counts below.

The [head effect checks](OOO_DESIGN.md#commit) run with vectors disabled
and enabled. In each configuration the solver must find four paths from
reset through a delayed flush. Each of 13 scalar mutations must also have
a counterexample from reset. These 13 completion checks are counted
separately from the out-of-order unit and interface fault inventory.

The same command checks the optional vector interface with arbitrary unit
replies. It checks scalar NaN boxing, vector length control, the delayed
register write from a load, index hazards, translation requests and status
updates under backpressure. It must detect 13 more faults in the wrapper.
It does not verify the arithmetic or memory engines inside the wrapper.

The front-end checks add four boundaries. Each starts with arbitrary state
and checks one transition. Each mutation must produce a counterexample.

| Boundary | What the solver checks | Faults |
|---|---|---:|
| [Instruction requests and replies](../tb/formal/fv_ooo_fetch_req.sv) | Block, steer, redirect and address selection. A cancelled reply cannot advance the byte queue. All four byte slots and D1 must match an immediate write, including the width bit. Predictor tables and subunit replies are arbitrary. | 14 |
| [Instruction pages and targets](../tb/formal/fv_ooo_fetch_pages.sv) | The two read ports and a free choice of any of the 16 rows. Split permissions, invalidation, faults, Sv39 and Bare. Signed target addition and comparison. | 20 |
| [Fetch queue](../tb/formal/fv_ooo_fetch_queue.sv) | All 32 slots, writes and preservation, direct and stored delivery, faults, partial instructions and rollback. | 15 |
| [Decode to rename](../tb/formal/fv_ooo_dec_extra.sv) | Two rows and a pending group with prefix transfers, cancellation, handoff across rows and operation selection. Both vector settings. | 28 |

The instruction reply check includes the pending write in the initial
contents of the four slots. D1 must see the newest answer for the selected
slot without an extra cycle, even across a redirect, a rewind or
consecutive writes to the same slot.

The queue check uses Bitwuzla with the actual RAMs. Each queue fault has a
witness from reset. The wrap check starts with an aligned empty queue at the
last slot. The decode check takes the two single-instruction decoder outputs
as inputs. The separate unit proof checks routing for one instruction.
None of these checks establishes the correctness of all earlier queue
contents, a full MMU walk or the instruction history through retirement.
The formal workflow runs these checks before the unit proofs.

**Out-of-order fault inventory (#193, January 1).** Count the site
changed in the production source, once per deliberate fault. Names below omit
`slop_ooo_`. The stand-alone timing wrappers are excluded. Each of the 27
modules has at least one direct test. This measures where the tests inject
faults. It does not measure the fraction of all possible bugs detected.

| Runner | Modules and number of faults |
|---|---|
| [Units](../tb/formal/run.cpp), front end | fetch_look 10, decode_one 15 |
| Units, rename and retirement | map_ram 1, map 3, rename 11, regfile 6, rob 13 |
| Units, issue and execution | iq 17, exec 16, alu 5, branch 5, slow 15, head 17 |
| Units, memory | memq 19, mem 22, pages 2, sq 22, dcache 59, dcache_ram 9 |
| [Interfaces](../tb/formal/prove_interfaces.sh), fetch | fetch 14, fetch_pages 17, fetch_target 3, fetch_queue 15 |
| Interfaces, decode and control | decode 20, decode_op 8, core 13, vec 13 |

The unit runner also changes the fetch package helper that recognizes x5
as a link register. This gives 267 module faults and one package fault in
the unit runner, plus 103 interface faults. Keep the local `formal-pick`
experiment separate.

The local `formal-pick` target connects the load pipe to the data cache with
`EARLY_PICK` enabled. It uses Yosys SAT to check the low page bits and every
word selection, including store and refill forwarding, against the original
M2 comparisons. An arbitrary M1 state and one clock edge suffice because the
registers in question are written every cycle. The checks include the full
64-set, eight-way cache with and without the MMU, smaller caches where some or
all key bits are in the page offset, and the fallback for wider keys. Each
of seven deliberate errors must produce a counterexample.

Before running the unit proofs, CI checks FPGA
memory inference with the same pinned Yosys. Run it from the repository root after
`scripts/install_formal.sh`.

```sh
deps/oss-cad-suite/bin/yosys -Q fpga/test/ram.ys
```

The script synthesizes six small examples for UltraScale+. It checks for block RAM
(`RAMB18E2` or `RAMB36E2`) in both data caches, the shared instruction cache, a vector
register bank and a slice of the L2 tags. A slice of the L2 data array must use UltraRAM
(`URAM288`). This checks primitive selection. Measuring clock frequency requires a
[routed FPGA build](FPGA_F2.md).

| Unit | Proven for every input sequence |
|---|---|
| `slop_icache`, both cores | A cached fetch returns the watched word from a read since the last FENCE.I, even across a refill interrupted by a fence. Each completed uncached fetch made exactly one read of the requested 32-bit half of the bus. Speculative requests cannot reach a device. |
| `slop_fifo` | every byte comes out once, in order; count and flags are right |
| `slop_bus_arb` | the beats of a written line stay together, also if the cache pauses; every answer goes to the cache that asked, with up to 4 line reads open; a single beat is alone on the bus |
| `slop_l2cache`, clean read misses | Up to four fills reserve different sets. Demand beats pass to L1 in order. Prefetch beats stay inside L2. The cycle after the last beat, all eight words go to the reserved way and set. No other access uses a reserved set early. A flush waits until the last write to the data array. |
| `slop_axi_memeng`, the AXI memory test engine | Checks the word pattern, mismatch count and first failing address on 64, 128, 256 and 512-bit buses, including back-to-back reads. |
| `slop_mbus_axi4`, the bridge to DDR4 | every request becomes the right AXI transaction, once; a read gets nothing older than what the last write before it wrote, although the next request does not wait until DDR4 has a written line; up to 4 line reads are open and answered in the order of the requests; `idle_o` comes exactly when nothing is open on either side; every error is counted, and the first one is reported with its address, also if two come in one cycle |
| `slop_dcache`, of the reference core | a load gets what the last store before it wrote, through store buffer, look-ahead, misses and the write-back buffer; FENCE.I leaves memory up to date; a device access reaches the bus exactly once, in order, and behind every write-back before it |
| `slop_bpred` in the reference core | a branch keeps its number from IF to MEM; every lookup uses exactly the directions before it, also after a wrong guess or a trap; training changes only what was read for that branch, and of the counters the one for the directions of the two branches before it |
| `slop_bpred` in the core, with 16 branches | the same when they turn out wrong in any order, one inside the other; a branch that commits trains with its real direction and its own address ([what is assumed](#the-direction-predictor-with-16-branches)) |
| `slop_jpred` in the core | no return and no indirect jump is guessed to go to an address that the same privilege level has not used itself since `satp` was written, whatever other levels do with this address and whatever the RAMs hold at the reset |
| `slop_tlb2` | a hit is what the last walk of this page found, and no SFENCE.VMA for the page came since, whatever comes in between in whatever cycle; a store never gets a page without D; an answer takes at most 4 cycles |
| `slop_ooo_regfile` | After any enabled write, every port reading that address sees the last value written to it. Disabled writes and writes elsewhere preserve it. Covers the six-port integer and three-port floating-point banks. Reads of unwritten registers are unconstrained. |
| `slop_ooo_iq` | every instruction that goes in leaves once, started or removed by a flush; the ALUs get what has started and nothing else; not before its operands are there; in each queue the oldest ready one first; whoever waits for what the queues name is ready exactly when the register is there. An instruction that starts on a bet leaves only if its operands came, and starts again if not |
| `slop_ooo_alu` | each of the 49 one-cycle operations gives the same result as `slop_alu` or `slop_bext` of the reference core |
| `slop_ooo_decode_one` | With vectors off and on, every expanded instruction goes to the unit required by the shared decoder's control signals, FS, VS and the fetch fault inputs. The proof checks which instructions stop rename, hold younger loads or stores, are safe at decode or must run alone under the test settings. It ends before the queues. |
| `slop_ooo_head`, start | The queue keeps the instruction's ordering fields. A stop waits to be oldest and for stores to drain. Other starts obey the reorder buffer's safety signal, older load and store checks, status and operand interlocks. An atomic passing older stores needs an answer for the same eight-byte word. The proof checks when the next instruction may overlap a finishing one. |
| `slop_ooo_branch` | a branch is taken as the instruction set says; a JALR goes to the right address; a wrong guess is always noticed, and a right one never called wrong |
| `slop_ooo_pages` | The head requests a translation on a page miss and stops on an answer or a fault, with the page comparison on either side of the register. |
| `slop_ooo_mem` | every load and store that goes in leaves the queue once, unless a flush removes it, and then nothing of it comes out, nor of a result of another unit that was booked before; such a result comes out once, under its name, but not if the head did not have it in time; it starts only when its operand is there or announced, and a start whose operand has not come is no try; a load only after the first try of every older store, the oldest one first, and not while an access of the head before it holds it; no load or store while a CSR instruction before it may still change how it is translated; each try gets one answer; who has to wait can start again after 16 cycles at the latest, one that waits for a page also after every event that may help, and does so only if something has happened since; the data of stores leave in program order; only one that nothing older can remove may start a page walk or, with `LINES_EARLY = 0`, ask for a line, and nobody asks for a line of a page that it may not read; a store starts a walk only when all older stores are written and all older loads have their data; such a one gets its question for a page through, and nobody takes its page out of the small TLB before it was there; one whose walk wrote an A or D bit goes to the head, behind a flush |
| `slop_ooo_dcache_ram` | A read samples the old 64-bit word at one edge and delivers it at the following edge, including a simultaneous write to that address. Only enabled bytes change. The proof checks both the four-word test bank and the 512-word hardware bank with arbitrary initial contents. |
| `slop_ooo_dcache` | a load gets what the last store before it wrote, or no hit, also in the cycles in which a store is written, a line comes or an old one goes; the head the same, also a word that was read before it asked; a store is taken once, and memory has it when CLEAN is over; no store comes between the walker's look at an entry and its write, nor between the two halves of an AMO, also while older stores wait; an answer that the head asked for ahead of time is the newest; no two lines of a set have the same bits that pick the way; a device is asked exactly once, behind every write-back before it, and never by a walk that may be for a wrong guess; a line comes only for an access that asks for one, and for a load only with a page that it may read; the events for the counters come when a word is read, a store is written or a line is fetched, and at no other time |
| `slop_ooo_rename` | every source gets the register of the last instruction before it that writes it, also after a flush; a new register is used by nobody else, so none is ever lost; nobody gets a place that is not free, and nothing goes in behind a wrong branch or a stop instruction that is not over; each of the two lanes goes in as soon as it has all it needs and the one before it goes, too; a load or store goes to the head instead of its queue only if it is done again |
| `slop_ooo_fetch_look` | A scan of the 16-bit parcels agrees on instruction boundaries and the first branch or jump, even across a fetch boundary. The prediction check matches its kind, position and width and, for a branch, whether more control flow follows. This covers one step before target checking and queue recovery. |
| `slop_ooo_rob` | instructions retire in program order, each once, as soon as they are done and cannot fail, and none with or behind one that failed; one cycle after a failed one was the oldest, all that is left is removed; whoever is told that nothing older can fail can rely on it; a place is free only after the cycle in which its instruction retired |
| `slop_ooo_exec` | Given the source tags, banks and bets, checks bank reads and writes and the operands that reach both ALUs, slow units, memory and head. Checks x0, constants, forwarding from either ALU or M2, and that a failed bet or flush keeps an ALU operation out of X. |
| `slop_ooo_sq` | a load gets each byte from the youngest older store that writes it, else from the cache, or it is told to wait, and that only if this store cannot help yet or an older atomic of the same 8 bytes is not over; "no older store of these 8 bytes" is said to an atomic only if it is so; every store is reported once, when it has its page and its data; it reaches the cache once, after it retired, in program order, and its offset is named one cycle before; a flush removes exactly the stores that have not retired |
| `slop_ooo_slow` | every instruction that goes in starts once, not before its operands are there and its unit is free, the oldest of these first and at once; it books one slot, never that of another one, and four cycles later its own result is there; after a flush nothing is heard of those before it. The units are replaced by simple ones with the same timing, their arithmetic is left to the testbenches |

Three steps for each unit, and the run is green only if all of them are:

1. **Prove** every promise (`a_*`) by induction. It holds after the reset,
   and from any state in which the promises and the facts about the inside
   (`h_*`) hold, one more cycle leads to a state in which they all hold. So
   the facts are proven too.
2. **Cover**: every situation the harness names (`c_*`: a store still in the
   buffer when its line is written back, ...) can happen.
3. **Bugs**: each planted bug (the list is in `run.cpp`) breaks a promise
   within a few cycles after the reset. The facts do not count here. For the
   few bugs that need many cycles (`deep` in the list), the search starts in
   any state in which all promises and facts hold.

Steps 2 and 3 are there because a proof can be green and worthless. An
assumption that is too strong rules out the very case that goes wrong. So:

- assumptions (`m_*`, or inputs gated in the harness) restrict inputs only,
  never a state of the unit, and the head of each harness lists all of them;
- a new promise comes with a planted bug that breaks it;
- `run.cpp` stops if a planted bug no longer fits the RTL, if a harness has
  no promise or no cover, or if `formal.yml` would not run when one of the
  files changes.

If a proof fails, it names the promises and facts that do not hold, after
the reset (`base`) or one cycle later (`step`). In the second case the state
may be one the unit never reaches: then a fact is missing. What stands behind
`NO ANSWER IN TIME` was not found wrong, but the solver had used up its 30 minutes
for this step; the first one there is the hard one.

The instruction cache proof checks all 64 bits of one arbitrary word in a
10-bit address space, with two sets and two ways. It uses 16-byte lines
with and without registered SRAM outputs, and 64-byte lines with the FPGA
settings. Memory can change between beats. A fence takes effect on the
next cycle. Stalls and fences may repeat forever, so this proves safety
and leaves eventual completion open.

The L2 proof uses 1 KiB with four ways, 1 MiB and 4 MiB with eight ways,
and 8 MiB with sixteen ways. It keeps the cache on and asks only for aligned
lines in RAM. Memory answers in order, with arbitrary stalls and data.
Each size runs with next-line prefetch off and on. The proof checks the
fill queue from the memory request to the data RAM port, the page boundary
and the priority of demand over a hint. `make -C sim l2-prefetch` also
checks a RAM window ending partway through a line, dirty victims, the
ordering of reads and writes during a fill, and all three counters.
Hit detection, victim selection, write-back and progress are outside its scope.

The proofs cover the sizes in `run.cpp`. Both L1 data caches use 2 sets, 2 ways and
16-byte lines there. In the out-of-order core, 2 tag bits pick the way instead of 8.
The FIFO has up to 1,024 entries. The small TLB in the memory queue has just 2 pages
and its table for 2 MiB pages has 2 blocks.

- **Rename.** The default proof uses an 8-place window and 40 registers of each
  kind. `LARGE=1` also checks the real sizes of 32 and 64.
- **Operand selection.** `ooo_exec` uses the two ALUs and all four register
  banks. A bet names a register other than x0, with a valid bank for that port.
  If a matching load misses, the proof checks that the bet fails. The unused
  operand bits in that case are unspecified.
- **Direction predictor.** For `slop_bpred` with 16 branches, the default proof uses four
  tables of 32 entries and histories of 3 to 24 branches. `LARGE=1` adds two
  cases, one with two 32-entry tables and one with full-size tables.

All other units use their real sizes. Only simulation checks that the neighbours
keep to the assumptions. The L1 data caches with registered SRAM outputs
(`SLOP_SRAM_OREG`) have no proof.

### The direction predictor with 16 branches

`fv_bpred_16.sv` proves `slop_bpred` as the core uses it, `fv_bpred.sv` for the reference
core (#295). What the second one assumes does not all hold in the core:

| Assumed for the reference core | In the core | In `fv_bpred_16.sv` |
|---|---|---|
| at most two branches wait in ID, one is in EX, one in MEM | no: up to 16 branches and JALR | up to 16 |
| they go in order | no: they run in any order, and commit in order | any of the 16 turns out wrong, the oldest commits |
| a wrong guess restarts fetch in the cycle it is found | yes, unless there is a trap in that cycle, which wins | the same |
| any other instruction in EX may restart fetch, too | no: the others do it when they commit, as a trap does | only `trap_i` |
| EX is empty in the cycle after a restart | no: the next wrong guess, of an older branch, may follow at once | not assumed |
| nothing comes in during a restart or a trap | yes | the same |
| nothing comes in behind a branch guessed taken in the same cycle | yes, and never two branches in one cycle | at most one branch or JALR |

New assumptions there: a branch runs and commits at the earliest two cycles after fetch
has handed it over, it turns out wrong at most once and not in the cycle in which
it commits, and no branch commits together with a trap.

If fetch hands over a branch while the predictor replays a lookup, two blocks can be
waiting in the next cycle. The proof checks that the older lookup uses the previous
cycle's address. The testbench keeps sending branches even when the predictor is busy
to exercise this case. In the core, fetch waits one cycle for the guess.

## Comparing with Spike

Spike, RISC-V International's simulator, says what each instruction must do. A
program runs on both, and the commit traces are compared record by record:
program counter, instruction bits, privilege, every integer, FP and vector
register write, CSR writes, stores, and every trap. That is how [our own random
programs](#our-own-random-programs) and the twelve [programs written by
hand](#programs-written-by-hand) are checked [nightly on AWS](../scripts/aws-ci/spike.sh).

```sh
scripts/build_spike.sh ~/opt/spike      # the pinned Spike, once
make -C sim random-programs SPIKE=~/opt/spike/bin/spike    # SEEDS=1-20
make -C sim random-directed SPIKE=~/opt/spike/bin/spike    # SEEDS=1
make -C sim spike-directed VECTOR=0 SPIKE=~/opt/spike/bin/spike
make -C sim spike-directed VECTOR=1 SPIKE=~/opt/spike/bin/spike
```

Spike is riscv-isa-sim `2c300cd90eb74bb79f3fcdd58596a6f8d842d01c` (1.1.1-dev,
2026-10-21) with its own `berkeley-softfloat-3`. From October to December 2026
the generated programs came from riscv-dv
([#8](https://github.com/bubblebabyboi/slopcore/issues/8)); our own took its
place because it is written in Python, needs minutes for a program and has no
vectors, page tables or interrupts
([#254](https://github.com/bubblebabyboi/slopcore/issues/254)).

### Reference model configuration (Spike)

```
spike --isa=rv64imafdcbv_zicsr_zifencei_zicntr_zbc_zbkb_zbkc_zbkx_zkne_zknd_zknh_zicond_zcb_zvl512b_svnapot_svadu \
      --priv=msu --triggers=0 --pmpregions=16 --pmpgranularity=4 --wfi-as-nop \
      -l --log-commits --log=spike.log --instructions=N test.elf
```

| Slopcore | Spike setting |
|---|---|
| RV64IMAFDC, B (Zba/Zbb/Zbs), Zbc, Zbkb/c/x, Zkn, Zicond, Zcb | ISA string above. With it Spike's `misa` reads `0x8000_0000_0034_112F`, the value Slopcore's read-only `misa` returns with the vector unit (checked on both) |
| RVV Zve64d, VLEN 512, ELEN 64 | `v` (Zve64d + Zvl128b) plus `_zvl512b`; Spike 1.1.1-dev takes VLEN from the ISA string (there is no `--varch`) |
| M/S/U | `--priv=msu` |
| 16 PMP entries, G=0 | `--pmpregions=16 --pmpgranularity=4` |
| no debug triggers (Sdtrig CSRs read 0) | `--triggers=0` |
| A/D bits set by the page walker (Svadu semantics, always on) | `svadu` in the ISA string; Spike then updates A/D when `menvcfg.ADUE` = 1, which `priv` and the generated programs set |
| misaligned loads/stores trap | no `zicclsm` in the ISA string (Spike emulates misaligned accesses only with it) |
| WFI completes like a NOP | `--wfi-as-nop` |
| RAM at `0x8000_0000` | Spike's default 2 GiB at `0x8000_0000`; programs are linked there and `core_tb` loads ELF segments at their physical addresses. Spike's boot ROM (5 instructions at `0x1000`) is skipped by the comparison, which starts at the ELF entry |

`--instructions=N` is a safety limit, and Spike charges it in steps of
5,000 instructions (`sim_t::INTERLEAVE`): a trap ends the current step
early, so every trap can cost up to 5,000 of the budget. Our programs get
100,000,000.

### DUT trace (simulation only)

`rtl/core/slop_core.sv`, the [reference core](#the-tests-of-the-out-of-order-core), ends
with a block under `` `ifndef SYNTHESIS `` that writes the trace when the simulation is built with
`+define+SLOP_COMMIT_TRACE` (as `core_tb` and `soc_rtl_tb` are) and run with
`+slop_trace=<file>`. Synthesis never sees it, nothing in it feeds back
into the design, and without the plusarg it writes nothing. (The define
keeps the `$value$plusargs` call out of harnesses that never pass their
arguments to Verilator, such as `fpga_ocl_tb`, where Verilator would
abort.) `make lint` checks the core with and without the define. One
line per retired instruction or trap:

```
I <cycle> <priv> <pc> <insn> [x<n>=<v>] [f<n>=<v>] [c<csr>=<v>] [m<va>:<bytes>=<data>] [v<n>=<512 bits>]...
E <cycle> <priv> <epc> <cause> <tval>
```

- An instruction retires in WB on the `minstret` condition
  (`memwb_valid_q && !memwb_exc_q && !mem_stall`); a trap is logged on
  `trap_take`. Instruction bits (the 16-bit parcel for RVC), privilege
  as executed, and the side effects MEM/WB does not carry ride along in
  shadow registers loaded under the pipeline registers' own update
  conditions.
- `x`/`f`: the register file write (`x0` is not logged); FP values are
  the 64-bit register contents (NaN-boxed singles).
- `c`: explicit CSR-instruction writes, with the value the CSR reads
  back after the write (as Spike logs it). `slop_csr.sv` has a
  sim-only copy of its read mux, addressed by the last written CSR, for
  this; an assertion checks the copy against the real read port whenever
  both read the same CSR. FP instructions that raise flags log the new
  `fflags` (`c001`). Other implicit CSR updates (trap entry, xRET,
  `mstatus.FS/VS` dirtying, `vl`/`vtype`/`vstart`) are not logged.
- `m`: the scalar store the instruction issued (virtual address, size,
  data; the write phase of an AMO; nothing for a failing SC).
- `v`: whole 512-bit vector registers the instruction wrote, as they
  were when it entered WB (from a shadow of every VRF write). Not as
  they are when it retires: a younger vector load in MEM stalls
  retirement while it writes the VRF, possibly the same registers.

`core_tb --drain 64` keeps clocking for 64 cycles after the HTIF
`tohost` store so that the store and everything older retire into the
trace; without `--drain` the harness stops at the store, as before.

### Comparison rules

[`tools/random-programs/compare.cpp`](../tools/random-programs/compare.cpp)
turns both logs into the same records and compares them in order, up to the
store to `tohost` or the endless loop at the end of a program; the first
difference is reported:

- record kind, pc and instruction bits; privilege for retired
  instructions;
- integer and FP register writes: same registers, same values;
- stores: the same (address, size, data) list for scalar stores (vector
  store data is checked when it is loaded back);
- CSRs: the value of every CSR both sides logged for the instruction
  must match (Spike also logs side effects the DUT does not, e.g.
  `mstatus` on FS dirtying or xRET; those are not compared), and an
  `fflags` update must be logged by both or neither. `fcsr`/`vcsr`
  writes are compared field by field (Spike logs the fields), and an
  `sstatus` write against the `mstatus` value Spike logs for it. Our own
  programs are held to more: a write of `sie` or `sip` must fit the `mie`
  or `mip` that Spike logs, and the CSR that an instruction names must be
  logged by the core if Spike logs it;
- vector registers: compared where both logged the register; a register
  that only one side logged must already hold that value on the other
  side (its last logged value, 0 at reset). Writes that leave a register
  unchanged may be logged by one side only (the DUT logs the mask
  register of a compare whose elements are all masked off; Spike does
  not);
- traps: cause, epc and tval (interrupts included). A vector load
  that faults on an element after writing earlier ones gets a commit
  line from Spike (those elements and the `vstart` write) before the
  exception; the instruction did not retire and the DUT logs only the
  trap, so that line is dropped and the partial contents are compared
  when the program next logs the register (`01995ef`);
- both traces must contain exactly the same records up to the end.

### Directed core tests against Spike (#193)

`spike-directed` runs the [core tests](../sw/core-tests) listed below.
It assembles each source once at `0x80000000` and runs
that ELF on Spike, the reference core and both out-of-order builds. Set
`BUILDS="core_tb core_tb_ooo_fpga"`, for example, to select a subset.
The original device-exit tests in `sim/run_directed.sh` still run separately.
With `SPIKE` set and explicit `SEEDS=1`, `random-directed` runs these
fixed cases first. That covers all six nightly AWS configurations once
and preserves the existing generated and hand-written seed ranges.

| Build | Cases |
|---|---|
| Both | `trap_illegal`, `trap_ebreak`, `trap_misalign`, `trap_store_misalign`, `trap_ecall` |
| Both | `pmp_modes_directed` (partial PMP matches, including page walks and fetches) |
| Additional with `VECTOR=1` | `pmp_whole64_directed`, `fpvec_nanbox_directed`, `vfcvt_sew16_directed`, `viota_cases_directed`, `vstart_illegal_directed` |

For the five `--expect-trap` cases a [wrapper](../sw/core-tests/spike_trap.h)
sets up an M-mode handler before entering the original assembly. The handler
checks `mcause` and writes the HTIF verdict. Each trace must contain exactly
one trap with the expected cause (2, 3, 4, 6 or 11 respectively). The normal
directed suite still runs the original entry point without the wrapper.

Each build must match Spike under the comparison rules above, and the
builds must agree with each other. The trace must start at the entry
point, include a trap, and end with an eight-byte store of 1 to the ELF's
`tohost` symbol followed immediately by a jump to itself with no writes.
The counts include that first jump and list traps separately. The bus uses
seed 1. With explicit `VECTOR`,
the ELFs, logs and traces stay in `build/spike-directed-v0` or
`build/spike-directed-v1`. Run `make -C sim test-spike-directed` for the
host-only trace fixtures. Other directed cases and Linux still need
instruction-by-instruction coverage.

### Programs written by hand

They draw their operands, and some of them everything else too, from a seed
(`-DSEED`), and are in
[`tools/random-programs/directed`](../tools/random-programs/directed).
`make -C sim random-directed SEEDS=7` runs all of them on the builds of
`BUILDS`.

| Program (`slop_<name>_test.S`) | What it does |
|---|---|
| `bitmanip_crypto` | Zba/Zbb/Zbs W forms, Zbkb/c/x, Zkn, Zicond; 300 PRNG iterations seeded by the seed |
| `hint` | HINT encodings, seeded by the seed: 200 blocks of 24 random HINTs written to memory and run after FENCE.I with PRNG data in the registers: 32-bit rd = x0 forms of LUI, AUIPC, OP-IMM (incl. the Zicbop prefetch encodings), OP (incl. M and the Zbb funct7 0x20 forms), OP-IMM-32, OP-32; FENCE with random pred/succ, fm and the ignored rs1/rd fields; 16-bit C.NOP with nzimm, C.ADDI with imm 0, C.LI/C.LUI/C.MV/C.ADD with rd = x0, C.SLLI with rd = x0 or shamt 0, C.SRLI/C.SRAI with shamt 0; about 250,000 records |
| `priv` | privileged architecture, seeded by the seed: 128 iterations, each with random Sv39 test mappings (4 KiB leaves with random V/R/W/X/U/G/D and backing page, sometimes a reserved PTE bit; a whole Svnapot 64 KiB group; a 2 MiB leaf, sometimes misaligned; a non-leaf with reserved bits), random PMP entries 0-2 (NA4, NAPOT 8 B-16 KiB, TOR) over the page tables and backing pages, random `medeleg`/`mideleg`/`mie` and pending SSIP/STIP/SEIP, random `mstatus` (MPP S or U, TVM, SUM, MXR, FS, SIE, SPIE, SPP, MPIE); then one random load, store, AMO, LR, FP load, fetch, EBREAK, S CSR read or SFENCE.VMA in S or U; handlers in M and S log cause/epc/tval/status, the iteration ends by ECALL; hardware D updates (`menvcfg.ADUE`) read back each iteration; about 110,000 records and 300 traps per run |
| `vector` | RVV, seeded by the seed: 24 iterations, each a random legal vtype (SEW 8-64, LMUL mf8-m8, ta/ma), AVL in [0, VLMAX], vxrm, frm and data with corner values; loads/stores of every addressing mode (unit-stride, strided incl. negative and zero stride, indexed, segment, fault-only-first, mask, whole-register); integer, fixed-point, widening/narrowing, extension, mask, permutation, reduction and FP (SEW 32/64) arithmetic, masked and unmasked; CSRs read back and all 32 vector registers stored and reloaded each iteration; about 82,000 records |
| `viota` | `viota.m`, self-checking, seeded by the seed: 96 iterations, each a random legal vtype (SEW 8-64, LMUL mf8-m8, ta/tu, ma/mu), AVL 0, 1, 2, VLMAX-1, VLMAX, above 2*VLMAX or random, masked or unmasked, an LMUL-aligned vd group (v0 when unmasked) and vs2 any register outside it (v0 included, also under `v0.t`), with random, all-ones, sparse or dense masks; every element of the vd group (tail elements unchanged or, under ta, all ones; unchanged at vl = 0) and every other register is checked in scalar code (and so compared); one iteration in 16 each runs vd not aligned, `v0.t` with vd = v0, or `vill` set, which must trap and change nothing. `-DVIOTA_VSTART=1` / `-DVIOTA_OVERLAP=1` are programs of their own below; about 720,000 records |
| `viota_sweep` | the same program with `-DVIOTA_SWEEP=1`: every combination of the 22 legal vtypes, tu/ta, mu/ma, unmasked/`v0.t` and 8 AVL classes (0, 1, 2, VLMAX-1, VLMAX, all ones, VLMAX+1, random), 1,408 in all, legal encodings only, vs2 an odd register (not LMUL-aligned) in 6 of 8 iterations and v0 in 1 of 8; each run is one chunk of 88 combinations (SEED mod 16). `sw/core-tests/viota_sweep_directed` runs all 1,408 on the core |
| `viota_vstart` | `viota` with `-DVIOTA_VSTART=1`: half the iterations run `viota.m` after `csrw vstart` (1-64), which must raise an illegal-instruction exception, change no register and keep `vstart` (RVV 1.0 sec. 15.8). Fails on the RTL before `fd22878` |
| `viota_overlap` | `viota` with `-DVIOTA_OVERLAP=1`: half the iterations use a vs2 inside the vd group (reserved by sec. 15.8 / 5.2), which Spike and Slopcore (since `913bc0a`) reject as an illegal instruction |
| `vf_nanbox` | the f-register scalar of every `.vf` instruction: NaN-boxed at SEW=32, raw at SEW=64, reserved at SEW 8/16; 28 scalars (boxed and unboxed singles, NaN payloads, doubles, near-boxed patterns, PRNG) x 12 vtypes with random ta/ma, AVL, frm, mask and data; f-register producers followed by a `.vf` after 0-3 instructions; vtype changes right before a `.vf`; self-checked against spec values; about 178,000 records |
| `vfcvt_sew16` | FP conversions at SEW 16 and 8 without Zvfh/Zvfhmin: the six int16 <-> f32 conversions run, every form with a 16-bit FP operand and every FP form at SEW=8 traps; random data, mask, frm, ta/ma and AVL over e16 mf4-m4 and e8. Fails on the RTL before `1eac727` |
| `pmp` | PMP matching (priority, NA4/NAPOT/TOR boundaries, partial matches of 8-byte accesses, L in M) for every access kind in M, M+MPRV (MPP S and U), S and U: scalar loads/stores of 1-8 bytes (compressed, misaligned), AMO, LR/SC, FP, every vector addressing mode, fetches straddling PMP words, Sv39 PTE reads and A/D write-backs; a sweep of fixed configurations, then 24 random iterations (odd seeds end with locked entries); about 800,000 records and 8,000 traps per run. Fails on the RTL before `3ae351d` |
| `pmp_whole64` | `pmp` with `-DPMP_WHOLE64`: also `vl1re64.v`/`vl2re64.v`, whose 8-byte elements an NA4 entry or a TOR boundary can split. Fails on the RTL before `9bdd552` |

### What Spike and random programs have found

The October runs of riscv-dv and these programs, with every root cause:
[`evidence/riscv-dv-8-2026-10-22/`](evidence/riscv-dv-8-2026-10-22/SUMMARY.md).

- **Core: `viota.m` with a mask register not aligned to LMUL trapped**
  (illegal instruction, e.g. `viota.m v24, v5, v0.t` at LMUL 2). The
  legality check treated vs2 as an LMUL group; it is one mask register.
  Fixed in `63a50a5`; `vec_directed` test 25 fails on the earlier RTL.
  Review (branch `8-dvfix-viota`): `viota`, the 1,408-case
  sweep (`viota_sweep`, `viota_sweep_directed`) and
  `viota_cases_directed` (hand-computed results: the spec's examples,
  LMUL 1-8, vl = 0 and VLMAX, vs2 = v0 under `v0.t`, back-to-back
  producers and consumers, the illegal encodings) pass on Spike and on
  the fixed RTL and fail without the fix
  (`evidence`).
- **Core: `vstart` != 0 did not make `viota.m` and its class illegal**
  (older than `63a50a5`). RVV 1.0 requires an illegal-instruction
  exception for `vstart` != 0 on `viota.m`, `vcpop.m`, `vfirst.m`,
  `vmsbf/vmsif/vmsof.m`, `vcompress.vm` and every reduction; Spike
  raises it, Slopcore executed all of them from `vstart` (`viota.m` counted
  from 0 at element `vstart`). The programs of riscv-dv never wrote `vstart`
  before them; the `viota.m` review found it. Fixed in `fd22878`, which
  also holds such an instruction in EX while a vector load/store that
  consumes `vstart` is in MEM (without that, the check saw the old
  `vstart` and trapped). `vstart_illegal_directed` (23 instructions,
  masked, `vstart` = vl and > vl, `vstart` kept by the trap, `vstart` = 0
  runs, an instruction right behind a load/store that consumes `vstart`)
  and `viota_vstart_directed` fail without it (exit `0x7fffffe`, cases
  1-26; exit 257); without the EX hold, case 31 fails.
- `viota.m` with vs2 inside the vd group is reserved; Spike raises an
  illegal-instruction exception. Before `63a50a5` Slopcore trapped an
  unaligned vs2 in the group through the alignment rule (e.g.
  `viota.m v8, v9` at LMUL 2) and ran an aligned one (`viota.m v8, v8`);
  after it, none trapped. Since `913bc0a` all do, as on Spike
  (`viota_overlap_directed`, `viota_overlap`).
- **Core: `.vf` scalars at SEW=32 were not NaN-box checked in the moves**
  (`vfmv.v.f`, `vfmv.s.f`, `vfmerge.vfm`, `vfslide1up/down.vf` took the low
  half of an f register that does not hold a NaN-boxed single; RVV
  requires the canonical NaN, as the FPU-computed `.vf` forms already
  did). Fixed in `63a50a5`; `fpvec_directed` test 11 fails on the
  earlier RTL. Both were found by the random RVV program in its first
  run (8 of 8 seeds), after rounds 1-3 had passed 1,500 runs with the
  fixed vector program.
- **Core: the int16 <-> f32 conversions trapped at SEW=16** (older than
  `63a50a5`). Zve32f/Zve64d define every vector FP instruction whose FP
  operands are EEW=32/64, so `vfwcvt.f.x(u).v` and
  `vfncvt.(rtz.)x(u).f.w` are legal at SEW=16 without Zvfh; Spike runs
  them, Slopcore rejected every FP instruction at SEW < 32. Found by the
  `.vf` review (`vfcvt_sew16`, seeds 1-4 MISMATCH at the first
  `vfwcvt.f.x.v` at e16). Fixed in `1eac727` (legality, int16 sign
  extension, int16/uint16 saturation with NV alone);
  `vfcvt_sew16_directed` fails at test 1 without it.
- **Core: some instructions that do not exist ran like others** (MISC-MEM
  with a function above 1, where the cache-block instructions are, as a
  FENCE; ECALL, EBREAK, xRET and WFI with a register in the rs1 or rd
  field; SFENCE.VMA with an rd). The ISA leaves open what they do, but a
  program that tries `cbo.zero` to see whether it is there must not get
  "yes". Found by our own programs once they drew from every opcode;
  illegal since then, as on Spike (`make -C sim decoder` checks it too).
- An invalid `frm` (5-7): Spike traps every vector FP instruction, Slopcore
  only the ones that round. RVV 1.0 makes any vector FP instruction
  reserved then (`norm:V_inv_frm_rsv`), so both are allowed; the
  programs keep `frm` in 0-4.
- **Core: PMP decided an 8-byte access by its first 4-byte word.** The
  lowest-numbered entry that matches any byte of an access decides, and
  an entry that matches only part of the access fails it in every mode.
  With the 4-byte grain an NA4 entry or a TOR boundary can split an
  8-byte load, store, AMO, 64-bit vector element or PTE access; the core
  checked only the first word, so such an access passed or failed by
  that word alone, and always passed in M-mode. Found by the random
  privileged program (5 of 8 seeds: Spike faults an M-mode `ld` of a
  PTE that a TOR top splits). Fixed in `3ae351d`; the new core test
  `pmp_partial_directed` fails on the earlier RTL, and `vec_trap_directed`
  test 11, which set up its buffer with M-mode stores across such a
  boundary, was corrected (`37aa1d7`)
  (`evidence`).
  Review (`pmp`, `pmp_modes_directed`; Spike and Sail):
  whole-register loads with EEW=64 still checked their 8-byte elements
  byte by byte, so an element split by NA4/TOR did not fault in M and
  reported the first failing byte as `mtval` in S/U (Spike and Sail:
  the element address). Fixed in `9bdd552`: the first byte of each
  element of an 8-byte-aligned `vl<n>re64.v` is checked as the whole
  element; `pmp_whole64_directed` and `pmp_whole64` fail
  without it, and `vec_trap_directed` test 13 now expects the element
  address (`evidence`).
- Trace probe: vector registers were logged after a younger vector load
  had overwritten them (false `vslide1down.vx` mismatches); fixed in
  `862868c` (simulation only).
- Comparator: a vector register write logged by one side only was not
  compared (`34ddf8e`).
- LR/SC of different widths (`lr.w` then `sc.d` to the same address):
  Slopcore's SC fails (its reservation covers exactly the LR's 4 bytes),
  Spike's succeeds. Both are allowed: the SC may only succeed if the
  reservation set contains the bytes it writes, and the reservation
  set's extent is implementation-defined. Our programs give both the same
  width.
- Delegation: Slopcore keeps instruction/load/store access faults in M
  (its `medeleg` write mask), Spike can delegate them. That is the
  implementation's choice: `priv` delegates only what both can
  (`evidence`).
- Other implementation-defined behaviour the programs stay clear of:
  fractional LMUL with SEW > LMUL*ELEN (Slopcore supports it, Spike sets
  `vill`), AVL between VLMAX and 2*VLMAX (the spec allows vl < VLMAX),
  `vfredusum` ordering, stride-0 and unordered-indexed stores with
  repeated addresses, `vstart` != 0 on arithmetic; speculative A-bit
  updates (A is preset; D, whose update must be exact, is random), the
  priority of misaligned against page and access faults, a failing SC
  to a page without write permission, imprecise FS dirtying, WFI in U,
  ASIDLEN, mixed Svnapot groups, PMP entries that hide only some page table
  entries of a Svnapot group (the core may already hold all of it in its TLB).

### Limits (what the comparison does not check)

- Interrupts at a given time: Spike does not have the interrupt registers of
  `core_tb`, and its CLINT counts instructions, not cycles. ACT and the
  directed tests use those, and the generated programs with the test device
  compare only builds of the core with each other. Compared with Spike:
  S-level interrupts made pending by `mip` writes (SSIP/STIP/SEIP), with
  random delegation and enables, taken after MRET/SRET or after the CSR write
  that enables them.
- Not covered: debug mode (the core has none), PMP entry 0 in TOR mode.
- A fetch that fails in M-mode needs a locked PMP entry. The generated programs
  lock none; `pmp` and `pmp_whole64` do, with some seeds (one of them, 871849687,
  runs every night), and so does the directed test `pmp_modes_directed`.
- The DUT trace does not log load addresses or implicit CSR updates
  other than `fflags` (trap entry, xRET, `vl`/`vtype`/`vstart`,
  `vxsat`, hardware A/D updates); a wrong implicit update shows up only
  when software reads it back (the RVV program reads the vector CSRs
  every iteration; the privileged program's handlers read
  cause/epc/tval/status and it reads every test PTE back).

## The tests of the out-of-order core

The out-of-order core (#185) is what `slop_cpu` holds (#370). The tests compare it with
**the reference core**: `rtl/core/slop_core.sv`, the simpler core that came before it. It
runs the instructions in program order, and `+define+SLOP_INORDER` puts it into `slop_cpu`,
with the same ports and the same retire trace. The public F2 image has it. It has the
directed suites, interrupt sweeps, ACT and random programs of its own, and most
programs of the out-of-order core run on both and are compared (below). The simulators say
in their names what they hold:

| Simulator | Core |
|---|---|
| `soc_rtl_tb`, `soc_tb`, `fpga_top_tb`, `fpga_top_tb_w512`, `fpga_top_tb_f2`, `fpga_ocl_tb`, `slop_host_tb` | out-of-order |
| `core_tb`, `core_tb_...`, `soc_rtl_tb_inorder`, `fpga_top_tb_inorder`, `slop_host_tb_inorder` | reference |
| `..._fpga`, `..._oreg`, `..._vrforeg` | reference, with the F2 timing options, registered SRAM outputs or registered vector reads respectively |
| `core_tb_ooo`, `core_tb_ooo_fpga`, `soc_rtl_tb_ooo_fpga`, `fpga_top_tb_ooo_fpga`, `fpga_top_tb_f2_ooo_fpga` | out-of-order, all but the first with the structures of the F2 build |
| `fpga_ocl_tb_image` | out-of-order: the [files and defines](FPGA_F2.md#checking-the-build-without-vivado) that Vivado gets for the F2 image |

Each of them can be built with or without the [vector unit](CORE.md#with-or-without-the-vector-unit):
`make -C sim VECTOR=1 ...` puts it into `build/sim-v1`, `VECTOR=0` into `build/sim-v0`. With
neither it goes to `build/sim`, without the unit (one line in `rtl/core/slop_pkg.sv` decides). Examples and
benchmarks that need vectors are left out without the unit.

SDK examples, crypto library, second-level cache, Linux and benchmarks run on the first row.
Whether the time of the crypto library depends on secrets is a question to each core, so
`soc_rtl_tb_fpga` answers it for the one in the public F2 image. That core with the structures of
the F2 build also has the F2's memory map and a second-level cache tested
(`make -C sim fpgatop-l2-f2`). `make -C sim fpga-image` boots two programs on the F2 image as
the build scripts make it now. Resets in the middle of AES
(`make -C sim fpgatop-aes-reset`) run on the F2 build of both cores.

```sh
make -C sim ooo-core          # all four parts, including ooo-alone in full runs
make -C sim ooo-open          # one of its four parts; the others: ooo-alone, ooo-fpga, ooo-random
make -C sim ooo-fpga PART=2/4 # a quarter of the longest part, as in the Actions fallback
```

- **[`sim/ooo_tests.txt`](../sim/ooo_tests.txt)** lists the riscv-tests and directed
  programs, and only grows. [`run_ooo.sh`](../sim/run_ooo.sh) runs each of them on both
  cores: they must retire the same instructions with the same results, only at other
  times. The first difference is the bug. A few programs read the clock or are
  interrupted from outside; those only have to pass. The log has a line for every run, with
  its options, seed and cycles, so two runs of CI can be compared.
- **Parts**: with `PART=2/4` a job runs a quarter of the list, with the same seeds. Every run is
  in exactly one part (`sim/test_run_ooo.sh` checks this in `ooo-open`), and the parts are
  equally long, because [`sim/ooo_cycles.txt`](../sim/ooo_cycles.txt) knows the long programs. A
  new program need not be there: it counts as a short one.
- **Atomics and CSR instructions close to loads and stores**: `amo_window_directed` and
  `csr_window_directed`, about 1,700 short sequences that the assembler picks at random,
  the same ones in every run. Same bytes, same offset in another page, uncached memory,
  addresses and values that come late, wrong paths, page walks and D bits; SUM, MXR, MPRV
  and MPP between accesses that they allow or not, FS and VS, interrupts that the program
  makes for itself, and traps.
- **Mode changes and vector accesses with a neighbour at a set distance**:
  `mode_edges_directed` (FS and VS off and on, MPP with MPRV, `csrrwi` of `sstatus`,
  interrupts that a CSRRW makes possible) and `vec_atomic_directed` (an atomic in the last
  cycle of a vector load or store). They find five bugs that were put in on purpose and that
  the window tests above miss. Three of those went through the whole list.
- **Pages of 2 MiB** (#399): `big_pages_directed`. Blocks with one place in the table of the load
  pipe, a missing D bit, new frames, a block that becomes a table of 4 KiB pages, 4 bytes in it
  that the PMP denies, SUM, MXR and U mode, a block that can only be read, two address spaces.
- **The instruction cache** (#171): `icache_index_directed`. Pages whose addresses differ in bit 12, which
  picks the set: two virtual addresses for one page, a page that moves with SFENCE.VMA or with a write
  to `satp`, new code written through one address and run at another. A cache that took this bit from
  the virtual address fails it. `icache_size_directed` runs 56 KiB of code twice, and the second
  time nothing may be missing.
- **Cycles** (#399): `wait_cycles_directed` reads `mcycle`. Compare and swap, LR and SC, an AMO whose result
  is needed, and lists over 128 pages may take only so long.
- **A failing SC right behind the FPU**: `sc_fp_directed`, 256 cases with multiplies and
  empty cycles between them. The SC ends in one cycle and must not touch a result that
  still has to be read.
- **Interrupts after a number of cycles** hit the reference core and this one at different
  places. So the list says in which part of a program they have to come, in per cent of
  the cycles that it takes without one.
- **Random programs** ([below](#our-own-random-programs)), on five builds and settings.
- **Page tables in uncached memory** (#345). In `spec_walk_io_directed` the last table of some
  pages is a device that counts its reads, and only wrong guesses lead there, in nine ways:
  the count must stay 0. At the end the program does go there, and the walk must read it. The
  reference core fails this one. `walk_uncached_directed` has all its tables in uncached memory
  and must get through: 40 pages of code, wrong guesses, an instruction in two pages, A and D
  bits, page faults, and a table that the PMP forbids.
- **Loads on a wrong path** (#178). In `spec_load_directed` a return is guessed wrong, and behind its
  call lies a load of a page that the core knows, but that may not be read there: a page of S-mode
  from U-mode, a page of the user without SUM, one that can only be executed without MXR, with
  MPRV, without a page table entry, a page or half of one that the PMP forbids, also inside a block
  of 2 MiB, and a device. The bus must not read there. In seven more cases it may be read, and
  there the bus has to: else the test would see nothing.
- **Vector instructions right behind others**: `vec_follow_directed`, each case with 0 to
  8 instructions in between. The head starts one in the last cycle of the other and has
  read its operands before; results, legality and order are what can go wrong then. Some
  of the others take 64 elements, so that the next one has to wait for them, and three
  that wait are illegal: each must trap and do nothing. What decides that (`vtype`,
  `vstart`, `frm`) changes right before them, in both directions.
- **Segment loads and stores** (#387): `vseg_legal_directed`, each number of fields with
  each LMUL. More than 8 registers trap, and so do registers past v31.
- **Reserved vector encodings** (#318): `vreserved_directed`, 35 of them that differ in one or
  two fields from an instruction, such as `vsub` with an immediate or `vmv1r.v` with a mask,
  with groups of one and of eight registers. Each must trap with itself in `mtval` and change
  nothing, and the instructions next to them must not trap. `make -C sim decoder` goes through
  all of OP-V and all FP and vector loads and stores.
- **Masked stores that trap inside a word** (#149): `vls_mask_fault_directed`. The elements of
  a 64-bit word move together, and here the first ones are inactive. The PMP denies half of the
  word, or its page is not mapped: `tval` and `vstart` must be those of the first active
  element that faults, nothing behind it is written before the handler has repaired it, and
  then all is.
- **The front end** (#155) has three programs for what its tables may get wrong: a page
  that goes away (`judge_directed`) or moves to a place with other permissions
  (`verdict_directed`) in the very cycle in which fetch asks for it, both without
  SFENCE.VMA, and a jump with a wrong target behind a full queue (`fetch_queue_directed`).
- **How much runs side by side** is a switch: `+slop_slower=` and the bits of `slower_t`
  ([`slop_ooo_pkg.sv`](../rtl/ooo/slop_ooo_pkg.sv)) in hex. `00`, the default:
  everything that the window can take. `ff`: every instruction alone, loads and stores at
  the head. `1f`: loads and stores go through memory queue and store queue, all else is
  alone. `80`: as `00`, but no user of a load starts
  [before the load has its data](OOO_DESIGN.md#the-early-wakeup-of-loads).
  `+slop_slower_random` draws new bits in every cycle. The programs must pass with all of
  these; if one fails, setting bits finds the class that is to blame.

## Our own random programs

[`tools/random-programs`](../tools/random-programs/main.cpp) writes random
programs, runs them on builds of the core and on Spike, and compares every
retired instruction. A program takes a few seconds.

```sh
make -C sim random-programs                    # seeds 1-20, three programs each
make -C sim random-programs SEEDS=7            # one seed again, SEEDS=100-199 for more
make -C sim random-programs SPIKE=~/opt/spike/bin/spike    # compare with Spike too
make -C sim random-directed SPIKE=~/opt/spike/bin/spike    # the programs written by hand
```

Each seed gives three programs:

- **Two that fill the window** ([`generate.cpp`](../tools/random-programs/generate.cpp),
  #193). An out-of-order core goes wrong where several instructions meet at
  the right distance. So these are put together from blocks made for one
  situation each: long chains of dependent instructions, wrong guesses inside
  wrong guesses, loads and stores of all sizes in the same 64 bytes, divides
  next to short instructions, traps, interrupts, CSR writes and FENCE.I with
  a lot of unfinished work before them, and code that a store changes. FP,
  SC, AMO, CSR and `vset*` instructions follow each other with multiplies in
  between, so that results wait for their turn to be written. Vector
  instructions are among all of these in some blocks, and in one kind of block
  their loads and stores overlap with scalar ones. The
  second one also reads and writes a test device that counts accesses, and
  gets timer interrupts at any time; Spike has neither and does not run it.
- **One with every instruction in every mode**
  ([`isa.cpp`](../tools/random-programs/isa.cpp), #254), out of 24 or more
  pieces. Before each, M-mode draws the mode, the page
  tables (4 KiB, 64 KiB and 2 MiB pages, reserved bits, D bits that the core
  sets), three PMP entries that may also hide the page tables, the traps and
  interrupts that go to S-mode, the interrupts that are pending, and
  `mstatus` (MPRV, SUM, MXR, TVM, TW, TSR, FS, VS). The piece is a stream of
  random instructions from tables of all that the core has: every size and
  every way to address memory for vectors, all SEW and LMUL, masks, tail and
  mask policies, misaligned accesses, results that go to `x0`, loops closed
  by every kind of branch, HINTs, CSRs, calls of pages that may not be
  there, and instructions that do not exist. Handlers in M and S read what
  the trap left behind and go on behind the instruction.

All builds must retire the same instructions with the same results, stores
and traps: the reference core, the same with a single lane and its FPGA version.
`make -C sim ooo-random` compares the out-of-order core and its FPGA version with
the reference core in the same way. A mistake that all of them share shows only
against Spike, with one exception:
[`reserved.cpp`](../tools/random-programs/reserved.cpp) lists what exists in
each opcode, from the ISA manual, and no build may retire anything else. Of the vector
encodings, those next to an instruction, such as `vsub` with an immediate, are drawn by name.
If a program fails, the first difference is printed and its files stay in
`build/random-programs`. The rules for Spike are those of
[Comparison rules](#comparison-rules) above, and the programs stay clear of
the same implementation-defined behaviour.

**A program that misses the hard situations proves nothing**, so both kinds
are counted, and a run of 20 seeds or more fails if something never happened:

- The core model ([CORE_MODEL.md](CORE_MODEL.md)) replays the first two as
  an out-of-order core with two lanes and 32 instructions in flight, and the run
  prints how often each situation came up.
- For the third, [`coverage.cpp`](../tools/random-programs/coverage.cpp)
  reads the trace: which instructions and CSRs, each trap from each mode to
  each mode, each reason for a page fault or an access fault, sizes of pages,
  SEW and LMUL, rounding modes and flags, each kind of branch taken forwards,
  backwards and not at all, units whose result went to `x0`, and opcodes with
  encodings that do not exist. All counts are in
  `build/random-programs/counts.txt`.

Every eligible PR runs `ooo-random` with vectors and seeds 1–4. The scalar
worker runs seeds 1–10 and the reference worker runs seeds 1–20 on three
builds when selected. These checks run without Spike. The [nightly Spike
run](../scripts/aws-ci/spike.sh) takes seeds 1–100 and 100 more selected by
UTC date. It also runs the [programs written by hand](#programs-written-by-hand)
with three seeds on the reference builds, the out-of-order core and its FPGA
version. After a change of the generator, run
`make -C sim random-programs SEEDS=1-100 BUILDS=core_tb` once: a program that
ends on no core would fail every night.

## What the out-of-order core must promise

The checks above see a mistake only when a wrong result retires. These
promises are checked in every cycle of every simulation instead, and name
the block that broke them. Each block of the core (#185,
[OOO_DESIGN.md](OOO_DESIGN.md)) brings its own, as assertions in its own file;
the last column says which ones also get a proof in `tb/formal`. Rename, the
ALU queues, the slow queue, the memory queue, the reorder buffer and the store
queue have theirs already, the rest comes with each ticket.

| Promise | Where | Also proven |
|---|---|---|
| Whatever the tables and predictors of fetch say, decode gets the instructions of the path that the program takes from the last redirect on, up to the first wrong guess, each with its own address and number | front end (#155): done, `slop_ooo_fetch.sv`, `ooo_fetch_tb.cpp` | no |
| Fetch asks only for words that translation and PMP allow, and never has more on its way than it has places for | front end (#155): done, `slop_ooo_fetch.sv`, `ooo_fetch_tb.cpp` | no |
| Rename gets the instructions of one path of the program, in order and each once. After a wrong guess the next one is from the right path | decode (#188) | no |
| Decode sends invalid instructions, fetch faults, AMOs, LR/SC, system instructions, FP arithmetic and vector instructions to the head. Scalar FP loads and stores normally use the memory queues. | decode (#192) | routing of a single instruction, `fv_ooo_decode.sv`. The head checks privilege and dynamic legality later. |
| The first instruction in the head queue starts exactly when its operands, ordering and the previous instruction permit it. A flush blocks the start. | head (#192) | `fv_ooo_head.sv`, with vectors off and on. This checks the decision given the registered waits, booking state and answers from other units. Allocation of free places, correctness of those answers and effects after the handoff are separate checks. |
| Instructions retire in program order, each once, and none that a wrong guess or a trap has removed | reorder buffer (#188) | done, `fv_ooo_rob.sv` |
| An instruction retires only when it is done, and nothing younger than a trap retires with it | reorder buffer (#188) | done, `fv_ooo_rob.sv` |
| Nobody is told too early that nothing older can fail any more | reorder buffer (#188) | done, `fv_ooo_rob.sv` |
| A place in the reorder buffer is given out again only after the cycle in which its instruction retired | reorder buffer, rename (#188, #189) | done, `fv_ooo_rob.sv` and `fv_ooo_rename.sv` |
| Every physical register is in exactly one place: it belongs to a name since the last commit, or it is in the ring of the others. Also in the cycle of a flush | rename (#189) | done, `fv_ooo_rename.sv` |
| Each name stands for the register of its last writer in the window, and after a flush for that of the last one that retired | rename (#189) | done, `fv_ooo_rename.sv` |
| No register is written twice before it is given out again, and none is read before it is written, or from the wrong bank | registers and ALUs (#189): done, `slop_ooo_exec.sv` | `fv_ooo_exec.sv` checks selection of the named bank. Ownership, readiness and single writes across the window remain simulation checks. |
| An instruction in a queue leaves it once: started or removed, never both, never neither | each issue queue (#190, #191) | yes; ALU queues done, `fv_ooo_iq.sv`; slow queue done, `fv_ooo_slow.sv`; memory queue done, `fv_ooo_mem.sv` |
| An instruction that has started without its operands does nothing: no result, report, redirect or request, and it starts again when they are there | registers and ALUs, every queue (#190) | ALU, memory and slow queues done. `fv_ooo_exec.sv` checks `came_o` for bets on actual registers, including the two-cycle load announcement and its cancellation on a flush. The load pipe must supply the right data on success. |
| Only instructions with all operands start, the oldest first where the queue says so | each issue queue (#190, #191) | yes; ALU queues, slow queue and memory queue done |
| An instruction that was removed announces no result: its register number may belong to another one by now, and the queues believe every announcement | load pipe, slow units (#190, #191) | slow units done, `fv_ooo_slow.sv`; load pipe done, `fv_ooo_mem.sv` |
| No queue takes an instruction when it is full | each queue (#188, #190, #191), rename (#189) | yes; ALU queues and slow queue done: a new one never gets a place in use, if rename counts right; that it does is done too, `fv_ooo_rename.sv` |
| A load gets each byte from the youngest older store that writes it, else from the cache | load pipe and store queue (#191) | yes; store queue done, `fv_ooo_sq.sv`. Both together: simulated, `ooo_pair` |
| A load never reads memory before an older access of the head that it has to wait for | memory queue and store queue (#350): done, `fv_ooo_mem.sv`, `fv_ooo_sq.sv`. That the head names each such access in time: checked in every cycle, `slop_ooo_core.sv` | both queues |
| A store reaches the cache only after it retired, in program order | store queue (#191) | done, `fv_ooo_sq.sv` |
| A load that has to wait is ready again after 16 cycles at the latest, also when an event was missed. It never tries again without a reason, so that stores get their cycle in the D$ | memory queue (#191) | done, `fv_ooo_mem.sv` |
| Only an instruction that nothing older can remove may start a page walk (#350), and there is one question for a page at a time | load pipe (#191): done, `fv_ooo_mem.sv`. That the MMU does not walk for the others: `mmu-random` | done |
| Two instructions whose pages have one place in the small TLB do not push each other out for ever | load pipe (#350) | done, `fv_ooo_mem.sv` |
| A page in the small TLB counts with the other value of SUM or MXR only if it is allowed there, too | MMU (#350): simulated, `mmu-random`, `ooo_mem`, `page_ask_directed`, `vm_mode_directed` | no |
| A block of 2 MiB is in the load pipe only if page table, PMP and memory map say the same for all of it, and it never lets a store pass whose D bit is missing | MMU and PMP (#399): simulated, `mmu`, `mmu-random`, `csr`, `ooo_mem`, `big_pages_directed`. The PMP table against its rule: checked in every cycle, `slop_csr.sv` | no |
| No two lines of a set have the same 8 tag bits that pick the way | new data cache (#191) | done, `fv_ooo_dcache.sv` |
| A device sees an access only from an instruction that nothing older can remove any more, exactly once, in program order. Fetch and the page walks for fetch obey the same rule | head: done, `slop_ooo_head.sv` (#188). Fetch: done, `ireq_spec_o`. A page walk for fetch: done, `walk_guess_o` of `slop_mmu.sv` (#345). That the D$ then asks no device: `fv_ooo_dcache.sv`. That a walk is called certain only if the oldest instruction needs it: simulated, `ooo_fetch`, `mmu-random`, `spec_walk_io_directed`. In the reference core a page walk does not wait | the D$ |
| CSRs, `fflags`, `instret`, the LR reservation and the D bits of page tables change only for instructions that retire: at the head, when nothing older can fail any more. A bits may also change for a page walk of fetch | CSRs, `instret`, reservation: done, `slop_ooo_head.sv`. D bits: done, for the head `slop_ooo_core.sv`, for the load pipe `slop_ooo_mem.sv`. That a load behind the instruction sees them, that a load before a store does not, and A bits behind a FENCE: done for the load pipe, `fv_ooo_mem.sv` (#350); `dbit_directed` and `page_ask_directed` (#367). That a removed store sets none, because its look never becomes a walk: `mmu-random` and `page_ask_directed`. `fflags`: done, the FPU starts only for an instruction that nothing older can remove, `slop_ooo_head.sv` (#192) | no |
| The load pipe reads the result of the head: it is there in time, also when the FPU has booked before it was done, and it stays, also when a slow unit took its cycle. An atomic books before it knows if its result comes in time, and says so in M2 (#399) | head: done, `slop_ooo_head.sv` (#188, #192) | no |
| Something retires at least every 100,000 cycles, not counting those in which memory has not answered. WFI does not sleep | `slop_cpu.sv` (#188, #370) | no |

`tb/sv/slop_ooo_checks.sv` looks at the whole core once more, from outside. It
is bound to `slop_ooo_core` and is no part of the hardware. It runs in every
simulation of this core that takes its files from `CPU_RTL` in `sim/Makefile`. Two
do not: the F2 image as Vivado gets it (`make -C sim fpga-image`, built with
`SYNTHESIS`), and the simulation of the image in XSIM. It keeps books of its own
from the wires between the blocks and asks no block for its opinion, except the
reorder buffer for who can still fail:

- **Order**: each instruction that retires is the next one of the program. After
  a branch that is where it really went, after a flush where that leads. A trap
  names the instruction that is next.
- **Registers**: a register has one user from rename until the next writer of
  the same name retires, or until a flush. Every operand names the last writer.
  Nothing retires before its register is written.
- **Devices**: memory that is not cached is read and written only for the head
  or the page walker, when nothing older can fail. What did it is not removed
  after that, and a scalar access does it once, but an AMO reads and writes. Fetch,
  and a page walk for fetch, go there only for the next instruction of the program.
  That is also when fetch may call its walk certain. The device sees the older stores
  of the program first.
- **Page walks for data**: only an instruction that nothing older can remove asks
  for one, also if the tables are cached. A store or an atomic, which may set a D
  bit, asks only when the older stores are written.
- **Stores**: the cache gets each store of the window once, after it has
  retired, in program order, with the address, bytes and data that the program
  gave it. A load behind a FENCE that names devices and orders
  writes before reads waits for the stores before the FENCE.

A new block is ready when bugs planted in it are found: by its proof, by its
assertions, or by the random programs.
