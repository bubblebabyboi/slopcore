# Checking the next timing candidates

All seven variants below start with the [MMU and refill trial](README.md).
Each is a separate synthesis input. Their RTL tree prefixes are Git tree
IDs, which make it possible to check the source after merging branches.

| Trial | Additional change | Component commit | RTL tree |
|---|---|---|---|
| next-head | Reuse the decoded FENCE opcode for FENCE.I | `ec1d9ae3` | `fee6dbaa9` |
| next-quick | Remove redundant opcode gating from the quick D-cache response | `892c1650` | `06cae4eff` |
| next-l2 | Split the single-beat L2 word selection across the existing read edge | `a5c460b9` | `5d09d153f` |
| next-stack | All three changes above | Combined | `261e94249` |
| bus-fabric | Decode the RAM address range with a reduction at the default base | `7e8d5c14` | `ba8743491` |
| bus-return | Track nonempty L2 reply slots in one register and simplify response selection | `4371404d` | `05c6b89d2` |
| bus-joined | Both bus changes above | Combined | `b998f8884` |

The bus experiments target two groups of paths in the initial 3.750 ns
MMU and refill route. One D-cache state bit fed 272 failed paths into L2 and 92 into the AXI bridge.
Another 440 failed paths ran from one L2 slot-valid bit into the I-cache.
Both changes leave RAM capacities and the load-hit latency unchanged.

## Tests before implementation

Every candidate matched the original RTL and the MMU and refill build in
all 14 directed traces below. Each also matched the short CoreMark cycles
and CRCs in the [first round](README.md) and the two 1.2-million-cycle
release binary traces. The Sv39 alias probe passed at cycle 24,190, with
201 L2 hits and 119 misses. L2 and AXI event counts agreed in each run.
The FPGA harness used Verilator 5.044, a 4 ns timer, and a 38-cycle AXI
delay without gaps or backpressure. These checks cannot predict post-route
slack or a new board score.

The control paths need additional tests since those FPGA harness runs
recorded no L2 write-backs. The L2 return change passed 22 formal checks.
Comparing the two standalone controllers over 14,395,100 cycles exercised
463,494 stalled cycles and 1,245,128 write beats. The RAM decode change
passed all 558 equivalence checks for each of five RAM bases, including
the generic fallback.

## Directed core traces

| Program | Cycles | SHA-256 |
|---|---:|---|
| amo_window_directed | 70802 | 067ed000c23095e727b966b290197aaa7c6f65c236ef17f173e58afb6151e89f |
| csr_window_directed | 40713 | fb5029f67076c5080d52f150200b5979939467857140a6fa6ded7d83054833e0 |
| dcache_index_directed | 13742 | 97c1c5a8cf4eaa0c2562de8961f9c870cb0ec78e044ddf9d41e5a319f91c55ee |
| irq_exc_race_directed | 1313 | 07da14c559d413d8788299118260e13dfe7a19fee01fe44e1d530a6bd3539f2c |
| ptw_ad_store_race_directed | 31379 | 8d09cc708f2d674211daa18ade2dd1f1f91deeb90f98416814e7792303857298 |
| ptw_lock_fencei_directed | 32243 | 61b5aa08695b32563379147ca84bbcc66c4065da8174e9ae6256eaffb2b5b438 |
| ptw_preempt_trapdrop_directed | 272152 | 9756e43fd90bdb776ab4eaf40ee8730ffeb0541b5ffa60acf32f249a68540a96 |
| smc_fencei_directed | 10457 | 94cfe663bc3369efa68622b78a519b02a7720eeb5c89189adeee80ebabff02fb |
| tlb2_directed | 108834 | a471257252b9d71ca3d0aba83c1bf2916e756652abeda23fd7ca9165c5f985c9 |
| trap_illegal | 67 | 2cff9d3b5be1559215d27727cbe5344a88a76ce404a600b5b4bf6ccf7b1faa43 |
| trap_pa_fetch | 76 | dcb40121d1be0779b1aa1be119fa9d00f868c50232fae98f4972c79ee67bb860 |
| trap_pa_load | 81 | 6593de13df18328681c2143d761ceecdaeb7b3b8b74b27a8e027e703a445efea |
| vm_ctx_switch_directed | 23761 | 64262a02d4da2ba66d8bec87e29b76e43a95577419ea5f3e79c0d374ba2f4db7 |
| vm_sfence_cache_directed | 8685 | 4fa171ed6addd9b6e908575d84df5cf7d4bd4c73e1e89ec9f10de39533a4cfe9 |
