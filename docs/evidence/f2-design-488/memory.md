# Memory system from L1 to DDR

**Keep the current hit paths and capacities for the next trials.** The 250 MHz release `f79d7c66` and `d81b2586` have identical `rtl/` trees. With Sv39 enabled, L1I uses 16 RAMB36s for 64 KiB and L1D uses 32 for 128 KiB. The 4 MiB L2 uses 128 UltraRAMs for data. In the released `docs/evidence/f2-250mhz-f79d7c66/core-paths.tsv`, 12 of the 100 tightest setup paths already ran from the AXI bridge or L2 to L1D refill registers. They had 2–13 ps slack and spent 3.219–3.492 ns on routing alone.

## What fails at 3.750 ns

Each cell counts failed setup endpoints in one full Shell route. For each trial, use fields 2 and 3 of `route.fail.tsv` as launch and capture pins, matching `g_l2.u_l2/`, `/u_bridge/`, `/u_icache/` and `/u_dcache/`. The tag column counts the subset inside `.u_tag/`. The last column matches L2 `u_data/*uram_*` to `lbuf_q_reg`. Counts span all failures. Individual delays come from `route.core_paths.rpt`.

| Trial | L2 → I | Of those, tags | D → L2 or bridge | L2 or bridge → D | UltraRAM → line buffer |
|---|---:|---:|---:|---:|---:|
| base2 | 1,103 | 938 | 678 | 510 | 108 |
| mmu2 | 1,406 | 989 | 1,079 | 478 | 17 |
| cache | 641 | 549 | 1,004 | 39 | 25 |
| mmu-cache | 494 | 316 | 404 | 0 | 0 |
| place | 1,509 | 956 | 996 | 138 | 6 |
| fanout | 1,368 | 793 | 837 | 197 | 39 |
| next-head | 4 | 0 | 658 | 21 | 34 |
| next-quick | 1172 | 868 | 941 | 15 | 21 |
| next-l2 | 80 | 32 | 686 | 9 | 1 |
| next-stack | 267 | 0 | 693 | 66 | 22 |
| bus-fabric | 217 | 0 | 476 | 69 | 28 |
| bus-return | 9 | 0 | 735 | 20 | 21 |
| bus-joined | 0 | 0 | 805 | 109 | 14 |

**First shorten the I-cache refill controls.** In `mmu-cache`, L2 combines four slot-valid bits into `pending`. Reply qualification crosses the fabric and owner queue before enabling the victim way (`rtl/fpga/slop_l2cache.sv:227,342–366`, `rtl/soc/slop_soc_fabric.sv:64–78` at `d81b2586`). The worst such path from `valid_q[1]` to way 6's BRAM enable missed by 243 ps. Routing consumed 3.007 of 3.438 ns. At 322.265625 MHz the period falls another 647 ps. Holding delays and skew fixed, this path needs about 890 ps of improvement.

The occupancy flag in `4371404d` left only nine late L2-to-I-cache paths and no late tag path in `bus-return`. The separate `next-head` trial left only four without touching the L2. Repeat placements before assigning causality. If the tag problem returns, test early writes independently. In `rtl/core/slop_icache.sv:206–241,276–318`, write the latched victim tag in `S_FILL_REQ` while clearing its validity. Repeated writes during request stalls are identical. This blocking cache cannot use the tag before replay. Publish validity only after the final valid beat, with invalidation taking priority. Keep data writes qualified by valid beats. This targets 316 tag endpoints. The other 178 comprise 89 data-array endpoints, 87 row registers and two uncached data bits. Try a registered one-hot victim mask with a local enable beside each bank. Compare several placements at fixed RTL.

**Then shorten the outbound path.** D-cache `line_q[1]` launched 272 failures into L2 and 92 into the bridge. Of the 272, 268 hit line-buffer clock enables. The −232 ps path to bit 273 traversed three carry elements and spent 3.449 of 4.010 ns routing. The simpler RAM address decode in `7e8d5c14` left 476 late paths from the D-cache to L2 or the bridge, up from 404. In `rtl/fpga/slop_l2cache.sv:429–446,489,580–595`, try writing each accepted continuation beat directly into lane `8 − wleft_q`, replacing the 512-bit shift on ingress. Preserve the first-word broadcast and outgoing shifts. This trades per-lane decode for shorter enable distribution. A [word-order model](lane_order.cpp) matched all 11,440 placements of seven valid beats in 16 cycles after the broadcast. RTL and timing still need testing. The single-word read mux split in `a5c460b9` improved post-physical-optimization slack by 179 ps but lost 112 ps after routing relative to `mmu-cache`. The worst UltraRAM-to-buffer path missed by 580 ps in `base2` and disappeared from the failure list in `mmu-cache`.

## Where an extra cycle would hurt least

Protect one doubleword per cycle on I hits and the X/M1/M2 load path, including page-hint retries and newest-word forwarding (`rtl/ooo/slop_ooo_dcache.sv:6–45`, trial `42758161`). An uncontended L2 hit returns its first word after eight cycles (`5 + DATA_LAT`). If the return still fails, register the I refill beat, valid and destination together after owner selection. Sustain one beat per cycle through the last word, delaying replay by one cycle. A simple estimate using release GCC counters gives 5.415 I misses per thousand instructions × 1.014 IPC ÷ 1,000 ≈ 0.55% more cycles for one exposed cycle per miss. Measure overlap, redirects and queue contention before accepting that estimate.

## Correctness and release gates

The arbiter holds stalled grants and orders up to four outstanding line reads. L2 overlaps clean misses to different sets. Test simultaneous push and final pop, older misses blocking hits, dirty victims, joined stores, killed refills, device serialization and L2 bypass. Verify that `FENCE.I` cleans L1D before invalidating L1I. Require L2 flush completion **and** bridge idle before host memory access. The bridge packs eight words per 512-bit transfer and waits for conflicting writes to retire. Preserve the 250 MHz Shell clock crossing to DDR4 and the HBM register slices (`rtl/core/slop_bus_arb.sv:59–98`, `rtl/fpga/slop_mbus_axi4.sv:6–55`, `fpga/cl_slop/design/cl_slop.sv:9–35`). Fixed external delays cost 28.9% more core cycles at 322.265625 MHz than at 250 MHz. Track queue occupancy and stalled cycles alongside clock speed.

Run formal checks and `make -C sim icache ooo_dcache_128_compact l2cache axibridge`, including AXI stalls and delayed write responses. Require cycle and CRC matches for latency-preserving trials. Reopen the routed checkpoint and require clean setup, hold, pulse width and bus skew. On F2 verify Linux boot, 25,000-iteration profile-guided `-O3` CoreMark and GCC, Python, gzip and SSH medians.

Only downsize if repeated routes implicate array placement and end-to-end performance improves. Hold `DATA_LAT=3` across 4/2/1 MiB L2 comparisons first. In the release `workload-comparison.tsv`, gzip data misses fell from 25.02 to 3.30 per thousand instructions and median time fell 27.7% between the 32 and 128 KiB L1D images with L2 enabled. CoreMark/MHz moved only 0.003%. Other changes between images limit attribution.

Build and run the ordering check from this directory.

```sh
c++ -std=c++17 -Wall -Wextra -Werror lane_order.cpp -o /tmp/check-lanes && /tmp/check-lanes
```
