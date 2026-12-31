## Release order for the two-lane core

[Clock epic #149](https://github.com/bubblebabyboi/slopcore/issues/149) tracks the path to **322.265625 MHz**. Keep both issue lanes, Sv39, both translation caches and the page walker enabled. Use scalar firmware for the clock comparison. Test vector builds separately.

The order below is for integration. Independent host tools, measurement code and tests can proceed in parallel. [#185](https://github.com/bubblebabyboi/slopcore/issues/185) records the hardware dependencies.

| Step | Work | Evidence to collect |
|---|---|---|
| 1 | [Out-of-order execution](https://github.com/bubblebabyboi/slopcore/issues/185) | Boot Linux, check exceptions and memory ordering, compare retirement with Spike. |
| 2 | [Hardware timer](https://github.com/bubblebabyboi/slopcore/issues/115) | Compare the same C workload on bare metal and Linux against a calibrated host interval. Include an empty block and preemption. |
| 3 | [Memory hierarchy](https://github.com/bubblebabyboi/slopcore/issues/170) | Measure latency, bandwidth and misses in flight for real programs. Compare prefetch on and off. |
| 4 | [Branch prediction and fetch](https://github.com/bubblebabyboi/slopcore/issues/171) | Separate direction, target and return misses. Check stalls and cycles per instruction on matching workloads. |
| 5 | [Optional vectors](https://github.com/bubblebabyboi/slopcore/issues/424) | Compare scalar and vector builds at one commit with matching synthesis settings. Check reserved encodings and vector lengths. |
| 6 | [SDK](https://github.com/bubblebabyboi/slopcore/issues/71) | Exercise a fresh installation, cross-build, deployment, console, file transfer, debugging and profiling. |
| 7 | [Requalify 250 MHz](https://github.com/bubblebabyboi/slopcore/issues/485) | Repeat the full F2 build and board tests after steps 1–6. Interim releases only establish the state of their own commit. |
| 8 | [266⅔ MHz](https://github.com/bubblebabyboi/slopcore/issues/486), 3.750 ns | Check the first failing groups against the verified 250 MHz baseline. Separate routing and logic delay. |
| 9 | [300 MHz](https://github.com/bubblebabyboi/slopcore/issues/487), 10/3 ns | Compare placement and DSP and RAM registers with the preceding build. Confirm the clock source and Linux timebase. |
| 10 | [322.265625 MHz](https://github.com/bubblebabyboi/slopcore/issues/488), 512/165 ns | Check timing and crossings at the line-side target. Reassess the retirement, load confirmation and fetch paths. |

At each frequency, save the exact commit and clock settings, the routed path groups, setup, hold, pulse width, bus skew and resource use. Compare one placement change at a time from the same optimized checkpoint. For example, measure a soft Pblock around the D-cache hit and memory queue logic against the full-core region. Check nearby paths for congestion. A floorplan experiment can preserve the existing cycle count.

**Stop at the first routed result at the target** and review the evidence and CoreMark/MHz before changing lane count or pushing the clock further. A hardware release also requires a matching AFI on a physical F2, measured clock, Linux and Debian checks, and fresh validation and performance runs. Use identical benchmark binaries for comparisons and report both CoreMark/s and CoreMark/MHz.

### Independent and deferred work

[Networking](https://github.com/bubblebabyboi/slopcore/issues/72) can start with packet handling on the host while the Linux device and driver are under development. For [wider vectors](https://github.com/bubblebabyboi/slopcore/issues/196), establish the [baseline workloads](https://github.com/bubblebabyboi/slopcore/issues/197) and finish [vector lengths](https://github.com/bubblebabyboi/slopcore/issues/433) before changing the datapath. [Vector cryptography](https://github.com/bubblebabyboi/slopcore/issues/215) depends on that work and on a demonstrated benefit in [the workload comparison](https://github.com/bubblebabyboi/slopcore/issues/216).
