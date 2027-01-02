# Do localized enables improve the entire route?

The comparison is against [the best of the first 13 trials](implementation.md),
`e219744f`. All four candidates start from that source, keep Sv39 and use
the same floorplan, clocks, optimization passes and route directive.
A single routing run can establish whether a specific build passes.
Differences between two placements can have more than one cause.

## Full Shell results at 3.750 ns

**The TLB change helped the intended path. None of the four designs
improved whole-chip timing.** The first row is the reference with the
same implementation passes. The [separate post-route experiment](#post-route-optimization-on-the-unchanged-reference)
recovered another 56 ps on the reference only.

Worst setup slack in ps follows each step. TNS is the final total negative
slack in ns. Hold is worst hold slack in ps. The four parallel builds took
88 minutes 33 seconds including launch, results transfer and shutdown.
All had zero routing errors, hold failures and pulse-width failures. Every build
failed setup. No candidate was packaged or tested on hardware.

| Trial | Place | Fanout | Physical | Route | TNS | Late | Hold |
|---|---:|---:|---:|---:|---:|---:|---:|
| mmu-cache | -1380 | -790 | -424 | -245 | -349.698 | 4002 | 10 |
| focus-head | -961 | -864 | -568 | -522 | -1343.323 | 7404 | 7 |
| focus-tlb | -1582 | -887 | -454 | -336 | -815.266 | 5828 | 8 |
| focus-l2 | -1922 | -1034 | -609 | -554 | -2163.455 | 9070 | 5 |
| focus-stack | -1029 | -902 | -591 | -461 | -1274.127 | 7968 | 9 |

### What happened to the intended paths?

Each pair gives worst setup slack in ps and late destinations within
that launch group. Head starts at the physical address and ends at
the retirement state registers. TLB starts inside TLB2 and ends at
the 3,104 first-level entry clock enables. Buffer starts in the D-cache
and ends at the 512 L2 line buffer clock enables. The two last columns
count core endpoints at risk at shorter periods with fixed path and
clock delays. See [measurement details](#measuring-the-target-paths).

| Trial | Head | TLB | Buffer | Below 417 ps | Below 647 ps |
|---|---:|---:|---:|---:|---:|
| mmu-cache | -245 / 5 | -240 / 560 | -232 / 268 | 20480 | 29982 |
| focus-head | -430 / 13 | -340 / 681 | -506 / 500 | 20141 | 30615 |
| focus-tlb | -186 / 6 | 1 / 0 | -325 / 470 | 20205 | 31071 |
| focus-l2 | -308 / 16 | -550 / 821 | -554 / 512 | 21573 | 33245 |
| focus-stack | -300 / 13 | -12 / 2 | -459 / 437 | 23375 | 32024 |

* **TLB.** Grouping the rows cleared all 560 late TLB2-to-entry
  enables and left 1 ps of margin. In the combined route only two
  such enables missed, by 12 ps. Other launch groups still reach
  these pins. With all launches allowed, the reference had 571 late
  entry enables, of which 527 were dominated by TLB2. The TLB trial
  had 397 late enables, all dominated by `u_head/run_q[insn][4]`.
  The combined trial had 2,291 late enables, all dominated by
  `u_dcache/side_rdata_q[1]`. Preserve cancellation, invalidation
  and walker priority when changing the late write qualification.
* **Head.** The longest address-to-state path lost two logic levels
  (12 to 10), but its slack worsened by 185 ps. The implementation
  used 13 state input pins for this measurement versus 16 in the
  reference. The longest path now ends at a clock enable. The worst
  path in the whole design stayed inside the D-cache.
* **L2.** All 512 buffer enables missed their deadlines from the
  D-cache. The worst was 554 ps late. A second equally late path ran
  from the page-table address to a D-cache enable. The reduced local
  fanout in the standalone map did not shorten these routed paths.
* **Combined.** The worst path ran from the load's reorder-buffer
  index at M2 to a memory queue enable. The aggregate deficit grew
  to more than three times the reference. Do not carry the three
  edits together into a release.

### Next experiment

Start from the reference and keep the grouped TLB trial as an
independent comparison. The longest path in that trial ran from
`u_csr/priv_q[1]` to the enable for `u_pmp/whole_q[39]`.
Its 3.754 ns data path had 0.966 ns in nine logic levels, 2.788 ns
in wires, −214 ps clock skew and 59 ps uncertainty. Compare an early
local request selection at the physical memory protection (PMP)
controller, leaving the final grant and kill checks intact. Test the
TLB cancellation and page-walk controls separately. Repeat placement
before assuming any local change improves the whole chip.

### Routed area

These are nested scopes. Top includes the Shell. CL includes all
customer logic. The core excludes L2 and L1I. Each build retained
187 RAMB36, 19 RAMB18, 128 UltraRAM and 24 DSP blocks at the top level.
In the core the counts stayed at 63, 16, zero and 21 respectively.

| Trial | Top LUT | Top FF | CL LUT | CL FF | Core LUT | Core FF |
|---|---:|---:|---:|---:|---:|---:|
| mmu-cache | 114557 | 126192 | 111625 | 115911 | 52621 | 27304 |
| focus-head | 114245 | 125802 | 111313 | 115521 | 52283 | 27120 |
| focus-tlb | 114675 | 126142 | 111743 | 115861 | 52704 | 27373 |
| focus-l2 | 114798 | 125585 | 111866 | 115304 | 52307 | 27040 |
| focus-stack | 114853 | 126115 | 111921 | 115834 | 52711 | 27436 |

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

## Post-route optimization on the unchanged reference

This separate experiment starts with the routed `mmu-cache` checkpoint.
The initial design, constraints and clock are unchanged. [The script](polish.tcl)
opens the reference and tries three physical optimizations in succession
on a working copy, with timing and routing checks after each. The run
took 26 minutes 52 seconds including transfer and verification.

| Operation | Worst setup (ps) | TNS (ns) | Late | Late by ≥175 ps | Hold (ps) |
|---|---:|---:|---:|---:|---:|
| Reopen original checkpoint | −245 | −349.698 | 4,002 | 441 | 10 |
| AggressiveExplore | −212 | −318.652 | 3,856 | 306 | 6 |
| ExploreWithHoldFix | −200 | −302.329 | 3,774 | 188 | 6 |
| AggressiveExplore | −189 | −292.331 | 3,737 | 146 | 6 |

Worst setup slack improved by 56 ps. No pass had a routing error, hold
failure or pulse-width failure. The original 245 ps miss into the head
state machine fell to 165 ps for that group in the final pass. Five
other paths shared the final worst slack of −189 ps. Two ran from a
fetch RAM to PC enables. The others ran from execution to a floating-point
DSP, from the head to an operand register, and from the AXI bridge to
the L2 read address. The TLB2-to-entry enables and D-cache-to-line-buffer
enables each still missed by 188 ps.

All rows fail setup. This trial only saves a new checkpoint when setup
and hold both pass. The original DCP is preserved. Use the first row
for comparisons with the unmodified route recipe of the new candidates.
The last row shows how much physical optimization can recover on this
particular placement.

SHA-256 digests identify the input DCP and timing summaries in row order.

```text
810d7b2469173584c2941955451389d9f9d32b2e8a244e63507462a285ad405a  extrafit/route.dcp
8fb1cd474d40325395b09dd6f14ebc4318f8d44c0c50fe2247a73151eba608d2  reopen.timing.rpt
17f2ec0af5e7a85c98359c037fa5bd8c26503bb0857f5ca456761afb1fa18fd7  aggressive.timing.rpt
9a6168f0a1966a0c09ce66d1a0debd8e7cd30c36a4b707883ea0110cfd98668d  hold.timing.rpt
5f69517c74f14ae251bcb7720d84b6a5aaf394d0df3a318fb488ef316c1d9474  final.timing.rpt
```

## Route identities

Each block gives the Git commit followed by SHA-256 hashes of the
implementation script, routed checkpoint, timing summary, all failing
paths and the five measurements from the probe. The probes on the
reference used the reopened DCP. For each new design the probe followed
the normal reports in the same session. All global negative slacks and
endpoints in the budget matched the original failure list.

### mmu-cache

```text
commit          e219744f7b30f9918623a2ff47deeef68a9264aa
implementation  192a306c8fb53a15874352b2b10b647725ba963d508ff338fecb135ad6ff634a
checkpoint      810d7b2469173584c2941955451389d9f9d32b2e8a244e63507462a285ad405a
timing.rpt      54d2fc80533d9c9692d7fbed6510486e654af571d9eb53e333fca59fdadb247b
fail.tsv        5dee53d12c978d34d3958dffd5891f9e469295fa7959db3885a680601bd66184
state           34eb97b90c5c9dc7099ec92a5eea9faa0c588227563e64d793601e929bebba71
reply           d0c6b9e73359eae7d13c61e9fa0b9bb244d4360c1838c2975098c46fab87ae79
refill          307b1c1eb026fdc2cae2bf9f0c4990dfa18d2b5b17f20ac0136c0b861ddfefb6
ingress         24335bd85c39da25def855bb389a5b9b4a61e500e7e454834a0eae8195af4bae
budget          3426d9bf2aea50ce7ae27864fe73fd8e7d67e286805b605e6a4b3b786c802419
```

### focus-head

```text
commit          5a254d355adff77c4290a4116db91ad211da400a
implementation  53c5c4cac9fa869a202cb4136a16cc9f2a5a6afedb9a17e8ca0d02441bb271d9
checkpoint      21b955319c0ed84dd7b75241c2c0d6cda3075c30c805bb40fbbd688abf1e96f7
timing.rpt      06bf29a405ca96d79779392f0f0519efe6c1625e9abd0ecf681ad5b0eb3ac92d
fail.tsv        e8803b11ba9213fbc8af887b0cb8127f133888adbd77e5a60c4b21e07642ac61
state           a121052339b7a35b304bed6b37bf3e82b174b577120413569e3843714e37de28
reply           f71c8ca7a33d1acb1aab2090040eb04790f7af376a08ef095c36a62cccc5ae07
refill          9e94a1534437e0de2855bf9c3e1b9a496a5924c40c3f9e5fb4f0fb61cc2dfa43
ingress         1c0cfba80355957ea758628e56b83fc58394b92867cfe54c898ba0fc4ca959ae
budget          fd1784e07fcca289f1e50b91b46cefc4e7ab42ab382d610b7d057ff8b3746c6f
```

### focus-tlb

```text
commit          19b33c093692e13c83142e2c305994d0af7e21c5
implementation  53c5c4cac9fa869a202cb4136a16cc9f2a5a6afedb9a17e8ca0d02441bb271d9
checkpoint      e75956ffb40944738061ba25a9378117c2bd8a0f71fad3d24f770674092683f3
timing.rpt      6900d07cd1594304cc03431e28a399ad7680d64e6d63ea469d6651b50dd8a7b4
fail.tsv        9fa77a1fa7f14f9a5fcc1235864cc061a73b3e4d947148e291c85e540768cae1
state           463f63f45cf0559507c22411e0641e5f3bed1a61cf42466d88e778cca08f84cf
reply           a233be913c0153364212984ac267973e18b78596c3cc29bd1cd3c6e8f1d1bd58
refill          1e7a9c10f64113dd24b37c3b87313bf210c05dc36e1b79a60f3dfc7c7e274d91
ingress         b3d28701ed2c02d19eda24d907d1540d4ef86fea57024cff88f3a0cf08881cc8
budget          b828aa65099218f2bc967a61b5a5e1c42a37201b6ef0b93e2291981cac0e9d8f
```

### focus-l2

```text
commit          c579141db4e7388ff8037335feae12ff99f060ac
implementation  53c5c4cac9fa869a202cb4136a16cc9f2a5a6afedb9a17e8ca0d02441bb271d9
checkpoint      de982376358fb9dd42b0179bce183df7f3a236dd90efcd28029f51e1271b6364
timing.rpt      2a304668a6691afd090fb934ddfc87ef5a1c04a33429c1f12bfc0a4748839524
fail.tsv        289f5c64ecda4ba28d22f2748479fa2e8fd79d103dc9490725df933c34c50f02
state           b5e9b052d81de99f3e95f55432f02ad3c3a8d29f1f5217e7f467fc138dea43a7
reply           776d58e52777a178207b7ba3c510aea7d2b28d1887bbb34edf076a609e76b40a
refill          e6f142fae8dbe9ff05639be91dd89842762d1695ba6496fa012524e11368ba49
ingress         80a44389a6ccbef50092008796177a7a0197e0d057c1082047a795e5fbe7c525
budget          47fea4f305d19f24bbfaa0a8cd17d77cbb2f956e2d55570ac66e910ad7c58e32
```

### focus-stack

```text
commit          ff27a45edd04e536a64e7ed2b2891f1e1dff9c3b
implementation  53c5c4cac9fa869a202cb4136a16cc9f2a5a6afedb9a17e8ca0d02441bb271d9
checkpoint      997cdcf2cadbe0593500e43998d8057fb4e9c239b2e582a24d353cb664c3e7d0
timing.rpt      f9864cbea3021fe970e672ed650e208d82b75f79d3ce75af00a308964184f57d
fail.tsv        3b356427527db104700df2ab3cdaa27c4e40137d261b097808824b3b7ae0d86e
state           f2e3d2cf8ba5681c40717abcf669c98d4a532266b9757c7897d9ab0c735aa998
reply           8ed419168748a737a1a820c383e159cc280008111ab40fe41e650243d1ecd6fe
refill          31a82e406c091260fb2ae2b145466910fcfc7af9bd2336f6654a81bd36642497
ingress         e4fccefe781181f0edd0e580eebda6f40090a3dcf93263796302e1609fcd64e9
budget          5554da67ce7f8e3f1f790b10ad3612f575bf70460e096a56fb3d9a51ba238d73
```
