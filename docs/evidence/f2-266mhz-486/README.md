# Testing the 266⅔ MHz F2 target

The best of six full Shell routes missed the 3.750 ns setup requirement
by **245 ps**. Combining the TLB and refill changes reduced the number
of failing endpoints from 10,496 to 4,002. All six routes finished with
zero routing errors, zero hold failures and zero pulse-width failures.
Every route failed setup. We kept the
[250 MHz release](../f2-250mhz-f79d7c66/README.md) as the hardware reference.

## What moved the timing

Each row is one implementation. The first four numbers give worst
setup slack in picoseconds after placement, fanout optimization, physical
optimization and routing. Negative values indicate a miss. The remaining
timing columns show routed total negative setup slack (TNS), the number
of failing setup endpoints and worst hold slack for the whole design.
The core clock accounts for the entire setup deficit in each trial.
Resource counts cover the customer logic.

| Trial | Place (ps) | Fanout (ps) | Phys (ps) | Route (ps) | TNS (ns) | Failures | Hold (ps) | LUTs | FFs |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| base2 | -1954 | -1818 | -808 | -582 | -2156.166 | 10496 | 8 | 111457 | 114401 |
| mmu2 | -1161 | -969 | -592 | -560 | -2611.993 | 10992 | 0 | 111016 | 115815 |
| cache | -1337 | -944 | -527 | -544 | -1441.416 | 8681 | 5 | 111472 | 115853 |
| mmu-cache | -1380 | -790 | -424 | -245 | -349.698 | 4002 | 10 | 111625 | 115911 |
| place | -1232 | -935 | -560 | -506 | -2331.522 | 12217 | 7 | 111646 | 115998 |
| fanout | -1102 | -844 | -559 | -601 | -2729.162 | 13125 | 7 | 111971 | 115907 |

All six used 187 RAMB36s, 19 RAMB18s, 128 UltraRAMs and 24 DSPs.
A single route per configuration cannot distinguish placement variation
from a repeatable gain. The combined change is the strongest candidate
for further experiments. It used 168 more LUTs and 1,510 more flip-flops
than the baseline. Its worst miss fell by 337 ps and the magnitude of
TNS fell by 83.8%.

- **base2** uses the released RTL and the 266⅔ MHz build profile
  from `8bc5d2b6`. The two earlier runs with the wrong frequency
  metadata were discarded before the comparison.
- **mmu2** adds `08cb8d76`. The second-level TLB compares tags and
  address spaces during the existing RAM output stage. Worst slack
  improved by 22 ps while the number of failed endpoints rose by 496.
- **cache** adds `42758161` to the baseline. One register captures
  each returning data word with its destination. Both readers bypass
  the newest word while the banks receive local copies.
- **mmu-cache** combines those two changes. No extra load-hit cycle
  or smaller cache was needed for the experiment.
- **place** starts at the baseline post-optimization checkpoint and uses
  the soft MMU placement hook in `353c094e` at `CLOCKREGION_X2Y10`.
  The worst miss improved by 76 ps, but TNS got worse.
- **fanout** reuses that same checkpoint and placement hook. It also
  requests a physical fanout limit of eight on 33 selected nets.
  It had the worst timing of the six.

## What still fails

In the baseline, the longest data path ran from the D-cache to the memory
queue. In the combined design it ran from a page-address register to the
head state machine. Routing took 3,182 ps and logic took 739 ps on that
path. Clock arrival, uncertainty and setup requirements also affect slack.

For the combined design, Vivado reported one worst path per failing
endpoint. Three launch pins accounted for 1,345 of the 4,002 endpoints.
The sums below use individually rounded path values. The table above
uses Vivado's aggregate TNS.

| Launch register | Failed endpoints | Sum of slack (ns) |
|---|---:|---:|
| TLB2 step bit 2 | 534 | -42.918 |
| L2 valid bit 1 | 447 | -36.595 |
| D-cache line state bit 1 | 364 | -37.027 |

These shared signals are candidates for local control and shorter
routing. The results give no reason to reduce cache capacity yet.

## Controls and checks

The January 2, 2027 UTC runs used Vivado 2025.2, the AWS F2 Small Shell,
a 250 MHz MMCM input and a verified 3.750 ns core clock. Each run used
the two-lane scalar core with Sv39, a 64 KiB instruction cache, a 128 KiB
data cache and a 4 MiB L2. Core and frontend soft placement regions were
X0Y9 to X3Y10 and X1Y9 to X2Y10 respectively. The 42 OCL write-address
and data capture registers stayed in SLR2. All runs used ExtraTimingOpt
placement, AggressiveFanoutOpt then AggressiveExplore physical optimization
and AggressiveExplore routing with TNS cleanup. No setup or hold exceptions
were added for these experiments.

All four unique RTL builds produced the same results in the FPGA timing
harness. Five CoreMark iterations took 829,785 timed cycles for performance
and 833,849 for validation, with final CRCs `0xf24c` and `0x6751`.
The release compiler, flags and profiles were held constant. The
unmodified 25,000-iteration binaries also produced identical retirement
traces over their first 1,200,000 simulation cycles. These short checks
screen for cycle regressions. They cannot establish a hardware score.
The [last measured result](../f2-250mhz-f79d7c66/README.md#coremark)
remains **6.268471 CoreMark/MHz** with L2 enabled.

[Input and checkpoint hashes](checksums.md) identify the runs.

[Next candidates and cycle checks](controls.md) cover seven follow-up experiments.
