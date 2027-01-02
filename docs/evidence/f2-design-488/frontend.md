# Fetch, translation and branch recovery

**Keep fast hits. Split correction and refill work.** At 322.265625 MHz (3.103 ns), the best initial trial, `mmu-cache` at `e219744f`, would miss by 892 ps at unchanged clock margins. Its worst path starts at a registered address, `u_pages/pa_q[34]` (`rtl/ooo/slop_ooo_pages.sv`, lines 60–71, 100–108), through the D-cache immediate reply and atomic completion to the head state machine. Routing takes 3.182 of 3.921 ns. Deeper fetch leaves this path intact.

## What the routes show

Release `f79d7c66` and main `d81b2586` share RTL tree `7f517d3e`. Of the 100 tightest 250 MHz core setup paths, all three displaying zero slack involve translation, including two from TLB2 RAM to first-level write enables (`docs/evidence/f2-250mhz-f79d7c66/core-paths.tsv`, data rows 1–3).

Count one failing setup path per endpoint in `route.fail.tsv` for `base2`, `place`, `fanout`, `cache`, `mmu2` and `mmu-cache` at 266⅔ MHz. In `mmu-cache`, 1,784 of 4,002 touch `u_fetch`, `u_icache`, `g_mmu.u_mmu` or `u_pages`. Groups below are disjoint. Times are ps. Logic, routing and skew are separate medians from the **250 worst** combined core paths in `route.core_paths.rpt`. Enable and data pins count separately.

| Start → end | Six-run count range | Combined count | Worst slack | Detailed paths | Logic | Routing | Skew |
|---|---:|---:|---:|---:|---:|---:|---:|
| Within MMU | 18–1,033 | 536 | −240 | 26 | 489 | 3,161 | −201.5 |
| Within fetch | 377–758 | 377 | −233 | 26 | 849 | 2,855 | −9 |
| L2 → I-cache | 494–1,509 | 494 | −243 | 14 | 464 | 3,130 | −107.5 |

All 250 share clock root X3Y8, 47,267 clock loads and 59 ps uncertainty. Changing BUFG phase shifts both edges together (`fpga/cl_slop/design/slop_mmcm.sv`, lines 30–47). Place enable drivers near consumers and recheck hold, currently +10 ps. The soft MMU region and the 33-net fanout test both worsened total setup slack.

## Where to split

1. **Instruction refill.** L2 `valid_q[1]` launches 440 of 494 failures. First evaluate `4371404d`, which registers queue occupancy beside the response logic. If needed, capture valid, beat, word and victim locally before driving I-cache writes. Sustain one beat per cycle, publish the row only with the final write and keep FENCE.I cancellation effective through replay. Budget one extra cycle per miss while retaining consecutive hits (`rtl/core/slop_icache.sv`, lines 183–239, 283–318).

2. **TLB refill.** M1 checks 128 small pages and 32 large mappings alongside cache selection. Preserve that and the registered shared lookup (`rtl/ooo/slop_ooo_mem.sv`, lines 590–642, `rtl/core/slop_mmu.sv`, lines 441–507 and 559–614). Trial `08cb8d76` compares tags and address spaces alongside TLB2 RAM output (`rtl/core/slop_tlb2.sv`, lines 197–214). In the combination, `step_q[2]` launches 534 failures, 527 at enables. All 26 detailed MMU paths share a 66-load net averaging 816 ps. In `next-quick` (`4b7c3ab9`), `space_q[1]` launches 901 failing enables. The worst uses the same 66-load qualifier followed by a 98-load row enable, costing 645 + 1,110 ps of routing. Try decoding the final enable locally per four rows using registered `near.place`. If needed, register the winning translation and invalidation mask before installation. Block stale lookups and cancel pending writes on flush or abort. Preserve older data priority, global overlap invalidation and atomic accessed/dirty updates (`slop_mmu.sv`, lines 337–345, 421–428, 682–735, 812–818, 899–919).

3. **Fetch correction.** F1 predicts from 256 near entries. F2 can correct from 4,096 far entries. D1 checks bytes and split instructions before D2 delivers up to two instructions. One far RAM launches 210 failures, including 114 on the saved partial instruction PC. Another 53 go from `pc_q[5]` through prediction logic to the jump predictor, 48 at checkpoint RAM write enables. Only 17 launch directly from `resolve_o` into fetch or I-cache. First localize `known_far` and the 72-load `meets_one → gives → mark_ram` write enable. If delaying checkpoint writes, forward pending marks on immediate recovery (`rtl/core/slop_jpred.sv`, lines 273–295, 321–387). Stage far correction only on near misses. Carry the slot and wrap bit, suppress stale D1 delivery and restore checkpoints on redirects (`rtl/ooo/slop_ooo_fetch.sv`, lines 724, 911–925, 954–992, 1082–1099, 1147–1153, 1187–1242). Keep oldest-redirect priority, immediate target requests on hits in the 16-entry page table and oldest-only uncached access (`slop_ooo_exec.sv`, lines 216–244, `slop_ooo_fetch.sv`, lines 138–180, 995–1022).

**Walker arbitration.** In `next-stack` (`bec74a39`), `pte_addr_q[16]` launches 110 D-cache failures, 95 at `side_addr_q`. Worst is `side_q[0]/CE` at −349 ps (745 logic, 3,133 routing, −103 skew). Precompute walker eligibility and address selection independently of the 135-load `walk_goes`. Require PMP approval for acceptance and preserve locked writes (`rtl/core/slop_pmp.sv`, lines 181–202, `rtl/ooo/slop_ooo_dcache.sv`, lines 524–548, 649–684).

## Performance checks

In the release’s L2-on `samples.tsv`, take the median event/cycles ratio per workload over nine runs. One fully exposed extra cycle per I-cache miss costs 0.018–0.55%, per committed prediction failure (events 2 + 4) 0.28–1.03%, or per conditional branch 13.57–18.79%. These are sensitivities. Collect event 25 for TLB2 hits. Event 21 counts instruction translation waits (`slop_ooo_core.sv`, lines 710–735). Bare-metal CoreMark runs with translation inactive.

Use `f2-v2-l2` from #569 for screening, then recalibrate the 250 MHz serial-load estimates (`docs/evidence/l1-model-557/calibration.md`). The model omits far targets and wrong-path cache activity and assumes four cycles for TLB2 hits (`tools/core-model/config.cpp`, lines 10–20, `ooo.cpp`, lines 1–4 and 115–126, `model.h`, lines 197–213). The far table improved throughput 6% in a historical Python RTL window (`docs/CORE_MODEL.md`, lines 760–781).

Run `make -C sim ooo_fetch ooo_fetch_small tlb2 mmu-random formal-interfaces formal-walk` plus nested redirects, page splits, SFENCE.VMA and speculative device probes. Compare retirement and trap traces, reroute matched builds, then repeat physical Linux workloads and CoreMark.
