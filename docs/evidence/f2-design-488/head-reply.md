# Why the D-cache reply misses its deadline

In the best of the first six 266⅔ MHz routes, a physical address bit
leaves a register, crosses the D-cache tag comparison and feeds the
controller for the oldest instruction. The destination register needs
the answer at 13.087 ns on Vivado's timing timeline. It arrives at
13.332 ns. That **245 ps miss** includes the clock paths, uncertainty
and setup check. The clock period is 3.750 ns.

An endpoint is a pin with a timing requirement. In this example, it
is the D input of one state register. Many destination registers can
share a single upstream control or address bit. A failing endpoint
records its worst path, so a repair may expose another path to the
same pin.

## Trace through the design

```text
u_pages/pa_q_reg[34]                 physical address, already registered
        |
        v
u_dcache/head_match[7:0]             does this address match a resident way?
        + reply_ways[7:0]            can that way answer this operation now?
        |
        v
now_ready -> head_rsp                immediate reply or a later completed reply
        |
        v
u_head/u_amo and head controls       final response? result already supplied?
        |
        v
u_head/FSM_onehot_state_q_reg[8]/D  next state of the oldest operation
```

The physical route has 12 logic levels. Wiring takes 3.182 ns of the
3.921 ns data delay (81.2%). The first three routed links alone take
0.872, 0.325 and 0.626 ns. Clock skew is −41 ps and uncertainty is 59 ps.
Bit 8 is a synthesized one-hot state bit. Its number can change on the
next build. It cannot be decoded as a source-level enum index.

Follow the signal on the `mmu-cache` trial using the
[combined RTL inputs](https://github.com/bubblebabyboi/slopcore/blob/b5dd4851/docs/evidence/f2-266mhz-486/README.md).
The common paths are in `rtl/ooo/slop_ooo_pages.sv` (60–108),
`slop_ooo_core.sv` (head and D-cache wiring), `slop_ooo_dcache.sv`
(594–632 and 695–702 in `42758161`), `rtl/core/slop_amo.sv` (38–47)
and `rtl/ooo/slop_ooo_head.sv` (592–605, 697–714 and 840–850).
The response serves serialized memory operations including atomics.
An atomic read that still needs a write is not the final reply.
An ordinary speculative load follows a different path.

## Two alternatives to test in order

1. **Keep same-cycle replies.** Predecode the head operation and the
   candidate ways that can answer before the physical tag arrives. The
   current RTL already separates `reply_ways` from `head_match`. Test
   physical copies of the registered address close to small groups of
   tags, compare and qualify within each group, then combine the local
   answers. Precompute the head's next action for the reply and no-reply
   cases in parallel. Keep the exact address check, valid tag, correct
   pre-read way, slot availability, store freshness, reservation, fault
   priority and PMP enforcement. No speculative store or wakeup may
   escape on an unconfirmed match. Removing opcode gating by itself
   missed by 482 ps on this same family of paths.
2. **Separate acceptance from completion on this port only.** If the
   first change still leaves the controller behind a full tag comparison,
   register the accepted reply and its data together beside the cache.
   Record ownership, operation phase and result eligibility. Stop issuing
   that request as soon as it is accepted. Consume exactly one response
   on the next cycle. Retain store ordering and the AMO lock across
   both halves. Align the predicted writeback slot or cancel it for this
   class. Keep the ordinary load hit at three cycles. The actual cost
   depends on serialized operations, their phases and hidden stalls.
   A fourth cycle on all loads would price the wrong design.

Check LR/SC success and failure, both halves of a read-modify-write,
a coincident older store, page faults, PMP denials, pipeline flush,
interrupt, FENCE.I, uncached I/O, delayed replies and reset. Assert
one accepted operation per phase, at most one result, no early wakeup,
and no duplicated stores. Compare both directions of the cache-to-head
interface in the next complete route.

## How much would fixing this one path buy?

In `mmu-cache` only **184 of 4,002** failing destinations miss by at
least 200 ps. Those 184 share 38 launch pins. The full set uses 141.
The ten most frequent launch pins account for 2,470 endpoints. This is
a count of shared starts. The number of fixes needed remains unknown.

| Miss in this route | Endpoints |
|---|---:|
| At least 200 ps | 184 |
| 150 to less than 200 ps | 571 |
| 100 to less than 150 ps | 807 |
| 50 to less than 100 ps | 1,076 |
| Less than 50 ps | 1,364 |

Among the 184 worst destinations, 26 run from L1D to L2, 23 lie within
fetch, 19 lie within the MMU and 12 lie within integer execution.
Even if the single longest path disappeared, the two next paths
already miss by 243 ps. An independent critical path starts at an L2
tag RAM and another starts at a queue-valid bit bound for the I-cache.
