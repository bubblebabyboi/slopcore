# The hard circuits of the out-of-order core

The out-of-order core (#185) gains its speed from a few circuits
that must finish within one clock cycle. If they take two, much of the gain
is lost. So they were built first, each alone, in [`rtl/ooo`](../rtl/ooo), to
see whether 300 MHz is possible (#187). [OOO_DESIGN.md](OOO_DESIGN.md) says how the core
is built and what it changes in these circuits. Where this page compares it with
something, that is the
[reference core](VERIFICATION.md#the-tests-of-the-out-of-order-core) of the tests.

[All four original two-lane circuits](evidence/f2-ooo-units-2026-12-30/README.md)
met a 3.333 ns setup constraint in separate Vivado routes on the F2 part.
The execution unit had the smallest margin at +0.248 ns. The complete
[processor on F2](evidence/f2-250mhz-release-2026-12-30/README.md) runs at 250 MHz.

- [Results](#results)
- [Wake and pick](#wake-and-pick)
- [Rename](#rename)
- [Load against stores](#load-against-stores)
- [Registers, ALUs and branches](#registers-alus-and-branches)
- [Reorder buffer](#reorder-buffer)
- [Slow units](#slow-units)
- [Memory queue and load pipe](#memory-queue-and-load-pipe)
- [Decode](#decode)
- [Head](#head)
- [Front end](#front-end)
- [Data cache](#data-cache)
- [Run it](#run-it)
- [What is left out](#what-is-left-out)

## Results

LUT levels / LUTs, from `make -C sim ooo-levels`:

| Circuit | Sizes for 2 / 3 / 4 lanes | 2 lanes | 3 lanes | 4 lanes | 4 lanes as 2 pairs |
|---|---|---:|---:|---:|---:|
| Wake and pick | 2 queues of 6 | 5 / 3,518 | | | |
| the same, before the early wakeup | 2 queues of 6 | 5 / 2,391 | | | |
| before #190: one queue | 12 / 16 / 16 entries, pairs 8 each | 7 / 3,802 | 8 / 9,279 | 8 / 12,193 | 7 / 7,922 |
| the same, smaller | 8 / 12 / 12 entries, pairs 6 each | 7 / 2,468 | 7 / 6,874 | 8 / 9,139 | 7 / 6,537 |
| Rename, for x and f, and all places (#189) | 64 + 64 registers | 7 / 1,156 | | | |
| before #189: x only | 64 / 80 / 96 registers, 8 / 12 / 12 snapshots | 7 / 2,196 | 7 / 4,357 | 7 / 4,858 | |
| Load against stores | 8 stores, 1 load per cycle | 6 / 880 | | | |
| before #191 | 8 / 12 / 16 stores, 1 / 2 / 2 loads per cycle | 7 / 1,334 | 7 / 5,731 | 8 / 8,201 | |
| Registers, ALUs and branches | 64 / 80 / 96 registers | 8 / 6,535 | **9** / 14,904 | **9** / 21,629 | |
| before #189: x registers and ALUs only | 64 / 80 / 96 registers | 8 / 7,090 | 8 / 17,672 | **9** / 26,203 | 8 / 24,847 |
| Reorder buffer | 32 places | 6 / 1,496 | | | |
| Slow units, the queue with its units | queue of 3 | 8 / 7,131 | | | |
| Memory queue and load pipe | 8 places, 128 pages, 32 blocks of 2 MiB | 8 / 3,351 | | | |
| Decode | two groups of two decoded instructions wait | 7 / 2,646 | | | |
| Head | 4 places | 7 / 5,445 | | | |
| Front end, with its predictors | 256 and 4,096 steps, 32 places in the queue | 8 / 7,175 | | | |
| Data cache | 32 KiB, 8 ways | 8 / 7,209 | | | |

Until the script behind the command changed, the same files gave one level less for
Rename and Decode.

LUTs used as RAM are included. The circuits in the rows with "before" are gone; commit
e0c63a6 has them. The command gives only the values for two lanes. For three and four
lanes the registers and ALUs were measured with `NUM_LANES`, `WINDOW` (48, 64) and
`NUM_REGS` (80, 96) changed in [`slop_ooo_pkg.sv`](../rtl/ooo/slop_ooo_pkg.sv).

The one queue handed through 16 bits per instruction, the new queues also the constants
(153 bits), and it knew nothing of f registers. Its size of 16 for three lanes is
mapped with a simpler script, because the usual one fails on it. That script gave one
level more for the queue of 16 for four lanes, so 8 may be one too many here.

**What this says.** With two lanes every circuit, measured alone, stays within the 7 to 8 levels that 300 MHz allows. Joined, the ALU loop keeps
its 8, but [the way of a load has 9](#registers-alus-and-branches). With three
or four lanes the ALU loop has 9 by itself. Two things brought the first version with
four lanes to 8. One was to build the four lanes as two pairs, which also made the one
queue a third smaller. The other was to give shift-and-add (`sh1add` to `sh3add`,
`add.uw`) a second cycle. The smaller queues save LUTs but hardly any levels, so there
is no reason to give up speed for them.

**What a level is.** One step through a LUT, the FPGA's basic logic cell, on
the longest way from one register to the next. Reading a small RAM counts as
one level and so does a whole carry chain. 300 MHz allows 7 to 8 levels and
400 MHz about 5 (#149). Every circuit has registers in front of its inputs,
so nothing hides before the first register.

The levels come from Yosys, which does not know where the cells are placed or
how long the wires are. They can move by one when unrelated code changes.
They are good for comparing two designs, not for promising a clock.

**Two pairs.** A result reaches its own pair of lanes in the next cycle and
the other pair one cycle later. The model loses 1.2% of the work per clock
cycle, and 2.1% with two queues of 8 that take at most two new instructions
each and see free places one cycle late, as built here.

**Losses.** The percentages on this page are work per clock cycle in the
[model](CORE_MODEL.md), for 2 / 3 / 4 lanes. The 2.1% above, and those for
one more stage before the queue and for later store data, come from
experiments with the model that are not in git.

## Wake and pick

[`slop_ooo_iq.sv`](../rtl/ooo/slop_ooo_iq.sv) holds the instructions for the
ALUs that wait for their operands: one queue of 6 for each ALU. Every cycle each
queue starts its oldest instruction that has its operands, and tells all that
waited for it. They can start in the next cycle, so a chain of additions runs at
one per cycle, also across both queues. `make -C sim ooo_chain` checks that with the
real registers and ALUs behind the queues. If this took two cycles the core
would lose 7.5% / 9.9% / 14.1% with 2 / 3 / 4 lanes
([CORE_MODEL.md](CORE_MODEL.md#other-choices)).

What makes it fast:

- An operand waits for a place in the queues, not for a register number. The
  pick itself wakes it, with nothing to compare in the loop. What the load pipe
  brings comes with its register number, but early, from a register.
- Each queue starts only one. So an instruction starts if no older one in its
  queue is ready, and nobody has to count. For every pair of places one bit says
  which was filled first.
- There is only one kind of flush, and it empties both queues.

The queues also say for the instructions of all other queues what their operands
wait for. For that they keep one bit per register: this result is still to come
out of the load pipe.

**The early wakeup of loads** ([how it works](OOO_DESIGN.md#the-early-wakeup-of-loads))
keeps the loop as it was. An instruction that starts on a bet keeps its place for two more
cycles, and is told to go or to stay. So for each operand there are two views: what is
still open, and what is open if all bets are won. The pick sees only the second one, from
registers. The first one is read beside it and says whether the start was a bet. That
costs 1,123 LUTs, 418 registers and no level.

## Rename

[`slop_ooo_rename.sv`](../rtl/ooo/slop_ooo_rename.sv) gives every result its
own physical register, so that instructions only wait for real results. A
group must be done before the next one arrives: every stage before the queue
costs 1.5% or more, because it makes wrong guesses more expensive. This is the
circuit of the core, not a study any more
([how it works](OOO_DESIGN.md#renaming-and-going-back)).

- **No snapshots.** The study kept a copy of the map for every branch, 1,908
  LUTs and 7 levels for the x registers alone. Now a wrong branch only closes
  rename. When it is the oldest instruction, a flush empties the whole window,
  and the map of the last commit is right again.
- **Three tables in LUT RAM** for x and three for f: the map of the last commit,
  a ring with the other 32 registers, and the newest register that each name got
  in the window. A flush only sets one pointer back and clears 32 bits.
- **A LUT RAM has one write port,** but two instructions rename and commit per
  cycle. So the maps for x have two copies, and one more bit in every word says
  which copy is newer (LaForest and others, 2012). A third lane would need a
  third copy and a second such bit.
- Neighbours in the ring are in different RAMs, so a group finds both its
  registers at once.
- Instructions of one group see each other: the later one takes the register
  of the earlier one instead of the map's.
- Rename also gives out the places in the window, in the store queue and in all
  other queues. It counts itself what is free, from what commits and leaves.

## Load against stores

[`slop_ooo_sq.sv`](../rtl/ooo/slop_ooo_sq.sv) (#191) holds the stores from
rename until the cache has them, in program order. Every load looks here for
older stores that write its bytes. The answer must come together with that of
the cache, or every load gets slower: one cycle more costs 3.5% / 4.0% / 5.4%.

- The youngest older store that writes any of the bytes decides alone. If it
  has all of them, and its data and its page are there, the load takes the data.
  Else the load tries again later.
- A committed store goes to the cache in a cycle that no load needs. It is found
  for one cycle longer than it waits there, because a load may have read the
  cache just before the write.
- A flush removes the stores that have not committed.

What keeps it small:

- The search compares address bits 11 to 3 only. They are the same before and
  after translation, so it runs beside the TLB. The load pipe compares the page
  one cycle later, for one store instead of eight.
- All older stores have left their address before a load searches. So no answer
  depends on an unknown address.
- Bytes of several stores are never put together. Before #191 they were.
- An AMO or SC at the head is one more thing to wait for. It is compared by address
  bits 11 to 3, too, and by its age in the reorder buffer.
- The head has an answer of its own, one cycle after it asked: is there no older store
  with these address bits? Then an atomic does not wait for the older stores.
- Page, data and all that is read by place only are in LUT RAM.
- The data are kept as they were in the register, and shifted when they are
  read. So they may come before or after the address.

If this one turns out too slow, the data can come one cycle after the
answer. The model says that costs 0 / 0.1% / 0.2%.

## Registers, ALUs and branches

[`slop_ooo_exec.sv`](../rtl/ooo/slop_ooo_exec.sv) reads the operands and
computes. The result of an ALU goes back to the operand registers of all ALUs
in the same cycle, so that the next instruction can use it. This loop,
operand register to ALU to operand register, cannot be split either, for the
same loss as above.

- [`slop_ooo_alu.sv`](../rtl/ooo/slop_ooo_alu.sv) has all 49 one-cycle
  operations with one carry chain. The control signals come
  decoded from registers.
- The forwarding is chosen while the registers are read. In the loop there is
  only the last multiplexer: the two ALUs, the load pipe, or everything else.
  With two lanes that is one LUT. A third lane makes it two.
- The registers are in LUT RAM, which has one write port. So each ALU and the
  load pipe write a bank of their own. The number of a register says which bank
  holds it, so nobody has to look up who wrote it last.
- Every reader needs a copy of each bank. There are 6 read ports for x registers:
  two for each ALU, one for addresses, one for store data. The slow units and the
  head borrow them, so that these have none of their own. The f registers have one
  bank and three ports.
- An ALU result goes into its bank at the end of the cycle that computes it. If
  these wires turn out too long, a register in front of the bank takes them away,
  for about 800 LUTs and the same 8 levels.

ALU 0 also decides branches ([`slop_ooo_branch.sv`](../rtl/ooo/slop_ooo_branch.sv)).
A JALR goes to a register plus an offset, and fetch has guessed the sum. Whether the
guess is right is seen without adding (Cortadella and Llaberia, 1992), so it takes no
longer than any other branch. A wrong guess sends fetch elsewhere in the next cycle,
unless an older one has done so already.

**Behind the real queues it stays at 8 levels.** The registers in front of this circuit
stand for the queues. Joined with the ALU queues, the slow queue without its units, the
memory queue with its load pipe and the store queue (then a scratch copy; without the
slow queue [`slop_ooo_load_top.sv`](../rtl/ooo/slop_ooo_load_top.sv) does the same), the
longest way to an operand was the ALU loop. With the data cache in the middle it is the
way of a load, see below. The slow queue has to stay as it is for these 8 levels. It
reads through the ports of ALU 1 and keeps its instructions in registers. With LUT RAM
there Yosys counts 9 levels for reading the registers.

**The way of a load through the joined blocks has 9 levels** with the new
[data cache](#data-cache) in the middle (`make -C sim ooo-levels_load`). It begins in the
store queue, whose answer decides in M2 if a load has its data. It ends in the operand of
an ALU, and in the decision if an instruction that has bet on this load goes into X. Before
the early wakeup it went on to every instruction that waits in a queue. Now these hear it
from a register, and a queue learns in the same cycle only if what it has started goes on:
8 levels in the ALU queues, 9 in the memory queue.

## Reorder buffer

[`slop_ooo_rob.sv`](../rtl/ooo/slop_ooo_rob.sv) (#188) has a place for every
instruction between rename and commit. It stores no results, only what has
become of each instruction: is it done, can it still fail, has it failed? In
every cycle it does three things. [Commit](OOO_DESIGN.md#commit) has the
rules.

- The oldest instructions retire, up to two, if they are done and cannot fail
  any more.
- If the oldest one has failed, everything behind it is thrown away one cycle
  later.
- Everybody is told which place is the oldest one that can still fail. Loads
  that need a page and instructions at the head wait for that.

What keeps it small:

- PC, `rd` and the class of an instruction are written once and read once. So
  they are in LUT RAM, with one bank for even and one for odd places.
- Of a free place all bits are 0. So nobody compares with the end of the
  window.
- That a retired instruction was done is cleared one cycle later, from
  registers. Nobody looks at it in between.

With 48 places it has 8 levels and 2,069 LUTs, with 64 places 7 levels and
2,649 (`WINDOW` in `slop_ooo_pkg.sv`). These levels are not exact: before one
small change they were 6 and 8.

## Slow units

[`slop_ooo_slow.sv`](../rtl/ooo/slop_ooo_slow.sv) (#190) is a queue of 3 in
front of the [multiplier, divider](CORE.md#m-unit-slop_mul_pipe-and-slop_muldiv_mc) and
[crypto unit](CORE.md#crypto-byte-lookup-and-bit-counting-slop_crypto_pipe). In every
cycle the oldest instruction starts that has its operands and a free unit.

| Cycles from its start until | a user starts | the next one of its kind starts |
|---|---:|---:|
| Multiply, carry-less multiply, AES, SHA, XPERM, bit counts | 4 | 1 |
| Divide with n steps, two bits each | 7 + n | 6 + n |
| Divide by zero or with an overflow | 6 | 5 |

- **One slot per cycle.** A result takes the slot of a load, booked four cycles
  before. All but a divide book theirs one cycle after they start, so no two want the
  same one. A divide books when it is done, and waits if the slot is taken.
- **A flush empties everything,** also a divide that runs. A slot is booked only
  for an instruction that is still there, so nobody hears of a removed one.
- **The vector unit** owns the multiplier while it is busy. Then no other
  multiply starts, but the rest of the queue goes on.

The queue alone has 4 levels and about 1,250 LUTs (estimate: measured with
registers in place of the units). With its units it has 8 levels: the divider counts the
leading zeros while the operands come in. A multiply has 3 levels up to the registers behind
the DSP blocks and 5 for the sum and the choice of the result. A divide could take two
cycles per step if the clock asks for it.

The divider is not changed here, and that costs time, compared with the
[model](CORE_MODEL.md) of the design. A divide books three cycles later than it
could, because the divider does not say in advance when it is done: 1.0% of
Dhrystone, in an experiment with the model that is not in git.

## Memory queue and load pipe

[`slop_ooo_mem.sv`](../rtl/ooo/slop_ooo_mem.sv) (#191) holds up to 8 loads and
stores that wait for their address, and starts one per cycle. The pipe behind
it adds the address, finds the page and says in M2 what becomes of the
instruction: it is done, it tries again later, or the head has to do it.
[Memory](OOO_DESIGN.md#memory) has the rules.

- The first level of the pick is an AND of five things: not on its way, not
  resting, operand there, all older stores tried, not held by the head. The age
  matrix has one bit for each pair of places.
- A page that the small TLB does not have is asked for in M2, from registers. The answer
  goes only into registers, so the way of a load to its data does not get longer. One
  question waits in a register of its own. Whether it may walk is one bit that says
  "certain" and, for a store, an equality of two numbers of stores and one bit that says
  that an older load has no data yet. Both bits are a cycle old. The answer has a wire of
  its own to the MMU and counts only for a question in that register: it decides whether a
  walk for fetch is given up, and from there the way goes on into the TLB.
- The table for blocks of 2 MiB is read beside the small TLB, with other bits of the same
  address, so it adds one OR behind the two compares.
- Whether an entry counts with another SUM or MXR is two bits of the entry that switch
  off two bits of the compare.
- Who has to try again remembers what it waits for: a page, the cache, a store, or its
  line, if that is on its way. Only that wakes it, or the clock that comes by every 16
  cycles, or that nothing older can fail any more. What happened while it was in the
  pipe counts, too. Nobody comes back without a reason: loads that try in every
  cycle would leave none for the store that they wait for.
- One more flip-flop per place says that the load waits for an access of the head. The
  comparison of ages that sets and clears it is not in the way of the pick.
- An instruction that starts on a bet is on its way like the others. If its operand
  does not come it is not, one cycle later, and it has not been tried either.
- A place is free as soon as the answer is known, straight from the hit. That
  way has 3 levels in this block.
- Offsets, numbers and pages are in LUT RAM, with one copy for each lane that
  writes. The data of the stores have a ring of their own, because they go to
  the store queue in program order.
- Two ways are the longest, with 6 levels: a new store takes its place in the
  ring of the store data; and the small TLB is read, the 21 bits of the page
  number are compared, allowed or not.

## Decode

[`slop_ooo_decode.sv`](../rtl/ooo/slop_ooo_decode.sv) (#188, #192) puts two
`slop_decoder` to work and turns their answers into `dec_t`: where an
instruction runs, what it reads and writes, and its constants, ready to use.
Behind the decoders two groups wait for rename, which takes the oldest two
instructions, one of them, or none.

What keeps it fast:

- Whether an instruction exists is the longest question, 6 to 7 levels in
  `slop_decoder`. Where it runs is clear from a few bits of it. So both are
  worked out side by side, and the answer "no" only makes a stop of it.
- There is one adder. It adds the PC and the immediate, or the PC and the
  length of the instruction, for no instruction needs both.
- The operation of an ALU is chosen behind the registers, in the time of
  rename. Rename only hands it on.
- How many instructions rename takes comes late. So what is next is worked out
  for none, one and two of them, and the answer only picks. It does not go on
  to fetch: there is room when registers say so.

About 1,200 of the LUTs are the two `slop_decoder`.
Rename says in the same cycle what it takes. Decode and rename joined, without
registers between them, have 7 levels, too (measured once by hand).

## Head

[`slop_ooo_head.sv`](../rtl/ooo/slop_ooo_head.sv) (#188, #192) runs what must not be
undone, one instruction at a time and in program order: CSRs, xRET, traps, interrupts,
fences, atomics, devices, and loads and stores that the load pipe cannot do. An
instruction reads its operands, is checked, reaches memory if it has to, and hands its
result to the load pipe. That takes 6 cycles or more, and nobody waits for them but the
instructions that need the result.

- What changes how others are fetched or decoded, or which pages there are (privilege,
  `satp`, PMP, the TLB, FS and VS) changes in the cycle of the flush, in which fetch
  starts somewhere else. So no instruction meets half of a change, and a trap needs no
  special case. SUM, MXR and MPRV change without a flush: younger loads and stores wait
  until the CSR has its new value, and each page in the small TLB says for which mode it is.
- A CSR instruction of a trap handler takes one cycle, two with a result, and one more
  ahead to read its register. The CSR unit has the number in the cycle in which the
  instruction starts. If it can let an interrupt in, it stays two cycles longer, to see
  whether one has to come right behind it.
- An interrupt is an instruction of its own that rename puts in. The head asks again when
  it is the oldest one. So an interrupt can come in any cycle, also in one in which the
  program switches it off.
- A result moves along in a delay line until the load pipe reads it. So the next atomic
  can be done while the result of the one before it is still on its way.
- 2,338 of its bits are registers, most of them the four places of its queue. They could
  go into LUT RAM. It adds an address of 64 bits, and has the arithmetic of the atomics
  and the shifter for its loads.

It has no testbench of its own. The whole core tests it, with
[programs](VERIFICATION.md#the-tests-of-the-out-of-order-core), and so do its assertions.

## Front end

[`slop_ooo_fetch.sv`](../rtl/ooo/slop_ooo_fetch.sv) (#155, #181) makes the path of the
program from tables and checks it against the bytes two cycles later.
[OOO_DESIGN.md](OOO_DESIGN.md#front-end) explains it with an example. `slop_fetch`, the
fetch of the reference core, has 17 levels and 3,632 LUTs with the same predictors.

What keeps it fast:

- The loop that must close in one cycle is only: read the table, compare the tag, pick
  the next address. MMU, PMP and I$ answer into registers.
- D1 says whether a step was right after everything else has gone on. The verdict goes
  into a register, and the next cycle puts the pointers back. The first version waited
  for it and had 17 levels.
- D1 begins with registers. Its step and the bytes are read one cycle before, for this step
  and for the next one, and what is written in that cycle goes past the RAMs.
- All four parcels are expanded at once, beside the search for where the instructions
  begin. So the queue holds expanded instructions.
- Whether a branch leads where the table said needs no adder: if it does, the carry into
  each bit follows from the bits below it (Cortadella and Llabería, 1992).
- A `+ 1` that comes late is written without a carry chain, which costs three levels here
  even for one bit. With the chains the longest paths, into the counters of
  `slop_jpred`, have 9.
- The queue has four RAMs with a read address each, so four instructions go in and two
  come out at any place without a shifter in front of the RAM.

## Data cache

[`slop_ooo_dcache.sv`](../rtl/ooo/slop_ooo_dcache.sv) (#191, #178): while it fetches
one line and writes another one back, loads and stores that hit go on. A load can come in
every cycle and gets its answer always at the same time, so nothing has to ask first
whether the cache is free. In front of `slop_dcache`, the D$ of the reference
core, that question took 12 levels.

- **Eight bits of the tag pick the way,** and the whole tag, compared beside it, says
  whether it is a hit. For that a set never holds two lines with the same eight bits.
  In M1 the core compares each RAM tag and the tag of the forwarded word with two
  possible keys. One comes from the small TLB. The other comes from a page already
  known on a retry, or from the large translation or a bare address. M2 chooses
  between the two sets of matches and still checks the full tag and permissions.
  This moves the short comparisons off the path from the registered page number
  to the next instruction's operands. It adds work in M1 after the tags have been
  put in RAM order. The [connected proof](VERIFICATION.md#formal-proofs) checks
  that the same words are selected in the same cycle.
- **A whole line goes in or out in one cycle.** There are as many ways as words in a
  line, and word w of way k is in RAM k ^ w. So a load finds its word of every way at one
  place of all RAMs, and the words of one line are in different RAMs. In the RAMs a line
  is there or not, never a part of it.
- **A load does not wait for the words behind its own.** The line that comes is collected
  in a register, and a load gets its word from there as soon as it has come, as if from
  one more way. The first hint that it may try again comes with the first word, or
  later if its word is one of the last three. So the load that missed has its data 8 cycles
  after its miss instead of 13, for these three 9 to 11 (memory after 1 cycle). If a line with
  the same eight bits is in the set, it waits until the new one is in, and no hint comes before.
- **Loads of this line and all others have hints of their own.** One that waits for another
  line would find nothing with the first word, and be on its way when the cache is free for it.
  Its hint comes so early that it is in M2 in the first cycle in which the next line can be asked
  for. What a load in the pipe has heard about its line is forgotten when that line is in: it may
  ask for the next one in the same try. A loop over 1,024 pages of 2 MiB, whose loads all miss and do
  not wait for each other, takes 12.3 cycles for each in place of 13.0 (memory after 1 cycle).
- **The clock of the memory queue can come by at a bad time.** It starts a try a few cycles
  before the hint, that finds nothing, and the next one comes 6 cycles after it. A loop of
  loads that all miss, each at an address from the last one, meets it again and again:

  | Cycles for one load, memory after | 1 cycle | 12 cycles | 38 cycles |
  |---|---:|---:|---:|
  | words 0 to 2 | 16.1 | 28.1 to 32.1 | 54.5 to 56.1 |
  | words 3 to 6 | 20.1 to 21.4 | 32.1 | 56.1 to 58.8 |
  | word 7 | 24.1 | 32.1 | 58.8 |
  | without that clock: words 0 to 4 | 18.1 | 29.1 | 55.1 |
  | words 5, 6 and 7 | 19.1, 20.1, 21.1 | 30.1, 31.1, 32.1 | 56.1, 57.1, 58.1 |

  With memory after 1 cycle it helps words 0 to 2: it starts a try right behind the miss, and
  their words come just in time.
- **The old line is read while the last three words of the new one come,** so it is on
  its way to memory right behind them. When that began some cycles later, a program with
  many written lines was 1.7% slower than with `slop_dcache` (hash table, memory after 38
  cycles). Now it is 0.7% faster.
- **A store is written one cycle after it was taken.** A load that reads in this cycle
  gets the bytes of the store, as if from a ninth way. Without that CoreMark lost 0.7%.
- **A line that stores write as a whole is not fetched.** Until memory is asked for a
  missing line, stores of whole words for it are taken all the same. They wait in the
  register that the line comes into, and the words of memory do not overwrite them. If they
  write all eight, the line goes in without memory. Most of the time the bus is busy with
  the last old line for as long as that takes. With the bus free, the default policy
  waits if stores wrote every word of the last line. It stops on a load miss, a
  conflicting store or four idle cycles. An intervening load miss clears the history.
- **Optional copy predictor** (`SLOP_DCACHE_COPY`, off by default). Only a full-word
  store that misses at word zero can start a wait. The cache looks for stores to
  every word offset since the last full-word store at offset zero (`row_q`).
  They can belong to different lines, and intervening loads
  leave the prediction intact. Only stores to the missing line count towards `have_q`,
  so a bad prediction can delay a fetch but can never suppress a needed one.
  The wait ends on a conflicting store, after eight cycles without another word, or
  when the counter reaches the previous read's refill time. The counter saturates
  at 63, so the wait lasts at most 64 cycles including the first cycle in `PICK`.
  On repeated failures the cache skips 0, 1, 3, 7, 15, then 31 eligible misses before
  trying again. A successful wait halves the penalty for the next failure. That lets
  a short copy recover quickly after a few isolated stores.

  With the predictor enabled, the F2 simulator counted 38,454 cycles, 1,027 D-cache
  misses and 515 fill requests in each copy region of `micro_dmem` (#178, 38-cycle
  reads, 22-cycle write responses, no L2). The test times 32 KiB after copying
  the entire buffer once.
  The two buffers together occupy 256 KiB or 2 MiB.

  A separate test of the same loop with two 128 KiB buffers compared the cache
  with and without the predictor. Enabling it cut fill requests from 1,028 to 517 and cycles
  from 60,325 to 41,256 without L2 and from 27,391 to 24,711 with 1 MiB of L2.
  The gain depends on the store pattern. With L2, copying nine words at a time
  saved 1.1% while two loads for every store cost 0.2% more.

  The default keeps the earlier policy because the predictor slowed down two
  recorded programs. These are cycles between trace positions 300,000 and 1,000,000
  with 1 MiB L2, using #448 as the baseline.

  | Program | Default | `SLOP_DCACHE_COPY` |
  |---|---:|---:|
  | Python | 754,648 | 755,925 |
  | GCC | 787,836 | 788,743 |

- **Head and walker** do one access at a time, and read when no load does, or after
  three cycles in its place. Stores are written meanwhile, but not between the two halves
  of an AMO, and not between the walker's look at an entry and its write. A walk for
  fetch that may be for a wrong guess ends after the look, if its table is not cached. The
  bit that says so is sampled as the walk starts, in the register that says for the head that
  older stores are not written yet.
- **The walker reply** is registered on the edge that enters `DONE`. The
  FPGA TLB sees the reply alongside the registered page table word, without
  decoding the cache state. A drop through that edge cancels the reply.
  A drop in `DONE` itself is handled by the MMU. A PMP denial still grants
  immediately in `FREE` when the port allows it, with no TLB fill.
- **The head says one cycle ahead where it goes,** and tags and RAMs are read then. So a
  store that hits is answered in the cycle of its request, a load one cycle later. A load whose
  word could not be read ahead goes the long way at once. It may read in the cycle in which a store
  is written, for it is known a cycle before whether that has another place in the RAMs.
- **A vector load says two cycles ahead where it goes** (`head_then_i`), and the cache reads
  that word when it can. If the head comes for it, it gets its answer at once. If not, or
  if a load of the window needed the RAMs, it takes one cycle more. What was read counts
  only if the tags, read again, say that its way was right and no line and no store has
  gone in since.
- **What comes last does not choose what is read.** Whether the head goes, and whether a store is
  taken, is known at the end of a cycle. So the tags of the head are read in any case, from
  a copy of their own, and a store that is not taken finds its tags still in the register.
  For the walker tags and RAMs are read before the PMP has its verdict. If it may not go
  after all, a store that comes in the next cycle waits for one more.

The released configuration has 32 KiB of data in 64 sets. A second simultaneous
miss is step 14 of the [design](OOO_DESIGN.md#build-order).

**128 KiB data cache experiment (#557)**

The experimental configuration keeps the 64 KiB instruction cache, eight data
ways and 64-byte lines. The 256 sets use physical address bits 13 through 6.
Bits 13 and 12 can change on a 4 KiB translation. A load needs them before
translation finishes, so X reads one bank using a hint. The other six set
bits come from the page offset as before.

- A 512-entry table remembers two physical bits per entry. The index is the
  XOR of virtual address bits 20 through 12 and 29 through 21. The table
  trains on translated, permitted loads. Bare builds use the address directly.
- M2 compares the bank with the translated page before accepting a cache hit,
  joining a refill or asking memory for a line. A disagreement wakes the load
  for retry. Its queue entry keeps the translated page and bypasses the hint
  on the next attempt. Store forwarding still checks its own address and
  permissions. Hints can be stale across a page remap without granting access.
- The store queue now supplies physical bank bits with its lookahead. Head
  requests can speculate on bank zero from the offset. A different bank
  takes the ordinary physical path. Walks, fills, evictions and cleaning use
  the physical set. For a 2 MiB translation, the tenth page bit used by
  early way selection comes from the translated block.
- When both cacheable windows end at or below 2^37 bytes (exclusive), each
  resident tag stores physical address bits 36 through 14 and a valid bit.
  A 65-bit sum checks each window so overflow cannot enable this layout.
  All three tag memories restore the upper zeros before comparisons and
  dirty write-back. Wider windows keep all 42 tag bits and the valid bit.

Use the following commands from the repository root. The simulator keeps
128 KiB builds in a separate directory ending in `-d128`. The in-order
reference keeps its original cache. Tests cover a second pass over all
2,048 lines, deliberate wrong-bank reads, virtual aliases, remapping,
atomic operations and dirty write-back.

```bash
make -C sim ooo_dcache_128 ooo_dcache_128_copy ooo_dcache_128_compact
make -C sim VECTOR=0 MMU=1 DCACHE_KIB=128 ooo-fpga
make -C sim VECTOR=0 MMU=1 DCACHE_KIB=128 L2_KIB=4096 \
  F2_TB=fpga_top_tb_f2_ooo_fpga fpgatop-f2-quick
```

The [F2 build](FPGA_F2.md) takes `--dcache-kib 128`. The 250 MHz target
still needs a full shell route and board validation for this configuration.
Keep the released 32 KiB default until those checks and application
measurements pass.

For the standalone 128 KiB cache with the F2 memory window, Yosys
0.72+120 (`792a22c39`) mapped 448 RAM64M8s, 2,579 FDREs and an estimated
4,998 logic cells with compact tags. The same map on `be8bf7df` used 736
RAM64M8s, 2,902 FDREs and an estimated 6,167 logic cells. Both used 32
RAMB36E2s. These resource estimates give no clock speed measurement.
To repeat the map on either revision, run from the repository root.

```bash
yosys -s /dev/stdin <<'YS'
read_slang --top slop_ooo_dcache -D SYNTHESIS -G EARLY_PICK=1 -G SETS=256 -G WAYS=8 -G C0_SIZE=64'h14_0000_0000 rtl/core/slop_cache_pkg.sv rtl/ooo/slop_ooo_pkg.sv rtl/ooo/slop_ooo_dcache.sv
synth_xilinx -family xcup -top slop_ooo_dcache -noiopad -noclkbuf
stat -tech xilinx
YS
```

Measured in #340 against `slop_dcache` in the same core, which still had `slop_fetch` and no
early wakeup:

| Cycles | `slop_dcache` | This one | |
|---|---:|---:|---:|
| CoreMark, 20 iterations | 4,426,984 | 4,426,926 | 0.0% |
| [Programs](../sw/bench/programs/programs.c) with 10 to 20 times as much data, memory after 38 cycles: sort | 13,633,426 | 13,576,762 | -0.4% |
| tree | 1,631,513 | 1,619,319 | -0.7% |
| interpreter | 361,361 | 361,361 | 0.0% |
| compress | 4,602,344 | 4,499,728 | -2.2% |
| hash table | 5,604,846 | 5,568,414 | -0.7% |
| The same, memory after 1 cycle: sort | 12,574,443 | 12,504,499 | -0.6% |
| tree | 1,037,577 | 1,029,821 | -0.7% |
| interpreter | 361,065 | 361,057 | 0.0% |
| compress | 4,314,629 | 4,289,553 | -0.6% |
| hash table | 2,373,442 | 2,275,333 | -4.1% |

Where all data fit, the same programs take between 1.0% less and 1.0% more. The one that
loses is the hash table, 516 of 50,256 cycles with memory after 1 cycle. Probably that is
the first store to each line: it waits for the whole line, and `slop_dcache` keeps it in a
buffer. The core model expects 1.6% for small programs and 3.2% for real ones. Real ones
need Linux and are not measured yet.

Lines that stores write as a whole, and loads that do not wait for the whole line, measured
in #350 (memory after 1 cycle):

| Cycles | Reference core | This one before | Whole lines not fetched | Loads do not wait, too |
|---|---:|---:|---:|---:|
| Linux boot to user space, in millions | 82.0 | 84.3 | 80.4 | 79.0 |
| A store of a loop that writes 64 KiB, lines not in the cache | 2.63 | 2.88 | 1.50 | 1.50 |
| Load and store of a loop that copies 64 KiB | 5.00 | 5.13 | 5.13 | 4.07 |
| A load that misses, and the next one needs its result, pages of 2 MiB | 15.0 | 24.0 | 24.0 | 18.7 |
| The same, 1,024 pages of 4 KiB | 19.1 | 32.0 | 32.0 | 21.4 |

The boot in the last column is of a later commit, which takes 79.5 million cycles without
the last step. The kernel's `memset` writes about 350,000 lines, half of all that miss.
Each of them was fetched to be overwritten, and with the old line that has to leave
that keeps the bus busy for 18 cycles. The loops are `fill_64K_miss`,
`copy_64K_miss` and `chase` of [`micro_kernel`](../sw/bench/micro_kernel). CoreMark takes
3,652,351 cycles for 20 iterations in all three cases.

Lists over many pages and atomics, measured in #399 with `micro_kernel` in S mode (memory after 1
cycle). An atomic runs alone, one after the other, or between ordinary instructions; then the number is
what it adds to them. "Pages in 2 MiB" are steps of a little more than 4 KiB through memory that is
mapped in pages of 2 MiB:

| Cycles for one | Reference core | This one before | Now |
|---|---:|---:|---:|
| Load whose result the next one needs, 16 pages of 4 KiB | 4.3 | 4.5 | 4.7 |
| 128 pages of 4 KiB | 8.1 | 10.8 | 4.6 |
| 128 pages in 2 MiB | 4.0 | 10.1 | 4.1 |
| 1,024 pages of 4 KiB, lines not in the D$ | 19.1 | 18.7 | 18.7 |
| 1,024 pages in 2 MiB, the same | 15.0 | 16.0 | 13.0 |
| 3,000 pages of 4 KiB, with page walks | 25.1 | 30.3 | 30.5 |
| Loads that do not wait for each other, 128 pages of 4 KiB | 7.1 | 4.9 | 2.8 |
| 1,024 pages in 2 MiB, lines not in the D$ | 14.0 | 12.3 | 12.8 |
| Compare and swap, alone / between others | 7.2 / 6.9 | 23.1 / 14.3 | 17.1 / 8.5 |
| LR and SC | 6.1 / 5.9 | 21.1 / 13.7 | 16.1 / 9.2 |
| `amoadd` | 2.2 / 1.9 | 5.1 / 4.6 | 5.1 / 2.5 |

Linux boots to user space in 73.1 million cycles instead of 74.2, and a loop that copies 256 KiB without page
tables is 12% faster. CoreMark does not change.

Where the cycles go that are left:

- **A page that only the MMU has** costs seven cycles: the load asks in M2, the second level answers
  two cycles later, the first one after that, then the page goes through a register into the small TLB,
  and the load starts again from S. A list over 1,024 pages of 4 KiB waits for that and for the line. To
  start the load one cycle sooner made it 16.0 cycles, but loads that do not wait for each
  other 9% slower over 3,000 pages, and in the F2 build the answer comes a cycle later anyway.
- **Loads that do not wait for each other** and miss in the D$ cost 12.8 cycles, before and now, if their pages
  are known (`read_64K_miss_stride64`). Now that is so for 1,024 pages in 2 MiB, too. Before, the
  questions for pages held some of them back, and that was a little faster.
- **LR, SC and compare and swap** run at the head. The branch between LR and SC needs the
  result of the LR, and the SC may not start before the branch is known to be right: four to
  five cycles on the way from the branch through the reorder buffer to the head.
- **`amoadd` alone** reads, computes and writes through the one port of the head before the next
  one starts.

Vector loads and stores run at the head. The 15 vector loops of
[`sw/bench/kernels`](../sw/bench/kernels/README.md), 4 calls each, memory after 1 cycle:

| Cycles | Reference core | Without the last two points above | With them |
|---|---:|---:|---:|
| All 15 | 1,161,846 | 2,063,115 | 1,176,178 |
| `dgemm` | 468,973 | 870,334 | 473,300 |
| `sgemm` | 333,795 | 534,450 | 337,975 |
| `fir_f32`, data not aligned to 8 bytes | 180,161 | 331,979 | 181,050 |
| `memcpy` | 8,438 | 18,887 | 8,683 |
| `memset` | 4,570 | 8,915 | 4,820 |

Measured in #353. The cycles that were still lost between two vector instructions are
[the head's](OOO_DESIGN.md), and #354 saves most of them. The scalar versions of these
loops do not change.

All these loops go from one word to the next. Others do not. Cycles for one instruction
with eight elements of 64 bits that all hit, from
[`micro_vec`](../sw/bench/micro_common/README.md) with memory after 1 cycle:

| | Reference core | Cache guesses the next word | Vector load says where it goes |
|---|---:|---:|---:|
| `vle64` | 17.2 | 18.2 | 18.2 |
| `vse64` | 17.1 | 17.3 | 17.3 |
| `vsse64`, every other word | 17.1 | 17.3 | 17.3 |
| `vlse64`, every other word | 17.1 | 25.3 | 18.3 |
| `vlseg2e64`, eight segments of two | 49.1 | 57.3 | 50.3 |
| `vluxei8` | 17.1 | 25.2 | 23.2 |
| `vluxei64`, `vsuxei64` | 25.1 | 41.3 | 33.3 |

A load still loses a cycle for its first word, and one with an index up to one for each
element: nobody knows the address before the index is read. The vector registers give
eight bytes at a time. For the numbers above, the head named an address one cycle after the
last one if the next index was in the same eight. Now every build waits a cycle for the
translation of such an element, as the F2 build did, and the head names its address in
that cycle, not before.

In the F2 build strided and segment loads gain the same. `vluxei8`, `vluxei64` and `vsuxei64`
take 49 cycles there, before and after, and 41 on the reference core: an address from an index
waited a cycle for its translation there, and the head did not tell the cache about it.

## Run it

```sh
make -C sim ooo          # all testbenches, including both D-cache policies at 2, 4 and 8 ways
make -C sim ooo_dcache_8 ooo_dcache_8_copy   # default and SLOP_DCACHE_COPY at full size
make -C sim ooo-levels   # the table above, needs Yosys and sv2v
```

Each testbench compares the circuit in every cycle with a simple reference,
on random input and on the corners: full and empty queues, wrong guesses
inside wrong guesses, traps, and results that are used in the first possible
cycle. It counts flushes, traps, forwarded loads and cycles without room, and
fails if one of them never happened. `ooo_pair` tests the memory queue, the load
pipe and the store queue together, connected as in the core. Decode is compared
with a list of all instructions, for all short encodings and all long ones, as
far as opcode, `funct3`, `funct7` and `rs2` go. The list was typed by hand, not
taken from the decoder, and compared once with what `objdump` says. For the
queues, rename, the reorder buffer, the store queue, the ALU and the branches
there are also
[proofs](VERIFICATION.md#formal-proofs).

On a machine with Vivado (costs money on AWS, ask first):

```sh
vivado -mode batch -source fpga/scripts/ooo_clock.tcl -tclargs build/ooo_clock
```

## What is left out

These circuits are the loops alone. The core still has to add:

- the choice of the pair for each instruction. The model puts instructions
  where their operands are made
- one stage between rename and queue, because one circuit's output register
  is the other one's input register here
