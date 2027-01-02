# Do localized enables improve the entire route?

The comparison is against [the best of the first 13 trials](implementation.md),
`e219744f`. All four candidates start from that source, keep Sv39 and use
the same floorplan, clocks, optimization passes and route directive.
A single routing run can establish whether a specific build passes.
Differences between two placements can have more than one cause.

## What changed

| Trial | Implementation | Standalone synthesis result |
|---|---|---|
| [Head](https://github.com/bubblebabyboi/slopcore/commit/5a254d355adff77c4290a4116db91ad211da400a) | Prepare the decision to book a result slot conditional on a final answer. Only a real completion can advance the state machine. Keep actual delivery on the live reply. | From response input to state registers, maximum logic depth fell from six to three. Other consumers still reach six. |
| [TLB](https://github.com/bubblebabyboi/slopcore/commit/19b33c093692e13c83142e2c305994d0af7e21c5) | Select one of eight groups of four rows in parallel with the second-level translation lookup. Gate the result locally and retain the exact replacement mask. | From TLB2 tag or address-space ID to entry enables, maximum depth fell from eight to six. Maximum depth from any launch fell from nine to eight. |
| [L2](https://github.com/bubblebabyboi/slopcore/commit/c579141db4e7388ff8037335feae12ff99f060ac) | After broadcasting the first word, write each accepted continuation beat to its final lane. Preserve the output shifts and the wait for the last input beat. | One write enable for 512 line buffer bits became eight enables for 64 bits each. |
| [Combined](https://github.com/bubblebabyboi/slopcore/commit/ff27a45edd04e536a64e7ed2b2891f1e1dff9c3b) | All three changes. The three RTL files match their individual branches byte for byte. | No additional RTL changes. |

The standalone mappings used Yosys targeting UltraScale+. The estimated
logic cells rose by 11 for the head, 86 for the MMU and 18 for the L2
controller. Flip-flop counts stayed constant within each of those units.
These mappings omit Shell placement, clock skew and route delays.

## Functional comparisons

All four designs matched the original RTL and `e219744f` on the
[14 directed traces](../f2-266mhz-486/controls.md#directed-core-traces)
including memory, traps, atomics and virtual memory. They matched both
1,200,000-cycle prefixes of the released binaries, the Sv39 alias probe,
L2 and AXI totals, and the five-iteration CoreMark tests. Performance
took 829,785 cycles with CRC 0xf24c. Validation took 833,849 cycles with
CRC 0x6751. The short tests are regression checks. The board score remains
6.268471 CoreMark/MHz at 250 MHz.

* Head equivalence passed all 4,739 scalar and 4,984 vector comparisons.
  Additional tests covered failed store-conditionals without a reply,
  delayed load-reserved replies and both phases of a read-modify-write.
  Twenty-one additional stress runs matched their reference traces.
* The MMU test compared all 22 outputs and 32 entries for two million cycles
  with fills from both TLB2 and the walker. Both walker proofs passed.
* The L2 comparison exercised 20,622,145 cycles with 217,723 complete line
  writes and 13,758 final-beat stalls. The new write proof rejected
  seven injected faults. The ordinary FPGA traces alone did not exercise
  dirty write-backs.
* On the combined commit Verilator 5.020 passed lint, the MMU, TLB2,
  L2 RAM, prefetch and 4 MiB L2 tests. The controller test exercised
  167,650 requests, including 479 atomics, 82 flushes and 77 resets.

## Measuring the target paths

Two counts answer different questions. The global count takes the
worst path to each endpoint from **any** launch. The targeted measurement
limits launches to a particular block before selecting the worst path
to each endpoint. An endpoint dominated by a different source in the
global count can still have a late path from our selected block.

For example, the original full-design list assigns 45 late head endpoints
to the registered physical address. Limiting launches to that address
reveals 65 late endpoints, including five state inputs. A change can fix
one input path while the same destination still fails globally.

After writing the checkpoint and the usual timing reports, run the
[probe](probe.tcl) with Vivado 2025.2 in a scratch directory. For the
baseline, reopen the saved routed checkpoint first. Its global negative
paths exactly reproduced all 4,002 launch pins, capture pins and printed
slacks from the original session. Summing rounded path slacks gives
−349.712 ns. The official timing summary uses more precision and reports
−349.698 ns. Use the official total to compare designs.

```tcl
set cc [get_clocks -of_objects [get_pins -hierarchical -filter {NAME =~ *CORE_MMCM*u_bufg*/O}]]
source probe.tcl
```

```sh
for group in state reply refill ingress budget
do
  awk -v trial=mmu-cache -v group="$group" -f probe.awk "probe.$group.tsv"
done
```

[The summary](probe.awk) prints trial, group, endpoints, worst slack
in ps, failing count, sum of negative rounded slack in ps, counts below
417 and 647 ps, then the worst path's logic levels and pin names.
The budget includes every core-clock endpoint below 648 ps, with one
worst path per endpoint. The baseline has 20,480 endpoints below 417 ps
and 29,982 below 647 ps. These are approximate exposure counts for 300
and 322.265625 MHz at unchanged delays. A new clock profile and route can
change placement, delay, skew and uncertainty.
