# Out-of-order back end

**Preserve one-cycle dependent ALUs and three-cycle load hits.** Shorten forwarding, comparison and conditional-zero paths first. If a register is necessary, try the serialized memory response before slowing every dependent integer instruction.

## Routed evidence

The released `f79d7c66` met 4.000 ns with 0.000 ns setup and hold slack reported on `raw_clk` (155,833 endpoints, zero failures). Its worst setup path ran from TLB2 to TLB (`fixed_timing.rpt:2330–2350`). Individual back-end margins are unknown. `d81b2586` adds clock profiles with unchanged `rtl/`. The `base2` trial at `8bc5d2b6` used the same RTL and FPGA sources as `d81b2586`. `mmu-cache` (`e219744f`) changed TLB2 and D-cache. `next-quick` (`4b7c3ab9`) simplified quick replies. `next-stack` (`bec74a39`) also predecoded fences and split L2 word selection.

Each cell gives **failing endpoints / worst setup slack in ps** at 3.750 ns. Counts use full `route.fail.tsv` files, one worst path per endpoint. Totals match `route.timing.rpt`. The 250 sampled paths in `route.core_paths.rpt` supply delay breakdowns only.

| Start → destination | base2 | mmu-cache | next-quick | next-stack |
|---|---:|---:|---:|---:|
| All core clock endpoints | 10,496/−582 | 4,002/−245 | 8,453/−482 | 5,458/−349 |
| `u_pages` → head | 205/−544 | 45/−245 | 197/−482 | 156/−308 |
| Head → D-cache | 256/−576 | 207/−224 | 89/−474 | 96/−329 |
| Store queue → operand registers | 258/−577 | 133/−213 | 104/−439 | 5/−254 |
| Operand → operand registers | 4/−408 | 98/−235 | 60/−467 | 44/−291 |
| Head → CSR read registers | 110/−562 | 91/−225 | 128/−458 | 59/−249 |
| Head → operand registers | 126/−567 | 104/−221 | 61/−447 | 33/−300 |
| Memory or D-cache → IQ `won_q` | 12/−566 | 12/−209 | 12/−464 | 12/−323 |
| Execute → registered resolution | 1/−541 | 1/−68 | 1/−59 | 1/−282 |

Across the eight routes through `next-stack`, including `mmu2`, `cache`, `place` and `fanout`, every route missed setup into registered branch resolution (59–541 ps). At 322.265625 MHz the period shrinks another 647 ps to 3.103 ns. With unchanged delays and skew, the −235 ps operand loop needs 882 ps back. Report paths through +647 ps slack, grouped by endpoint, to find emerging limits.

## Issue, operands and feedback

References use `rtl/ooo/slop_ooo_*.sv` at `d81b2586`. Rename feeds two six-entry ALU queues. Q records producer slots, S picks the oldest ready entry per queue, G reads operands, X executes and bypasses. Selection speculatively clears dependencies. Loads predict availability in X. If M2 cannot deliver, G suppresses the dependent operation's destination and validity and its queue retains it for retry. Keep `came`, `try_q`, `won_q`, store data and flush aligned (`pkg:15–22`, `iq:61–83,179–215`, `exec:155–185`, `mem:714–742`).

Rename-to-IQ failures fell from 372 to 24 between `base2` and `mmu-cache` despite identical scheduler RTL. Try registering queue select beside the micro-op to localize write enables (`rename:383–405`, `iq:89–98,239–242`).

* **Prepare store data earlier.** In `mmu-cache`, the store index through byte replication and load selection to G costs 2.746 ns routing and 0.886 ns logic. Carry two width bits from decode through the independent store-data queue. Replicate bytes on write, accepting extra write-side logic. Data may precede the address. Preserve youngest-overlap selection, full byte coverage, page equality and atomic exclusion (`mem:275–278,308–351,714–721`, `sq:75–90,124–151,217–231`).
* **Localize ALU results.** The two ALU banks and the load bank each supply six distributed-RAM reads. FP has three. The final mux also takes both ALUs and M2 directly. In `mmu-cache`, lane 1 crosses conditional-zero detection, result merge and bypass in nine levels, with 3.166 ns routing and 0.751 ns logic. Its first data net drives 161 sinks. Try local operand copies and a grouped zero reduction. Check replicated RAM writes too (−233 ps). Synchronous BRAM changes G latency (`regfile:18–22`, `exec:102–154`, `alu:63–99`).
* **Capture head source tags when scheduling the read.** Currently `take_q` drives a source mux, FP RAM and operand selection in G. Preserve `reads_second`, the partial atomic operand mask and cancellation on flush (`head:321–335,440–441`).

## Redirects, completion and precise state

Lane 0 computes the JALR target and checks the prediction in parallel. Only an older misprediction may supersede a known redirect. In `next-stack`, scale control crosses nine CARRY8s through `less_o` to operand 4 (−343 ps). Try a dedicated signed/unsigned comparator for branches and min/max, trading LUTs for a shorter path around scaled addition without delaying recovery (`alu:18–30,94–99`, `branch:28–38`, `exec:186–245`).

Slow units and the head reserve the shared load result port four cycles ahead. The operand-to-FPU DSP input misses by 238 ps on `mmu-cache`. Moving FP unpack requires checking booking, flags and completion together (`slow:10–24`, `head:718–740`, `rtl/core/slop_fpu.sv:349–363`). The 32-entry ROB merges five reports and commits up to two in order, with at most one branch and one FP write. Registered flush misses by 107 ps into CSR controls (`core:658–661`, `rob:143–160,193–247`).

**The head already reads CSR addresses ahead.** `b82d2660` introduced `head_csr_q` with enqueue forwarding. The 91 remaining `mmu-cache` CSR read failures start at one-hot FSM bits 5 (48) and 11 (43). On `next-stack`, all 59 start at bit 8. Follow the logic across builds, since state encoding can change. Try predecoding the `at_first` address select beside the FSM. Preserve reset, flush, illegal-access and post-write interrupt timing (`head:468–490,886–896`, `core:233–252`).

The worst `mmu-cache` path crosses `pa_q[34]`, cache `now_ready` and head response logic in 12 levels with 3.182 ns routing. The same path family still fails on `next-stack`. A registered reply must capture acceptance, data and fault consistently and prevent request replay. Preserve stop/drain rules, failed SC suppression, AMO ordering and deferred trap effects at flush (`dcache:692–699`, `head:309–317,568–595,685–716,783–789,840–849,876–904`).

Run `make -C sim ooo_chain ooo_sq_8 ooo_mem_early ooo_rob_32 formal formal-interfaces`. Stress lost wakeups, overlapping stores, ROB wrap, redirects, IRQ/fault races and FENCE.I. Require identical cycle traces for latency-neutral edits. For intentional latency changes compare architectural retirement, trap state, CoreMark/MHz and application time.
