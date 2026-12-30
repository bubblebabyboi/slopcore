# Out-of-order core: the design

A simple core starts its instructions in program order. When one waits, for example
for a load, everything behind it waits too. Slopcore's core (#185) keeps up to
32 instructions in flight and starts whichever has its operands. They still take
effect in program order, so no program, trap or debugger can tell the difference.
Where this page and [OOO_CIRCUITS.md](OOO_CIRCUITS.md) compare it with something, that is the
[reference core](VERIFICATION.md#the-tests-of-the-out-of-order-core) of the tests.

This page says how it is built and in which steps, so that several people can work at
once. The structs between its parts are in
[`slop_ooo_pkg.sv`](../rtl/ooo/slop_ooo_pkg.sv). The hard circuits have a page
of their own ([OOO_CIRCUITS.md](OOO_CIRCUITS.md)). No code of another core was used; published ideas
are named. (m): measured with the core model or Yosys, (e): an
[estimate](#how-the-numbers-were-made).

## In short

```
     in program order         |          in any order             |  in program order
                              |                                   |
 F1 -> F2 -> D1 -> D2 -> R -> Q -+-> ALU queue 0 --> S  G  X ---------+
 next  I$    cut   de-   new     |   ALU, branches                    |
 PC    RAM   out   code  names   +-> ALU queue 1 --> S  G  X ---------+
                                 |   ALU                              +-> reorder -> commit
                                 +-> memory queue -> S  G  X  M1  M2 -+   buffer
                                 |   loads, stores                ^   |
                                 +-> slow queue ---> units -------+   |
                                 |   multiply, divide, crypto     |   |
                                 +-> head queue ---> units -------+---+
                                     FP arithmetic, vector, atomics, CSRs, devices:
                                     one at a time, in program order
```

1. **A window and a head.** Common instructions run in any order in the *window*.
   All others run at the *head*: one at a time, in program order, in the units of
   `rtl/core`, and only when nothing older can still fail. So nothing in these
   units ever has to be undone.
2. **One way back.** Whatever goes wrong, the whole window is emptied at once, when
   the instruction that went wrong is the oldest one: the *flush*.
3. **Do it again.** A load or store that meets something unusual (a device, a page
   fault, a misaligned address) only sets a bit. When it is the oldest one, the head
   does it again and finds the exact trap: a *redo*.
4. **Slow is always right.** Any load or store may go to the head, any other
   instruction may run alone. So at first everything runs alone, and then one class
   after the other moves into the window.

| Per clock cycle (m) | Reference core | First release (step 8) | Complete (step 11) |
|---|---:|---:|---:|
| Mean of 14 small programs | 1.00x | 1.08x | **1.25x** |
| Mean of real programs: Linux boot, gcc, Python, gzip, ssh | 1.00x | up to 1.16x, [with a wider fetch](#how-the-numbers-were-made) | **1.23x** |
| CoreMark, instructions per cycle | 1.06 | 1.21 | **1.59** |
| Quicksort | 0.82 | 0.64 | 0.73 |
| Floating-point kernels | 0.55 | 0.73 | 0.74 |

That is about 6.1 CoreMark/MHz (e). **Measured in the RTL: 1.499
instructions per cycle, 5.71 CoreMark/MHz.** Quicksort is slower per cycle than on the
reference core, because a wrong guess costs 9 cycles instead of 3. **The larger part must
come from the clock.** Each part alone has at most 8 LUT levels between two registers (m),
as many as 300 MHz allows (#149). Joined, [one path has 9](#size-and-longest-paths),
and the divider had 10 before it counted leading zeros a cycle earlier; the whole core has 11. **And real programs need the
[second-level cache](CORE.md#second-level-cache),** because at a fast clock they mostly
wait for memory. It exists, but no F2 image has it yet (#160).

| Complete design against the reference core at 100 MHz (m) | 100 MHz | 200 MHz | 300 MHz |
|---|---:|---:|---:|
| Small programs | 1.3x | 2.2x | 3.1x |
| Real programs | 1.2x | 1.6x | 1.9x |
| Small programs, 1 MiB second-level cache | 1.5x | 2.9x | 4.2x |
| Real programs, 1 MiB second-level cache | 2.3x | 3.7x | 4.8x |

## Decisions

What a decision costs is the mean of the small programs (m). Real programs and
CoreMark are named where they differ much.

| | Decision | Reason | Not taken |
|---|---|---|---|
| 1 | A new core file with the ports of `slop_core.sv`, but with its data cache inside; `slop_cpu.sv` has it, or the reference core with `+define+SLOP_INORDER`. Logic that both need has files of its own (#274) | The pipeline of `slop_core.sv` stops as a whole (`mem_stall`, `ex_hold`), and that wire rules out a fast clock. No tested logic exists twice | Changing `slop_core.sv` step by step: more work per cycle, but no better clock |
| 2 | The reorder buffer holds status (done, open, failed, `rd`, PC), no results and no exceptions | Results are in the registers; a redo finds the exception again | A record of the exception: one more thing that can belong to the wrong instruction |
| 3 | No copies of the register map (snapshots): the window is emptied when the wrong branch commits | Costs 0.8%, real programs 0.6%, FP kernels 5.5%. Saves about 1,250 LUTs and a second kind of flush in every queue | 8 snapshots |
| 4 | Two ALU queues of 6 with one pick each | Costs 0.8%, CoreMark 2.1%. 2,207 LUTs and 5 levels instead of 3,802 and 7 | One queue of 12 that picks two |
| 5 | One result port for loads and everything slow | Costs nothing, CoreMark 0.5%. Saves a write port and a wake port | Results through ALU 1: -0.9%, CoreMark -2.0% |
| 6 | A load wakes its users before it knows that it hits: 3 cycles instead of 5. [ALU queues and memory queue take that bet](#the-early-wakeup-of-loads), slow units and head do not | Brings 8%, real programs 2%, CoreMark 12% with `slop_fetch`, 9% in the RTL. It is the only guess inside the window | Multiplies that bet: 0.04% on CoreMark in the RTL |
| 7 | Only an instruction that can no longer be removed starts a page walk. The others may look into the TLB of the MMU | No page walk for a wrong path, and the D bit is exact. In the RTL loads over 128 pages of 4 KiB take 5.0 cycles each, 16.2 when the others do not look (#350) | Walks for everybody that only read, and the head sets the A and D bits |
| 8 | A load asks memory for a missing line at once, also while something older can still fail (`LINES_EARLY = 1`), but only for a line that its program may read | Five recorded programs average 1.60% faster without a second-level cache and 2.64% faster with 1 MiB. See [risk 2](#risks) | It waits until nothing older can fail (`LINES_EARLY = 0`). The D$ then fetches 2 to 3% fewer lines |
| 9 | No load queue | Only this core writes memory: one hart, no DMA ([PROGRAMMING.md](PROGRAMMING.md)). A second hart (#60) needs one | |
| 10 | The store queue is searched by the low 12 address bits | They are the same before and after translation, so the search runs beside it. 633 LUTs and 184 as RAM instead of 1,334, 6 levels instead of 7 | Full addresses, bytes of several stores put together |
| 11 | FP loads and stores in the window, FP arithmetic at the head | 0.74 instead of 0.13 for about 700 LUTs (e) | The [other ways](#floating-point-and-vector) |
| 12 | [A front end](#front-end) and a [D$](#memory) of its own | The front end is needed for the clock, and brings CoreMark 14%: `slop_fetch` gives two instructions per cycle at most, and none from the next doubleword in the first cycle in one ([numbers](#how-the-numbers-were-made)). `slop_dcache` gives no hits for about 50 cycles after a miss | `slop_fetch` and `slop_dcache` of the reference core |

Sizes: a window of 24 costs 2.3%, one of 48 brings 0.4%. ALU queues of 4 cost 3.5%,
CoreMark 10%; of 8 bring 0.2%. A memory queue of 6 costs 2.5%, one of 10 brings 0.3%.
Two slow places instead of three cost CoreMark 2.1%, 6 stores instead of 8 cost real
programs 0.8%. A small TLB of 32 pages instead of 64 costs real programs 0.9%, one of
128, as built since #399, brings them 0.6%. All sizes and the number of lanes are parameters. In the RTL the
window has to be a power of two: 32 is built, and 64 passes the same tests.

## Pipeline

F1 picks the next PC and gives it to the I$. F2 reads the I$ and the TLB. D1 checks
the tags, cuts out the instructions and compares them with [what F1 believed](#front-end).
D2 decodes two of them and finishes all constants, so that no ALU has to add a PC. R
gives registers new names. Q finds out what each operand waits for and writes the queues. S picks the oldest ready instruction of a
queue, G reads its registers, X is the ALU or the address adder, M1 and M2 are the
data cache. There are registers between all stages.

| Cycle | ALU | Load | Store | Branch | Multiply |
|---|---|---|---|---|---|
| c, c+1 | S, G | S, G | S, G; needs only the address | S, G | S, G |
| c+2 | X, bypass, write | X: add | X: add | X: compare | DSP |
| c+3 | report | M1: D$ RAM, small TLB, older stores | M1: offset into the store queue | F1 of the right path | DSP |
| c+4 | commit decides | M2: tags, way, align, bypass | M2: page into the store queue | F2; commit decides | add |
| c+5 | committed | write, report | report when the data is there | D1; committed | M2: bypass |
| A user may start (S) | c+1 | c+3, on a bet; else c+5 | | | c+4 |

- **A wrong guess costs 9 cycles** from the start of the branch to the start of the
  first right instruction: F1 in c+3, F2, D1, D2, R in c+7, Q, S in c+9.
  Emptying the window hides behind that: the branch commits in c+5 together with the
  flush, and R could read the clean map from c+6 on. It costs time only when the
  branch has to wait for older instructions. A JALR costs the same, because `rs1 +
  imm` is compared with the guess without adding (Cortadella and Llabería, 1992).
  One more stage in front costs 1.1% (m).
- **Who can still fail?** The reorder buffer tells everybody in every cycle
  (`progress_t`) which place is the oldest one that can. Whoever has to wait for older
  instructions compares his own place with it. The news is a few cycles old, so he may
  wait longer than he must, but he never starts too early.
- **Does CoreMark need fast multipliers?** A new carry-less multiply every cycle (#240)
  instead of one in four steps brings 1.9% in the RTL, because GCC 16 computes the checksum
  with it. In the model (m) an integer multiply in 3 cycles instead of 4 brings 0.9% more,
  both units in 3 cycles 1.6%, and an integer multiply in 5 cycles costs 1.7%. Without the
  early wakeup of loads the same core would lose 14.6%.

## Rules

Every simulation checks them. P: proven for any number of cycles on a small prototype
(4 to 8 places). The real blocks need
[proofs of their own](VERIFICATION.md#what-the-out-of-order-core-must-promise); that
page says which have one.

| | Rule | Owner |
|---|---|---|
| 1 | Instructions enter at rename and leave at commit, both in program order | reorder buffer, P |
| 2 | Each instruction has a bit `open`: it can still fail. Set at rename for loads, stores, branches and all that runs at the head; cleared once, never set again. What has failed stays open | reorder buffer, P |
| 3 | An instruction is *certain* when nothing older is open. Only then may it start at the head or start a page walk | reorder buffer, P; all who wait |
| 4 | Only commit and the head change what a program can see | commit, head |
| 5 | One flush, one cycle after a failed instruction was the oldest. It clears every valid bit in queues and pipes. Whatever else is said in that cycle does not count, except the commit of the failed instruction itself | reorder buffer, P |
| 6 | In the window nothing traps, reaches a device or changes a CSR: it has no path to uncached memory. Fetch, and a page walk for fetch, may read uncached memory only while nothing older is left in the core (#131) | load pipe, fetch, MMU |
| 7 | A physical register is in the committed map or in the ring of spares, never in both or neither. Only commit moves it, by an exchange | rename, P |
| 8 | Every place an instruction will need is taken at rename. Nobody asks for room later. A place in the reorder buffer is given out again after the cycle of its commit, not in it | rename, P |
| 9 | An instruction waits only for older ones, and what is shared (walker, line fill, divider) ends by itself | all queues |
| 10 | Memory has one writer at a time: committed stores, or else the head | store queue, head |
| 11 | A result counts only if all its operands were there | units, P (needed from step 10) |

- **What a wrong path may do:** run ALU instructions, read the D$, and fetch, with all
  that belongs to it: lines for the I$, page walks, and A bits, as RISC-V allows. With
  `LINES_EARLY = 1`, as set now, it also brings lines into the D$ ([choice 8](#decisions)), but only
  such that the program may read at this moment: page table, privilege level, SUM, MXR and PMP
  are checked before memory is asked, and a device is never asked. It never writes memory, CSRs, vector registers or `fflags`, and the predictors
  learn only at commit. A load that is not allowed gives no data to anything behind it.
- **Side channels.** Wrong paths leave traces in the caches, as in every out-of-order
  core. An instruction that closes rename stops them, for instance `csrr` of `cycle`
  or FENCE.I ([Commit](#commit)): it starts when nothing before it can fail any
  more, and nothing behind it runs before it is over. `csrr` of `sscratch`, `sstatus`
  or `time` does not.
  A load on a wrong path that misses leaves its line in the D$, and which one that is may depend
  on data. So a bounds check in the kernel that is guessed wrong can show user mode by the
  time of a later load what lies behind the array (Spectre variant 1), as on every core whose
  loads do not wait. Software has to stop that where it matters, with a mask on the index
  or with an instruction that closes rename. `LINES_EARLY = 0` closes only this way: a load on a
  wrong path then asks for no line, but one that hits still marks its line as used.
  What a program may not read at all, no wrong path reads (Meltdown): such a load gets no data
  and asks for no line.
  Where an indirect jump or a return is guessed to go depends only on what the same
  privilege level did since `satp` was written ([whose guesses count](CORE.md#whose-guesses-count),
  #400). So user mode cannot send the wrong path of the kernel to an address of its choice
  (Spectre variant 2), nor can another process. The guessed directions of branches are shared.

## Front end

`slop_ooo_fetch.sv` (#155, #181). The fetch of the reference core, `slop_fetch`, looks at the
bytes to find the next PC, which takes 17 LUT levels from register to register. This one
knows the next PC before the bytes are there, and has 8.

**It goes in steps.** A step starts at some address and ends with that doubleword, or
behind the first branch or jump that is taken. A table says for the start of a step what
it meets and where that leads: a fetch target buffer (Reinman, Austin, Calder, 1999), here
for one doubleword at a time. So every cycle makes one step:

```
 100c  loop: lw   a5, 0(a0)      step 100c: nothing known, goes on at 1010
 1010        c.addi a0, 4
 1012        c.add  a4, a5       step 1010: "a branch ends in parcel 3, to 100c"
 1014        bne  a0, a1, loop
```

| Cycle | F1: next step | F2: I$ | D1: check | To decode |
|---|---|---|---|---|
| 1 | 100c | | | |
| 2 | 1010, branch taken | 100c | | |
| 3 | 100c | 1010 | 100c: right | `lw` |
| 4 | 1010, branch taken | 100c | 1010: right | `c.addi`, `c.add` |
| 5 | 100c | 1010 | 100c: right | `bne`, `lw` |

**D1 checks everything a table said** against the bytes. An entry that is wrong, old or
made by another program with the same address bits costs cycles, never a wrong
instruction. So nothing ever empties these tables, not even a reset: they have no valid
bit, and the testbench starts with random contents. Indirect jumps and returns are different.
Only the register says where they go, long after D1, so their guesses
[have an owner](CORE.md#whose-guesses-count).

| Who knows the jump | Cycles that F1 loses |
|---|---|
| First level, 256 steps, LUT RAM: answers in the same cycle | 0 |
| Second level, 4,096 steps, block RAM: answers in F2 | up to 2 |
| Nobody, D1 finds it: it is guessed there, if F1 has met no other one since | 3 |
| The same, but F1 has met one, or an entry was wrong: the steps are taken back | 3 or 4 |

The queue behind D1 hides many of them. A loop of 700 pieces with a jump behind every
three instructions, far too many for the first level, still gives 1.98 instructions per
cycle if they lie one behind the other. In an order that jumps back and forth it is 1.36.

| Decision | Reason |
|---|---|
| 8 bytes per read of the I$ | 16 bring 0.1% to 0.4% with two lanes (m), but need two tags, two tables and wider shifters |
| The queue holds whole instructions, 32 places in four RAMs | Lengths are found once, in D1. An instruction across two doublewords is put together there, so behind it nobody knows about halves. 12 to 16 are enough (m); a step on its way keeps four places, and LUT RAMs have 32 rows anyway |
| The second level has one way, and its rows fill the first level | A row is for 32 bytes. F2 reads the row where a jump leads, then those behind it, before F1 gets there. Four ways (#181) bring 0.1% to 0.3% more (m) |
| A jump that nobody knew is guessed in D1 | The predictors need no repair if F1 has met no other one since. This and the row above brought a piece of gcc that jumps through much code from -11.7% to -2.4% against `slop_fetch` (m) |
| D1 believes F1 | The queue takes every step at once. Whether it was right goes into a register, and the next cycle takes back the step and what it gave to decode (`take_back_o`). Waiting for the answer made paths of 17 levels |
| If the queue is empty, D1 gives to decode directly | One cycle less after each wrong guess: the same piece of gcc then has -1.2% (m) |
| Fetch has a table of 16 pages of its own | The MMU and the PMP answer into registers. A page that the PMP splits is asked for word by word. A trap, xRET, SFENCE.VMA, FENCE.I and writes to `satp`, the PMP, or FS and VS in `mstatus` empty it: whenever fetch gets a new PC from the head. An entry gets its address and its permissions from the same cycle: if the program moves a page without SFENCE.VMA, the MMU may name another one in the next cycle |

**The predictors hear of a branch in F1**, long before it is decoded. Going back is what
they do for wrong guesses anyway: a branch or JALR leaves a mark under its number, any
other jump under one of 16 more marks (`PLACES`, `BRANCHES = 32`), and steps are taken back
by a "wrong guess" of the last mark before them, whose outcome was right.

**Uncached memory** is read only when the request is the oldest thing in fetch and nothing
older is in the core (`ireq_first_o`, #131). A step that is made again keeps its bytes. Only
two steps in one word, with a branch between them, read it twice, which is allowed.

In the RTL 20 iterations of CoreMark take **3,501,077** cycles, that is 5.71 CoreMark/MHz.
Measured in #336, before the early wakeup, with `slop_fetch` in this core and with this front
end:

| CoreMark, 20 iterations | Cycles | Instructions per cycle |
|---|---:|---:|
| `slop_fetch` | 4,426,984 | 1.185 |
| This front end | 4,042,894 | 1.298 |

In the model (m), against `slop_fetch` in the same core, it brings Dhrystone 5.0%, CoreMark
3.4%, five small programs 1.5%, pieces of gcc 1.0% and -1.2%, Python 0.5%, Linux boot -0.1%.
That is less than in the RTL, because the model lets `slop_fetch` take up to four
instructions per cycle, and the real one takes two ([see below](#how-the-numbers-were-made)).
A program that jumps through much code loses, because `slop_fetch` finds the target of a
direct jump in the bytes by itself, and this one has to have seen it before. 512 steps
in the first level bring that piece of gcc 0.5%, 128 cost it 0.5%.

In the RTL the five programs of `sw/bench/programs`, with the early wakeup, take:

| Program | `slop_fetch` | This front end | |
|---|---:|---:|---:|
| Quicksort | 737,794 | 753,992 | +2.2% |
| Search in a tree | 785,207 | 813,789 | +3.6% |
| Bytecode interpreter | 965,116 | 772,950 | -19.9% |
| Compression | 377,832 | 355,603 | -5.9% |
| Hash table | 87,105 | 83,568 | -4.1% |

The first two are full of branches that nobody can guess, and there it loses:

- After a wrong guess `slop_fetch` gives the next instruction one cycle later in 84% of
  the cases: its path of 17 levels. This one needs two in 86%, and four if a 32-bit
  instruction starts in the last two bytes of a doubleword, as in the inner loop of
  quicksort.
- 3% more guesses are wrong (64,997 instead of 62,864), in the tree 9%. In four other
  layouts of the same programs it is 2.5% to 4.5%, in the tree 4% to 9%, so it is not chance.

Tried: asking the I$ one doubleword ahead of F1 makes the four cycles three. It brings
quicksort 0.9%, changes the others and CoreMark by at most 0.3%, and costs a ninth level.

## Renaming, and going back

There are 64 x and 64 f registers: 32 names plus one for each place in the window.
**They cannot run out.** `cmap` holds the numbers after the last commit, `spare` is
a ring with the 32 others, and `smap`, valid where `spec` is set, holds the newest
number given out in the window.

```
rename   new = spare[give++];  smap[rd] = new;  spec[rd] = 1
source   spec[rs] ? smap[rs] : cmap[rs]
commit   exchange cmap[rd] with spare[take++]
flush    give = take;  spec = 0;  all registers are ready
```

`spare[take]` is by itself the register of the oldest writer in the window. So the
reorder buffer stores no register numbers, and none can be forgotten or freed twice.
ALU 0, ALU 1 and load pipe each write a copy of the registers of their own, a bank
(register write specialization: Seznec, 2002). The bank travels with the number, so
the reader knows which copy to take.

**All mistakes use the same two bits.** What the oldest instruction does:

| Done | Failed | It commits | Then |
|---|---|---|---|
| yes | no | once it is not open | |
| yes | yes | alone | flush. A wrong branch steered fetch long ago; xRET, FENCE.I, SFENCE.VMA and writes to `satp`, the PMP, or a new FS or VS in `mstatus` give the next PC now |
| no | yes | no | flush. Trap: go on at the handler. Redo: at the same PC, and the load or store there goes to the head |

- **A wrong branch** steers fetch at once and closes rename until the next flush. If
  an older branch also turns out wrong, it takes over; a younger one is ignored. The
  branch stays open, so nothing behind it starts at the head. At the flush everything
  older has committed: nothing still needed is in flight, and all valid bits may go.
- **The front end** numbers branches and JALR, up to 16 between fetch and commit, and
  keeps by number what the predictors need to go back: the history, and which entry
  of the return stack was the newest. A call never writes over an entry that is still
  needed, so the stack is exact again. A wrong branch goes back to its number, a flush
  with a PC to the oldest number that has not committed
  ([built](CORE.md#with-16-branches-in-any-order)). At most one of them leaves fetch per
  cycle. Direct calls have no number, so the core also reports each one that commits.
- **When something is full,** rename waits, or takes one instruction if one place is
  left. Without a free branch number, fetch waits. The oldest instruction has all its
  places, so it never waits for one.

## Queues

- **ALU results are waited for by place,** not by number: 12 bits per operand, one
  for each place in the two queues. A pick clears its column, and the users can
  start in the next cycle without a compare in the loop (matrix scheduler: Goshima
  et al., 2001). This path must close in one cycle.
- **Everything else is waited for by number.** One result per cycle leaves the load
  pipe, and `wake_t` announces it. A result of a slow unit or of the head takes the
  slot of a load. It is booked four cycles before (`book_t`), and the memory queue
  starts nothing in that cycle. Slow units go first.
- **Slow units** ([built](OOO_CIRCUITS.md#slow-units) with the units in `rtl/core`): a user starts 4
  cycles after a multiply, carry-less multiply, AES or SHA instruction. The
  model has 5 for the carry-less one and a divide that is 3 cycles faster, see [below](#how-the-numbers-were-made).
- Queue 0 takes branches, both take ALU instructions, each one per cycle; rename fills
  the emptier. There are 6 read ports: two for each ALU, one for addresses, one for
  store data. The head borrows the last two, slow units those of ALU 1, and the owner
  pauses for a cycle (`pause_t`). While the vector unit runs, it owns the multiplier.

### The early wakeup of loads

In X a load bets that its data will come in M2. A user that starts in the next cycle
reads its registers just then and takes the data from the bypass. **If the data do not
come, the start did not happen.** So nothing ever has to be cancelled:

| Cycle | Load | User | User of the user |
|---|---|---|---|
| c+2 | X: "I will have it" (`wake_t.bet`) | hears it | |
| c+3 | M1 | S: starts, but keeps its place in the queue | hears that it started |
| c+4 | M2: hit or not (`m2_ok`) | G: are all operands there? (`came_t`) | S, the same way |
| c+5 | the queues hear if the data came (`wake_t.sure`) | came: X, its place is free (`won_t`). Not: it waits in the queue again | G: its operand is there only if the one before went into X |

- **One place decides.** `slop_ooo_exec.sv` compares in G what was bet with what is in
  the bypass. Without all its operands an instruction does not go into X: no result, no
  report, no redirect, no request to the D$, no training of a predictor. Then its own
  result is not in the bypass one cycle later, so whoever started on that has lost, too,
  over any number of steps and through both ALUs.
- **All queues hear the load pipe through registers.** The way from the hit in M2 to
  all queues, once the longest of the joined blocks, is gone. The hit now decides only
  what goes into X.
- **Why it does not deliver does not matter:** a miss, a busy D$, a page that is not in
  the small TLB, an older store with only some of the bytes or without its data, an
  access that the head has to do. The load tries again and bets again. A flush removes
  both.
- **Slow units and the head take only a bet that cannot be lost** (`bet_won`): a result
  that was booked. A multiply books its slot in the load pipe in G, and from then on
  everybody relies on it. The head tells the reorder buffer that an FP instruction
  cannot fail any more when it starts. Both would need a way back, and in the RTL it
  brings nothing: CoreMark 0.04%, all else 0.0%. FP kernels are where the model has them.
- **Data that did not come wake nobody.** A load that waits for an older store comes back
  when store data arrive. Data that had bet on this very load, and lost, must not count: the
  two would wake each other in every cycle, and no store would get into the D$ any more.
- **For younger loads a store counts as started** only when it has won, because its
  address goes into the store queue only then. The data of the stores leave in program
  order. If those in G have not come, the next ones do not start.
- **Two can leave an ALU queue in one cycle:** one that has won, and one that starts
  without a bet. Rename counts both.
- `slower_t.bet` (`+slop_slower=80`) lets no load bet. When step 10 was built
  (#343) that gave CoreMark in exactly the cycles from before, and Dhrystone in 716,383
  instead of 716,381: store data that take a result from the bypass now wake a waiting
  load one cycle later, when it is known that they came.
- In CoreMark 1.48 of 5.16 million starts of ALU instructions and addresses are bets, and
  1.5% of these are lost. In Dhrystone, which reads what it has just written, ALU
  instructions lose a quarter of their bets.

## Memory

**A load** starts when its address operand is there and all older stores have been
started once. In M1 it reads the D$, looks into the small TLB and searches the older
stores. In M2 it gets one of three answers, always after the same time:

| Found | Answer |
|---|---|
| hit, and no older store overlaps | the data |
| the youngest older store that overlaps has all bytes, its data and the same page | the data of the store |
| any other overlap, a D$ miss, D$ busy, page not in the small TLB | *later*: it keeps its place in the memory queue and tries again |
| misaligned, not allowed, a device, a page that the PMP allows only in part, an address that Sv39 does not have | *redo*: the head does it |

- **Who waits tries again,** the oldest first, as soon as anything happens that may
  help: a line, a page or a store is done, store data came, the D$ becomes free, or
  the load has become certain. And every 16 cycles in any case, so a forgotten event
  costs time but never stops the core. A hint of the D$ that stays on counts once, else
  loads could try again in every cycle. Loads whose line is on its way get hints of their
  own. The first try that finds the page keeps it, so the others cannot fault.
- **A page** that the small TLB does not have: the load or store asks the MMU from M2. If it
  is certain, the walker may read the page tables from the next cycle on and sets A and D
  bits at once, and no flush comes before the answer. If it is not certain, only the two levels of the
  TLB are asked. They answer with the page, if it is allowed, or with "none". What a page
  refuses counts only for one that is certain. There is one question at a time. One that
  got "none" waits until its instruction is certain, or until another one asks.
- **Two pages with one place** in the small TLB could push each other out for ever. So the
  oldest one that can still fail asks at once, whoever else has a question, and its page
  stays until it was there. With `LINES_EARLY = 0` a missing line, too, waits until the load
  is certain.
- **A and D bits** change in program order for a program that reads its own page table. For D
  the privileged architecture asks for that, for A it says that the update comes before
  the access in the order of memory, so a load behind it and a FENCE R,R has to see it. A
  walk for a store starts when all older stores are in the D$ and all older loads have
  their data: one of them may read that entry, and must not see the D bit yet. If a walk
  writes an entry, a younger load may have read the old one already: the head does the load
  or store again, behind a flush.
- **A store** leaves its offset in M1 and its page in M2. Its data follow in program
  order. It commits with both, and only then is it written to the D$, in order, in
  any cycle. The store queue names the next one a cycle ahead, so that the D$ has its
  tags and takes it in one cycle. Its place is free one cycle after the write.
- **The small TLB** has 128 entries, direct-mapped, each for a whole page (#78) that is
  cacheable and that page table and PMP allow, for reading and for writing. It is
  asked in machine mode too. Each entry says for which mode it is: privilege with MPRV,
  SUM and MXR. It also says if the page would be the same with the other value of SUM or
  MXR. SUM matters only for a page of the user in S mode, MXR only for one that cannot be
  read. So entries stay over traps, xRET and most writes to `mstatus`. SFENCE.VMA and
  writes to `satp` or the PMP empty it. Every flush from the head but a redo removes the
  entries that refuse something, because a trap handler may have allowed it since.
- **Blocks of 2 MiB** have a table of their own beside it, with 32 entries (#399). If the page
  table maps 2 MiB or more as one page, or nothing is translated, and the PMP allows all of it,
  the MMU says so with its answer. Then the block goes into this table, too, and none of its other
  511 pages needs a question. The kernel of Linux maps its memory like that. A block says for which mode
  it is and is forgotten as the small TLB is, but it never refuses anything: a store to a block
  without D asks. While the page of a walk that wrote an A or D bit waits for the head,
  nothing goes into this table.
- **The head's accesses** (AMO, LR, SC, vector, devices, redone ones) wait until
  older loads have their data and older stores are written. They have a port of
  their own at the D$, and the MMU and the PMP check every byte.
- **An atomic reads its address first,** as soon as that is there, even if its data come later:
  so the loads behind it wait only for the address (#399). It reads all its operands again when it
  starts, if they were not there. In the cycle in which it reads the D$ no load does. If a
  store is just written, it reads beside it, for it has said where it goes.
- **Its result has a place in the load pipe before it is there,** like that of a load that
  bets: an LR and an AMO book it when they ask the D$, an SC one cycle before. If
  the line is there, the result is, too, and its users start three cycles sooner. If not, the
  place stays empty, and the head books another one when it has the result.
- **An atomic does not wait for all older stores,** only for those of its own 8 bytes.
  It asks the store queue for them (`before_t`) and gets the answer in the next cycle.
  So it can write the cache before an older store of other bytes: nobody sees that, for
  there is one hart, and both have retired or will. Between the read and the write of an
  AMO the D$ takes no store. An atomic still waits for all older stores if it goes to a
  device or to uncached memory, or if the small TLB does not know its page: the page
  tables could be in one of those stores.
- **Loads behind such an access.** Rename stays open, and a load waits in the memory
  queue. Behind a FENCE, a vector store, or a load or store that the head does, it does
  not start until that is over (`hold_t`). Behind an AMO or SC it waits only until the
  head has read the address of that: from then on the store queue knows the offset
  (`lock_t`) and sends back the loads of the same 8 bytes, as for a store whose
  data are missing. All others go on. Nobody waits for an LR or a vector load.
  If the walk for an atomic or a vector load sets an A or D bit, all that is younger is
  removed when the instruction is over (#367): a load of that page table entry must see
  the bit, A at least behind a FENCE, and it may have read before.
  Behind a CSR instruction that may change SUM, MXR, MPRV or MPP younger stores wait,
  too (`hold_t.stores`), for the small TLB would look for the wrong mode.
- **Where they go** is in a table of their own (`slop_ooo_pages.sv`), 16 pages for loads and
  16 for stores that the PMP allows as a whole. It is read in the cycle before the access,
  so that this starts from registers and not behind MMU and PMP. A page that is not there
  costs two cycles more, and so does every access to a page that the PMP splits. Each entry
  says for which mode it is, like those of the small TLB, and the same events empty it.
- **Page walks.** The walker serves one at a time. A question for data stops a walk for
  fetch, and so do a trap, SFENCE.VMA and a write to `satp` or the PMP. A walk
  for fetch reads a table in uncached memory only when nothing older is left in the core and
  fetch still wants to go to this very address. Else a wrong path could read a device
  through a wrong table entry (#345). It does not wait in the walker: the D$ says that the
  table is not cached, the walk is given up, and fetch asks again from the start. So the
  walker is free for a page that data need, and nothing is left of a walk for a wrong guess.
- **The D$** ([circuit](OOO_CIRCUITS.md#data-cache); against `slop_dcache`, in the model: +1.6%,
  real programs 3.2%) goes on with loads and stores that hit while it fetches one line and
  writes one back. For a load that may not ask for its line yet nothing is fetched. A
  load for the line that is coming gets *later* until its word has come, and a hint for
  that, which no other load gets. A line of which stores write every word is not fetched, and Linux
  starts 4.6% sooner for that. To be fast it picks the way by 8 bits of the tag, so no two lines of a set
  may have the same 8: a miss replaces the one that has. The [memory
  bus](CORE.md#memory-bus-mbus) can carry a second miss at once, but this cache asks for one line at a
  time. In the model a second one brings 0.9%, real programs 11%, or 6 to 7% with a second-level cache.
- **The head's port of the D$** has to be as fast as that of the reference core, or vector loops
  lose: with 3 to 4 cycles for each access they took 1.78 times as long. The head says one cycle
  ahead where it goes, and a vector load two, as far as it has no index
  ([circuit](OOO_CIRCUITS.md#data-cache)). So consecutive, strided and segment accesses that hit
  take as long as there, but for the first one of a load. Loads and stores with an index take up
  to one cycle more for each element.
- **Eight ways at a high clock,** [as in the I$](CORE.md#larger-caches-at-the-same-clock):
  comparing eight whole tags and joining the words with an AND-OR takes one level more
  than four ways, as long as nothing waits for the number of the way. So the store
  buffer or store queue is compared by its own tag, and valid, dirty and used bits are
  looked up with a register. One used bit for each line misses within 1% as often as
  true LRU.

**Memory model.** With one hart, RVWMO asks for little:

| RVWMO asks | Why it holds |
|---|---|
| store after anything older | A store in the store queue waits for commit. On replay, rename can send a scalar store to the head. It waits for certainty, older stores to drain and older loads to finish. The head may then issue the write before reporting completion to the ROB. |
| two loads of one address in order | nobody else writes between them |
| load after an AMO or SC to the same address | the load tries again until the head is done |
| `.aq` and `.rl` | nobody else can see in which order cacheable memory is read and written: there is one hart, and no DMA that the caches see. So a load of other bytes may read before an older atomic, and an atomic may write before an older store of other bytes. Younger stores are written after it, and devices are served by the head, in order, when all older stores are written |
| FENCE | one that orders only memory (`rw,rw`, FENCE.TSO) does nothing, for the same reason as `.aq` and `.rl`. One that names devices, too, and orders a write before a read runs at the head: it waits until older stores are written, and younger loads wait in the memory queue |
| LR/SC | never on a wrong path. A store from the store queue ends the reservation, too, when it goes to the D$. An SC waits for the older stores of its 8 bytes, the only ones that can end it. The page walker of the same hart does not end it: if it sets the A bit of the very entry that is reserved, the SC writes the entry back without that bit. RISC-V asks an SC to fail only for writes of other harts and of devices. An AMO on the entry loses nothing |
| address, data and control dependences | no value is guessed |

## Commit

At most two instructions per cycle, none past a failed one. At most one of them writes
an f register, and at most one is a branch or JALR, for the predictors learn one by one.

| Case | What happens |
|---|---|
| Trap | only the head raises it, for the oldest instruction. That one is not counted, so `instret` is exact |
| *Stop* class: most CSRs (#81, #82), xRET, ECALL, SFENCE.VMA, FENCE.I, WFI, illegal | rename closes behind it, until it has read and written its CSR; behind those that end with a flush, until that. It starts when nothing older is left, the last commit has taken effect and all stores are written. So no other instruction sees half a change. FENCE.I then cleans the D$, empties the I$ and fetches again; WFI only checks `TW` |
| The CSRs of a trap handler (#350): `tvec`, `scratch`, `epc`, `cause`, `tval`, `ie`, `ip` and `status` of S-mode and M-mode, and `time` | rename stays open, and one starts as soon as nothing older can fail. Only the head reads and writes them, in program order, so nobody else can see a change too early or too late. What `status` decides for others is below |
| SUM, MXR, MPRV, MPP | decide how loads and stores are translated. One that may change them waits until all older loads have their data and all older stores their page. Younger loads and stores do not start before it is over. If it sets or clears only other bits, as the kernel does to give SIE back, nobody waits: the head sees that as soon as it has the operand |
| An interrupt that a CSR instruction makes possible, by a new enable or pending bit | has to come before the next instruction. The head looks for one two cycles after the write; after one of `mstatus` or `sstatus` only if MIE or SIE changes while an interrupt is pending. If there is one, everything younger is removed, and rename starts again with the marker below |
| Fetch fault | travels as a stop instruction, with cause and address. The head only raises it |
| Interrupt | rename puts a stop instruction as a marker before the next one. When it is the oldest, the head asks again. If the interrupt is still there: trap. If not, the marker leaves like a redo, and the next instruction comes in without one |
| `fflags`, FS and VS Dirty | set at the head when the FPU is done, or at commit for a write to an f register. Never taken back |
| `frm`, `vl`, `vtype`; FS, VS | the head reads the first three, in order, and finds what is illegal with them. Decode reads FS and VS: a write to `mstatus` or `sstatus` that changes them ends with a flush. One that changes other bits does not: a kernel switches SIE off and on around many of its locks. While FS or VS is Initial or Clean, an older instruction can still make it Dirty: then an access to `mstatus` or `sstatus` waits until it is the oldest one |
| `trap_halt_i` | Holds the fault at the head in TRAP. Older instructions can retire. Once the fault is oldest, the debug output indicates the held trap and retirement cannot pass it. A data fault can still leave room for younger instructions to enter and execute. The held indication does not update the trap CSRs. |
| Retire trace | printed at commit, in the format of the reference core. So Spike and that core can both be compared with it |

**Interrupt cancellation and store faults (#192).** An interrupt marker
discards the interrupted instruction's controls. If the interrupt is no
longer pending when the head executes the marker, the head reports a
failure for that ROB slot and asks for the original PC again. There is
no deferred trap for that marker.

For a scalar store at the head, a failed translation with no valid
physical address, a PMP refusal or an address above the physical range
prevents a request by that store. The head saves the original virtual
address and PC. The cause is 15 for a store page fault and 7 for a
store access fault. Once allowed to leave TRAP, the head reports the
failure once. It keeps the pending effect and redirect in FAIL until
the flush, when the trap takes effect.

The [head checks](../tb/formal/fv_ooo_head_effects.sv) in
`make -C sim formal-interfaces` exercise both vector configurations and
include reset traces for cancellation and all three kinds of refusal.
They check the head's own request, report and deferred outputs. The ROB
must still supply the right flush. Older store queue writes and page
table updates can occur independently.

## Floating point and vector

| Floating point | FP kernels (m) | Extra cost |
|---|---:|---|
| Reference core | 0.55 | |
| Alone in the empty window, as in #192 | 0.13 | none |
| All of it at the head, integer code goes on | 0.43 | none |
| **Loads and stores in the window, arithmetic at the head** | **0.74** | about 700 LUTs (e): map and ring 255 (m), registers 240 (m), wires |
| + a queue in front of the FPU | 0.76 | + about 300 LUTs (e), and `fflags` that must be taken back |
| + an FPU that takes an instruction every cycle | 0.78 | + a rebuilt FPU |

**The bold line is built (#192).** The C kernels of `sw/bench/kernels`, compiled without
vectors, in the simulated SoC, memory that answers after one cycle, 4 calls each:

| Cycles | Reference core | This core | |
|---|---:|---:|---:|
| `dgemm`, `sgemm` | 1,479,173; 1,475,375 | 1,259,632; 1,264,383 | 1.17x |
| `fir_f32` | 741,473 | 549,589 | 1.35x |
| `ddot` | 22,598 | 16,522 | 1.37x |
| `daxpy`, `saxpy` | 24,643; 49,207 | 16,555; 32,919 | 1.49x |
| All six, instructions per cycle | 0.564 | **0.681** | 1.21x |

The model expects 0.74 of its own FP kernels. What is missing is in the matrix loops, and
the front end loses it, about one cycle per step of the inner loop. The benchmark runs
the same `dgemm` code again, and then it takes 1,143,299 cycles (1.29x); with
`slop_fetch` in this core it did so both times. Why is still open.

The first version (#334) reached only 0.384, and its matrix multiply took 2,192,509
cycles, 1.48 times as many as the reference core. Each instruction had the head for itself
until its result was written, and a multiply-add that needs the one before started 16
cycles behind it. What the head does now:

- It reports "cannot fail any more" when the FPU starts, not when it is done.
- The FPU takes its operands straight from the registers and the bypass, in X.
- The result goes through the load pipe, which reads it four cycles after its place was
  booked. So the head books before the result is there. The opcode says how
  long it takes at the most; only a divide or square root books when it is done.
- The next instruction starts in the last cycle of the one before, also if it needs its
  result: the load pipe has promised it by then.

**`fflags` need no way back,** because the FPU starts only when nothing older can fail.

**Vector** instructions keep their registers and units and run at the head, one at a
time, when nothing older can fail. `slop_ooo_vec.sv` holds four modules of
`rtl/core`: registers, arithmetic, loads and stores, and what is legal. It shares the FPU
and the multiplier with the rest of the core. So that one follows directly behind the
other:

- **Operands ahead of time.** The oldest instruction in the queue of the head reads its
  operands as soon as they are there, while the one before it still works. If it is
  removed later, nothing has happened. When a `vset*` starts, the one behind it reads.
- **No cycle in between.** The next one starts in the last cycle of the one before. A
  load or store goes straight to its first access; only behind a `vset*` one cycle later,
  because `vl` is new then.
- **Legal or not** is judged in the cycle in which an instruction starts, and kept in a
  register. If a `vset*` runs in that cycle, its new `vtype` counts. That comes late, so an
  instruction brings the answer for each LMUL, SEW and LMUL/SEW along in the queue.
- **`vset*` cannot fail** (`safe` in `dec_t`): decode knows all that could stop it. So
  what is behind it does not wait for it.
- **Arithmetic cannot fail** once it has started, and says so then.
- **What a load reads** goes through a register into the vector registers, one cycle later.
  Only an indexed load whose next index lies in the word that is just written waits for it.
- **A result stays** until the load pipe has read it, four cycles after its booking. An
  instruction that has the next one ready sooner waits for that: the vector unit in its
  last cycle, a `vset*` before it starts.

The RVV kernels, measured in the same way:

| Cycles | Reference core | This core | |
|---|---:|---:|---:|
| `dgemm`, `sgemm` | 468,973; 333,795 | 460,137; 324,808 | 1.02x; 1.03x |
| `fir_f32` | 180,161 | 179,332 | 1.00x |
| `mac_i8`, `mac_i16` | 42,476; 18,453 | 42,702; 18,646 | 0.99x |
| `ddot`, `idot` | 12,731; 13,855 | 12,850; 14,043 | 0.99x |
| `daxpy`, `saxpy`, both `vadd` | 63,642 | 64,119 | 0.99x |
| `memcpy` and `memset`, each with e8 and with the widest elements | 27,760 | 28,101 | 0.99x |
| All 15 | 1,161,846 | **1,144,738** | 1.01x |

The model says 2.5% fewer cycles for all of them; it is 1.5%. Without reading operands ahead it
would be 1,176,178 cycles, more than on the reference core. Twelve kernels are still 0.5 to 1.8%
slower than there, `memset` the most. They lose 11 to 56 cycles per call. In `memset` that is
one for each store, because it stands behind a `vset*`, and the rest between the calls.

## Blocks

Each file has one owner. `..._t` are the structs of the package. All blocks also get
`flush_t`, and those that wait for older instructions `progress_t`. `slop_ooo_core.sv`
holds the wires between them and the modules of `rtl/core`.

| File in `rtl/ooo` | Gets | Gives |
|---|---|---|
| `slop_ooo_fetch.sv`: front end, with its predictors | `resolve_t`, `flush_t`, which branches and direct calls commit, "room for two" from decode | two instructions, PC, guess, branch number, fault; "what I gave in the last cycle was wrong"; "nothing older waits in here" for the I$ and the walker |
| `slop_ooo_decode.sv` around two `slop_decoder` | two instructions; `resolve_t`, FS and VS, `slower_t`, how many instructions rename took, "nothing is left" from rename | `dec_t` x2, and the `ctrl_t` of `slop_decoder` for the head; "room for two" and "nothing waits here" for fetch |
| `slop_ooo_rename.sv` | `dec_t` x2, `commit_t` x2, `resolve_t`, `places_t`, `mem_left_t`, one bit from each other queue ("one has left"), "the stop instruction is over" from the head (`head_runs_t`), interrupt | `uop_t` x2; "nothing is left" for fetch and walker |
| `slop_ooo_iq.sv`: ALU queues | `uop_t` x2, `wake_t`, `pause_t`, `came_t` | `alu_go_t` x2; `wait_t`, `places_t` and `won_t` for all queues |
| `slop_ooo_exec.sv`, `_regfile`, `_alu`, `_branch`: registers, ALUs, branches | `alu_go_t` x2, `slow_go_t`, `mem_go_t`, `data_go_t`, `head_go_t`, `wake_t`, `cache_tell_t`, `write_t` and `m2_ok` of the load pipe; `uop_t` x2 for its checks | `came_t`, `write_t` x2, `report_t` x2, `resolve_t`, operands for all other units |
| `slop_ooo_slow.sv`: multiply, divide, crypto | `uop_t` x2, `wait_t`, `places_t`, `won_t`, `wake_t`, operands | `slow_go_t`, `pause_t`, `book_t`, results |
| `slop_ooo_mem.sv`: memory queue, small TLB, load pipe | `uop_t` x2, `wait_t`, `places_t`, `won_t`, `came_t`, `pause_t`, address, `page_t`, `found_t`, `cache_tell_t`, `book_t` and results of slow units and head, `hold_t`, `page_end_t` | `mem_go_t`, `data_go_t`, `search_t`, `leave_t`, `page_ask_t`, `page_ahead_t`, `cache_ask_t`, `cache_page_t`, `wake_t`, `write_t`, `report_t`, `mem_left_t` for loads; "a place is free" for rename |
| `slop_ooo_sq.sv`: store queue | `search_t`, `leave_t`, `data_go_t` and the data, `commit_t`, `lock_t` x2, `before_t`, "taken" from the D$ | `found_t`, "no such older store" for the head, `report_t`, `store_put_t`, `mem_left_t` for stores |
| `slop_ooo_dcache.sv`: D$ | `cache_ask_t`, `cache_page_t`, `store_put_t`; the requests of head and walker | `cache_tell_t`; their answers; the memory bus |
| `slop_ooo_rob.sv`: reorder buffer | `uop_t` x2, `report_t` x5, `head_runs_t`, `head_next_t` | `commit_t` x2, `flush_t`, `progress_t` |
| `slop_ooo_vec.sv`: vectors | the instruction at the head and the one behind it, operands, CSRs, answers of MMU, PMP and D$ | `vec_access_t`, result, changes of the CSRs, requests to FPU and multiplier |
| `slop_ooo_pages.sv`: pages of the head's accesses | the next access and its address, mode; answers of MMU and PMP | address, allowed or not, fault; requests to MMU and PMP |
| `slop_ooo_head.sv` | `uop_t` x2 with `ctrl_t`, `wait_t`, `places_t`, `won_t`, `wake_t`, operands, `mem_left_t` | `head_go_t`, `pause_t`, `head_runs_t`, `book_t` and results, `report_t`, `head_next_t`, `hold_t`, `lock_t` x2, `before_t`; requests to CSRs, FPU, vector unit, MMU and D$ |

| Module in `rtl/core` | In this core |
|---|---|
| `slop_decoder`, `slop_rvc`, `slop_fpu`, `slop_mul_pipe`, `slop_muldiv_mc`, `slop_icache`, `slop_bus_arb` | unchanged. FPU and vector unit are never killed. The head reads a result of the FPU one cycle later (`late_o`) |
| `slop_vlegal` | in two halves: the rules of the operation (`slop_vrule`) in front of the head's queue, the verdict (`slop_vjudge`) when the instruction starts |
| `slop_vls`, `slop_vregfile` | the head's next vector load or store is decoded (`vls_ctl`) one cycle before it begins. In the FPGA build the address of an index is made one cycle earlier, so port A has its output register in `slop_ooo_vec` |
| `slop_crypto_pipe` | SHA, `xperm` and bit counting one cycle later (`LATE`), in the cycle in which the result only waited |
| `slop_amo` | sees the stores that go from the store queue to the D$, for the reservation |
| `slop_csr` with `slop_pmp` | two events per cycle; brings out "the whole page is allowed" for data |
| `slop_mmu` | answers `page_ask_t` with `page_end_t` and `page_t`, looks into its TLB without a walk for an instruction that can still be removed, says if a page needs SUM or MXR, and gives up a walk for fetch that would read uncached memory for a guess |
| `slop_bpred`, `slop_jpred` | 16 numbers, and 16 more marks for jumps without a number; learn at commit |
| `slop_fetch`, `slop_dcache`, `slop_alu`, `slop_bext`, `slop_regfile`, `slop_fpregfile` | replaced; only the reference core has them |

**The circuits of #187** change in step 1, and their proofs (#269) with them. Queue (done): two
of 6 with one pick each, no branch bits, one outside result per cycle. Rename: two maps
and a ring instead of map, free list and snapshots, and a smaller one for f registers.
Store queue (done): search by offset, the youngest overlap decides. Registers and ALUs
(done): bank bits instead of the table of last writers, 6 read ports, 64-bit constants,
branches.

## Size and longest paths

LUTs as Yosys counts them for the F2's FPGA (`make -C sim ooo-levels`). Registers without
those that only the test puts around a block. The script that counts has changed since most of
these circuits were made: with the one before, the same files gave one level less for decode
and rename.

| Part | LUTs + as RAM | Registers | Levels |
|---|---:|---:|---:|
| Two ALUs, branches, bypass, x and f registers | 4,855 + 1,680 | 880 | 8 |
| ALU queues, with constants | 3,334 + 184 | 1,114 | 5 |
| Memory queue, order of the store data, load pipe, small TLB with 128 pages and 32 blocks of 2 MiB | 3,047 + 304 | 2,651 | 8 |
| Store queue, with its search | 696 + 184 | 336 | 6 |
| Reorder buffer | 1,400 + 96 | 213 | 6 |
| Decode, with three groups that wait. About 1,200 of it are the two decoders | 2,646 | 1,720 | 7 |
| Rename for x and f, and all places. Registers: 672 of them are the two `uop_t` | 876 + 280 | 803 | 7 |
| Multiplier, divider, crypto unit with the slow queue. The queue alone is about 1,250 of it (e) | 7,131 | 1,640 | 8 |
| Head, with its queue | 5,445 | 2,441 | 7 |
| D$, 32 KiB in 16 block RAMs. `slop_dcache`: 2,799 + 368, 9 levels, as many block RAMs | 5,737 + 1,472 | 3,935 with those around it | 8 |
| Front end with its predictors and tables, and 62 block RAMs of 18 Kb | 5,545 + 1,424 | 2,457 | 8 |
| For comparison `slop_fetch` with its predictors, and 10 of these block RAMs | 3,464 + 168 | 723 | 17 |

Vector unit, FPU, CSRs and MMU are not in the table; the reference core has the same.

For a local comparison of the two F2 configurations, run
`make -C sim ooo-levels_cpu VECTOR=0` and repeat with `VECTOR=1`. The same
switch selects the decoder, head and FPU settings for `ooo-levels_decode`,
`ooo-levels_core` and `ooo-levels_fpu`. Without an explicit setting the
standalone FPU keeps its streaming input. `ooo-levels_decode_novec` always
excludes vectors.

Adding `LIST=10` maps each module separately to preserve signal names and
lists paths of at least ten levels. Compare counts only within the same
mapping mode. These estimates omit placement and wiring. The clock target
needs a routed timing report.

Measured, the whole `slop_cpu` with its caches in the F2 build (`make -C sim ooo-levels_cpu`; the
reference core with `-DSLOP_INORDER`):

| | LUTs + as RAM | Registers | Block RAMs of 18 Kb | Levels |
|---|---:|---:|---:|---:|
| This core, before the [carry-less multiply](CORE.md#crypto-byte-lookup-and-bit-counting-slop_crypto_pipe) of #240, which adds 801 LUTs | 64,908 + 5,808 | 30,224 | 80 | 11 |
| Reference core, before the clock cuts (#149) | 54,042 + 1,416 | 19,863 | 64 | 23 |

Without vector unit, FPU, slow units, decoders, CSRs, MMU and fetch the early wakeup takes
the core from 22,460 LUTs and 8,773 registers to 24,986 and 9,403.

The tool makes every path of the whole core as long as the longest one may be, because that
saves LUTs. So 11 says little about a single path. Before the clock cuts it was 17. These
paths were looked at then, each mapped alone, and the longest one has 12 levels. The row of
the FPU is newer: its result ends in registers now, so nothing of its readers is in it:

| Longest path | Levels | Way out if it does not fit |
|---|---|---|
| Operand, ALU, bypass, operand | 8, also [behind the real queues](OOO_CIRCUITS.md#registers-alus-and-branches) | the 14 rarest operations in two cycles: -0.2%; all shifts in two: -1.5% |
| M2: tags, way, store data, align, bypass | 7 | load in 4 cycles: -3.8%, CoreMark -8% |
| M2: a load has its data, so who has bet on it goes into X | 9 from the answer of the store queue (`ooo-levels_load`) | one more stage behind the search in the store queue |
| M1: small TLB, page number, allowed or not | 6 | the compare ends in M2, beside the hit |
| Q: a new store takes its place in the ring of the store data | 6 | |
| Search in the store queue | 6 | one more stage in front of it |
| Reorder buffer: who may leave | 6 | |
| Pick, clear, ready | 5 | |
| Divider; the other slow units | 10; 8 | two cycles per step |
| FPU, on its own: aligning; rounding, up to the registers of the result | 10; 9 | one more stage, so one more cycle per FP operation; or half the clock (#158): step 12 |
| The head: may the next instruction start, and where does it go; is it legal | 8; 9 | |
| Vector unit: next element, its place in the registers, is that word being written | 10 | |
| Vector loads and stores: next address; next translation; the divider's dividend | 12 | |

Divider, vector unit, and vector loads and stores were changed after that to make these
paths shorter (#149). Their numbers here are from before.

## Build order

Every step is one or more merged pull requests. The core became the default with step 13.
It has its own list of tests in CI, and that list only grows.

| Step | Content | Tickets | Files | Tested with | Needs | Beside |
|---|---|---|---|---|---|---|
| 1 | Each block alone: rename, reorder buffer, ALU queues, registers and ALUs, slow units, memory queue and load pipe, store queue, decode | #187 to #191 | one file, one testbench and, where VERIFICATION.md asks for it, one proof each | random tests against a simple reference, planted bugs, size and levels | | each other, 2, 9, 11 |
| 2 | Predictors with 16 branches on the way. The reference core keeps its sizes | #295 | `slop_bpred.sv`, `slop_jpred.sv`, `slop_fetch.sv`, their testbenches and models | their testbenches; the reference core with the same cycles | | 1, 3, 9 |
| 3 | The whole core, every instruction alone. Four pull requests: integer and traps; A, F, D; vector; Linux | #188, #192, #193 | `slop_ooo_core.sv`, `slop_ooo_head.sv`, `slop_cpu.sv`; counters and checkers that look into the core (`slop_perf.svh`, `slop_fpga_top.sv`, `tb/sv`) | riscv-tests, ACT, directed suites, random programs, Linux boot, vector kernels | 1 | 2, 9, 11 |
| 4 | ALU and branches in the window | #189, #190 | core | as 3; N additions in a chain take N cycles; wrong guesses inside wrong guesses | 2, 3, choice 2 | 9, 11 |
| 5 | Multiply, divide, crypto | #190, #154 | core, `slop_mul_pipe.sv`, `slop_vec.sv` | as 3; `md_*`, `crypto_*` | 4 | 9, 11 |
| 6 | Loads; stores still at the head | #191 | `slop_ooo_mem.sv`, `slop_mmu.sv`, `slop_csr.sv`, `slop_pmp.sv`, `slop_jpred.sv` | as 3; `ptw_*`, `pmp_*`, `spec_fetch_io`; wrong paths that read a device, a forbidden page, a table entry that points to a device | 4 | 9, 11 |
| 7 | Stores | #191 | `slop_ooo_sq.sv`, core | as 3; overlapping addresses at random | 6 | 9, 11 |
| 8 | FP loads and stores. **First release** | #192 | rename, core | as 3; `fp_*`, `fs_dirty_load` | 7 | 9, 11 |
| 9 | New D$ with hits under a miss | #191, #178 | `slop_ooo_dcache.sv` | own testbench and proof, then as 3 | 7 to plug in | 1 to 8, 10 to 12 |
| 10 | Early wakeup of loads | #190, #157 | queues, exec, mem | proof that no unit uses a missing value; as 3 | 7 | 9, 11, 12 |
| 11 | [Front end](#front-end) in four stages, 256 targets and 4,096 behind them, queue of 16 or more | #155, #181, #182 | `slop_ooo_fetch.sv` | own testbench with wrong entries on purpose, then as 3 | 2; 4 to plug in | 1, 3 to 10, 12 |
| 12 | Faster clock: registers around FPU, vector unit, CSRs and MMU, or half the clock | #158 | those modules, core | as 3; place and route | 8 | 9 to 11 |
| 13 | Default core, F2 image, Debian | #194 | `slop_cpu.sv`, docs | everything, nightly runs clean for a week | 8 | |
| 14 | Second miss; third lane | #178, #195 | parameters, bus | everything | 9, 13, #160 | |

- **Now:** steps 1 to 11 are built, and of step 13 the first part: the core is the default
  in simulation (#370), Linux boots on it, and the F2 scripts build it. The public F2 image
  has an earlier core until this one reaches its clock (step 12).
- Up to eight people can work in step 1. Steps 3 to 8 share the core file and go one
  after another. Nobody else needs the files of the second-level cache (#160).
- With every instruction alone the core does 0.13x the work per cycle (m, short
  traces), but about 0.4x while Linux starts, so the boot can be tested from step 3
  on. From step 4 on the RTL is compared with the model; #190 allows 10% on CoreMark.
- **Verification (#193) runs along.** This core and the reference core run the same programs
  and must give the same retire trace. One switch per class, and one at random, sends
  instructions to the head or makes them run alone, so a failing program soon shows the
  guilty class. In a simulation that is `+slop_slower=<slower_t in hex>` or
  `+slop_slower_random`
  ([VERIFICATION.md](VERIFICATION.md#the-tests-of-the-out-of-order-core)). *Redo*, *later*,
  full queues and forgotten events are forced at random. One bug is planted per rule. Tests
  that raise an interrupt after a number of cycles fit the reference core only. For this one
  the cycles are given in per cent of the program.

## Risks

| | Risk | How to find out early | Way out, or stop |
|---|---|---|---|
| 1 | Wires: levels say nothing about the way from the D$ to the ALUs | place and route ALUs, queues and load pipe as one block (`fpga/scripts/ooo_clock.tcl`), before step 4 | the table of [longest paths](#size-and-longest-paths). **Below 200 MHz: stop** |
| 2 | Loads on a wrong path fill the D$ with junk. The model does not see them | On `928d2f87` (64 KiB I$, before #448), compare `LINES_EARLY` 0 and 1 at 38 cycles per read and 22 per write response (#178). Between instructions 3.4 M and 11.2 M the geometric mean speedup over five replays is 1.60% without L2 and 2.64% with 1 MiB. gzip gains 5.37% and 10.47%. The other changes range from −0.08% to +1.58%. Memory reads per 1,000 instructions rise 1.6% and 3.8%. [Five programs](OOO_CIRCUITS.md#data-cache) with much data: 1 to 11% faster, up to 5% more lines. CoreMark and all that fits in the D$: no change | set it to 0 again |
| 3 | FPU, vector unit, CSRs, MMU miss the new clock | time them in the run of risk 1 | half the clock (#158) |
| 4 | Redo is frequent: devices, misaligned data | rare while Linux starts: at most 532 in 3 million instructions (m), about 0.1% of the time (e). For other programs a counter in step 6 | |
| 5 | Two blocks understand a signal differently | the package; in step 3 everything already goes through all blocks | |

## Choices for the owner

1. **Floating point:** the bold line of [the table](#floating-point-and-vector) is
   planned. Without extra LUTs it is 0.43, slower than the reference core.
2. **One paid run of place and route** (#187) before step 4. Nothing else answers
   risks 1 and 3.
3. **Finish the second-level cache (#160) now, beside the core.** Open are the way a
   saved disk survives a power-off, and an F2 image. With 1 MiB the design does 1.3x the
   work at 200 MHz on small programs and 2.3x on real ones (m).
4. **FPU and vector unit from 200 MHz on:** half the clock, or a rebuilt FPU. Decide
   after choice 2.

## How the numbers were made

**Speed:** the core model ([CORE_MODEL.md](CORE_MODEL.md#what-is-modelled)). Its
preset `design` is this core, `today` the reference core. Two things differ. A divide
takes 3 cycles less in `design`. A user of a carry-less multiply starts after 5 cycles there
and the next one after 4, in the core after 4 and 1; only CoreMark notices that, and the
table has a line for it. Record the traces as described there, then:

```sh
cd build/core-model
./core-model run today lat=40 + design lat=40 : \
    traces/{coremark,dhrystone,kernels,programs,large,linux}.trc.gz
./core-model rtl design : traces/kernels.trc.gz    # vector loops
```

| What | Options after `design lat=40` | Small | Real | CoreMark |
|---|---|---:|---:|---:|
| Complete design | | 1.255 | 1.231 | 1.579 |
| First release (step 8), but with a wide fetch | `load=5 hold=0 blocking=1 sure=2 btb=16 btbmiss=2 fq=4 front=4` | 1.138 | 1.162 | 1.318 |
| + new D$ (step 9) | the same without `blocking=1 sure=2` | 1.157 | 1.199 | 1.318 |
| + early wakeup (step 10) | `btb=16 btbmiss=2 fq=4 front=4` | 1.251 | 1.220 | 1.529 |
| Pages for everybody; lines only when certain | `sure=0`; `sure=2` | 1.256; 1.246 | 1.240; 1.214 | 1.579 |
| Second miss | `misses=2` | 1.265 | 1.364 | 1.579 |
| 8 snapshots; one queue of 12 | `flush=0 snaps=8`; `split=0` | 1.265 | 1.238; 1.237 | 1.585; 1.613 |
| Carry-less multiply as it is built (#240) | `clmul=4 clmulbusy=1` | 1.255 | 1.231 | 1.590 |
| The same in four steps, as it was before | `clmul=7 clmulbusy=5` | 1.253 | not run | 1.557 |
| Multiply in 3; in 5 | `mul=3`; `mul=5` | 1.262; 1.244 | 1.232; 1.230 | 1.594; 1.551 |

**CoreMark with `slop_fetch`.** The model's fetch takes a whole doubleword per cycle, up
to four instructions. `slop_fetch` takes two at most, and none from the next doubleword in the
first cycle in one. With that added to a copy of the model (not in the repository) and the
carry-less multiply in four steps, CoreMark gets 1.21 in the first release, 1.36 with the
early wakeup, and 1.56 with the front end of step 11. The RTL with `slop_fetch` had 1.185
without the early wakeup and 1.296 with it (#343). The mean of
the small programs is 1.08 instead of 1.14 in the first release and 1.15 instead of 1.25 with
the early wakeup. Real programs were not run that way.

Real programs are ten pieces of 2.5 million instructions, two each of a Debian boot,
gcc, Python, gzip and an SSH login (#172, recorded with #284). At a higher clock a miss
takes more cycles: 54 at 100 MHz and 120 at 250 MHz (#160, e), so about 98 at 200 and
142 at 300 MHz (`lat=54`, `98`, `142`). The second-level cache is `l2=1024` with
`l2lat=7`, `12` and `16`.

**The model leaves out** loads on wrong paths, redo, lost bets, two slow results in one
cycle, and the D$ port that vector and scalar loads share. Differences below 0.5% mean
nothing.

**Sizes:** Yosys, `make -C sim ooo-levels` for the circuits in the repository. The study
circuits (not simulated) and the proven prototypes are not in it; step 1 replaces both.
Nothing here has been placed, routed or run on an FPGA.
