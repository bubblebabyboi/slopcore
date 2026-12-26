# Core model

How big should the parts of the out-of-order core be? Building each size in
RTL would take months. [`tools/core-model`](../tools/core-model) answers it
in seconds: a small C++ program that replays the instructions of a real run
and counts the cycles, once on today's in-order core and once on the planned
out-of-order one (#185). All speeds here are per clock cycle. What a size
does to the clock is not in the model; #187 measures that.

- [Run it](#run-it)
- [The sizes](#the-sizes)
- [Other choices](#other-choices)
- [Branch predictors](#branch-predictors)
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
| `today` | the in-order core of this repository |
| `ooo2`, `ooo3`, `ooo4` | the planned core with 2, 3 and 4 lanes and the sizes below |
| `frost` | FROST, with the numbers from its documents, for comparison |

`record.sh` builds the benchmarks and the simulator, runs them, and keeps
only a packed trace, one to five bytes per instruction, in
`build/core-model/traces`. Nothing of that goes into git.

| Program | Instructions | Why |
|---|---:|---|
| CoreMark, Dhrystone | 5.2 M, 1.0 M | the usual scores |
| C kernels of `sw/bench/kernels` | 2.4 M | simple loops. The floating-point ones have their own column and do not count in the mean |
| [`sw/bench/programs`](../sw/bench/programs/README.md): sort, tree, interp, lz, hash | 3.3 M | branches and loads that are hard to guess |
| the same with 10 to 20 times more data (`.l`) | 7.6 M | cache misses |
| Linux 6.12, 4 M instructions of the kernel start-up | 3.0 M measured | supervisor code, page tables, large code |

The mean is the geometric mean over all these programs. Memory answers after
40 cycles in all tables (`lat=40`). `large40` is the large run on an RTL with
that memory. It is only there for the comparison with the RTL.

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

All limits together, against today's core at the same clock:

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
CoreMark (1.32x and 1.18x). Not every program gains: quicksort is 7% slower
per cycle than today with two lanes, because a wrong guess costs more in the
longer pipeline. Scalar floating point falls from 0.55 to 0.31 instructions
per cycle, because each such instruction runs alone (#192).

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

Speed against 64 two-bit counters on today's core, and against `tage:1024`
in the planned cores, which also guess indirect jumps:

| Predictor | Today | Wrong per 1,000 | 2 lanes | 3 lanes | 4 lanes |
|---|---:|---:|---:|---:|---:|
| 64 two-bit counters (`counters:64`) | 0 | 34.9 | -5.6% | -7.2% | -7.9% |
| 1,024 counters | +0.2% | 33.2 | -5.1% | -6.7% | -7.3% |
| 4,096 counters picked with global history (`gshare:4096`) | +0.2% | 32.8 | -5.1% | -6.4% | -6.8% |
| Tagged tables, 4 of 256 (`tage:256`) | +1.1% | 26.5 | -0.6% | -1.0% | -0.9% |
| 4 of 512 | +1.2% | 25.8 | +0.2% | +0.4% | +0.2% |
| **4 of 1,024** | +1.2% | 25.6 | 0 | 0 | 0 |
| 4 of 4,096 | +1.4% | 24.8 | +0.8% | +0.9% | +1.2% |
| 6 of 4,096, longer history (`tagebig:4096`) | +1.5% | 24.1 | +1.4% | +2.0% | +2.0% |
| Never wrong | +7.3% | 0 | +30% | +42% | +50% |

**Direction (#180).** Only tagged tables with several history lengths help;
counters picked with global history do not. On today's core they bring 4.5%
on CoreMark but only 1.2% on average. Out of order 512 to 1,024 entries per
table are enough for these programs. Their code is small, so large programs
may want more.

**Indirect jumps (#182).** A table that uses the path of earlier jumps makes
the interpreter 17% faster today, 2.4x with two lanes and 3.2x with four.
Remembering only the last target brings nothing there. A return stack of 8
is enough here: 16 entries add 0.5% on Linux.

**Taken branches.** Today 16 targets are remembered. 64 bring 1.4% on
average. The planned cores need 128 or more.

**For today's core**, 64 targets, `tage:512`, path history and 8 returns
together bring 4.6% on average and 6.4% on CoreMark.

## How far to trust it

**Today's core: to the cycle, almost.** A trace holds the cycle in which the
RTL finished every instruction, so the model can be compared directly
(`core-model rtl : TRACE...`):

| Program | Instructions | RTL cycles | Model |
|---|---:|---:|---:|
| CoreMark | 5,246,413 | 5,200,507 | 0.00% |
| Dhrystone | 1,036,022 | 978,220 | 0.00% |
| `sort`, `tree`, `interp`, `lz`, `hash` | 3,271,764 | 3,568,056 | at most 0.01% off |
| the same, larger data, memory after 1 cycle | 7,564,615 | 9,113,385 | at most 0.05% off |
| the same, memory after 40 cycles | 7,564,615 | 13,412,196 | at most 0.04% off |
| C kernels, 13 | 2,404,986 | 4,050,166 | at most 0.65% off, one -2.35% |
| Linux kernel start-up, memory after 40 cycles | 2,999,999 | 11,880,712 | -0.16% |

The kernel that is 2.35% off (region 20, `vadd_i64`) is short, and the vector
version of another kernel ran just before it. The model does not follow
vector code into the data cache, so it starts with other lines there. The
rules come from the RTL and `CORE.md`. The one for code fetched on a wrong
path was only added after Linux came out 3 to 5% too fast.

**The out-of-order core: a good guide, not a promise.** There is no RTL to
compare with yet. What speaks for it:

- With FROST's sizes and CoreMark built with FROST's compiler flags it gives
  6.90 CoreMark/MHz. FROST publishes 6.68, so the model is 3% too fast. This
  is one number of one program, and it was used while the model was written:
  it led to a mistake in the predictor.
- Thirteen short programs whose time can be worked out by hand (chains of
  additions, loads, multiplications, misses, wrong guesses, ...) take exactly
  that time, with 2, 3 and 4 lanes.
- More of anything never makes all programs together more than 0.5% slower,
  see below.

It is too optimistic in some points: wrong paths use no queue places and
bring nothing into the caches, there are no bank or write-port conflicts, and
loads never have to be repeated. The L2 was never compared with hardware
either. Differences below about 0.5% mean nothing.

The sizes were chosen on the same programs that the tables show, and all of
them are small. gcc, Python, SSH and a Debian boot (#172) need the F2 and are
still missing. They have more code and more data, so they should ask for more
predictor and more cache first.

### The self-check

`make -C tools/core-model check` runs as part of `make test`. It needs less
than half a minute, on seven tiny traces in `tools/core-model/tests`:

- the short programs with known times, and branch patterns that a predictor
  has to learn;
- 32 steps for each width and 12 for today's core (more lanes, a larger
  window, a shorter latency, ...): none may be slower. Allowed are 0.5% for
  all programs together and 2.5% for a single one, because other instructions
  in flight change what the predictor and the caches see, and "oldest ready
  first" does not always start the most urgent instruction. A larger
  predictor has to be faster only where it guesses better, because some of
  the traces are too short to train it;
- an early version of the model let some wrong guesses cost nothing. That
  mistake can be switched on (`plantbug=1`), and both checks above must
  notice it;
- the in-order model within 2% of the RTL on a short Dhrystone run;
- the cycles of every preset must equal `tests/expected.txt`. After a wanted
  change: `make check-accept`.

## What is modelled

**Both:** L1 caches with the RTL's sizes and its way of replacing lines, one
memory bus, dirty lines written back, a TLB and page walks through the data
cache, return stack, predictors.

**In order** (`inorder.cpp`): a copy of the timing rules in
[`CORE.md`](CORE.md) and `rtl/core`: fetch buffer and target buffer, the rules
for two instructions at once, load look-ahead and store buffer, long
operations, code fetched on a wrong path.

**Out of order** (`ooo.cpp`), every cycle: finish in order, start the oldest
ready instructions, rename, fetch one block. A load waits until the addresses
of all older stores are known and takes its value from a waiting store. After
a wrong guess fetch restarts 3 cycles after the branch started, and new
instructions need 5 cycles to rename. An L2 can be added (`l2=256`).

**Not modelled:**

- Vector code. It is replayed with the time the RTL took, and its memory
  accesses do not reach the cache model.
- Floating point, CSR, fence and atomic instructions run alone in the
  out-of-order core, as planned in #192. Floating point has the RTL's times.
- Page sizes and physical addresses are not in the trace. Kernel text and the
  linear map count as 2 MiB pages, everything else as 4 KiB.
- Loads on a wrong path, and interrupts at other times than in the trace.
