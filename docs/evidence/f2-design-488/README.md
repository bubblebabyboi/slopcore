# Which paths should we shorten for 322.265625 MHz?

**Start the next placement comparison from `e219744f`.** The best
3.750 ns route still misses setup by 189 ps after additional physical
optimization. Test the D-cache to L2 and memory queue to MMU paths
separately. Measure the return paths too. Keep the current cache sizes,
three-cycle load and one-cycle integer dependency while comparing
placements. No candidate is ready for a faster release.

## Evidence at 266⅔ MHz

[Three further trials](pins.md) targeted the L2 line buffer, operand
selection and the page selector. None beat the reference. Across all
25 routes, 242 exact pin names consistently missed setup.

[Five protection and walker trials](guard.md) improved individual paths,
but the closest missed setup by 258 ps, 13 ps behind the previous route
at the same step.

[414 destination pins](recurring.md) missed in the first 17 implementations.
The largest groups are L2 line buffer enables and execution operands.

The [follow-up experiments](focus.md) cleared all 560 TLB2-to-entry
enable failures on one placement. None of the four new routes improved
overall timing. Extra physical optimization on the reference alone
narrowed the worst miss to **189 ps**.

[Thirteen full Shell implementations](implementation.md) missed the
3.750 ns constraint. The combined MMU and D-cache changes gave the best
result. Worst setup slack improved from −582 to **−245 ps**, total
negative slack fell in magnitude from 2,156.166 to **349.698 ns** and
the count of late destinations fell from 10,496 to **4,002**. Hold passed
with 10 ps to spare. The [250 MHz image](../f2-250mhz-f79d7c66/timing.md)
remains the hardware reference. None of these trials qualifies for an AFI.

The [longest path](head-reply.md) runs from a registered physical address
through the D-cache tag comparison to the next state of the oldest
operation. Wires account for 81.2% of its data delay. Across the worst
250 paths in this build the figure is 80.8%. Tightening the MMU placement
alone or replicating high-fanout signals broadly left more failures than
the baseline. The evidence favors moving specific decisions closer to
their consumers.

The L2 reply trial illustrates the risk. It reduced late L2-to-I-cache
destinations from 494 to nine. In the same run, late D-cache requests to
L2 or the bridge grew from 404 to 735. The longest path now ran from an
execution operand register to the address input of a data RAM at −256 ps.
An address-to-head path still missed by 255 ps. No single endpoint
explains the clock limit.

A 322.265625 MHz clock has a 3.103 ns period. Moving from 3.750 ns costs
another 647 ps. With unchanged path delays and clock margins, the worst
path would need to improve by about **892 ps**. A new implementation can
move both the critical path and the margins. This is a design budget.

## Original experiment order and constraints

The first six implementations identified problems at the boundaries
between units. The follow-ups show that removing a term from one logic
expression can move hundreds of failures elsewhere. Compare the placement
of the same RTL more than once before attributing a small improvement to
a source edit.

| Priority | Change and reason | What must stay true |
|---|---|---|
| 1 | [Shorten the D-cache reply](head-reply.md). Keep the tag and eligibility checks close to their way. Prepare the head's reply and wait actions in parallel. | One request per operation phase, no duplicated write or premature wakeup. Preserve ordinary three-cycle loads. |
| 2 | [Localize refills and write controls](memory.md). Separate I-cache tag installation from publication of validity. Replace a wide L2 input shift with local lane enables where possible. | No stale line after invalidation. Keep beat rate, throughput on hits and dirty evictions. |
| 3 | [Localize translation enables](frontend.md). Distribute the winning TLB row locally. Prepare page-walk arbitration before the final PMP decision. | Keep Sv39 and both TLB levels. Cancel stale fills and enforce permissions before issuing requests. |
| 4 | [Shorten execution feedback](backend.md). Separate branch comparisons from scaled addition, prepare store width earlier and distribute conditional-zero control locally. | Preserve the one-cycle integer dependency, exact recovery, store forwarding and committed state. |
| 5 | Add a register at a **specific** remaining boundary. Candidates include a queued I-cache fill, TLB installation or an accepted serialized reply. | Compare both sides of the new register. Check backpressure, replay, interrupts and kills. Measure cycle cost before promotion. |

### The stage boundary matters

Instructions move through fetch and prediction, decode, rename, queue
selection and operand read into execution. Three return paths affect the
next instruction differently.

* An ALU result can feed the next instruction's operands directly.
* A load goes through the address and two memory stages before bypass.
  A miss takes the refill, translation and replay paths as needed.
* The oldest instruction handles serialized memory operations. Its
  response determines whether to reserve a result slot, finish or recover.

Operations can overlap and individual
instructions take different paths. Inserting a register on the completion
of an occasional cache miss has a different effect from adding one to
every dependent load. Keep the 64 KiB instruction and 128 KiB data caches
in block RAM and the 4 MiB L2 in UltraRAM until repeated routes show a
capacity-related placement limit. Keep two lanes, the MMU and hardware
page walker enabled.

## What makes 322.265625 MHz worthwhile?

At the same 6.268471 CoreMark/MHz as today's release, the theoretical
total is **2,020.11 CoreMark/s**. Starting from a hypothetical 300 MHz
image leaves only **7.42%** extra cycles for the same work. The 300 MHz
design is the comparison that matters when deciding whether to keep a
higher-latency pipeline for that last step.

| Cost at the same 322.265625 MHz | Extra cycles over five workload groups | Extra cycles in the warm CoreMark performance trace |
|---|---:|---:|
| One extra effective L2 cycle | 0.26–0.91% | 0.00% |
| One extra fetch-to-rename cycle | 0.11–0.60% | 0.16% |
| Both together | 0.71–1.44% | 0.16% |
| Four-cycle dependent load | 0.79–5.24% | 10.31% |
| Two-cycle integer ALU | 2.67–17.51% | 10.09% |

[The model sweep](model.md) includes 45 matched regions and 14 settings.
[The CoreMark study](coremark.md) uses warm prefixes of the released
binaries. All numbers here are estimates. The model undercounts absolute
cycles for the performance prefix by 8.58%. It cannot tell us whether a
proposed register placement will close timing.

## Decision gates

Keep a small change only if it improves the **routed** critical groups in
matched implementations without spreading failures into other groups.
Use worst setup slack, total negative slack, endpoint count and resources
together. For attempts near 322 MHz, also collect currently passing paths
with less than 647 ps margin at 266⅔ MHz or 231 ps at 300 MHz. The
failure-only census cannot see those paths yet.

Progress through [266⅔ MHz](https://github.com/bubblebabyboi/slopcore/issues/486),
[300 MHz](https://github.com/bubblebabyboi/slopcore/issues/487) and
[322.265625 MHz](https://github.com/bubblebabyboi/slopcore/issues/488).
At each frequency require [physical and board checks](board.md). Preserve
CoreMark/MHz for latency-neutral changes and remeasure all five workloads.
At the first qualifying 322.265625 MHz result, stop for review.

This audit covers the scalar, two-lane F2 build. Vector timing, dynamic
clock switching, Ethernet link qualification and other FPGA parts have
not been evaluated.
