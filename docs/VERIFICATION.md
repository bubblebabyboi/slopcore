# Verification

How the Slopcore core is checked, and where the evidence lives. The
compliance claims (riscv-tests, ACT, TestFloat) and their evidence are
in [`COMPLIANCE.md`](COMPLIANCE.md) and [`evidence/`](evidence/README.md);
the gates are listed in [`../AGENTS.md`](../AGENTS.md) (`make test`,
`make lint`, `make core-test`, `make riscv-tests`, ACT).

| Flow | What it checks | Entry point |
|---|---|---|
| Unit and directed core tests | each RTL unit, then directed asm (`sw/core-tests`) on the [reference core](#the-tests-of-the-out-of-order-core), with coverage | `make core-test` |
| **The core against the reference core** | riscv-tests, directed asm and random programs: both must retire the same instructions | `make -C sim ooo-core` ([below](#the-tests-of-the-out-of-order-core)); every pull request |
| riscv-tests | upstream rv64ui/um/ua/uf/ud/uc/mi/si `-p-`, on the reference core with random bus timing, and on the core | `make riscv-tests`; `make -C sim ooo-riscv-tests` |
| ACT (riscv-arch-test) | signatures vs the Sail reference, per extension | `scripts/build_act4_core.sh`, `sim/run_act_core_par.sh` ([`sw/act4-core`](../sw/act4-core/README.md)) |
| Linux boot | OpenSBI and Linux 6.12 to user space on the RTL SoC, no kernel error or warning and no failed driver in the log | `sim/run_linux_boot.sh` |
| **Full regression** | Linux boot and all of ACT, each on the core and on the [reference core](#the-tests-of-the-out-of-order-core), and on the FPGA version of each; the whole directed suites with the caches on and off, on the reference core and its FPGA version | CI on demand: `.github/workflows/full-regression.yml` (next section) |
| **Formal proofs** | single units, for every input and any length of time | `make -C sim formal` (this page); CI `.github/workflows/formal.yml` when one of them changes |
| TestFloat | the FPU against SoftFloat | `scripts/testfloat_fpu_vectors.sh` |
| **riscv-dv vs Spike** | random programs on the reference core; every retired instruction compared with Spike | `make -C sim riscv-dv` (this page); nightly/manual CI `.github/workflows/riscv-dv.yml` |
| **Our own random programs** | every instruction in every mode, and what is hard for an out-of-order core: the same instructions retire on the core, on three builds of the reference core and on Spike | `make -C sim random-programs` for the reference core, `ooo-random` for the core (this page); every pull request, and nightly with Spike |

## Full regression

The checks that take too long for every pull request run on GitHub's
runners when asked for. Any branch can have them:

- on a pull request: set the label `full-regression`. It runs then, and
  again on every push while the label is there;
- on a branch: `gh workflow run full-regression.yml --ref <branch>`.

The last job, `Full regression`, is green only if every other job is.
Its summary page lists the jobs with their times.

| Job | Fails when |
|---|---|
| `Linux boot` (default: the core; ooo-fpga: with the structures of the F2 build; inorder: the reference core; fpga: the F2 build, which has the reference core) | Linux 6.12 does not reach `SLOP_LINUX_BOOT_OK`, or the console shows an oops, a warning, or a driver or initcall that failed (`BAD` in `sim/run_linux_boot.sh` has the exact patterns; four initcalls for hardware the SoC does not have are expected to fail). The kernel comes from the release named in the workflow, the device tree from the branch |
| `ACT` (two jobs per shard) | a test outside `waivers.txt` fails, a test did not run, or a listed suite has no test. Each shard runs on the core and its FPGA version, and on the reference core and its FPGA version |
| `directed` | a directed test fails. Five jobs: caches on with random bus timing and caches off, each on the reference core and on its FPGA version; and `core-xinit`, where every register and input that nobody sets starts with a random value |

`sw/act4-core/suites.txt` lists the ACT suites and their shards; to test
one more extension, add it there. The ELFs are cached until the list, the
core's ACT configuration, `tools/act-tests`, `tools/act-generator` or a tool
version changes. A cache made on `main` serves every branch, so after such a
change run the workflow once on `main`. 2,155 of the 2,729 tests are not files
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
make -C sim formal                   # everything
make -C sim formal PROOFS="dcache"   # one unit; JOBS=4 for more at a time
make -C sim formal LARGE=1           # also the sizes that take many minutes (CI: on main)
```

| Unit | Proven for every input sequence |
|---|---|
| `slop_fifo` | every byte comes out once, in order; count and flags are right |
| `slop_bus_arb` | transactions of the two caches never mix; every answer goes to the cache that asked |
| `slop_dcache`, of the reference core | a load gets what the last store before it wrote, through store buffer, look-ahead, misses and the write-back buffer; FENCE.I leaves memory up to date; a device access reaches the bus exactly once, in order, and behind every write-back before it |
| `slop_bpred` in the reference core | a branch keeps its number from IF to MEM; every lookup uses exactly the directions before it, also after a wrong guess or a trap; training changes only what was read for that branch |
| `slop_bpred` in the core, with 16 branches | the same when they turn out wrong in any order, one inside the other; a branch that commits trains with its real direction and its own address ([what is assumed](#the-direction-predictor-with-16-branches)) |
| `slop_tlb2` | a hit is what the last walk of this page found, and no SFENCE.VMA for the page came since, whatever comes in between in whatever cycle; a store never gets a page without D; an answer takes at most 4 cycles |
| `slop_ooo_iq` | every instruction that goes in leaves once, started or removed by a flush; the ALUs get what has started and nothing else; not before its operands are there; in each queue the oldest ready one first; whoever waits for what the queues name is ready exactly when the register is there. An instruction that starts on a bet leaves only if its operands came, and starts again if not |
| `slop_ooo_alu` | each of the 49 one-cycle operations gives the same result as `slop_alu` or `slop_bext` of the reference core |
| `slop_ooo_branch` | a branch is taken as the instruction set says; a JALR goes to the right address; a wrong guess is always noticed, and a right one never called wrong |
| `slop_ooo_mem` | every load and store that goes in leaves the queue once, unless a flush removes it, and then nothing of it comes out, nor of a result of another unit that was booked before; it starts only when its operand is there or announced, and a start whose operand has not come is no try; a load only after the first try of every older store, the oldest one first, and not while an access of the head before it holds it; no load or store while a CSR instruction before it may still change how it is translated; each try gets one answer; who has to wait can start again after 16 cycles at the latest, one that waits for a page also after every event that may help, and does so only if something has happened since; the data of stores leave in program order; only one that nothing older can remove may start a page walk or, as set now, ask for a line, and a store starts a walk only when all older stores are written and all older loads have their data; such a one gets its question for a page through, and nobody takes its page out of the small TLB before it was there; one whose walk wrote an A or D bit goes to the head, behind a flush |
| `slop_ooo_dcache` | a load gets what the last store before it wrote, or no hit, also in the cycles in which a store is written, a line comes or an old one goes; the head the same, also a word that was read before it asked; a store is taken once, and memory has it when CLEAN is over; no store comes between the walker's look at an entry and its write, nor between the two halves of an AMO, also while older stores wait; an answer that the head asked for ahead of time is the newest; no two lines of a set have the same bits that pick the way; a device is asked exactly once, behind every write-back before it; a line comes only for an access that is certain; the events for the counters come when a word is read, a store is written or a line is fetched, and at no other time |
| `slop_ooo_rename` | every source gets the register of the last instruction before it that writes it, also after a flush; a new register is used by nobody else, so none is ever lost; nobody gets a place that is not free, and nothing goes in behind a wrong branch or a stop instruction that is not over; each of the two lanes goes in as soon as it has all it needs and the one before it goes, too; a load or store goes to the head instead of its queue only if it is done again |
| `slop_ooo_rob` | instructions retire in program order, each once, as soon as they are done and cannot fail, and none with or behind one that failed; one cycle after a failed one was the oldest, all that is left is removed; whoever is told that nothing older can fail can rely on it; a place is free only after the cycle in which its instruction retired |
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

What the proofs do not say: they hold for the sizes in `run.cpp` (the cache
has 2 sets, 2 ways and 16-byte lines there, that of the reference core and that of the
core, the latter with 2 tag bits that pick the way instead of 8; the FIFO has up to 1,024 entries;
rename has a window of 8 places and 40 registers of each kind in a pull request,
and its real size, 32 and 64, only on main; all others have their real size, but the small TLB of the memory queue has only 2
pages there), and only simulation checks that the neighbours keep to the
assumptions. The cache variant with registered
SRAM outputs (`SLOP_SRAM_OREG`) has no proof.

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

## riscv-dv random-instruction regression vs Spike (issue #8)

For each (test, seed) the regression generates a random program with
riscv-dv, runs it on Spike and on the Verilated reference core, and compares the
two commit traces record by record: program counter, instruction bits,
privilege, every integer/FP/vector register write, CSR writes, stores,
and every trap. Both runs must also end the same way (HTIF `tohost` = 1).

It leaves with its Python (#254) once [our own random
programs](#our-own-random-programs) have run beside it for a week. The
directed programs of its test list stay; `make -C sim random-directed` runs
them already.

```
testlist.yaml ──> pygen (target slop) ──> test.S ──gcc──> test.elf
                                                              │
                       spike -l --log-commits <── test.elf ──> core_tb +slop_trace
                                │                                   │
                            spike.log                           dut.trace
                                └──────> rdv_trace.py compare <─────┘
                                     ref.csv / dut.csv (riscv-dv trace CSV)
                                     compare.txt, one row in results.csv
```

### Running it (sigil-verify)

```sh
cd ~/wt/8-riscv-dv                      # any checkout of this branch
source deps/env.sh                      # Verilator + riscv64-unknown-elf-gcc
scripts/build_spike.sh ~/opt/spike      # pinned Spike, once (idempotent)
export SPIKE=~/opt/spike/bin/spike      # or put spike on PATH
make -C sim riscv-dv                    # all supported tests, seeds 1,2,3
make -C sim riscv-dv TESTS=riscv_amo_test,riscv_b_ext_test SEEDS=1-10 JOBS=16
scripts/riscv_dv_regress.sh --list      # supported and excluded tests
scripts/riscv_dv_regress.sh --help      # all options
```

`make -C sim riscv-dv` builds `build/sim/core_tb` (the harness that runs
riscv-tests and ACT) if needed and calls `scripts/riscv_dv_regress.sh`,
which runs `scripts/riscv_dv_setup.sh` the first time (and whenever the
pygen patch, the core setting or the riscv-dv pin changes). `TESTS` is
only taken from the make command line (`sim/Makefile` has its own
`TESTS` list of directed programs); extra driver options go in
`RDV_ARGS`, e.g. `RDV_ARGS="--instr-cnt 1000 --keep"`. Keep `JOBS` at 16
or below on the shared machine. Generation dominates the run time:
pygen took 3 to 11 minutes (median 5) per 5,000- to 10,000-instruction
program on the busy c7i.8xlarge, Spike and the core a few seconds; the
full list (22 tests x 5 seeds) takes about 30 minutes with 12 jobs. The
four directed programs need no generation and take seconds each.

Useful driver options: `--instr-cnt N` (override every test's
`+instr_cnt`, for quick runs), `--out DIR` (default
`build/riscv-dv/run`), `--keep` (keep Spike logs and DUT traces of
passing runs too), `--core-tb PATH` (e.g. a harness built with another
Verilator), `--gen-mem-gb` (below), `--max-cycles`, `--max-instr`
(Spike's budget, below), `--gen-timeout`, `--sim-timeout`.

### CI (nightly and manual)

[`.github/workflows/riscv-dv.yml`](../.github/workflows/riscv-dv.yml)
runs the regression on a GitHub-hosted `ubuntu-24.04` runner (4 vCPUs,
16 GB): nightly (03:41 UTC) every supported test with seed 1 (the same
programs every night, so a red run after a change is a regression) and
seed 1000 + the run number (new programs every night), and on demand
(`workflow_dispatch`: tests, seeds, instruction count). Each seed gets
its own runner. It never runs
on push or pull_request and is not a required check: one program takes
minutes to generate. It installs apt Verilator 5.020 and the pinned
GCC toolchain of `compliance.yml`, builds Spike with
`scripts/build_spike.sh`, and caches the toolchain, Spike, and the
riscv-dv clone with the generator's venv. The step summary lists the
status counts and every failing (test, seed) with its first divergence,
and whatever these programs reached that our own did not;
the artifact holds `results.csv`, the log and the run directories of
the failures. A failure reproduces locally with `make -C sim riscv-dv
TESTS=<test> SEEDS=<seed>`.

### Generator memory

pygen needs far more memory than Spike or the core. Peak resident set
size per program, all generated tests x seeds 100000-100009 on
sigil-verify (`gen_rss_mb`):

| Test | pygen peak RSS |
|---|---|
| `riscv_amo_test` (randomizing the LR/SC and AMO streams) | 7.8-8.4 GiB (up to 9.0 GiB, 9,231 MiB, over the 65 seeds of rounds 2 and 3) |
| `riscv_mmu_stress_test`, `riscv_floating_point_mmu_stress_test`, `riscv_rand_instr_test` | 1.8-2.0 GiB |
| the other 14 generated tests | 0.9-1.8 GiB |

Started together, the ten seeds of `riscv_amo_test` need about 80 GiB;
sigil-verify has 61 GiB and no swap. In round 1 (seeds
100000-100009, 16 jobs, all ten `riscv_amo_test` generations started
within 90 s) the kernel's OOM killer stopped four of them: `GEN_FAIL`
with `pygen rc=-9`, `gen.log` ending at "Start generating 5000
instruction", no traceback, no program. A harness failure, not a core
result: no program existed for the core to run, and the four programs,
regenerated alone (pygen is deterministic), match Spike.

The driver therefore runs generations under a memory budget. Each
generation reserves its test's `gen_mem_gb` from `testlist.yaml` (10 for
`riscv_amo_test`; 2.5 for tests without the key, `DEFAULT_GEN_MEM_GB`
in `rdv_regress.py`) while pygen runs, and waits, in submission order,
until it fits in `--gen-mem-gb` (default 75% of `MemAvailable` when the
driver starts: about 44 GiB on an idle sigil-verify, so four
`riscv_amo_test` generations at a time; 0 turns the limit off). A
generation larger than the whole budget still runs, alone. Jobs are
queued seed by seed (every test's seed 1, then seed 2, ...), so the
seeds of one test are spread over the run. The budget is fixed at
start: pass a lower `--gen-mem-gb` when another job will start using
memory during the run. GB here are GiB.

pygen's peak resident set size goes into the `gen_rss_mb` column, the
driver prints the maximum per test at the end, and it prints a note
when a generation exceeds its test's `gen_mem_gb`. A pygen killed by
SIGKILL is reported as `pygen rc=-9 (SIGKILL: out of memory? ...)`:
check `dmesg` for an OOM kill, then lower `--gen-mem-gb` or raise the
test's `gen_mem_gb`.

### Results

`<out>/results.csv`, one row per (test, seed):

| Column | Meaning |
|---|---|
| `status` | `PASS`, `MISMATCH`, `DUT_TIMEOUT`, `DUT_FAIL`, `GEN_FAIL`, `SPIKE_FAIL` (below) |
| `first_divergence` | first differing record: index, pc, instruction, Spike's disassembly, and each differing field (`x: dut {...} ref {...}`, `store: ...`, `csr 0x300 (mstatus): ...`, `cause: ...`) |
| `ref_records`, `dut_records` | records compared (up to and including the `tohost` store) |
| `dut_cycles`, `gen_s`, `spike_s`, `dut_s` | core cycles to `tohost`, wall-clock seconds per step |
| `gen_rss_mb` | pygen's peak resident set size (MiB) |
| `dir`, `asm`, `elf`, `spike_log`, `dut_trace`, `ref_csv`, `dut_csv`, `report` | artifacts of the run |

| Status | Meaning |
|---|---|
| `PASS` | traces match and both sides wrote `tohost` = 1 |
| `MISMATCH` | the core finished, but its trace diverges from Spike's |
| `DUT_TIMEOUT` | `core_tb` reached `--max-cycles` (or `--sim-timeout`); `first_divergence` says where the traces split, if they did |
| `DUT_FAIL` | `core_tb` reported a failing `tohost` value or crashed |
| `GEN_FAIL` | pygen or the assembler failed (`gen.out`, `gcc.out`); `pygen rc=-9` is usually an out-of-memory kill ("Generator memory") |
| `SPIKE_FAIL` | Spike failed or did not end with `tohost` = 1 (a generator or config problem, not a core bug) |

Each run directory holds `<test>_0.S`, `<test>.elf`, `gen.log`
(pygen's log with the randomized configuration), `spike.log`,
`dut.trace`, `ref.csv`/`dut.csv` (riscv-dv trace CSV, the format of
`scripts/riscv_trace_csv.py`, so riscv-dv's own
`scripts/instr_trace_compare.py` can read them too) and `compare.txt`
(the first divergence with the four records before it). Triage
starts there; a single comparison can be re-run by hand:

```sh
sim/riscv-dv/rdv_trace.py --elf T.elf --spike spike.log --dut dut.trace
```

Generation is deterministic: pygen seeds Python's `random` from its
`--seed`, which the driver derives from the test name and the seed
(`gen_seed` column, CRC32 of the name plus the seed; with the bare seed
every test would draw the same boot mode). A failing (test, seed)
reproduces with `TESTS=<test> SEEDS=<seed>`. The seed also seeds
`core_tb`'s random bus latency/backpressure (`--mem-lat 1:6 --mem-gap 2
--mem-ready 70 --mem-seed <seed>`, as in `make riscv-tests`).

### Pins and versions

| Item | Version |
|---|---|
| riscv-dv | chipsalliance/riscv-dv `0d71c2b666dec48dde0b804a2138426da56aa252` (master, 2026-09-21); cloned to `third_party/riscv-dv` (git-ignored, never modified) |
| Generator | riscv-dv's Python generator (pygen, `run.py --simulator pyflow` equivalent): no SystemVerilog simulator is available. Copied to `build/riscv-dv/gen` and patched with [`sim/riscv-dv/patches/pygen-slop.patch`](../sim/riscv-dv/patches/pygen-slop.patch) |
| Python | 3.12.3 (Ubuntu 24.04), venv `build/riscv-dv/venv` with [`sim/riscv-dv/requirements.txt`](../sim/riscv-dv/requirements.txt) (pyvsc 0.9.1.10086043874, pyboolector 3.2.4.20240823.1, pyucis 0.1.3.7162246580, PyYAML 6.0.3, bitstring 5.0.0, ...) |
| Spike | riscv-isa-sim master `2c300cd90eb74bb79f3fcdd58596a6f8d842d01c` (1.1.1-dev, 2026-10-21) with its `berkeley-softfloat-3` submodule at `32eb3295`, built into `~/opt/spike` on sigil-verify; [`scripts/build_spike.sh`](../scripts/build_spike.sh) builds this pin (CI uses it) |
| Toolchain | `deps/` riscv64-unknown-elf GCC 16.1.0 (`g6afcc4f6d`), binutils 2.47 (`scripts/install_deps.sh --gcc15`); CI: the same release from riscv-collab `2026.08.27` (as `compliance.yml`) |
| DUT simulator | Verilator 5.048 (`deps/`); the trace probe also lints and builds with 5.044 (macOS) and 5.020 (Ubuntu apt, used by CI) |

### Generator configuration (target `slop`)

[`sim/riscv-dv/target/slop/riscv_core_setting.py`](../sim/riscv-dv/target/slop/riscv_core_setting.py),
installed into the pygen copy by the setup script. What Slopcore
implements against what riscv-dv's pygen can generate:

| Slopcore | Generated | Notes |
|---|---|---|
| RV64I, M, A, F, D | yes | groups RV32/RV64 I, M, A, F, D |
| C (Zca, Zcd) | yes | RV32C, RV64C, RV32DC (`c.fld`/`c.fsd`...) |
| Zcb | via the assembler | programs are assembled with `-march=rv64gc_zba_zbb_zbc_zbs_zbkb_zcb`, so eligible instructions get Zcb encodings |
| Zbb, Zbs, Zbc, Zbkb `pack`/`packh` | yes, `riscv_b_ext_test` | pygen only has the draft-0.92 B extension (one RV32B group). The draft instructions that were ratified with unchanged encodings are generated, with the ratified mnemonics (patch D); the dropped draft instructions are in `unsupported_instr` |
| Zba, Zbb/Zbs RV64 W forms, Zbkb (rest), Zbkc, Zbkx, Zkne, Zknd, Zknh, Zicond | no | not in pygen; covered by the directed `slop_bitmanip_crypto_test` (operands from a PRNG seeded per seed) |
| RVV 1.0 Zve64d, VLEN 512 | no | pygen has no vector instruction classes; covered by the random directed `slop_vector_test` (random vtype, AVL, operands and data per seed; below) |
| M/S/U | yes | all three boot modes: `+boot_mode` where the test asks for one, otherwise random per (test, seed) as in SV (patch V). pygen does not delegate traps (`gen_delegation_instr` is a TODO), so in its tests every trap is handled in M-mode; delegation is covered by the random directed `slop_priv_test` (below) |
| Sv39 (+Svnapot, Svadu) | no (`SATP_MODE = BARE`) | pygen cannot build page tables (`create_page_table` is a TODO upstream); covered by `slop_priv_test` |
| PMP, 16 entries, G=0 | opened, not tested by pygen | pygen's PMP setup is a TODO; [`user_init.s`](../sim/riscv-dv/user_extension/user_init.s) opens entry 0 (NAPOT, RWX, whole PA space) so S/U code can run. `slop_priv_test` programs random NA4/NAPOT/TOR entries |
| S-level interrupts, delegation | no | `slop_priv_test`: SSIP/STIP/SEIP made pending by M-mode `mip` writes, random `mideleg`/`mie`/`medeleg`/`sstatus.SIE` |
| misaligned loads/stores trap | yes | `riscv_unaligned_load_store_test`; the generated handler skips the access and resumes (patch AE), about 2,000 misaligned traps per run |
| read-only `misa` | yes | `MISA_VALUE` (patch C) makes the generator write Slopcore's value, which Spike (writable misa) keeps |
| CSRs | init only | free-running counters (cycle/time/instret) are left out of `implemented_csr`: they differ between RTL and an ISS by construction. pygen's random CSR instruction never constrains the CSR address, so random CSR instructions stay off (as in upstream pygen) |

pygen at this pin is a partial port of the SV generator and has bugs
that stop generation or make programs wrong. The setup applies fixes A
to Z and AA to AE, each described in the
[patch header](../sim/riscv-dv/patches/pygen-slop.patch). In groups:

- generation fails: Python 3.12 (`imp`), wrong `randrange` bounds,
  enum/string mix-ups in instruction selection, an AMO stream that
  cannot be constructed, unsatisfiable register picks, a
  multiprocessing hang on any generator error, no SSTATUS/SIE model;
- programs do not assemble: load/store offsets the encodings cannot
  hold, `la zero`, compressed FP loads/stores printed with integer
  registers, a missing S-mode trap handler section;
- programs are wrong or end early: S/U boots that silently stayed in
  M-mode and no random boot mode; operand fields shared between
  instruction copies (loads through another stream's base register);
  load/store addresses off by one and a mis-indented "unaligned" branch
  (misaligned accesses in every test); loops whose counter update and
  branch were unconstrained or used one register for counter and limit
  (endless loops); `ra`/`jal` destinations that overwrite the trap
  handlers' stack pointer; no ebreak handler and no ECALL-from-S/U
  dispatch; the AMO stream drawing from every instruction, and LR/SC
  without base-register constraints or with mismatched widths;
  `+enable_b_extension` ignored by most B groups; every misaligned-access
  exception ending the test in `test_done` (AE: the Slopcore target's
  handler skips the access, since the core traps every misaligned
  access).

Before these fixes, at 10,000 instructions every test with a
load/store stream failed to assemble, and most of the rest ended within
a few hundred instructions at a misaligned access or the first ebreak.
Sub-programs (the call stack) are not implemented in pygen at all:
every test runs with `+num_of_sub_program=0`.

### Reference model configuration (Spike)

```
spike --isa=rv64imafdcbv_zicsr_zifencei_zicntr_zbc_zbkb_zbkc_zbkx_zkne_zknd_zknh_zicond_zcb_zvl512b_svnapot_svadu \
      --priv=msu --triggers=0 --pmpregions=16 --pmpgranularity=4 --wfi-as-nop \
      -l --log-commits --log=spike.log --instructions=N test.elf
```

| Slopcore | Spike setting |
|---|---|
| RV64IMAFDC, B (Zba/Zbb/Zbs), Zbc, Zbkb/c/x, Zkn, Zicond, Zcb | ISA string above. With it Spike's `misa` reads `0x8000_0000_0034_112F`, the value Slopcore's read-only `misa` returns (checked on both) |
| RVV Zve64d, VLEN 512, ELEN 64 | `v` (Zve64d + Zvl128b) plus `_zvl512b`; Spike 1.1.1-dev takes VLEN from the ISA string (there is no `--varch`) |
| M/S/U | `--priv=msu` |
| 16 PMP entries, G=0 | `--pmpregions=16 --pmpgranularity=4` |
| no debug triggers (Sdtrig CSRs read 0) | `--triggers=0` |
| A/D bits set by the page walker (Svadu semantics, always on) | `svadu` in the ISA string; Spike then updates A/D when `menvcfg.ADUE` = 1, which `slop_priv_test` sets (pygen programs run with satp Bare and never touch `menvcfg`) |
| misaligned loads/stores trap | no `zicclsm` in the ISA string (Spike emulates misaligned accesses only with it) |
| WFI completes like a NOP | `--wfi-as-nop` |
| RAM at `0x8000_0000` | Spike's default 2 GiB at `0x8000_0000`; programs are linked there (riscv-dv `scripts/link.ld`) and `core_tb` loads ELF segments at their physical addresses. Spike's boot ROM (5 instructions at `0x1000`) is skipped by the comparison, which starts at the ELF entry |

`--instructions=N` is a safety limit, and Spike charges it in steps of
5,000 instructions (`sim_t::INTERLEAVE`): a trap ends the current step
early, so every trap can cost up to 5,000 of the budget, and at the
limit Spike exits 0 without writing `tohost` (reported as `SPIKE_FAIL`,
"did not write tohost within its --instructions budget"). The default
budget is 2,000,000 (`--max-instr`); a trap-heavy test sets its own with
`spike_max_instr` in `testlist.yaml` (`riscv_unaligned_load_store_test`:
40,000,000 for about 2,000 traps).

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

`sim/riscv-dv/rdv_trace.py` turns both logs into the same records and
compares them in order; the first difference is reported.
[`tools/random-programs/compare.cpp`](../tools/random-programs/compare.cpp)
does the same for our own programs, up to the endless loop at their end:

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
- Spike's trace is cut after its first store to `tohost`; the DUT trace
  must contain exactly the same records up to that point.

The comparator was checked against corrupted DUT traces (a dropped
record, changed x/f/vector/CSR/store values, a changed privilege or trap
cause, a missing `fflags` update, a dropped vector register write): each
is reported as `MISMATCH` at the right record.

### Test list

[`sim/riscv-dv/testlist.yaml`](../sim/riscv-dv/testlist.yaml) lists
every riscv-dv built-in test at the pin (`yaml/base_testlist.yaml` and
the `target/*/testlist.yaml` lists) once, either with the options it
runs with or with `excluded:` and the reason. Changes for all runnable
tests: `+num_of_sub_program=0`, `gen_test: riscv_instr_base_test` with
the directed streams spelled out (pygen's `riscv_rand_instr_test`
hard-codes 5 sub-programs), and the streams pygen does not implement
(`riscv_hazard_instr_stream`, `riscv_multi_page_load_store_instr_stream`,
`riscv_mem_region_stress_test`) dropped.

Supported (18 generated + 12 directed):

| Test | Source list | Notes |
|---|---|---|
| `riscv_arithmetic_basic_test` | base | M-mode, no load/store/branch |
| `riscv_rand_instr_test` | base | load/store, loop, hazard and jal streams |
| `riscv_jump_stress_test` | base | `riscv_jal_instr` x20 |
| `riscv_loop_test` | base | `riscv_loop_instr` x20 (needs patches O/P) |
| `riscv_no_fence_test` | base | pygen never emits FENCE in random streams anyway |
| `riscv_illegal_instr_test` | base | 5 illegal instructions per 1000 |
| `riscv_ebreak_test` | base | about 50 breakpoint exceptions per run, each resumed by the handler (patches E, AC) |
| `riscv_unaligned_load_store_test` | base | Slopcore traps misaligned accesses; the handler skips each one and resumes (patch AE; SV riscv-dv and pygen end the test at the first): about 2,000 load/store-misaligned traps and 200,000 records per run |
| `riscv_mmu_stress_test` | base | load/store stress in a random boot mode; satp Bare |
| `riscv_machine_mode_rand_test` | rv64gc | |
| `riscv_privileged_mode_rand_test` | rv64gc | random boot mode (patch V) |
| `riscv_u_mode_rand_test` | rv32imc_sv32 | U-mode |
| `riscv_non_compressed_instr_test` | rv32imc | assembled without C/Zcb |
| `riscv_amo_test` | rv64gc | LR/SC and AMO streams (needs patches G-M, R) |
| `riscv_floating_point_arithmetic_test` | rv64gc | F/D, M-mode |
| `riscv_floating_point_rand_test` | rv64gc | |
| `riscv_floating_point_mmu_stress_test` | rv64gc | satp Bare |
| `riscv_b_ext_test` | rv32imcb | ratified subset of draft B |
| `slop_bitmanip_crypto_test` | Slopcore, directed | Zba/Zbb/Zbs W forms, Zbkb/c/x, Zkn, Zicond; 300 PRNG iterations seeded by the seed (`-DRDV_SEED`) |
| `slop_hint_test` | Slopcore, directed, random | HINT encodings, seeded by the seed: 200 blocks of 24 random HINTs written to memory and run after FENCE.I with PRNG data in the registers: 32-bit rd = x0 forms of LUI, AUIPC, OP-IMM (incl. the Zicbop prefetch encodings), OP (incl. M and the Zbb funct7 0x20 forms), OP-IMM-32, OP-32; FENCE with random pred/succ, fm and the ignored rs1/rd fields; 16-bit C.NOP with nzimm, C.ADDI with imm 0, C.LI/C.LUI/C.MV/C.ADD with rd = x0, C.SLLI with rd = x0 or shamt 0, C.SRLI/C.SRAI with shamt 0; about 250,000 records |
| `slop_priv_test` | Slopcore, directed, random | privileged architecture, seeded by the seed: 128 iterations, each with random Sv39 test mappings (4 KiB leaves with random V/R/W/X/U/G/D and backing page, sometimes a reserved PTE bit; a whole Svnapot 64 KiB group; a 2 MiB leaf, sometimes misaligned; a non-leaf with reserved bits), random PMP entries 0-2 (NA4, NAPOT 8 B-16 KiB, TOR) over the page tables and backing pages, random `medeleg`/`mideleg`/`mie` and pending SSIP/STIP/SEIP, random `mstatus` (MPP S or U, TVM, SUM, MXR, FS, SIE, SPIE, SPP, MPIE); then one random load, store, AMO, LR, FP load, fetch, EBREAK, S CSR read or SFENCE.VMA in S or U; handlers in M and S log cause/epc/tval/status, the iteration ends by ECALL; hardware D updates (`menvcfg.ADUE`) read back each iteration; about 110,000 records and 300 traps per run |
| `slop_vector_test` | Slopcore, directed, random | RVV, seeded by the seed: 24 iterations, each a random legal vtype (SEW 8-64, LMUL mf8-m8, ta/ma), AVL in [0, VLMAX], vxrm, frm and data with corner values; loads/stores of every addressing mode (unit-stride, strided incl. negative and zero stride, indexed, segment, fault-only-first, mask, whole-register); integer, fixed-point, widening/narrowing, extension, mask, permutation, reduction and FP (SEW 32/64) arithmetic, masked and unmasked; CSRs read back and all 32 vector registers stored and reloaded each iteration; about 82,000 records |
| `slop_viota_test` | Slopcore, directed, random | `viota.m`, self-checking, seeded by the seed: 96 iterations, each a random legal vtype (SEW 8-64, LMUL mf8-m8, ta/tu, ma/mu), AVL 0, 1, 2, VLMAX-1, VLMAX, above 2*VLMAX or random, masked or unmasked, an LMUL-aligned vd group (v0 when unmasked) and vs2 any register outside it (v0 included, also under `v0.t`), with random, all-ones, sparse or dense masks; every element of the vd group (tail elements unchanged or, under ta, all ones; unchanged at vl = 0) and every other register is checked in scalar code (and so compared); one iteration in 16 each runs vd not aligned, `v0.t` with vd = v0, or `vill` set, which must trap and change nothing. `-DVIOTA_VSTART=1` / `-DVIOTA_OVERLAP=1` are the next two entries; about 720,000 records |
| `slop_viota_sweep_test` | Slopcore, directed, sweep | the same program with `-DVIOTA_SWEEP=1` (testlist `asm_defs`): every combination of the 22 legal vtypes, tu/ta, mu/ma, unmasked/`v0.t` and 8 AVL classes (0, 1, 2, VLMAX-1, VLMAX, all ones, VLMAX+1, random), 1,408 in all, legal encodings only, vs2 an odd register (not LMUL-aligned) in 6 of 8 iterations and v0 in 1 of 8; each run is one chunk of 88 combinations (RDV_SEED mod 16). `sw/core-tests/viota_sweep_directed` runs all 1,408 on the core |
| `slop_viota_vstart_test` | Slopcore, directed, random | `slop_viota_test` with `-DVIOTA_VSTART=1`: half the iterations run `viota.m` after `csrw vstart` (1-64), which must raise an illegal-instruction exception, change no register and keep `vstart` (RVV 1.0 sec. 15.8). Fails on the RTL before `fd22878` |
| `slop_viota_overlap_test` | Slopcore, directed, random | `slop_viota_test` with `-DVIOTA_OVERLAP=1`: half the iterations use a vs2 inside the vd group (reserved by sec. 15.8 / 5.2), which Spike and Slopcore (since `913bc0a`) reject as an illegal instruction |
| `slop_vf_nanbox_test` | Slopcore, directed, random | the f-register scalar of every `.vf` instruction: NaN-boxed at SEW=32, raw at SEW=64, reserved at SEW 8/16; 28 scalars (boxed and unboxed singles, NaN payloads, doubles, near-boxed patterns, PRNG) x 12 vtypes with random ta/ma, AVL, frm, mask and data; f-register producers followed by a `.vf` after 0-3 instructions; vtype changes right before a `.vf`; self-checked against spec values; about 178,000 records |
| `slop_vfcvt_sew16_test` | Slopcore, directed, random | FP conversions at SEW 16 and 8 without Zvfh/Zvfhmin: the six int16 <-> f32 conversions run, every form with a 16-bit FP operand and every FP form at SEW=8 traps; random data, mask, frm, ta/ma and AVL over e16 mf4-m4 and e8. Fails on the RTL before `1eac727` |
| `slop_pmp_test` | Slopcore, directed, random | PMP matching (priority, NA4/NAPOT/TOR boundaries, partial matches of 8-byte accesses, L in M) for every access kind in M, M+MPRV (MPP S and U), S and U: scalar loads/stores of 1-8 bytes (compressed, misaligned), AMO, LR/SC, FP, HLV/HLVX/HSV, every vector addressing mode, fetches straddling PMP words, Sv39 PTE reads and A/D write-backs; a sweep of fixed configurations, then 24 random iterations (odd seeds end with locked entries); about 800,000 records and 8,000 traps per run. Fails on the RTL before `3ae351d` |
| `slop_pmp_whole64_test` | Slopcore, directed, random | `slop_pmp_test` with `-DPMP_WHOLE64`: also `vl1re64.v`/`vl2re64.v`, whose 8-byte elements an NA4 entry or a TOR boundary can split. Fails on the RTL before `9bdd552` |

Excluded (18), with the reason recorded in the test list:

| Test | Reason |
|---|---|
| `riscv_rand_jump_test` | jumps among sub-programs; pygen has none |
| `riscv_ebreak_debug_mode_test` | debug mode: Slopcore has none, pygen's debug ROM is a TODO |
| `riscv_full_interrupt_test` | needs interrupts raised at the same instruction on the core and on Spike (riscv-dv's UVM irq agent); `core_tb` raises them at a cycle, Spike's CLINT counts instructions. Needs a lockstep flow. Interrupts made pending by software (`mip` writes) are covered by `slop_priv_test` |
| `riscv_csr_test` | `gen_csr_test.py` needs a per-field CSR description of Slopcore; upstream runs it RTL-only (`no_iss`) |
| `riscv_pmp_test` | pygen's PMP configuration (`riscv_pmp_cfg`, `+pmp_*`) is not ported; random PMP entries are in `slop_priv_test`, PMP is also covered by ACT |
| `riscv_hint_instr_test`, `riscv_rand_test` (ml) | pygen's HINT generation fails to solve for every seed tried (`evidence`); HINT encodings run in `slop_hint_test` |
| `riscv_misaligned_instr_test` | for IALIGN=32 cores; with C no misaligned-fetch exception can occur |
| `riscv_invalid_csr_test` | pygen's CSR instruction does not constrain the address; random addresses hit the counters |
| `riscv_sfence_exception_test` | pygen never emits SFENCE.VMA in random streams |
| `riscv_page_table_exception_test` | no page tables in pygen (upstream runs it with 0 iterations); page-table exceptions (permissions, reserved bits, misaligned superpages, PMP on PTE reads) are in `slop_priv_test` |
| `riscv_vector_*` (4 tests) | no vector instructions in pygen; see `slop_vector_test` |
| `riscv_zbb_zbt_test` | Zbt is not ratified; Slopcore does not implement it |
| `riscv_load_store_shared_mem_test`, `riscv_single_hart_test` | multi-hart target; Slopcore is single-hart |

### Results and findings

Evidence: [`evidence/riscv-dv-8-2026-10-22/`](evidence/riscv-dv-8-2026-10-22/);
every round, run count, root cause and waiver is in its
[`SUMMARY.md`](evidence/riscv-dv-8-2026-10-22/SUMMARY.md), and the "#8"
entries of [`evidence/README.md`](evidence/README.md) index the files.

| Round | Commit | Seeds | Runs | Result | Records |
|---|---|---|---|---|---|
| builder | `384d813`, `661c046` | 1-6 | 120 | 120 PASS | 1,354,066 |
| rounds 1-3 | `b86bc8d`-`84974af` | 100000-300039 | 1,500 | 1,496 PASS, 4 GEN_FAIL (generator OOM kills; PASS under the memory budget) | 16,533,928 |
| review: full list | `34ddf8e`, `e1c4338` | 1-5 | 200 | 200 PASS | 5,070,824 |
| review: directed programs | `ef27681` | 6-205 | 400 | 400 PASS | 21,417,310 |
| main merged into the branch | `adf4c97` | 1-5 | 100 | 100 PASS | 2,535,412 |
| review: full list with the PMP fix and `slop_priv_test` | `c98428b` | 1-5 | 105 | 105 PASS | 3,100,449 |
| review: the four directed programs | `37aa1d7` | 1-205 | 820 | 820 PASS | 97,111,729 |
| merge-ready: whole list (30 tests) x 1-3, vector programs x 4-16, PMP/privileged x 4-12 | `1eac727` | 1-16 | 208 | 208 PASS | 69,840,382 |

The full list on `c98428b` (21 tests then; 30 minutes with 12 jobs)
compared 12,645 traps and interrupts and 3.1 million records, with the
generated programs booting in M, S and U mode. Over its 205 seeds on
`37aa1d7` the privileged program took 67,826 traps: 17,212 S-level
interrupts (SSI, STI and SEI about equally), 12,209 page faults, 1,060
access faults, 5,216 illegal instructions, 809 breakpoints and 31,320
ECALLs; the RVV program ran 4,920 iterations over all 22 legal SEW/LMUL
pairs; the HINT program ran 984,000 HINTs. All 820 runs passed.

Rounds up to 3 ran the earlier directed programs (a fixed 53-record
vector program, one PRNG seed for the bit-manipulation program) and the
earlier `riscv_unaligned_load_store_test` (ended at its first
misaligned access); the privileged and HINT programs came with the
review.

Findings:

- **Core: `viota.m` with a mask register not aligned to LMUL trapped**
  (illegal instruction, e.g. `viota.m v24, v5, v0.t` at LMUL 2). The
  legality check treated vs2 as an LMUL group; it is one mask register.
  Fixed in `63a50a5`; `vec_directed` test 25 fails on the earlier RTL.
  Review (branch `8-dvfix-viota`): `slop_viota_test`, the 1,408-case
  sweep (`slop_viota_sweep_test`, `viota_sweep_directed`) and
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
  from 0 at element `vstart`). The riscv-dv programs never write `vstart`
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
  (`viota_overlap_directed`, `slop_viota_overlap_test`).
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
  `.vf` review (`slop_vfcvt_sew16_test`, seeds 1-4 MISMATCH at the first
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
  Review (`slop_pmp_test`, `pmp_modes_directed`; Spike and Sail):
  whole-register loads with EEW=64 still checked their 8-byte elements
  byte by byte, so an element split by NA4/TOR did not fault in M and
  reported the first failing byte as `mtval` in S/U (Spike and Sail:
  the element address). Fixed in `9bdd552`: the first byte of each
  element of an 8-byte-aligned `vl<n>re64.v` is checked as the whole
  element; `pmp_whole64_directed` and `slop_pmp_whole64_test` fail
  without it, and `vec_trap_directed` test 13 now expects the element
  address (`evidence`).
- Trace probe: vector registers were logged after a younger vector load
  had overwritten them (false `vslide1down.vx` mismatches); fixed in
  `862868c` (simulation only).
- Harness: pygen out-of-memory kills when ten `riscv_amo_test`
  generations ran at once (round 1; memory budget, `d02176b`; the amo
  estimate is 10 GiB since round 2 peaked at 9,231 MiB); Spike's
  `--instructions` budget is charged up to 5,000 per trap (per-test
  `spike_max_instr`, `a397c78`); Spike's CLINT raises MTIP after reset
  (`slop_priv_test` sets mtimecmp to the maximum).
- Comparator: a vector register write logged by one side only was not
  compared (`34ddf8e`).
- LR/SC of different widths (`lr.w` then `sc.d` to the same address):
  Slopcore's SC fails (its reservation covers exactly the LR's 4 bytes),
  Spike's succeeds. Both are allowed: the SC may only succeed if the
  reservation set contains the bytes it writes, and the reservation
  set's extent is implementation-defined. pygen picks the LR and SC
  widths independently (so does the SV generator); patch R pairs them
  so the regression only checks architecturally defined outcomes. Seen
  in a 300-instruction smoke run of `riscv_amo_test` seed 3 before the
  patch
  (`compare report`).
- Delegation: Slopcore keeps instruction/load/store access faults in M
  (its `medeleg` write mask), Spike can delegate them. That is the
  implementation's choice: `slop_priv_test` delegates only what both can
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

### Limits (what this regression does not check yet)

- Interrupts at a given time: `riscv_full_interrupt_test` needs
  interrupts raised at the same instruction on both sides (a lockstep
  flow), and Spike does not have the interrupt registers of `core_tb`.
  Those are used by ACT and the directed tests. Compared here: S-level
  interrupts made pending by `mip` writes (SSIP/STIP/SEIP), with random
  delegation and enables, taken after MRET/SRET or after the CSR write
  that enables them (`slop_priv_test`).
- Address translation is exercised by the directed `slop_priv_test`
  only: the generated tests run with satp Bare, so no random instruction
  stream runs under Sv39. Not covered: debug mode, random CSR accesses
  (`riscv_csr_test`), sub-programs, PMP entry 0 in TOR mode (locked PMP entries and MPRV:
  `slop_pmp_test`).
  ACT, riscv-tests `-v-` and the directed core tests cover parts of
  these.
- V, Zba/Zbk*/Zkn/Zicond and HINTs come only from directed programs:
  random operands and (for V) random vtype/AVL, but a fixed instruction
  order; no vector traps (faulting elements, `vstart`) in them.
- The DUT trace does not log load addresses or implicit CSR updates
  other than `fflags` (trap entry, xRET, `vl`/`vtype`/`vstart`,
  `vxsat`, hardware A/D updates); a wrong implicit update shows up only
  when software reads it back (the RVV program reads the vector CSRs
  every iteration; the privileged program's handlers read
  cause/epc/tval/status and it reads every test PTE back).
- CI: the workflow has not run on GitHub yet (`workflow_dispatch` needs
  it on the default branch); its steps were replayed on sigil-verify.

## The tests of the out-of-order core

The out-of-order core (#185) is what `slop_cpu` holds (#370). The tests compare it with
**the reference core**: `rtl/core/slop_core.sv`, the simpler core that came before it. It
runs the instructions in program order, and `+define+SLOP_INORDER` puts it into `slop_cpu`,
with the same ports and the same retire trace. The F2 image build still uses it. It has the
directed suites, interrupt sweeps, ACT, riscv-dv and random programs of its own, and most
programs of the out-of-order core run on both and are compared (below). The simulators say
in their names what they hold:

| Simulator | Core |
|---|---|
| `soc_rtl_tb`, `soc_tb`, `fpga_top_tb`, `fpga_top_tb_w512`, `fpga_top_tb_f2`, `fpga_ocl_tb`, `slop_host_tb` | out-of-order |
| `core_tb`, `core_tb_...`, `soc_rtl_tb_inorder`, `fpga_top_tb_inorder`, `slop_host_tb_inorder` | reference |
| `..._fpga`, `..._sky130`, `..._fakeram45` | reference, as for the F2 image and the chips; also `..._oreg` |
| `core_tb_ooo`, `core_tb_ooo_fpga`, `soc_rtl_tb_ooo_fpga` | out-of-order, the last two with the structures of the F2 build |

SDK examples, crypto library, second-level cache, Linux and benchmarks run on the first row.
Whether the time of the crypto library depends on secrets is a question to each core, so
`soc_rtl_tb_fpga` answers it for the one in the F2 image. The F2 build, whose core comes from
`SLOP_SOC_DEFINES` in [`rtl/slop_soc_files.mk`](../rtl/slop_soc_files.mk), also has its memory
map and second-level cache tested (`make -C sim fpgatop-l2-f2`), and AES after a reset.

```sh
make -C sim ooo-core          # all that it passes so far: CI runs this for every pull request
make -C sim ooo-open          # one of its four parts; the others: ooo-alone, ooo-fpga, ooo-random
```

- **[`sim/ooo_tests.txt`](../sim/ooo_tests.txt)** lists the riscv-tests and directed
  programs, and only grows. [`run_ooo.sh`](../sim/run_ooo.sh) runs each of them on both
  cores: they must retire the same instructions with the same results, only at other
  times. The first difference is the bug. A few programs read the clock or are
  interrupted from outside; those only have to pass.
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
- **A failing SC right behind the FPU**: `sc_fp_directed`, 256 cases with multiplies and
  empty cycles between them. The SC ends in one cycle and must not touch a result that
  still has to be read.
- **Interrupts after a number of cycles** hit the reference core and this one at different
  places. So the list says in which part of a program they have to come, in per cent of
  the cycles that it takes without one.
- **Random programs** ([below](#our-own-random-programs)), on five builds and settings.
- **Vector instructions right behind others**: `vec_follow_directed`, each case with 0 to
  8 instructions in between. The head starts one in the last cycle of the other and has
  read its operands before; results, legality and order are what can go wrong then. Some
  of the others take 64 elements, so that the next one has to wait for them, and three
  that wait are illegal: each must trap and do nothing. What decides that (`vtype`,
  `vstart`, `frm`) changes right before them, in both directions.
- **Segment loads and stores** (#387): `vseg_legal_directed`, each number of fields with
  each LMUL. More than 8 registers trap, and so do registers past v31.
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
retired instruction. It is C++ and a few seconds of work per program; riscv-dv
needs Python and minutes. Both run every night for a week, then riscv-dv
goes (#254).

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
each opcode, from the ISA manual, and no build may retire anything else.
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
  `build/random-programs/counts.txt`. `COVERS=DIR` counts the traces of
  another run too (riscv-dv with `--keep`), and fails if only they reached
  something.

Every pull request runs seeds 1-20, without Spike. The nightly run
(`riscv-dv.yml`) takes seeds 1-100 and 100 new ones, and the twelve
[directed programs](#test-list) with two seeds, on these three builds, on the
out-of-order core and its FPGA version, and on Spike. So after a change of the
generator, run `make -C sim random-programs SEEDS=1-100 BUILDS=core_tb` once: a
program that ends on no core would fail every night.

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
| No instruction that is illegal, an AMO, LR or SC, or needs a CSR, the FPU or the vector unit goes into the window: the head does it | decode (#192) | no |
| Instructions retire in program order, each once, and none that a wrong guess or a trap has removed | reorder buffer (#188) | done, `fv_ooo_rob.sv` |
| An instruction retires only when it is done, and nothing younger than a trap retires with it | reorder buffer (#188) | done, `fv_ooo_rob.sv` |
| Nobody is told too early that nothing older can fail any more | reorder buffer (#188) | done, `fv_ooo_rob.sv` |
| A place in the reorder buffer is given out again only after the cycle in which its instruction retired | reorder buffer, rename (#188, #189) | done, `fv_ooo_rob.sv` and `fv_ooo_rename.sv` |
| Every physical register is in exactly one place: it belongs to a name since the last commit, or it is in the ring of the others. Also in the cycle of a flush | rename (#189) | done, `fv_ooo_rename.sv` |
| Each name stands for the register of its last writer in the window, and after a flush for that of the last one that retired | rename (#189) | done, `fv_ooo_rename.sv` |
| No register is written twice before it is given out again, and none is read before it is written, or from the wrong bank | registers and ALUs (#189): done, `slop_ooo_exec.sv` | no |
| An instruction in a queue leaves it once: started or removed, never both, never neither | each issue queue (#190, #191) | yes; ALU queues done, `fv_ooo_iq.sv`; slow queue done, `fv_ooo_slow.sv`; memory queue done, `fv_ooo_mem.sv` |
| An instruction that has started without its operands does nothing: no result, report, redirect or request, and it starts again when they are there | registers and ALUs, every queue (#190) | yes; ALU queues, memory queue and slow queue done. That what is said about the operands is right: checked in every cycle, `slop_ooo_exec.sv` |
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
| No two lines of a set have the same 8 tag bits that pick the way | new data cache (#191) | done, `fv_ooo_dcache.sv` |
| A device sees an access only from an instruction that nothing older can remove any more, exactly once, in program order. Fetch and the page walks for fetch obey the same rule | head: done, `slop_ooo_head.sv` (#188). Fetch: done, `ireq_spec_o`. A page walk for fetch does not wait yet, as in the reference core (#191) | no |
| CSRs, `fflags`, `instret`, the LR reservation and the D bits of page tables change only for instructions that retire: at the head, when nothing older can fail any more. A bits may also change for a page walk of fetch | CSRs, `instret`, reservation: done, `slop_ooo_head.sv`. D bits: done, for the head `slop_ooo_core.sv`, for the load pipe `slop_ooo_mem.sv`. That a load behind the instruction sees them, that a load before a store does not, and A bits behind a FENCE: done for the load pipe, `fv_ooo_mem.sv` (#350); `dbit_directed` and `page_ask_directed` (#367). That a removed store sets none, because its look never becomes a walk: `mmu-random` and `page_ask_directed`. `fflags`: done, the FPU starts only for an instruction that nothing older can remove, `slop_ooo_head.sv` (#192) | no |
| The load pipe reads the result of the head: it is there in time, also when the FPU has booked before it was done, and it stays, also when a slow unit took its cycle | head: done, `slop_ooo_head.sv` (#188, #192) | no |
| Something retires at least every 100,000 cycles, not counting those in which memory has not answered. WFI does not sleep | `slop_cpu.sv` (#188, #370) | no |

A new block is ready when bugs planted in it are found: by its proof, by its
assertions, or by the random programs.
