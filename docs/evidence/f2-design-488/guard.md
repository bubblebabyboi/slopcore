# Can the page walker and physical protection meet 3.750 ns?

**No build met 266⅔ MHz.** The best new route missed setup by 258 ps
with 5,179 late endpoints. At the same step the reference missed by
245 ps with 4,002 late endpoints. All five designs routed with zero
routing errors, hold failures and pulse-width failures. The five builds
took 98 minutes 6 seconds together, including supplemental measurements
and shutdown. No new AFI was made.

Keep the previous reference. Its [extra post-route passes](focus.md#post-route-optimization-on-the-unchanged-reference)
narrowed the worst miss to 189 ps. None of these five qualified for
that additional experiment.

## Controlled trials

Start with [the two earlier designs](focus.md). Each trial uses the
same Vivado 2025.2 implementation passes, fixed 3.750 ns core clock,
AWS F2 Shell, HBM recipe H0, two lanes, scalar execution and Sv39.
The 64 KiB instruction cache and 128 KiB data cache use block RAM.
The 4 MiB L2 uses UltraRAM for data. No new pipeline stage, relaxed
exception or change in the CPU model's latency parameters.

| Label | RTL | Change |
|---|---|---|
| mmu-cache | `e219744f` | Best previous route before extra physical optimization |
| focus-tlb | `19b33c09` | Group first-level TLB entry enables in sets of four |
| guard-solo | `c2db4456` | Restructure physical memory protection (PMP) on mmu-cache |
| guard-pmp | `b32c9a94` | Same PMP edit on focus-tlb |
| guard-walk | `9a77f5e3` | Run PTE format and access tests together and qualify TLB rows locally on focus-tlb |
| guard-stack | `f247a73f` | Combine guard-pmp and guard-walk |
| guard-side | `f23e989d` | Work out data-cache port priority in parallel with PMP on focus-tlb |

The PMP trial preloads the potential request while idle. Only a miss
can start a check. Cancellation can change invalid payloads, which
must be overwritten before use. This trade may increase switching
activity. Power was not measured. The side-port trial preserves locked
walker updates, older memory operations and load-port contention.

## Whole-design timing

Slack is in ps at each milestone. TNS is total negative setup slack in ns
after routing. Late counts the final setup failures. Hold gives the final
worst hold slack in ps. All rows include the F2 Shell.

| Trial | Placement | Fanout | Physical | Route | TNS | Late | Hold |
|---|---:|---:|---:|---:|---:|---:|---:|
| mmu-cache | -1380 | -790 | -424 | -245 | -349.698 | 4002 | 10 |
| focus-tlb | -1582 | -887 | -454 | -336 | -815.266 | 5828 | 8 |
| guard-pmp | -1433 | -767 | -380 | -258 | -486.390 | 5179 | 3 |
| guard-walk | -832 | -721 | -426 | -371 | -702.945 | 5995 | 10 |
| guard-solo | -852 | -782 | -520 | -551 | -2418.675 | 9697 | 4 |
| guard-side | -902 | -819 | -419 | -363 | -742.735 | 5722 | 8 |
| guard-stack | -1133 | -866 | -512 | -486 | -1889.187 | 9595 | 10 |

### Worst routed paths

The delay split, logic depth and maximum data net fanout come from the
worst of 250 distinct core destinations per implementation. The last
column is the share of aggregate data delay in wires across the 250.

| Trial | From | To | Logic ps | Wire ps | Levels | Fanout | Wire share |
|---|---|---|---:|---:|---:|---:|---:|
| mmu-cache | `u_pages` | `u_head` | 739 | 3182 | 12 | 25 | 80.8% |
| focus-tlb | `u_csr` | `u_csr` | 966 | 2788 | 9 | 76 | 81.2% |
| guard-pmp | `u_dcache` | `g_l2.u_l2` | 513 | 3362 | 7 | 157 | 80.1% |
| guard-walk | `u_mem` | `g_mmu.u_mmu` | 743 | 3172 | 9 | 66 | 78.8% |
| guard-solo | `u_fpu` | `u_exec` | 729 | 3225 | 9 | 3 | 84.5% |
| guard-side | `g_l2.u_l2` | `g_l2.u_l2` | 128 | 3791 | 1 | 10 | 81.8% |
| guard-stack | `u_dcache` | `g_l2.u_l2` | 792 | 3178 | 10 | 24 | 81.5% |

### Routed resources

Each pair is LUTs / flip-flops. The top includes the Shell. The customer
logic includes the processor core, caches and peripherals. Rows are nested.
The memory columns show RAMB36 / RAMB18 / UltraRAM counts.

| Trial | Top | Customer logic | Core | Top memory | Core memory | DSPs top / core |
|---|---:|---:|---:|---:|---:|---:|
| mmu-cache | 114557 / 126192 | 111625 / 115911 | 52621 / 27304 | 187 / 19 / 128 | 63 / 16 / 0 | 24 / 21 |
| focus-tlb | 114675 / 126142 | 111743 / 115861 | 52704 / 27373 | 187 / 19 / 128 | 63 / 16 / 0 | 24 / 21 |
| guard-pmp | 114664 / 126097 | 111732 / 115816 | 52527 / 27345 | 187 / 19 / 128 | 63 / 16 / 0 | 24 / 21 |
| guard-walk | 114349 / 126183 | 111417 / 115902 | 52268 / 27439 | 187 / 19 / 128 | 63 / 16 / 0 | 24 / 21 |
| guard-solo | 114669 / 126365 | 111737 / 116084 | 52484 / 27552 | 187 / 19 / 128 | 63 / 16 / 0 | 24 / 21 |
| guard-side | 114835 / 126201 | 111903 / 115920 | 52781 / 27513 | 187 / 19 / 128 | 63 / 16 / 0 | 24 / 21 |
| guard-stack | 114681 / 126110 | 111749 / 115829 | 52473 / 27419 | 187 / 19 / 128 | 63 / 16 / 0 | 24 / 21 |


## What changed in the paths we targeted?

Each cell gives worst slack in ps / number of late destination pins.
Privilege starts at the privilege register and ends inside PMP.
All PMP permits any core launch. TLB2 and walker start at the second
translation table and the D-cache walker reply respectively. Both end at
first-level TLB entry enables. All TLB counts any launch to those same
3,104 enable pins. Address measures the page-table address into data-cache
side-port registers. Columns overlap.

| Trial | Privilege | All PMP | TLB2 | Walker | All TLB | Address |
|---|---:|---:|---:|---:|---:|---:|
| mmu-cache | 59 / 0 | -181 / 74 | -240 / 560 | -89 / 41 | -240 / 571 | -217 / 50 |
| focus-tlb | -336 / 509 | -336 / 821 | 1 / 0 | 15 / 0 | -288 / 397 | -316 / 74 |
| guard-pmp | -251 / 180 | -251 / 214 | -74 / 24 | -255 / 1202 | -255 / 1202 | -248 / 69 |
| guard-walk | -142 / 44 | -350 / 372 | -132 / 186 | -39 / 9 | -256 / 951 | -335 / 63 |
| guard-solo | -327 / 300 | -535 / 420 | -503 / 269 | -499 / 254 | -550 / 443 | -484 / 110 |
| guard-side | -212 / 388 | -341 / 719 | 35 / 0 | -250 / 268 | -340 / 556 | -303 / 44 |
| guard-stack | -258 / 4 | -446 / 192 | -245 / 966 | -203 / 52 | -478 / 2626 | -425 / 82 |

* **PMP on grouped TLB.** Late privilege paths fell from 509 to
  180, and total late PMP pins from 821 to 214. But 1,202 TLB
  enables were now late from the walker. The worst design path
  was from D-cache side state bit 2 to L2 buffer bit 104. Its
  3.362 ns of wire delay represents 87% of its 3.875 ns data delay.
* **PMP on the stronger ungrouped reference.** The same change grew
  the late PMP count from 74 to 420. The worst path started in the
  floating-point unit and ended at execution operand bit 45. That
  placement gives no reason to change the shipping protection logic.
* **Page walker.** The worst path started in the memory queue's
  pending request valid bit and ended in registered physical address
  bit 26. The memory unit still selects the virtual page before the
  MMU can use it. With both the walker and PMP changes, the worst
  path instead ran from the D-cache to L2 controller state. The
  combined trial had 2,626 late TLB enables from the head instruction.
* **Data-cache side port.** The late address pins fell from 74 to 44
  relative to focus-tlb. Three paths tied at −363 ps at report precision.
  They went from head to operand, fetch to decode and between registers
  inside L2. The detailed table shows one of those paths.

A single run per design cannot separate the effect of the logic from
placement variation. These runs reject the specific builds for release.
The [recurring pin analysis](recurring.md) explains the next three
independent trials.

## Functional checks

* Each trial matched the original main RTL, the mmu-cache reference
  and the grouped TLB design on 36 traces from 18 directed programs.
  The two memory schedules use seeds 486 and 159, latency ranges 3–38
  and 9–67 cycles, gaps 2 and 4, and ready percentages 70 and 48.
  Another 14 directed traces matched main and mmu-cache. These checks
  cover PMP, address-space changes, preemption, cancellation, dirty
  bits, superpages and TLB replacement. The full-system harness and
  directed checks took 4m 36s to 6m 03s per trial. Each additional
  group of 36 took 39s to 82s.
* The Sv39 alias test and the first 1,200,000 cycles of each optimized
  CoreMark binary matched main and mmu-cache in signatures and bus
  counters. Short five-iteration runs matched both CRCs and cycle
  counts (829,785 performance, 833,849 validation). These are regression
  checks. The released F2 score is still **6.268471 CoreMark/MHz at
  250 MHz**. Only a full hardware run can update that number.
* With the harness from [#571](https://github.com/bubblebabyboi/slopcore/pull/571)
  overlaid on each trial, `make -C sim formal-walk` passed 15
  configurations in 5m 05s. Each trial exercised the scalar and vector
  32 KiB cases and the deployed 256-set, eight-way scalar 128 KiB case.
  The harness checks geometry, control, permissions and fill feasibility
  under induction. It abstracts RAM data and unrelated state.
* The combined PMP and walker change passed Verilator 5.020 lint,
  three MMU tests, 7,895,450 TLB2 checks and 2,179,571 FPGA CSR checks
  in 21m 59s. The processor model approximates translation and does
  not model individual physical protection slots. RTL checks cover
  arbitration and access control directly.

## How to reproduce the timing probes

Run [guard.tcl](guard.tcl) with Vivado 2025.2 in a separate directory
for each routed checkpoint. The two earlier checkpoints were reopened
without changing placement or routing. The five new runs used the same
measurements after writing each checkpoint. A failed or empty selection
requires review. The regular budget query only includes slacks below
648 ps. It reproduces the complete negative endpoint set and leaves
enough data for fixed-delay sensitivity at 300 and 322.265625 MHz.

```sh
vivado -mode batch -source "$tools/guard.tcl" -tclargs "$checkpoint"
for f in probe.*.tsv; do
    sel=${f#probe.}
    awk -v trial="$name" -v group="${sel%.tsv}" -f "$tools/guard.awk" "$f"
done
```

[guard.awk](guard.awk) returns trial, selection, sampled pins, worst
slack in ps, late pins, summed negative slack in ps, counts under 417
and 647 ps, and then the worst path's logic depth, source and endpoint.
Per-pin slack is rounded. The design totals use Vivado's timing summary.
The scripts stop on duplicate destinations or a path limit.

Vivado named entries `g_entry[N].tlb_q_reg` on the two walker variants.
For guard-walk and guard-stack use this selector adjustment before
opening the routed checkpoint. The reruns preserved every slack and
endpoint in the budget query.

```sh
sed 's|/tlb_q_reg\*|/g_entry*.tlb_q_reg*|g' "$tools/guard.tcl" >entries.tcl
```

## Source and checkpoint identity

Git commit followed by SHA-256 digests of the post-optimization
checkpoint, implementation Tcl and routed checkpoint.

```text
mmu-cache
commit   e219744f7b30f9918623a2ff47deeef68a9264aa
input    3015c2a59f4a534cea03069f841708f5e5d8282ace0e26b69a89507055978bc6
script   192a306c8fb53a15874352b2b10b647725ba963d508ff338fecb135ad6ff634a
route    810d7b2469173584c2941955451389d9f9d32b2e8a244e63507462a285ad405a
focus-tlb
commit   19b33c093692e13c83142e2c305994d0af7e21c5
input    39e022c7fa85a5a473bcb9d3028f02a3b93d550732fbf3193e70d4c3496fa03c
script   53c5c4cac9fa869a202cb4136a16cc9f2a5a6afedb9a17e8ca0d02441bb271d9
route    e75956ffb40944738061ba25a9378117c2bd8a0f71fad3d24f770674092683f3
guard-pmp
commit   b32c9a94cca3c65f90f1a15de1acbded0da473df
input    223cd370e9525badf096b275aa3815495ca7b3220af739be66b7fa38af44b775
script   d28efc2318bfbe985273abed1f23dc0ccb1bdff2bdb2277aa370d01b3fe16083
route    d9d3dcc2f7daa5439e1ff94b46d5f7496f977ddd0ce467a1b7f7f5dda2b9e009
guard-walk
commit   9a77f5e3545afbc2ca9bcf4efd5783c9cdf2aa92
input    6b236f1b16b3f569d14f323a95f37137a5abfa6b9b8ff52c3d877866e6b15c27
script   d28efc2318bfbe985273abed1f23dc0ccb1bdff2bdb2277aa370d01b3fe16083
route    1f349b1b2dcdf96142cc2369f4660877d782d69fc5e49b4b90687faa3761c18b
guard-solo
commit   c2db445676678c2a4f18f2b954dd802ccb8ed37a
input    5932b47b5ac6461879cd01d27ffd7a4ccdbb3f16f357219e80e2c59d9fc6e0d5
script   d28efc2318bfbe985273abed1f23dc0ccb1bdff2bdb2277aa370d01b3fe16083
route    d10634d2119279061a3e1bf2ac9bb617bb184a41f2abb97aff6fa4d81322a6f2
guard-side
commit   f23e989dc5f7f2519d1b39ed2578b1f8209c2f61
input    7effa1f3ed994a809860fd1cc721f44b9acb41e5f6bea04abe3ae4d14fc66524
script   d28efc2318bfbe985273abed1f23dc0ccb1bdff2bdb2277aa370d01b3fe16083
route    681d09dd71dabf18fe1625667da26908cfe59093dadb972d558ba07c36e2e75e
guard-stack
commit   f247a73f62ea2dfcb172283b67fa5b8987b7d9d4
input    e74aa262ed446c3776b283bd8deddb5f6312e38c43055005e80e2d51180bbeb2
script   d28efc2318bfbe985273abed1f23dc0ccb1bdff2bdb2277aa370d01b3fe16083
route    a1ac04a4673b4236ce029f8825b58a2a65f707f8c345fff7234eec146f9b8419
```
