# Linux workloads and process timers on a 250 MHz F2

On December 31, 2026, three fresh Debian boots produced **36 checked application runs**. GCC, Python and gzip met the 2% wall-time repeatability target in every pass. SSH exceeded it in all three. A fourth boot exercised the Linux timer. All four guests powered off cleanly.

We loaded the [December 31 image](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-250-2026-12-31) once on an AWS F2. The [hardware](../f2-250mhz-d75fbde8/) was built from `d75fbde8` with two scalar lanes, Sv39, both translation caches and no L2. The guest used the same boot inputs as the [December 30 baseline](../f2-250mhz-workloads-2026-12-30/). The image stayed loaded throughout. These measurements describe variation on one image. A hardware speedup needs a comparison against another design.

## Repeatability across boots

Each cell gives the median wall time and the full range divided by that median. Each comparison uses the same pass from three distinct boots of the same starting disk. We kept the first invocation. Each workload ran three times per boot, in the order shown.

| Workload | Pass 1 | Pass 2 | Pass 3 |
|---|---:|---:|---:|
| GCC | 11.693 s · 0.10% | 11.617 s · 0.37% | 11.595 s · 0.32% |
| Python | 4.171 s · 1.84% | 4.013 s · 1.59% | 4.016 s · 1.33% |
| gzip | 10.702 s · 0.51% | 10.751 s · 0.59% | 10.752 s · 0.18% |
| SSH | 1.760 s · 4.43% | 1.661 s · 3.22% | 1.648 s · 3.84% |

The host measured [46.5 seconds from CPU release to login prompt](boots.tsv) on all three boots at 0.1 s resolution. File transfer and verification precede CPU release. The [clock readings](clocks.txt) list the 120 s calibration first, then the four boots in order. We used the measured 249,999,618 Hz for wall-cycle estimates and the nominal 250,000,000 Hz for the device tree.

Every group of nine performance counters ran for the entire enabled interval. The [full table](passes.tsv) includes all 168 comparisons. Two findings matter for [#172](https://github.com/bubblebabyboi/slopcore/issues/172).

- The loopback SSH login retired different amounts of work across boots. The instruction spread was 4.63%, 5.06% and 5.40%. The spread in counted cycles closely followed wall time. Changing the clock conversion alone cannot explain this variation.
- Stable elapsed time can hide changes in other counters. On Python's third pass the data translation wait count varied by 20.76% while wall time varied by 1.33%. The two translation events include waits resolved without a page walk.

The counter windows include kernel and other single-hart activity. They start after login. We still need boot counters and a more repeatable SSH measurement to complete #172.

## Why the gzip command changed

In the first session, all nine gzip round trips succeeded but the compressed files had three different digests, one per boot. We excluded that session from the table. With the same 4,000,000 input bytes, changing the modification time of the regular file attached to standard input changed the gzip header. The [revised command](../../../tools/core-model/guest.sh) uses `gzip -n`. All nine archives in the new session matched the independent GNU gzip digest `f09baafe870e49b46fde5461a10483b35ff28849117d22a5dec45ee9132d9f04`. We retained the full archive comparison, integrity check and byte-for-byte decompression check.

## Timers under Debian

The fourth boot ran three sets of [paired timer tests](../../../sw/sdk/tests/timer_pair.c), [process tests](../../../sw/sdk/tests/timer_process.c) and active loops. The [checked output](timer.txt) includes every sample.

- All 300 dependent add chains returned the expected number of cycles after subtracting the 10-cycle read cost. Each set used 20 trials at each of 0, 1, 25, 100 and 1,000 additions.
- The three sleeps lasted 20.137–20.168 ms. Process CPU time was 115, 165 and 169 µs. Each sleep recorded one voluntary context switch, six interrupts and seven traps.
- Each set ran eight short loops of 131,072 dependent adds and one long loop of 4,194,304, in groups of 16. The [disturbance check](../../../sw/sdk/include/slop_process_time.h) flagged two short intervals out of 24 and all three long intervals. All long intervals had interrupts and involuntary switches. One short interval recorded interrupts without a context switch.

Process accounting surrounds the hardware timestamps, so the windows differ slightly. These samples cover observed interruptions and switches. [#123](https://github.com/bubblebabyboi/slopcore/issues/123) still needs coverage of missed disturbances and clock alignment across harts.

## Replay the comparison

The [input digests](inputs.sha256) identify the boot assets, generated workloads, guest tools and timer inputs. The three files below contain only counter and output checks. To verify the report, run these commands from the repository root.

```sh
set -eu
export LC_ALL=C
d=docs/evidence/f2-250mhz-phase1-2026-12-31
(cd "$d" && sha256sum -c SHA256SUMS)
awk -v by_pass=1 -f tools/core-model/f2/summarize.awk \
  "$d/boot1.txt" "$d/boot2.txt" "$d/boot3.txt" | cmp - "$d/passes.tsv"
sh tools/core-model/f2/summarize_test.sh
```

See the [F2 instructions](../../../tools/core-model/f2/README.md) to repeat the workload on a disposable guest disk.
