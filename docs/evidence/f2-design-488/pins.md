# Three timing trials on the most frequent failing destinations

**Keep the 250 MHz release.** All three designs missed the 266⅔ MHz
target by more than the earlier reference. They all kept two scalar
lanes, Sv39, 64 KiB and 128 KiB L1 caches, 4 MiB L2 and the existing
three-cycle load. No firmware, bitstream or AFI was produced.

The [17-route comparison](recurring.md) found the same 414 late pin
names on every route. We chose these candidates from that list before
seeing the results of the [five other routes](guard.md). Each candidate
changes one part of `e219744f`. All eight new designs ran alongside
each other on two existing builders. This group took 87m 59s including
startup, report transfer and shutdown.

| Trial | Source | Change |
|---|---|---|
| pins-l2-arrive | [1c94682b](https://github.com/bubblebabyboi/slopcore/commit/1c94682b) | Shift lower words according to the preceding word's validity. Capture the final word at the original edge. |
| pins-operand | [12fe1c4b](https://github.com/bubblebabyboi/slopcore/commit/12fe1c4b) | Resolve the integer zero register before the last operand selector. |
| pins-page-busy | [3e2ebb4c](https://github.com/bubblebabyboi/slopcore/commit/3e2ebb4c) | Register the next page-request selector beside the pending request. |

All trials used the same 3.750 ns full F2 Shell flow with Vivado 2025.2.
They had no routing errors or failing hold endpoints. The L2 build
also failed a minimum-skew check by **61 ps** in the Shell DDR4 PHY
on `mmcm_clkout0`. Vivado reports it in the pulse-width summary.
That build fails the release gate independently of core setup timing.
The other two had zero pulse-width failures. A hold value of zero
below is zero margin at report precision.

## Whole-design timing

Slack is in ps at each milestone. TNS is total negative setup slack in ns
after routing. Late counts the final setup failures. Hold gives the final
worst hold slack in ps. All rows include the F2 Shell.

| Trial | Placement | Fanout | Physical | Route | TNS | Late | Hold |
|---|---:|---:|---:|---:|---:|---:|---:|
| mmu-cache | -1380 | -790 | -424 | -245 | -349.698 | 4002 | 10 |
| pins-l2-arrive | -1535 | -889 | -434 | -398 | -1125.584 | 7946 | 8 |
| pins-operand | -1624 | -890 | -471 | -432 | -1124.680 | 7094 | 10 |
| pins-page-busy | -1525 | -898 | -540 | -495 | -1621.408 | 8226 | 0 |

### Worst routed paths

The delay split, logic depth and maximum data net fanout come from the
worst of 250 distinct core destinations per implementation. The last
column is the share of aggregate data delay in wires across the 250.

| Trial | From | To | Logic ps | Wire ps | Levels | Fanout | Wire share |
|---|---|---|---:|---:|---:|---:|---:|
| mmu-cache | `u_pages` | `u_head` | 739 | 3182 | 12 | 25 | 80.8% |
| pins-l2-arrive | `soc.u_uart` | `u_core` | 765 | 3179 | 10 | 13 | 80.5% |
| pins-operand | `u_fetch` | `u_icache` | 1394 | 2230 | 6 | 22 | 81.0% |
| pins-page-busy | `u_fetch` | `u_fetch` | 947 | 3199 | 9 | 71 | 81.1% |

### Routed resources

Each pair is LUTs / flip-flops. The top includes the Shell. The customer
logic includes the processor core, caches and peripherals. Rows are nested.
The memory columns show RAMB36 / RAMB18 / UltraRAM counts.

| Trial | Top | Customer logic | Core | Top memory | Core memory | DSPs top / core |
|---|---:|---:|---:|---:|---:|---:|
| mmu-cache | 114557 / 126192 | 111625 / 115911 | 52621 / 27304 | 187 / 19 / 128 | 63 / 16 / 0 | 24 / 21 |
| pins-l2-arrive | 114150 / 126037 | 111218 / 115756 | 52036 / 27157 | 187 / 19 / 128 | 63 / 16 / 0 | 24 / 21 |
| pins-operand | 114359 / 126144 | 111427 / 115863 | 52600 / 27558 | 187 / 19 / 128 | 63 / 16 / 0 | 24 / 21 |
| pins-page-busy | 114532 / 125766 | 111600 / 115485 | 52616 / 27381 | 187 / 19 / 128 | 63 / 16 / 0 | 24 / 21 |

## What the routed netlists tell us

Cells give worst slack in ps / late destinations across all launches.
L2 enable and L2 data each cover 512 pins. Physical address covers
62 data pins on the registered MMU answer. The operand query found
450 data pins in the reference and 453 in the operand trial, including
synthesis replicas.

| Design | L2 enable | L2 data | Operand data | Physical address |
|---|---:|---:|---:|---:|
| mmu-cache | -232 / 268 | -225 / 14 | -235 / 360 | -222 / 43 |
| pins-l2-arrive | -341 / 296 | -395 / 152 | -388 / 430 | -393 / 44 |
| pins-operand | -404 / 508 | -425 / 245 | -391 / 281 | -377 / 44 |
| pins-page-busy | -488 / 490 | -481 / 249 | -490 / 434 | -489 / 44 |

* **L2.** The new shift register had 346 ps of positive slack. A
  D-cache counter still drove a buffer data input 395 ps late and
  the D-cache side state reached a buffer enable 341 ps late. The
  design's longest path connected the UART receive count to the
  interrupt cause register. Removing an input from the standalone
  enable logic did not isolate the integrated buffer.
* **Operands.** Local mapping reduced all 448 final load-data muxes
  to one LUT. In the routed design, the number of late operand pins
  whose worst launch was a store queue or D-cache register fell from
  151 to 82. The longest operand path came from the memory queue's
  `go_at_q` and missed by 391 ps. The worst overall path ran from a
  predictor RAM clock pin to the instruction-cache state enable.
* **Page selection.** The new selector's input missed by 456 ps from
  the second memory stage's reorder-buffer index. The longest physical
  address path came from `addr_q[33]` and missed by 489 ps. The launch
  changed, but the deadline was still missed. The worst overall
  path was between replicated fetch PC bits 5 and 6.

### What persisted across 25 designs?

[recurring.cpp](recurring.cpp) intersected exact late pin names
from the original 17 routes with all eight subsequent runs. A pin
is counted once per design, regardless of which register launched
the worst path. The extra physical optimization run on the reference
is excluded. Register renaming can change these counts.

| Pin family | All first 17 | All 25 |
|---|---:|---:|
| L2 buffer enable | 109 | 52 |
| Execution operand data | 79 | 34 |
| Atomic reservation address enable | 49 | 30 |
| Registered physical page data | 39 | 37 |
| Memory queue store reset | 26 | 17 |
| All families including those omitted above | 414 | 242 |

### Recommended next measurement

Repeat the strongest reference with one placement change at a time.
Measure the paths from the D-cache to L2 and from memory requests to
the MMU together with the return paths. Across the three new routes
wires contributed 80.5–81.1% of delay on the worst 250 paths. That
justifies checking placement around those interfaces. It does not
show that shrinking the caches or adding a pipeline stage is required.
Compare total negative slack, hold, clock checks, and late endpoints
alongside the single worst path. A placement that improves one group
can make another slower.

## Verification

All three matched main and `e219744f` on the same 50 directed traces,
Sv39 alias test, optimized CoreMark prefixes, short CRC and cycle
checks, L2 traffic and AXI counters used in [the protection trials](guard.md).
The integrated checks took 2m 18s, 2m 14s and 2m 10s respectively.
These are functional comparisons only. They leave the released
hardware score unchanged.

* The L2 consumer proof passed in both prefetch modes and rejected
  eight deliberate faults. A differential run covered 20,622,145 cycles,
  including 98,488 gaps between transfers and 13,758 gaps on the last word.
* All 5,342 operand equivalence points passed. Verilator 5.020 and
  5.044 each passed 9,108,038 execution checks. All 18 formal steps
  passed, including 16 deliberate faults.
* The page-selector proof passed 45 steps, including 41 deliberate
  faults. Both Verilator versions passed 186,987,218 memory checks each.
  The 5.020 Linux rerun took 43 seconds.

## Reproduce the pin measurements

Use [pins.tcl](pins.tcl) in a fresh directory with the 3.750 ns routed
checkpoint. The optional `shifted` and `busy` groups exist only in their
respective trials. The reference was reopened read-only. The same
queries ran after checkpoint creation on each new design.

```sh
vivado -mode batch -source "$tools/pins.tcl" -tclargs "$checkpoint"
for f in probe.*.tsv; do
    sel=${f#probe.}
    awk -v trial="$name" -v group="${sel%.tsv}" -f "$tools/pins.awk" "$f"
done
```

[pins.awk](pins.awk) uses the [same columns as guard.awk](guard.md#how-to-reproduce-the-timing-probes).

## Source and checkpoint identity

Git commit followed by SHA-256 digests of the post-optimization
checkpoint, implementation Tcl and routed checkpoint.

```text
mmu-cache
commit   e219744f7b30f9918623a2ff47deeef68a9264aa
input    3015c2a59f4a534cea03069f841708f5e5d8282ace0e26b69a89507055978bc6
script   192a306c8fb53a15874352b2b10b647725ba963d508ff338fecb135ad6ff634a
route    810d7b2469173584c2941955451389d9f9d32b2e8a244e63507462a285ad405a
pins-l2-arrive
commit   1c94682b7576cf74b6ce2d0040c3dc41516c0b7f
input    8416e23c7fdaf721af60d40973d9bbc084469a1cdddd34ac4e065ae45b476e92
script   37cef2eb009d198469af472e88d6d8de277b67536211ec2af754b0269cbb85f1
route    6b9f107b2825e5a4e25a40a9cdb6422368113158c947d17295a56b707c759bdb
pins-operand
commit   12fe1c4b057cc5cb0b4070e6b0803946877787cd
input    68c15ecaf299e181c0f057cb0f2f4202fd9c03a85f2fa71b4bfbc4c5db057ca1
script   37cef2eb009d198469af472e88d6d8de277b67536211ec2af754b0269cbb85f1
route    16a1dc2dac51bf152327ea529ce0930c17f0a0ccb4c46abf267044025705aa8c
pins-page-busy
commit   3e2ebb4cd77f03bffbe52c7798d37b9ef60b8c13
input    f4c138aec9119cc9ab7b37922fe5873d94e83b01ae3cc55cff6fd3240cf0d020
script   37cef2eb009d198469af472e88d6d8de277b67536211ec2af754b0269cbb85f1
route    fbcf865e79eb1b37688f73e97576ab6e444b8c72ce5f3012470d98ec3a557d54
```
