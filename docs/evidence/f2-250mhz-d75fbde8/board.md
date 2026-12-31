# F2 register test after #539

**This image failed on the board.** The [routed timing report](timing.md) covers the 4.000 ns clock constraint. Software could read the design ID and the cycle counter, but could not write the scratch register. Testing stopped before boot. There is no measured clock, Linux result or CoreMark score for this image.

## Controlled comparison on December 31, 2026 UTC

We loaded the released image, the candidate and the released image again in slot 0 on a single F2 host during one host boot. We verified the loaded image and Shell version each time, held the processor in reset and verified a clear slot between loads. All three runs used the same probe executable linked to the same AWS FPGA SDK 2.3.5 static library. The SDK reported successful writes. A read of the design ID on the same BAR followed each write.

| Load | Image | Expected nonzero values observed | Zero samples after clearing |
|---|---|---:|---:|
| 1 | [Released 690a525e](../f2-250mhz-release-2026-12-30/README.md) | 12/12 | 12/12 |
| 2 | Candidate d75fbde8 | 0/12 | 12/12 |
| 3 | Released 690a525e | 12/12 | 12/12 |

We wrote `0x250000a5`, `0x00000009` and `0xfffffff6` separately to scratch at BAR0 offset `0x03c`. We also wrote `0x80000000` to host flags at `0x038`. After each write we read both registers immediately, then again after waits of 1 ms and 100 ms. We wrote zero after each pattern and repeated the samples. The candidate returned zero throughout. Each nonzero write accounts for three samples. A zero sample alone cannot establish that the clear took effect.

Four earlier cold loads of the candidate had failed the initial scratch check. The controlled comparison reproduced the failure only on the candidate. The host register and FPGA wrapper sources match across these revisions. The physical implementation differs. The comparison does not establish the underlying cause.

## Checkpoint identity

| Image | SHA-256 of routed checkpoint |
|---|---|
| Released | `32e2b714444362312a7a408567db71e5a0254ce9dffe4b945fee9d39d42830e8` |
| Candidate | `18e01cd8aef088ab46bce5020b48cb63f9d908ee454073de368aabc0c5635c55` |

Keep using the [verified release](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-250-2026-12-30). A replacement needs to pass the register checks, clock measurement, memory tests, Linux boot and both CoreMark modes on physical hardware.
