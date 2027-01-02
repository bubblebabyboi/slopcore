# Core model

How big should the parts of the out-of-order core be? Building each size in
RTL would take months. [`tools/core-model`](../tools/core-model) answers it
in seconds: a small C++ program that replays the instructions of a real run
and counts the cycles, once on the out-of-order core (#185) and once on the
[reference core](VERIFICATION.md#the-tests-of-the-out-of-order-core) of the tests, with
which the tables compare it. The preset for the reference core is called `today`: it was the
only core when the model was written. All speeds here are per clock cycle. What a size
does to the clock is not in the model: the circuits that decide it are built
alone (#187, [OOO_CIRCUITS.md](OOO_CIRCUITS.md)).

- [Run it](#run-it)
- [Replaying the scalar F2 configuration](#replaying-the-scalar-f2-configuration)
- [The sizes](#the-sizes)
- [Other choices](#other-choices)
- [Branch predictors](#branch-predictors)
- [Real programs](#real-programs)
- [How far to trust it](#how-far-to-trust-it)
- [What is modelled](#what-is-modelled)

## Run it

```sh
make -C tools/core-model check       # build and self-check, seconds, no simulator
tools/core-model/record.sh           # record the programs, about 5 minutes
tools/core-model/record.sh linux     # a part of a Linux boot, about 20 minutes
build/core-model/core-model run ooo2 lat=40 window=16,24,32 : build/core-model/traces/{coremark,programs}.trc.gz
```

`run` prints instructions per cycle, one line per configuration and one
column per program. An option with several values gives several lines, `+`
starts another configuration, `gain` prints percent against the first line,
`csv` prints CSV. Without arguments the program lists all presets and
options.

| Preset | What it is |
|---|---|
| `today` | the reference core, with the caches it had before #176 |
| `ooo2`, `ooo3`, `ooo4` | an out-of-order core with 2, 3 and 4 lanes and the sizes below |
| `design` | the 2-lane core of [OOO_DESIGN.md](OOO_DESIGN.md), with older [crypto timing](#crypto-timing) |
| `frost` | FROST, with the numbers from its documents, for comparison |

`record.sh` builds the benchmarks and the simulator, runs them, and keeps
only a packed trace, one to five bytes per instruction, in
`build/core-model/traces`. Nothing of that goes into git.

| Program | Instructions | Why |
|---|---:|---|
| CoreMark, Dhrystone | 5.2 M, 1.0 M | the usual scores |
| C kernels of `sw/bench/kernels` | 2.4 M | simple loops. The floating-point ones (`.fp`) and the vector ones (`.vec`) have their own columns and do not count in the mean |
| [`sw/bench/programs`](../sw/bench/programs/README.md): sort, tree, interp, lz, hash | 3.3 M | branches and loads that are hard to guess |
| the same with 10 to 20 times more data (`.l`) | 7.6 M | cache misses |
| Linux 6.12, 4 M instructions of the kernel start-up | 3.0 M measured | supervisor code, page tables, large code |

The mean is the geometric mean over all these programs. Memory answers after
40 cycles in all tables (`lat=40`). `large40` is the large run on an RTL with
that memory. It is only there for the comparison with the RTL.

## Replaying the scalar F2 configuration

The C++ model schedules instructions from an existing trace. Verilator runs
the RTL and supplies the trace and counters for comparison. A faster replay
shortens a model experiment. Only a routed design and a physical run can
establish the FPGA clock and release score.

The opt-in v1 presets follow the two-lane, out-of-order core at `cc01d6f5`
with the MMU enabled, vectors disabled, 64 KiB of instruction cache, 32 KiB
of data cache, four predictor tables and a 32-entry window. Each L1 can
fill one line at a time. The two fills can overlap (`misses=2 per_l1=1`).
Older presets keep the pooled limit (`per_l1=0`).

The F2 presets also fetch both 16-bit halves of a 32-bit instruction that
spans a cache line, even when a taken jump skips the rest of the second
line (`cross_line=1`). A second translation is needed at a page boundary.
The retired stream cannot reconstruct discarded speculative fetches.

With `csr_head=1`, ordinary trap and status register operations can wait
at the head of the instruction window while younger instructions enter.
A possible change to memory permissions holds younger memory operations.
The model conservatively restarts scalar fetch on status writes that may
change floating-point state. The trace records the source operand but
omits the prior status value, so these barriers remain an approximation.
Set `csr_head=0 cross_line=0` in a sweep to reproduce the earlier behavior.

| Preset | L2 in the RTL | L2 in the model |
|---|---|---|
| `f2-v1` | Absent | Off |
| `f2-v1-bypass` | 4 MiB with `--no-l2` | Off |
| `f2-v1-l2` | 4 MiB enabled | 4 MiB, 8 ways, 8 cycles |
| `f2-v2-l2` | 4 MiB enabled, 128 KiB L1D | 4 MiB, 8 ways, tree PLRU, 11 cycles |

Use **`f2-v2-l2`** for the [250 MHz D128 image](evidence/f2-250mhz-f79d7c66/README.md).
It retains two scalar lanes, Sv39, the 64 KiB instruction cache and a
three-cycle load. The data cache has 256 sets of eight 64-byte lines.
The load pipeline checks 32 large (2 MiB) translations alongside 128
small ones. On a miss in L2, the timed model takes the first invalid way
if available. Otherwise it follows the per-set tree in
[`slop_l2cache.sv`](../rtl/fpga/slop_l2cache.sv). Hits and fills
update the tree. The v2 preset requires eight L2 ways. Earlier timed
presets keep the global replacement counter.

For a reproducibility check, `memory f2-v2-l2` replayed the
[45 archived windows](evidence/l1-model-557/inputs.sha256) from Linux
boot, GCC, gzip, Python and SSH. All counters and cycle totals matched
the [earlier tree-PLRU experiment](https://github.com/bubblebabyboi/slopcore/blob/04fcb62af7d77f47ad56b27990d75c840bb52cd8/docs/evidence/cache-balance-557/tree.tsv)
at `icache=64 dcache=128 l2=4096 lat=84 l2lat=11 utlb2m=32`.
This checks agreement between models. The
[on-board comparison](evidence/f2-250mhz-f79d7c66/README.md) measures
the actual hardware.

Inspect settings and compare five **existing** replay pairs from the repository root.

```bash
make -C tools/core-model check
model=build/core-model/core-model
preset=f2-v1-l2
"$model" config "$preset"
MODEL="$preset" tools/core-model/replay_rtl.sh --show-config
p=build/core-model/rtl/$preset
"$model" accuracy "$preset" : "$p"/{boot,gcc,python,gzip,ssh} > accuracy.tsv
```

To capture a new set with the snapshots from `record_qemu.sh memory`, run
`MODEL="$preset" tools/core-model/replay_rtl.sh` without `--show-config`.
The v1 driver pairs `lat=40` with `--axi-lat 38:38`. V2 uses the separate
`build/sim-v0-d128` simulator and `--axi-lat 82:82`, carrying the same
two-cycle offset into the testbench as an assumption.

Each prefix names a packed `.trc.gz` file and its matching `.log`. The tool
checks one marked region, instruction count, cycle interval, L1 geometry,
L2 activity and successful termination before printing any rows. Tagged
captures require the same preset and successful trace packing and restore
check. The restore check compares the common prefix with QEMU and can stop
at an interrupt or divergence after a timer read. The model then uses the
RTL instruction stream. Older untagged captures appear as `legacy`.
Their logs cannot prove the exact hardware revision, bypass setting or
memory latency. Keep the source revision and input hashes with each run.

Signed cycle error is `100 × (model cycles / RTL cycles − 1)`. Positive
means the model took more cycles. The TSV includes IPC, raw counts, misses
per thousand instructions, interrupts and exceptions. Direction counts
exclude branches whose destination is hidden by a trap. RTL second-level
TLB hits and model page walks are distinct events. The report keeps them
separate. MMIO timing depends on recorded cycle gaps. The model approximates
the target buffers, large pages and speculative traffic. Older packed RTL
traces lack selective SFENCE.VMA operands. Repack the original text or
recapture before drawing conclusions about translation behavior.

### Modeling a faster core clock

V2 fits `lat=84` and `l2lat=11` to the
[250 MHz dependent-load measurements](evidence/l1-model-557/calibration.md)
from the earlier 32 KiB D-cache image. A load takes three cycles plus ten
for request, burst and replay on a miss. That gives 24 cycles for an L2 hit
and 97 for a bypassed access to memory. These are effective costs for
serial loads. The D128 preset assumes they carry over. Check them again
on the board after changing the clock, pipeline or memory path.

The [45-window sensitivity sweep](evidence/f2-clock-model-486/README.md)
holds the L2 hit cost fixed and varies external
latency. Keeping the entire 84-cycle cost fixed in nanoseconds gives
`round(84 × MHz / 250)`, or 90, 101 and 108 cycles at 266.67, 300 and
322.265625 MHz. Some of that cost may instead stay fixed in cycles.
Compare both assumptions on the same trace.

```bash
build/core-model/core-model memory f2-v2-l2 lat=84,90,101,108 : tools/core-model/tests/sort.trc.gz
```

For equal work, estimated throughput relative to 250 MHz is
`(MHz / 250) × (baseline cycles / candidate cycles)`. This calculation
cannot establish routed timing, Linux boot success or a CoreMark score.

### Comparing cache capacity

`memory` prints integer totals per trace from the out-of-order model. Each
row includes the complete list of overrides so configurations remain distinct.
For example, to compare two splits of 192 KiB of L1 on the same instructions,

```bash
build/core-model/core-model memory f2-v2-l2 \
  + f2-v2-l2 icache=128 dcache=64 : tools/core-model/tests/sort.trc.gz
```

Sum counts before computing IPC and misses per thousand instructions.
The model samples events at the boundaries of the marked intervals. A
successful refill counts once even if the request retried. When L2 is
enabled, its hits plus misses equal the L1 instruction and data misses
combined. With bypass, both L2 counts are zero. Dirty evictions count
displaced L1 lines. The model does not track dirty L2 lines or host flushes.
These totals cannot be compared directly to whole-boot write-back counters.

The model uses 64-byte lines, address-space tags and recorded virtual
addresses. Increasing the number of sets beyond 64 uses virtual bits above
the 4 KiB page offset. The corresponding physical index can differ on
hardware. The model cannot check synonyms, banking, access time or timing
closure. Vary `load` separately to test load-use latency.

The optional `utlb2m=32` adds the direct-mapped data translation table
for 2 MiB blocks alongside the 128 small entries. Use it with a nonzero
`utlb`. Setting `utlb=0` disables both fast tables. A large entry can
supply a page after eviction from the shared TLB. The RTL uses both
tables for a large mapping, including bare addresses. The model treats
machine mode as bare and uses its existing kernel address heuristic for
large pages. Traces do not give exact leaf sizes or effective MPRV state.
The v1 presets keep `utlb2m=0` for reproducibility. See the
[F2 pointer-chase comparison](evidence/l1-model-557/calibration.md)
for a separate set of settings derived from the board.
The [L1 cache comparison](evidence/l1-model-557/README.md) uses those settings
to test six instruction and data cache layouts with 4 MiB of L2.

### Checking the two L2 modes

After recording both `f2-v1-bypass` and `f2-v1-l2` from the same snapshots,
run the following from the repository root.

```bash
build/core-model/core-model compare-l2 build/core-model/rtl boot gcc python gzip ssh > l2.tsv
```

Each row compares the RTL and model cycle counts on the same instructions
within each capture. It also checks whether the two captures followed the
same path. The warm-up and measured columns give the number of consecutive
matching records from the start of each interval, the first difference and
the two PC/instruction pairs in hex (bypass first). Retirement timestamps may
differ. Trap flags, PCs, instructions, privilege and recorded operands such
as memory addresses must match. The stop marker's PC and trap flag also
determine the last instruction's outcome. A length difference or a mismatch in the
interrupt or exception counts also makes the pair `diverged`.

For a diverged pair the two IPC change columns describe different windows.
Treat these numbers as diagnostic only. An interrupt can change the path,
even with identical starting memory. The two fixed-trace columns isolate the model's
L2 change by running **each recorded stream** with both settings. Both use
`100 × (cycles with bypass / cycles with L2 − 1)`. Differences between these
estimates show how much the chosen stream matters. This check requires tagged
logs and does not verify the initial snapshot bytes. Retain input hashes.

### Historical check and replay speed

Five archived no-L2 runs of RTL `2855f893` used the following model settings.
These runs predate the current F2 configuration.

```bash
"$model" accuracy design pred=ahead:8192+early lat=40 icache=64 iways=8 \
  dcache=32 dways=8 used=1 tlb2=2048 fence=1 l2=0 : "$archive"/{boot,gcc,python,gzip,ssh}
```

| Workload | Instructions | RTL cycles | Model cycles | Signed error |
|---|---:|---:|---:|---:|
| Linux boot | 8,097,055 | 13,998,296 | 14,711,752 | +5.10% |
| GCC | 8,237,673 | 16,874,986 | 15,163,632 | −10.14% |
| Python | 8,002,827 | 9,429,020 | 10,889,226 | +15.49% |
| gzip | 8,112,133 | 20,625,016 | 20,053,348 | −2.77% |
| SSH | 8,006,620 | 11,529,539 | 11,572,539 | +0.37% |

Median absolute error was 5.10%. GCC and Python exceeded the proposed
10% limit for individual workloads in [#558](https://github.com/bubblebabyboi/slopcore/issues/558).
Fresh held-out windows are required to judge current presets.

A separate speed test ran four configurations on the same GCC window on
an Apple M3 with Apple Clang 21, C++17, `-O2` and one replay worker.
The candidate changed only `ooo.cpp` from `cc01d6f5` to the version in
`856392c8`. Each of five paired trials produced byte-identical TSV output.
Each replay measured 10,000,001 instructions per configuration. Throughput
counts those instructions and includes startup, decompression and warm-up
in elapsed time.

```bash
/usr/bin/time -l "$model" predictions design icache=64 iways=8 dcache=32 dways=8 \
  used=1 tlb2=2048 fence=1 lat=40,120 l2=0,4096 l2lat=8 : "$real/gcc-3.trc.gz" > gcc.tsv
```

Input SHA-256 was `bbf8ed4dcc271c2f7bab887dadb9801ce4dd3d42dc70db16795916403914c927`.

| C++ replay | Median wall time (range) | Median peak RSS | Measured instructions/s |
|---|---:|---:|---:|
| Baseline | 9.68 s (9.39–10.79) | 2,384,379,904 B | 4.13 M |
| Bounded prediction storage and idle-cycle skipping | 8.74 s (8.43–8.79) | 1,902,247,936 B | 4.58 M |

This single sweep used 9.7% less wall time and 20.2% less peak memory by
the medians. The accuracy changes are outside that comparison.

## The sizes

`tools/core-model/sizes.sh 2` (3, 4) limits one part and makes all others
larger than needed. The table shows how much speed that one limit costs, as
the mean over all programs. **Bold** is the chosen size.

| Part | 2 lanes | 3 lanes | 4 lanes |
|---|---|---|---|
| Window (instructions in flight) | 16: 5.3%, 24: 3.3%, **32: 2.0%**, 48: 1.2% | 32: 3.1%, **48: 1.9%**, 64: 1.2% | 48: 2.7%, **64: 1.2%**, 96: 0.5% |
| Integer queue | 8: 1.7%, **12: 0.8%**, 16: 0.7% | 8: 3.3%, 12: 1.9%, **16: 1.3%**, 24: 0.7% | 12: 3.5%, **16: 2.0%**, 24: 1.0% |
| Memory queue | 4: 1.0%, **8: 0.7%**, 16: 0.4% | 4: 2.1%, 8: 1.0%, **12: 0.9%** | 8: 1.8%, **16: 0.9%**, 24: 0.6% |
| Multiply queue | 1: 0.2%, **2: 0** | 2: 0.4%, **4: 0** | 2: 0.5%, **4: 0** |
| Loads in flight | 4: 4.6%, **8: 1.2%**, 12: 0.8% | 8: 2.5%, 12: 1.4%, **16: 1.1%** | 8: 5.6%, **16: 1.4%**, 24: 1.0% |
| Stores in flight | 4: 1.2%, **8: 0.6%**, 16: 0.2% | 8: 1.1%, **12: 0.7%**, 16: 0.3% | 8: 1.5%, **16: 0.6%** |
| Branch snapshots | 4: 1.5%, 6: 0.9%, **8: 0.7%** | 4: 2.6%, 8: 1.3%, **12: 1.0%** | 8: 1.6%, **12: 1.0%**, 16: 0.8% |
| Physical registers | 48: 4.0%, **64: 1.5%**, 80: 0.7% | 64: 2.2%, **80: 1.2%**, 96: 0.5% | 80: 1.1%, **96: 0.5%** |
| Misses at once | 1: 3.3%, **2: 0.5%**, 4: 0 | 1: 3.8%, **2: 0.5%**, 4: 0 | 1: 3.8%, **2: 0.6%**, 4: 0 |

What the last step brings, for the case that a circuit turns out too slow and
a size has to shrink:

| Last step up to the chosen size | 2 lanes | 3 lanes | 4 lanes |
|---|---|---|---|
| Window | 24 to 32: +1.4%, `hash.l` +14% | 32 to 48: +1.3%, `hash.l` +5.0% | 48 to 64: +1.4%, `hash` +4.7% |
| Integer queue | 8 to 12: +0.9%, `lz` +4.5% | 12 to 16: +0.6%, `lz` +2.5% | 12 to 16: +1.5%, CoreMark +4.8% |
| Memory queue | 6 to 8: +0.1% | 8 to 12: +0.1% | 12 to 16: +0.3% |
| Multiply queue | 1 to 2: +0.2%, CoreMark +2.3% | 2 to 4: +0.4%, CoreMark +3.3% | 2 to 4: +0.5%, CoreMark +7.8% |
| Loads in flight | 6 to 8: +0.5%, `hash.l` +2.1% | 12 to 16: +0.4%, `lz` +2.0% | 12 to 16: +1.1%, `interp.l` +3.8% |
| Stores in flight | 6 to 8: +0.2%, `sort.l` +1.6% | 8 to 12: +0.4%, CoreMark +2.6% | 12 to 16: +0.5%, CoreMark +3.5% |
| Branch snapshots | 6 to 8: +0.2% | 8 to 12: +0.3%, `lz.l` +1.2% | 8 to 12: +0.5%, CoreMark +2.2% |
| Physical registers | 56 to 64: +0.6%, `hash.l` +4.1% | 64 to 80: +1.1%, `hash.l` +6.4% | 80 to 96: +0.7%, CoreMark +4.0% |
| Misses at once | 1 to 2: +2.9%, `hash.l` +24% | 1 to 2: +3.5%, `hash.l` +25% | 1 to 2: +3.3%, `hash.l` +25% |

The first number is the mean, the second the program that gains most.

All limits together, against the reference core at the same clock:

| Core | CoreMark, instructions per cycle | Mean of all programs |
|---|---:|---:|
| `today` | 1.01 | 1 |
| 2 lanes with the sizes of #185 (window 24, integer queue 8) and one miss at a time | 1.70 | 1.37x |
| **`ooo2`** | 1.70 | **1.41x** |
| 3 lanes, larger: queues 16, 16, 6, 16 stores, 16 snapshots, 96 registers | 2.26 | 1.69x |
| **`ooo3`** | 2.25 | **1.69x** |
| 4 lanes, larger: window 96, queues 32, 32, 12, 32 loads, stores and snapshots, 160 registers | 2.79 | 1.94x |
| **`ooo4`** | 2.66 | **1.91x** |

The third lane is worth 1.19x and the fourth 1.13x on average, less than on
CoreMark (1.32x and 1.18x). Not every program gains: with two lanes quicksort is
7% slower per cycle than on the reference core, because a wrong guess costs more
in the longer pipeline. Scalar floating point falls from 0.55 to 0.31 instructions
per cycle, because each such instruction runs alone (#192).

**The design came later** ([OOO_DESIGN.md](OOO_DESIGN.md)), and its rules are
not in these tables. Two of them cost speed: a place can be filled again only
some cycles after an instruction has left it, and after a wrong guess the whole
window is emptied. So its sizes were chosen with the preset `design`. `today` in
these tables still has the data cache that wrote a changed line back before it
asked for the new one. Since #279 it asks first, which brings 4.4% on average.

## Other choices

Each line changes one thing in the chosen core.

| Change | 2 lanes | 3 lanes | 4 lanes | Hit hardest, 2 lanes |
|---|---:|---:|---:|---|
| ALU result one cycle later | -7.5% | -9.9% | -14.1% | `tree` -23% |
| Load in 4 cycles instead of 3 | -3.5% | -4.0% | -5.4% | `tree` -9% |
| Load in 5 cycles | -7.3% | -8.2% | -10.5% | `tree` -17% |
| Multiply in 7 cycles instead of 4 | -1.8% | -2.4% | -2.7% | `hash` -6% |
| Restart 5 cycles later after a wrong guess | -6.8% | -7.6% | -8.5% | `sort` -21% |
| 3 more stages before rename | -4.3% | -4.8% | -5.3% | `sort` -14% |
| One miss at a time instead of 2 | -2.0% | -2.5% | -2.7% | `hash.l` -14% |
| ALUs in two halves, results reach the other half one cycle later | -3.0% | -4.0% | -1.2% | `tree` -10% |
| Only one branch per renamed group | -0.5% | -0.7% | -1.5% | `lz` -3% |
| Fetch 8 bytes per cycle | chosen | -9.9% | -8.2% | |
| Fetch 16 bytes per cycle | +0.8% | chosen | -0.9% | |
| Fetch 32 bytes per cycle | +1.5% | +1.7% | chosen | |
| Second load or store per cycle | +1.5% | chosen, one: -3.3% | chosen, one: -9.4% | |
| Fetch past one taken branch | +1.1% | +2.2% | chosen, without: -1.7% | |
| Simple additions and copies done while renaming | +0.6% | +1.1% | +2.0% | |
| Loads pass stores with unknown addresses, never wrong | +0.1% | +0.5% | +0.9% | |
| L2 of 256 KiB | +8.3% | +8.8% | +8.9% | |
| Data cache of 32 KiB | +3.2% | +3.4% | +3.6% | |
| Instruction cache of 16 KiB | +0.9% | +1.0% | +1.0% | |

The larger instruction cache helps only Linux, by 14 to 16%. The L2 gives
Linux about 50% and `tree.l` about 60%.

## Branch predictors

Speed against 64 two-bit counters on the reference core, and against `tage:1024`
in the out-of-order cores, which also guess indirect jumps:

| Predictor | `today` | Wrong per 1,000 | 2 lanes | 3 lanes | 4 lanes |
|---|---:|---:|---:|---:|---:|
| 64 two-bit counters (`counters:64`) | 0 | 34.9 | -5.6% | -7.2% | -7.9% |
| 1,024 counters | +0.2% | 33.2 | -5.1% | -6.7% | -7.3% |
| 4,096 counters picked with global history (`gshare:4096`) | +0.2% | 32.8 | -5.1% | -6.4% | -6.8% |
| Tagged tables, 4 of 256 (`tage:256`) | +1.1% | 26.5 | -0.6% | -1.0% | -0.9% |
| 4 of 512 | +1.2% | 25.8 | +0.2% | +0.4% | +0.2% |
| **4 of 1,024** | +1.2% | 25.6 | 0 | 0 | 0 |
| **2 of 2,048, looked up early (`ahead:2048`): `slop_bpred` as built in #180** | +1.2% | 26.7 | -0.8% | -0.9% | -1.2% |
| 4 of 4,096 | +1.4% | 24.8 | +0.8% | +0.9% | +1.2% |
| 6 of 4,096, longer history (`tagebig:4096`) | +1.5% | 24.1 | +1.4% | +2.0% | +2.0% |
| Never wrong | +7.3% | 0 | +30% | +42% | +50% |

**Direction (#180).** Only tagged tables with several history lengths help;
counters picked with global history do not. On the reference core they bring 4.5%
on CoreMark but only 1.2% on average. Out of order 512 to 1,024 entries per
table are enough for these programs. Their code is small; large programs
want more, see [Real programs](#real-programs).

The model in this comparison reads all four tables in the cycle of the
guess. Block RAM takes longer, so the RTL starts the lookup two branches
ahead ([direction predictor](CORE.md#direction-predictor)). The first
version used two tables of 2,048 entries (`ahead:2048`). #328 added counters
(`ahead:2048+early`). #171 enlarged the tables to 8,192 entries each
(`ahead:8192+early`) and then added two more (`ahead4:8192+early`, see
[Real programs](#real-programs)).
On the original reference core, correcting a fast guess a cycle later
would have brought only 0.7% on CoreMark. The out-of-order cores lost
about 1% with `ahead:2048`, because wrong guesses cost them more.

**Indirect jumps (#182).** Speed against a core that does not guess them, with
4 returns, on the reference core and with two lanes:

| Indirect jumps | Returns | `today`, mean | `interp` | Linux | 2 lanes, mean | `interp` | Linux |
|---|---:|---:|---:|---:|---:|---:|---:|
| not guessed | 8 | 0 | 0 | +0.1% | 0 | 0 | +0.7% |
| the last target (`indirect=1`) | 8 | +0.1% | 0 | +0.8% | +0.5% | +0.1% | +5.5% |
| two tables of 1,024 picked by the last 3 and 16 targets, read at once (`indirect=2`) | 8 | +2.4% | +17% | +0.8% | +14.6% | 2.4x | +6.0% |
| **`slop_jpred` (`indirect=3`): as built** | 8 | +2.7% | +20% | +0.6% | +18.6% | 3.2x | +5.7% |
| the same | 4 | | | | +18.5% | 3.2x | +4.9% |
| the same | 16 | +2.7% | +20% | +0.6% | +18.6% | 3.2x | +6.2% |

The path of earlier jumps is what the interpreter needs; the last target brings
nothing there. [`CORE.md`](CORE.md#jump-predictor) describes the circuit. In
the model of the out-of-order core it always answers in time.

Of the designs tried, `slop_jpred` is the smallest that keeps nearly all of the
gain. The sizes come from replaying the indirect jumps of CoreMark, `interp`,
Linux and six small programs written for this (two interpreters, virtual
calls, a scanner, a sort through a function pointer, a tree walk). These
programs and the replay are not in the repository. Wrong or missing guesses,
if every guess came in time:

| Tables | CoreMark | `interp` | Linux | Scanner | Virtual calls |
|---|---:|---:|---:|---:|---:|
| 512 by address only | 1.2% | 99.9% | 11.5% | 99.9% | 73% |
| 512 by address and path only | 8.1% | 0.06% | 31.5% | 17% | 12% |
| 512 by address, 512 by path | 0.6% | 0.05% | 9.9% | 17% | 12% |
| **512 by address, 2 times 512 by path** | 0.6% | 0.05% | 9.8% | 7.0% | 5.5% |
| the same with confidence bits | 1.3% | 0.05% | 7.6% | 5.4% | 6.4% |
| 4 of 16,384 with several path lengths | 1.1% | 0.04% | 4.1% | 4.1% | 2.9% |

Left out, with what it would bring:

- **The directions of `slop_bpred` as history.** They do not tell the cases of an
  interpreter apart: 53% of the jumps in `interp` stay wrong.
- **1,024 entries by address:** 7.7% instead of 9.8% wrong on Linux.
- **Far calls.** Half of the indirect jumps in Linux are the second half of an
  `auipc`/`jalr` pair, a direct call to a far function. Fetch could compute their
  target. With 512 entries for the others, 763 instead of 4,031 of the 37,286
  jumps would go wrong.
- **Waiting for a late guess.** 9% of the jumps in Linux come so soon after the
  one before that the guess is not there yet. On the reference core waiting
  costs as much as a wrong guess.

**Taken branches.** The reference core remembers 16 targets. 64 bring it 1.4% on
average. The out-of-order cores need 128 or more.

**For the reference core**, 64 targets, `tage:512`, path history and 8 returns
together bring 4.6% on average and 6.4% on CoreMark.

### Count wrong guesses in the out-of-order model

`predictions` prints a tab-separated row per configuration and trace region.
It uses the same fetch and training times as `run`. Try the two short traces
in the repository after `make -C tools/core-model check`.

```sh
build/core-model/core-model predictions design btb=256 indirect=0,3 : \
  tools/core-model/tests/interp.trc.gz tools/core-model/tests/coremark.trc.gz
```

In the 8,999 measured instructions of `interp`, all 697 indirect jumps miss
with prediction off and none miss with `indirect=3`. Direction misses rise
from 21 to 25. The equally short CoreMark sample has 47 returns, four wrong,
and no other indirect jumps. These counts describe the model on the saved
windows only.

- `branches`, `indirect` and `returns` count conditional branches, non-return
  JALRs and returns. Each count is followed by its misses. A branch or JALR
  just before a trap goes in `before_trap` instead because the next PC is the
  handler. Sum all four miss columns, multiply by 1,000 and divide by the
  total instructions to reproduce `wrong` in `run`.
- `btb_lookups` counts the single target buffer's actual lookups, including
  direct jumps. Fetch skips this lookup after a wrong guess or a restart,
  so the count can change with the predictor. `btb_misses` counts absent
  entries even when `pred=perfect` hides the delay. Keep these separate from
  wrong guesses. The RTL has [two levels](#real-programs-in-the-rtl) and
  needs its own measurement of lost cycles.

## Real programs

For the physical processor, use the [F2 workload runner](../tools/core-model/f2/README.md).
It times whole commands in Debian and checks hardware performance counters.

The programs above are small, and most of them fit into the caches. For the
caches, the TLB and the predictors (#173) the model replays real programs and the
kernel under them. Slopcore Debian boots, compiles a C file with gcc, runs a
Python script (words of a 4 MB text, sorting, JSON), packs and unpacks 4 MB with
gzip, and logs in over SSH on the same machine. The RTL simulator is too slow for
that. QEMU is not, and a plugin
([`qemu_trace.cpp`](../tools/core-model/qemu_trace.cpp)) writes down every
instruction and the address of every load and store.

```sh
tools/core-model/record_qemu.sh check    # is the recorder right?
tools/core-model/record_qemu.sh          # 45 traces, 1.6 GB, 5 minutes
tools/core-model/sizes_real.sh misses    # misses of all sizes, 6 minutes
tools/core-model/sizes_real.sh speed     # speed of all sizes, 4 hours on 4 processors
export REAL=build/core-model/long        # one long window of each program, for large caches
COUNT=300000000 WINDOWS=1 tools/core-model/record_qemu.sh
tools/core-model/sizes_real.sh misses
unset REAL
tools/core-model/sizes_real.sh           # prints the tables; with 2468 those of the other windows
tools/core-model/record_qemu.sh memory   # for the RTL, see below
tools/core-model/replay_rtl.sh
```

This needs Linux and QEMU 10 or newer; a container with Debian 13 is enough, and
the script names the packages. QEMU's processor has the extensions of ours and no
others. Its clock counts instructions, so a second recording on another machine
gives the same 45 files, bit for bit.

Every program has 9 windows, spread evenly over its run. In each of them the first
3.3 million instructions fill the tables and the next 10 million count. Windows 1,
3, 5, 7 and 9 give the results.

**How much depends on the windows.** The other four windows say the same about every
choice, but not with the same numbers. They move the lines of the speed table by at
most 1.5 percentage points, and by 2 to 4 for the two smaller instruction caches, no
second-level cache and the 64 counters. What the chosen sizes bring together moves by 4
to 22: on `today` +144% becomes +148%, on `design` +129% becomes +138%, on `ooo4` +144%
becomes +166%. Two programs cause most of this. Half of all cycles of the boot on `today`
belong to one window, in which the kernel goes through its list of all memory pages, 64
bytes each; without it the boot runs at 0.37 instructions per cycle and not at 0.22. And
Python gains 5.3x on `ooo4` in the other windows, not 3.9x.

| Program | Instructions | In the kernel | `today`, per cycle | `design`, per cycle |
|---|---:|---:|---:|---:|
| Boot, from the reset on | 4,057 M | 59% | 0.22 | 0.30 |
| gcc | 1,493 M | 4% | 0.23 | 0.27 |
| Python | 638 M | 6% | 0.21 | 0.25 |
| gzip | 876 M | 3% | 0.32 | 0.37 |
| SSH login | 945 M | 16% | 0.39 | 0.46 |
| CoreMark, to compare | | 0% | 1.06 | 1.58 |

Real programs run at a quarter of CoreMark's speed, and most of the time goes into
waiting for memory. The chosen sizes are in
[PERFORMANCE.md](PERFORMANCE.md#sizes-for-real-programs).

The preset `today` has the caches from before #176: 8 KiB for code and 16 KiB for data.
In the RTL it is 64 KiB for code and 32 KiB for data now, and lines are replaced in another
way (`used=1`). The presets and the tables do not have that yet, except where they say so.

### Misses of real programs

Per 1,000 instructions. "Others" is the mean of the other four windows, "long" that
of one window of 300 million instructions per program. **Bold** is the chosen size.

| | Boot | gcc | Python | gzip | SSH | Mean | Others | Long |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Instruction cache, 8 KiB, 2 ways (`today`) | 9.87 | 31.3 | 37.0 | 1.39 | 13.5 | 18.6 | 17.9 | 19.1 |
| 16 KiB, 8 ways | 6.57 | 20.7 | 16.4 | 0.83 | 8.02 | 10.5 | 10.3 | 11.2 |
| **32 KiB, 8 ways** | 4.49 | 14.2 | 6.91 | 0.39 | 5.94 | 6.39 | 5.51 | 6.27 |
| 64 KiB, 8 ways (as built since #171) | 2.91 | 8.84 | 2.42 | 0.14 | 4.21 | 3.70 | 2.74 | 3.25 |
| Data cache, 8 KiB, 8 ways | 53.3 | 38.8 | 44.8 | 48.8 | 25.4 | 42.2 | 37.5 | 42.0 |
| 16 KiB, 4 ways (`today`) | 41.9 | 24.9 | 29.2 | 38.8 | 15.1 | 30.0 | 25.9 | 28.4 |
| **32 KiB, 8 ways** | 34.6 | 13.8 | 14.2 | 27.1 | 8.49 | 19.6 | 15.3 | 17.0 |
| 64 KiB, 8 ways | 30.1 | 8.46 | 8.62 | 14.3 | 5.99 | 13.5 | 9.42 | 10.3 |
| TLB, 32 entries (`today`) | 11.6 | 20.7 | 35.0 | 7.98 | 11.5 | 17.4 | 18.3 | 19.5 |
| 64 | 3.83 | 10.7 | 17.4 | 0.12 | 4.74 | 7.35 | 6.83 | 7.99 |
| 128 | 1.39 | 5.22 | 6.25 | 0.03 | 1.18 | 2.81 | 2.74 | 3.26 |
| 32, then 256 | 1.12 | 3.20 | 3.23 | 0.02 | 0.96 | 1.71 | 1.49 | 1.86 |
| 32, then 1,024 | 0.97 | 1.04 | 1.45 | 0.02 | 0.76 | 0.85 | 0.59 | 0.84 |
| **... and SFENCE.VMA drops only what it names** | 0.42 | 0.35 | 0.11 | 0.01 | 0.11 | 0.20 | 0.10 | 0.16 |
| 32, then 4,096, the same | 0.37 | 0.10 | 0.04 | 0.01 | 0.06 | 0.11 | 0.06 | 0.05 |
| Target buffer, 16 entries (`today`) | 38.7 | 81.2 | 84.4 | 25.5 | 52.7 | 56.5 | 57.6 | 59.6 |
| 256, 4 ways | 11.4 | 31.5 | 30.8 | 1.82 | 14.5 | 18.0 | 18.0 | 19.4 |
| 1,024, 4 ways | 9.83 | 17.3 | 10.7 | 1.79 | 10.6 | 10.1 | 8.86 | 11.0 |
| 4,096, 4 ways | 9.73 | 10.5 | 8.31 | 1.78 | 10.3 | 8.12 | 7.21 | 9.26 |
| 4,096, 1 way, never emptied | 3.04 | 9.57 | 5.33 | 0.28 | 4.50 | 4.54 | 4.06 | 4.46 |
| **4,096, 4 ways, never emptied** | 2.10 | 6.30 | 1.39 | 0.08 | 2.89 | 2.55 | 2.08 | 2.41 |
| 16,384, 4 ways, never emptied | 0.90 | 2.38 | 0.22 | 0.07 | 0.86 | 0.88 | 0.82 | 0.88 |
| Direction, 64 counters | 15.1 | 36.0 | 37.4 | 15.5 | 22.2 | 25.2 | 25.6 | 26.9 |
| `ahead:2048`, before #328 | 5.72 | 18.3 | 7.16 | 9.64 | 7.71 | 9.71 | 8.68 | 10.1 |
| `ahead:16384` | 4.19 | 11.8 | 4.77 | 9.20 | 5.06 | 7.00 | 6.50 | 7.46 |
| **`ahead:2048+4096`** | 3.62 | 9.51 | 4.30 | 9.05 | 4.61 | 6.22 | 5.79 | 6.67 |
| `ahead:2048+early`, before #171 | 3.68 | 10.0 | 4.47 | 8.92 | 4.74 | 6.37 | 5.88 | |
| `ahead:8192+early` | 3.05 | 7.38 | 3.72 | 8.76 | 3.57 | 5.30 | | |
| **`ahead4:8192+early` (as built)** | 2.75 | 6.59 | 3.15 | 8.44 | 3.16 | 4.82 | | |
| `tage:1024` | 3.75 | 10.0 | 4.12 | 8.49 | 4.89 | 6.25 | 5.78 | 6.61 |
| `tage:4096` | 2.67 | 6.18 | 3.02 | 8.25 | 2.97 | 4.62 | 4.39 | 5.09 |
| Return stack, 4 entries | 0.48 | 1.02 | 0.73 | 0.11 | 0.65 | 0.60 | 0.59 | 0.62 |
| **8 (as built)** | 0.19 | 0.24 | 0.13 | 0.06 | 0.23 | 0.17 | 0.15 | 0.18 |
| 16 | 0.04 | 0.04 | 0.03 | 0.02 | 0.07 | 0.04 | 0.04 | 0.04 |
| Other indirect jumps, last target | 0.49 | 1.50 | 3.29 | 0.02 | 1.04 | 1.27 | 1.50 | 1.68 |
| **3 tables of 512 (as built)** | 0.43 | 1.73 | 1.69 | 0.02 | 0.67 | 0.91 | 0.79 | 0.90 |
| 3 tables of 2,048 | 0.24 | 0.97 | 0.88 | 0.01 | 0.39 | 0.50 | 0.44 | 0.53 |

The RTL replaces lines in another way since #176 (`used=1`): 5.87 misses instead of 6.39
in the instruction cache of 32 KiB, and 17.8 instead of 19.6 in the data cache. That makes
all programs together 5 to 6% faster without a second-level cache, and 1 to 2% with all
chosen sizes. With the 64 KiB that the instruction cache has since #171 there are 3.30
misses instead of 3.70.

A large second-level cache is still nearly empty after 3.3 million instructions, so
for it only the long windows count. Behind L1 caches of 32 KiB:

| Second-level cache, long windows | Boot | gcc | Python | gzip | SSH | Mean |
|---|---:|---:|---:|---:|---:|---:|
| 256 KiB, 8 ways | 6.59 | 6.95 | 4.27 | 1.29 | 8.97 | 5.61 |
| 512 KiB | 4.95 | 3.53 | 3.23 | 0.62 | 6.43 | 3.75 |
| 1 MiB | 3.59 | 1.88 | 2.50 | 0.37 | 4.82 | 2.63 |
| 2 MiB | 2.10 | 1.05 | 1.93 | 0.24 | 3.96 | 1.86 |
| **4 MiB** | 1.31 | 0.45 | 1.35 | 0.20 | 2.93 | 1.25 |
| 8 MiB | 1.08 | 0.23 | 0.51 | 0.20 | 1.47 | 0.70 |

What stands out:

- **Direction.** The tables of the predictor are not too small; the 64 counters
  behind them are. They guess every branch that the tables do not know, and large
  programs have many of those. With 4,096 counters (`ahead:2048+4096`) the predictor
  is better than with tables of 65,536 entries, and as good as `tage:1024`. But the model
  reads these in the cycle of the guess, which block RAM cannot do. The RTL looks up
  [8,192 counters early](CORE.md#counters-for-large-programs), picked by the way that
  leads to the branch (`ahead:2048+early`, #328), and is nearly as good. Behind these counters
  larger tables do help: with everything four times as large (`ahead:8192+early`, #171) there
  are 17% fewer wrong guesses, in gcc 26%. Four tables of this size, with histories of 6, 17, 47
  and 130 branches, instead of two with 11 and 64 (`ahead4:8192+early`, #171) bring another
  9%, in Python 15%.
- **Target buffer.** The one of the reference core holds code, so every trap, every
  return from one, `fence.i`, SFENCE.VMA and writes to `satp` or the PMP empty it. With
  4,096 entries that causes two thirds of the misses. A second level that holds only
  addresses, like `slop_jpred`, may keep them.
- **TLB.** If every SFENCE.VMA empties everything, that causes three quarters of the page
  walks that are left behind a large second level. So in the RTL (#177) an SFENCE.VMA with
  an address clears only the [sets of this address](CORE.md#second-level-tlb) there. The 32
  entries in front are still emptied each time.
- **gzip** goes through 32 KiB of text again and again. That is why it wants a data
  cache of 64 KiB.

### Speed of real programs

Every line changes one part of the core with all chosen sizes, with 1 MiB of second-level
cache. The numbers are the geometric mean of the five programs, then the program that
changes most with 4 lanes.

| | `today` | `design` | `ooo2` | `ooo4` | Most, `ooo4` |
|---|---:|---:|---:|---:|---|
| **Instructions per cycle, all chosen sizes** | 0.64 | 0.73 | 0.91 | 1.18 | |
| **Back to the size before:** | | | | | |
| Instruction cache 8 KiB, 2 ways | -10.2% | -10.2% | -13.8% | -13.6% | Python -31% |
| Data cache 16 KiB, 4 ways | -6.9% | -6.2% | -5.5% | -6.8% | gzip -13% |
| No second-level cache | -31.8% | -28.6% | -26.0% | -28.6% | gzip -39% |
| TLB of 32 entries, emptied by SFENCE.VMA | -7.2% | -5.1% | -5.6% | -7.0% | Python -14% |
| Target buffer of 16, 1 way, holds code in `today` | -3.3% | -2.3% | -4.8% | -8.1% | Python -14% |
| Direction `ahead:2048` | -1.2% | -3.3% | -3.6% | -5.0% | gcc -11% |
| `ahead:2048+early` (#328) | | -0.2% | | | |
| **Other sizes:** | | | | | |
| Instruction cache 16 KiB, 8 ways | -3.8% | -3.6% | -5.1% | -5.2% | Python -12% |
| 64 KiB | +2.7% | +2.5% | +3.6% | +3.8% | gcc +8% |
| Data cache 8 KiB, 8 ways | -13.3% | -11.9% | -10.4% | -13.0% | gzip -21% |
| 64 KiB | +6.3% | +5.8% | +5.3% | +6.6% | gzip +21% |
| Second-level cache 256 KiB (e) | -7.6% | -8.1% | -8.6% | -10.3% | gcc -18% |
| 512 KiB (e) | -3.0% | -3.1% | -3.4% | -4.1% | SSH -7% |
| 2 MiB, 1 cycle slower (e) | +0.1% | +0.5% | +0.8% | +1.1% | SSH +3% |
| **4 MiB, 1 cycle slower (e)** | +1.9% | +2.3% | +2.8% | +3.6% | SSH +8% |
| 8 MiB, 2 cycles slower (e) | +1.8% | +2.6% | +3.3% | +4.5% | SSH +15% |
| 1 MiB, first word after 12 cycles instead of 7 | -8.2% | -7.5% | -6.8% | -7.7% | gcc -9% |
| TLB of 64 entries, no second level | -2.8% | -2.7% | -2.8% | -3.6% | Python -9% |
| 256, no second level | +1.1% | 0.0% | +0.1% | -0.2% | gcc -1% |
| 32, then 1,024 | -3.3% | -1.2% | -1.3% | -1.3% | Python -2% |
| 64, then 256 | -1.1% | -1.1% | -1.1% | -1.4% | Python -3% |
| 64, then 4,096 | +0.2% | +0.2% | +0.2% | +0.3% | gcc +1% |
| 128, then 1,024 | +1.6% | +0.6% | +0.7% | +0.7% | Python +2% |
| SFENCE.VMA empties all of it | -0.7% | -0.7% | -0.7% | -1.0% | Python -2% |
| Target buffer of 64 | -2.2% | -1.4% | -2.8% | -5.7% | Python -11% |
| 256 | -1.5% | -0.9% | -1.5% | -3.7% | gcc -7% |
| 1,024 | -0.7% | -0.3% | -0.5% | -1.6% | gcc -4% |
| 16,384 | +0.4% | +0.1% | +0.2% | +0.6% | gcc +1% |
| 4,096, but 1 way | -0.3% | -0.1% | -0.2% | -0.5% | gcc -1% |
| 4,096, but it holds code (`btbkeep=0`) | -0.7% | | | | |
| Direction `counters:64` | -4.0% | -15.1% | -15.8% | -20.3% | Python -34% |
| `ahead:8192` | -0.6% | -1.4% | -1.5% | -2.1% | gcc -6% |
| `ahead:2048+1024` | -0.5% | -1.1% | -1.2% | -1.7% | gcc -4% |
| `ahead:8192+4096` | +0.2% | +0.7% | +0.8% | +1.1% | gcc +2% |
| `tage:4096` | +0.5% | +1.8% | +1.9% | +2.8% | gcc +5% |
| Never wrong | +1.8% | +8.9% | +9.8% | +15.4% | gcc +26% |
| Return stack of 4 | -0.1% | -0.4% | -0.4% | -0.5% | gcc -1% |
| 16 | 0.0% | +0.1% | +0.1% | +0.2% | |
| Indirect jumps not guessed | -0.9% | -7.6% | -8.1% | -10.7% | Python -20% |
| the last target | +0.4% | -0.6% | -1.2% | -1.7% | Python -6% |

(e): estimates. The short windows give the cycles that a miss costs, the long ones how
many misses there are. A hit in the second level takes 7 cycles to the first word up
to 1 MiB, 8 up to 4 MiB and 9 with 8 MiB, like in the RTL. `ooo2` and `ooo4` guess
indirect jumps with larger tables (`indirect=2`) than `today` and `design`. The
out-of-order cores have no code in the target buffer, so nothing empties it there.

One part alone, added to the core as it was:

| | `today` | `design` | `ooo2` | `ooo4` |
|---|---:|---:|---:|---:|
| Second-level cache of 1 MiB | +78% | +72% | +64% | +71% |
| L1 caches of 32 KiB | +47% | +48% | +48% | +53% |
| TLB | +12% | +11% | +10% | +11% |
| Target buffer | +3.8% | +0.7% | +1.2% | +6.1% |
| Direction | +1.1% | +1.4% | | |
| **All chosen sizes, 1 MiB** | **2.4x** | **2.3x** | **2.2x** | **2.4x** |
| All chosen sizes, memory after 120 cycles (250 MHz) | 4.4x | 4.0x | 3.7x | 4.1x |

`ooo2` and `ooo4` have `tage:1024`, which is as good as `ahead:2048+4096`. With memory
after 120 cycles a second-level cache of 4 MiB instead of 1 brings 8 to 11% (e), and 11
to 16% in the other windows.

**Where the small programs were wrong:**

| | Small programs, `ooo2` | Real programs, `ooo2` |
|---|---|---|
| Second-level cache | 256 KiB: +8% | 1 MiB: +64% |
| Instruction cache | 16 KiB: +0.9%, and only Linux gains | 32 KiB instead of 8: +16%, Python +45% |
| TLB | only Linux has page tables, and gains 0.1% | +10% |
| Direction, `ahead:2048` against `tage:1024` | -0.8% | -3.6% |
| Targets | 128 are enough | 4,096: +1.6% over 256, `ooo4` +3.8% |
| Jump predictor in `today` | `interp` +20% | Python +2.0%, and the last target alone is better by 0.4% |

The return stack is the one part where both agree: 8 entries.

### Real programs in the RTL

The model can be checked on these programs too. `record_qemu.sh memory` also saves the
registers and all memory at the start of a window, and `replay_rtl.sh` lets the simulated
F2 go on from there ([`restore.S`](../tools/core-model/restore.S)): with the kernel, page
tables, its timer interrupts at 62.5 MHz, and memory that answers after 38 cycles on the
AXI bus. A quarter of a window fills the caches, the next 8 million instructions count.
That takes a quarter of an hour for each program.

| Instructions per cycle, F2 build | Boot | gcc | Python | gzip | SSH | Mean | Model |
|---|---:|---:|---:|---:|---:|---:|---:|
| L1 caches of 8 and 16 KiB, as before #176 | 0.243 | 0.184 | 0.190 | 0.231 | 0.319 | 0.229 | 0.238 |
| and 1 MiB of second-level cache | 0.424 | 0.371 | 0.378 | 0.463 | 0.538 | 0.431 | 0.455 |
| L1 caches of 32 KiB each | 0.381 | 0.310 | 0.389 | 0.326 | 0.492 | 0.375 | 0.402 |
| and 1 MiB | 0.528 | 0.493 | 0.563 | 0.562 | 0.658 | 0.558 | 0.610 |
| and the second level of the TLB (#177) and the PMP tables of #327 | 0.594 | 0.581 | 0.717 | 0.616 | 0.707 | 0.643 | 0.642 |
| The model is too fast by, first row | 4.1% | 3.4% | 4.8% | 2.7% | 4.2% | | |
| second row | 3.7% | 5.8% | 7.9% | 4.3% | 4.7% | | |
| third row | 6.1% | 6.6% | 10.4% | 3.9% | 7.0% | | |
| fourth row | 5.8% | 9.4% | 14.7% | 6.0% | 6.5% | | |
| fifth row | -1.3% | -0.1% | 0.2% | -0.9% | 0.7% | | |

The model promises a little more than the RTL gives, but the order is the same. The
second-level cache brings 88% in the RTL and 91% in the model, with the larger L1 caches 49%
and 52%. The larger L1 caches bring 64% and 69%, behind a second-level cache 29% and 34%.
(The first two rows ran on main 6fbfdf8, the next two on 776ac2d, the fifth
on 9d8d617 with the new PMP tables; there the model has `tlb2=2048 fence=1`. With 4 MiB the
fourth row is 0.565: runs this short do not fill it.)

**The out-of-order core** runs them with `CORE=ooo tools/core-model/replay_rtl.sh`. Here it has
no second-level cache:

| Instructions per cycle, F2 build | Boot | gcc | Python | gzip | SSH | Mean |
|---|---:|---:|---:|---:|---:|---:|
| Before #171 | 0.493 | 0.385 | 0.597 | 0.391 | 0.614 | 0.486 |
| Instruction cache of 64 KiB | | 0.460 | 0.837 | | | |
| and two direction tables of 8,192 entries (#445) | 0.578 | 0.488 | 0.849 | 0.393 | 0.694 | 0.579 |
| **Per 1,000 instructions:** | | | | | | |
| Instruction cache misses, before | 11.95 | 26.08 | 13.00 | 0.78 | 11.16 | 12.59 |
| after #445 | 7.25 | 15.76 | 2.45 | 0.40 | 7.63 | 6.70 |
| Wrong branches, before | 9.11 | 18.39 | 2.71 | 8.72 | 8.56 | 9.50 |
| after #445 | 6.54 | 12.99 | 2.34 | 8.53 | 6.63 | 7.41 |

These windows differ from those in the model tables above. On the instructions the RTL
ran in gcc after #445, the model counted 86,064 wrong branches and 95,243 instruction
cache misses. The RTL counted 107,004 and 129,802 (`misses` on the trace from
`replay_rtl.sh`). The model follows no wrong paths and reads the direction tables
immediately. In the RTL a redirect can delay a lookup by a cycle.

`replay_rtl.sh` checks the trace against QEMU up to the first interrupt, which
comes at a different time. In the original replays the first 17,530 instructions
of Python and 120,000 to 370,000 of the others agreed one by one.

The next three comparisons use the out-of-order F2 simulator with the bus of #448
and 38-cycle AXI responses. All runs bypass the second-level cache. The gcc build
of #453 omitted it. The others used `L2_KIB=1024` with `--no-l2`. Each comparison
starts from one saved Linux snapshot. Timer interrupts move the end of the window,
so the rates use the instructions each run retired.

**Direction prediction on gcc (#171).** Four tables reduced wrong guesses from
13.09 to 11.79 per 1,000 instructions. Keeping the [start address of the delayed
block](CORE.md#with-16-branches-in-any-order) and waiting one cycle for the guess
brought that down to 9.58. Cycles per instruction fell from 1.922 to 1.903 and then
1.857. The three runs retired between 8.08 and 8.21 million instructions.

**Indirect jumps on Python (#182).** To isolate the [jump predictor](CORE.md#jump-predictor),
both builds kept the four direction tables, the fix above and the stack of eight
return addresses. Only `JPRED_IW` in `slop_cache_pkg.sv` changed. `replay_rtl.sh`
reports `jalr_redir` per 1,000 instructions, including returns.

| Target tables for indirect jumps | Instructions | Cycles | Instructions per cycle | JALR redirects per 1,000 |
|---|---:|---:|---:|---:|
| None (`JPRED_IW = 0`) | 8,001,801 | 11,073,860 | 0.723 | 14.23 |
| Three of 512 entries (`JPRED_IW = 9`) | 8,001,404 | 8,974,359 | 0.892 | 1.96 |

In this window the core retired 23.4% more instructions per cycle with the tables.
The [return stack test](../sw/core-tests/return_stack_directed.S) also counted zero
wrong returns in calls eight deep with both fixed and random memory delays.

**Target buffer on Python (#181).** The same Python snapshot ran with both
[levels of the target buffer](OOO_DESIGN.md#front-end) and with only the first.
Both runs kept the 256 first-level entries and `JPRED_IW = 9`. Only `FAR` on
`slop_ooo_fetch` changed.

To count a gap after a jump, a temporary counter in
[`slop_perf_ooo.svh`](../rtl/core/slop_perf_ooo.svh) watched for a cycle where
the last instruction retired was a JAL or JALR and the core did not flush.
It counted the consecutive `stk_fetch` cycles immediately following it, stopping
on a flush or any other kind of cycle. These gaps include instruction cache
misses. A delay hidden by the queue costs no cycles here.

| Second level | Instructions | Cycles | Gaps | Cycles in gaps | Per 1,000 instructions |
|---|---:|---:|---:|---:|---:|
| None (`FAR = 0`) | 8,002,413 | 9,515,089 | 18,916 | 227,856 | 28.47 |
| 4,096 entries (`FAR = 4096`) | 8,001,404 | 8,974,359 | 10,619 | 165,942 | 20.74 |

Fetch lost 27.2% fewer cycles in these gaps per 1,000 instructions.
Throughput in the window rose 6.0%. All the original performance counters
matched the earlier run with both levels and no extra counter.
[`target_buffer_directed`](../sw/core-tests/target_buffer_directed.S) passed
with either value of `FAR`, with both fixed and random memory delays.

<details>
<summary>How to repeat the target buffer measurement</summary>

In a test copy of `slop_perf_ooo.svh`, add `PE_JUMP_FIRST, PE_JUMP_FETCH,`
immediately before `PE_COUNT`. Declare `logic perf_jump, perf_streak;` at
module scope and clear both with blocking assignments where `perf_cnt`
is cleared. Immediately before `perf(stk, 1'b1);`, insert this block.

```systemverilog
begin
  automatic logic last_jump = !u_core.flush.valid &&
      (u_core.commit[1].valid ? u_core.kind[1].jump : u_core.kind[0].jump);
  automatic logic gap = perf_jump && (stk == PE_STK_FETCH) && !u_core.flush.valid;
  perf(PE_JUMP_FIRST, gap && !perf_streak);
  perf(PE_JUMP_FETCH, gap);
  perf_jump = last_jump || gap;
  perf_streak = gap;
end
```

Run `CORE=ooo L2_KIB=1024 tools/core-model/replay_rtl.sh python` with
`--no-l2` added to the simulator arguments in the script. Repeat with
`slop_ooo_fetch #(.FAR(0)) u_fetch` in `slop_ooo_core.sv`, using the same
saved pages and restore binary. Save the first log before the second run.
The two new fields of `SLOP_PERF` give the number of gaps (`jump_first`)
and their length in cycles (`jump_fetch`). Divide the latter by `instret`
and multiply by 1,000. The directed runs used `core_tb_ooo` with its default
memory timing and again with `--mem-lat 1:6 --mem-gap 2 --mem-ready 70 --mem-seed 182`.

</details>

**Where the model was too fast.** It describes the reference core without
`SLOP_FPGA_TIMING`. The F2 build has that and needs extra cycles for its clock, which are not
in the model. Python, which lost most, with 32 KiB and 1 MiB, before #177 and #327:

| Build | Instructions per cycle | The model is too fast by |
|---|---:|---:|
| Without `SLOP_FPGA_TIMING` | 0.654 | 1.2% |
| F2, but PMP verdicts worked out in the cycle | 0.632 | 4.7% |
| F2 | 0.563 | 14.7% |

Most of it came from the tables of PMP verdicts, which covered too little memory. The
[new ones](CORE.md#pmp-tables-of-the-f2-build) cost Python 0.3%, and the fifth row shows that
the model now fits the F2 build, too. `replay_rtl.sh` prints the cycles spent waiting for them.

### What QEMU does not show

- **Cycles.** A trace from QEMU has none from the RTL, so `core-model rtl` refuses
  it. That is what the section above is for.
- **Wrong paths.** What the core fetches and loads after a wrong guess is not in the
  trace. In the out-of-order cores such loads throw lines out, or bring some in early.
- **Physical addresses in the speed model.** The traces say where every page is, and
  `misses` looks the caches up with physical addresses. The speed model uses virtual ones.
  For the data cache that is the same, because its index lies inside the page. In the
  instruction cache of 64 KiB one bit of the index does not. In a second-level cache of
  1 MiB it counts too many misses, 5.76 instead of 5.39 per 1,000 instructions (boot 19.3 and
  18.4, gcc 2.96 and 2.92, Python 2.98 and 2.44, gzip 0.51 and 0.50, SSH 3.05 and 2.67;
  `misses virtual` against `misses`).
- **Interrupts at real times.** QEMU's clock gives every instruction 16 ns, so the
  timer comes every 625,000 instructions. In the RTL real programs have only done 115,000
  to 200,000 by then, so there the kernel runs more often in between.
- **Devices.** Disk and network answer at once, their data does not use the memory
  bus, and the time of waiting for them is missing.
- **The copy routine.** QEMU does misaligned loads and stores, our core traps. Linux
  measures at the start that they are fast, and glibc then copies memory with them:
  0.6 per 1,000 instructions, in gzip 1.8. They count as ordinary accesses here.

## How far to trust it

**The reference core: to the cycle, almost.** A trace holds the cycle in which the
RTL finished every instruction, so the model can be compared directly
(`core-model rtl : TRACE...`; `rtl design` compares the design instead):

| Program | Instructions | RTL cycles | Model |
|---|---:|---:|---:|
| CoreMark | 5,246,413 | 5,200,507 | 0.00% |
| Dhrystone | 1,036,022 | 978,220 | 0.00% |
| `sort`, `tree`, `interp`, `lz`, `hash` | 3,271,764 | 3,568,056 | at most 0.01% off |
| the same, larger data, memory after 1 cycle | 7,564,615 | 9,113,385 | at most 0.05% off |
| the same, memory after 40 cycles | 7,564,615 | 13,412,196 | at most 0.04% off |
| C kernels, 13 | 2,404,986 | 4,050,166 | at most 0.65% off, one -2.35% |
| Linux kernel start-up, memory after 40 cycles | 2,999,999 | 11,880,712 | -0.16% |

These cycles, and `today` in the tables, belong to the reference core at
commit d79cc4d. The first pipelined crypto unit (#225) took CoreMark from
5,200,507 to 5,219,307 cycles on that core. The [crypto timing](#crypto-timing)
changed again with #209 and #240.

Since then the preset `today` has got the new direction predictor (#180, #328), the
jump predictor and the return stack of 8 (#182), and the data cache that asks for
a new line first (#279). The tables on this page, except where they say something
else, and all traces recorded before need the old ones:
`core-model rtl pred=counters:64 indirect=0 returns=4 victim=2 : TRACE...`. With
the predictors of #180 and #182 the model expected 9,106 wrong branches on CoreMark,
and the RTL made 9,115. For `interp` it expected 1,366,124 cycles, and the RTL took
1,366,127. That was before the 8,192 counters of #328; no comparison with those is
recorded here.
The caches of today (#176, #171) are not in the presets:
`today icache=64 iways=8 dcache=32 dways=8 used=1`.

On real programs the model is 3 to 15% too fast against the F2 build, because it
describes the reference core without `SLOP_FPGA_TIMING`. There it is 1.2% too fast on
Python, the only one tried ([Real programs in the RTL](#real-programs-in-the-rtl)).

The kernel that is 2.35% off (region 20, `vadd_i64`) is short, and the vector
version of another kernel ran just before it. The model does not follow
vector code into the data cache, so it starts with other lines there. The
rules come from the RTL and `CORE.md`. The one for code fetched on a wrong
path was only added after Linux came out 3 to 5% too fast.

**The out-of-order core: a good guide, not a promise.** Only CoreMark has been
compared with the RTL (#330). The model said 1.32 instructions per cycle for what
was built then, the RTL did 1.185. Most of the difference is fetch: the model takes a
whole doubleword of code per cycle, the RTL two instructions. With a fetch like that
and the carry-less multiply of that time the model says 1.21, 2% too fast. With the
early wakeup of loads it says 1.36, and the RTL does 1.296: 5% too fast. What
speaks for it otherwise:

- With FROST's sizes and CoreMark built with FROST's compiler flags and
  branch profiles it gives 7.02 CoreMark/MHz. FROST publishes 6.68, so the
  model is 5% too fast. This is one number of one program, and it was used
  while the model was written: it led to a mistake in the predictor.
- Thirteen short programs whose time can be worked out by hand (chains of
  additions, loads, multiplications, misses, wrong guesses, ...) take exactly
  that time, with 2, 3 and 4 lanes and in the design.
- More of anything never makes all programs together more than 0.05% slower,
  see below.

It is too optimistic in some points: wrong paths use no queue places and
bring nothing into the caches, there are no bank or write-port conflicts, and
loads never have to be repeated. Differences below about 0.5% mean nothing.

The lanes, the window and the queues were chosen on the same small programs that
the tables show. The caches, the TLB and the predictors were chosen on
[real programs](#real-programs), where the model knows no wrong paths, no real
interrupt times and no devices.

### The self-check

`make -C tools/core-model check` runs as part of `make test`. It needs less
than half a minute, on seven tiny traces in `tools/core-model/tests`:

- the short programs with known times, and branch patterns that a predictor
  has to learn;
- 42 steps for each width, 41 for the design and 13 for the reference core (more
  lanes, a larger window, a shorter latency, ...): none may be slower. Allowed
  are 0.05% for all programs together and 1% for a single one, because other
  instructions in flight change what the predictor and the caches see, and
  "oldest ready first" does not always start the most urgent instruction. The
  largest losses there are 0.03% and 0.94%. The design keeps places longer, so
  more depends on the order: there it is 0.2% and 1.5%, with 0.13% and 1.3%
  seen. A larger predictor has to be faster only where it guesses better,
  because some of the traces are too short to train it;
- an early version of the model let some wrong guesses cost nothing. That
  mistake can be switched on (`plantbug=1`), and both checks above must
  notice it;
- the model of the reference core within 2% of the RTL on a short Dhrystone run (recorded
  before #180, #182 and #279, so with the old predictors and data cache);
- in the same model an interrupt behind a division waits until the division is
  done. The model once waited for ever there, and the first real programs from the
  RTL showed it;
- `misses check`: loops over as many lines, pages or jumps as a table holds must miss
  once each, and in a table of half the size more often. And the code of every trace
  must go on where the instruction before it says;
- the cycles of every preset must equal `tests/expected.txt`. After a wanted
  change: `make check-accept`.

### Crypto timing

The table counts cycles from the start of an instruction to the earliest
start of one that uses its result, with other operands ready and issue slots
free. Both RTL columns come from the source at `690a525e` (#503). The F2
build uses the two-lane out-of-order core.

| Instructions | Reference RTL | Two-lane out-of-order RTL | `today`, `ooo2`, `ooo3`, `ooo4` | `design` |
|---|---:|---:|---:|---:|
| CLZ, CTZ, CPOP (including W), XPERM4, XPERM8, SHA-256 and SHA-512 | 2 | 4 | 1 | 1 |
| AES | 3 | 4 | 1 | 1 |
| CLMUL, CLMULH, CLMULR | 3 | 4 | 1 | 5 |

Both RTL cores can start a new independent crypto instruction every cycle.
In the [reference core](../rtl/core/slop_core.sv), `cry_stall` waits one extra
cycle for [`bop_pipe`](../rtl/core/slop_bext_pkg.sv) and a second for `bop_wb`.
The [out-of-order core](../rtl/ooo/slop_ooo_slow.sv) sets `LATE=1` for the
[crypto unit](../rtl/core/slop_crypto_pipe.sv). For a start in cycle S it books
the result in S+1. A user can start in S+4. The value appears on `result_o`
in S+5.

The [`design` preset](../tools/core-model/config.cpp) still spaces independent
carry-less multiplies 4 cycles apart. Use `design clmul=4 clmulbusy=1` to match
the two-lane RTL for those three instructions alone. In the [RTL comparison
for #240](PERFORMANCE.md#coremark-over-time), the same CoreMark binary took
3,652,347 cycles before the change and 3,582,557 after it.

For #186 the [reference model](../tools/core-model/inorder.cpp) still needs
both latencies. The [out-of-order model](../tools/core-model/ooo.cpp) needs
to send the other instructions through the slow queue. Both need fresh
traces to check the changes against RTL.

## What is modelled

**Both:** L1 caches with the RTL's way of replacing lines (`used=1`: the one since
#176, `used=0`: the one before), one memory bus, dirty lines written back, a TLB and page walks through the data
cache, return stack, predictors. An L2 can be added (`l2=1024`, `l2lat`: cycles to
the first word), and a second level of the TLB (`tlb2=1024`, 4 ways, a hit there
costs 4 cycles). SFENCE.VMA empties both levels, or drops only what it names in both
(`fence=1`). The RTL does something in between: it empties its 32 entries, but in the second
level only the sets of the address. With a second level `fence=1` is closer to it.

**The reference core** (`inorder.cpp`): a copy of the timing rules in
`slop_core.sv`, `slop_fetch.sv` and `slop_dcache.sv`: fetch buffer, target buffer (`btb` entries in
`btbways`; what empties it in the RTL empties it here, with `btbkeep=1` nothing does), the
rules for two instructions at once, load look-ahead and store buffer, long
operations, code fetched on a wrong path.

**Out of order** (`ooo.cpp`), every cycle: finish in order, start the oldest
ready instructions, rename, fetch one block. A load waits until the addresses
of all older stores are known and takes its value from a waiting store. After
a wrong guess fetch restarts 3 cycles after the branch started, and new
instructions need 5 cycles to rename.

**The design** has these rules on top. Each is an option (`model.h`):

- An instruction retires 4 cycles after its result at the earliest, a load or
  store when it has passed the load pipe (`lag`).
- No snapshots: after a wrong guess, renaming goes on 2 cycles after the branch
  has retired (`flush`).
- One queue for each ALU (`split`). Places can be filled again only later
  (`hold`, `turn`), and a load keeps its place until its data is there.
- Multiply, divide and carry-less multiply start through the second ALU's slot,
  and their results take the place of a load (`slow`, `clmul`, `clmulbusy`).
  The other [crypto instructions](#crypto-timing) use integer ALU slots.
- Vector, floating-point, atomic and device instructions start one after the
  other as soon as nothing older can fail, and younger ones go on (`head`). Only
  loads wait until an atomic, a device access or a vector store before them is
  over. Floating-point loads and stores run like all others (`fp`).
- That nothing older can fail is known 2 cycles after the last one of them has
  proven it.
- A small direct-mapped TLB (`utlb`). A page that is not in it costs 8 cycles
  more, and only an instruction before which nothing can fail may ask for it. With
  `sure=2` the same holds for a line that the data cache does not have, with
  `sure=0` for neither.
- One branch per cycle retires, because the predictors learn from one (`learn`).
- The order in which a changed line is written back (`victim`, also for `today`).
  With `blocking=1` the data cache answers nothing during a miss, like that of the reference core.

**Not modelled:**

- Vector code. It is replayed with the time the RTL took, and its memory
  accesses do not reach the cache model.
- Floating point, CSR, fence and atomic instructions run alone in `ooo2` to
  `ooo4`, as planned in #192. Floating point has the RTL's times.
- Page sizes are not in the trace. Kernel text and the linear map count as 2 MiB
  pages, everything else as 4 KiB. Traces from QEMU have physical addresses, but only
  `misses` uses them.
- What only the F2 build has (`SLOP_FPGA_TIMING`), like its tables of PMP verdicts. They cost
  real programs [0 to 1.7%](PERFORMANCE.md#sizes-for-real-programs).
- Loads on a wrong path, and interrupts at other times than in the trace.

