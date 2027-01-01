## F2 comparison at 250 MHz

The previous image (db4b6aa0) has 32 KiB of L1 data cache. The new image (f79d7c66) has 128 KiB. Both use 64 KiB of L1 instruction cache, a 4 MiB L2 when enabled, two lanes and Sv39. The images ran in separate sessions. Other changes between revisions can also affect these results.

### CoreMark

| L2 | Previous CoreMark/MHz | New CoreMark/MHz | Change | Previous CoreMark/s | New CoreMark/s | Change | Caution |
|---|---:|---:|---:|---:|---:|---:|---|
| on | 6.268671 | 6.268471 | -0.00319% | 1567.167356 | 1567.116173 | -0.00327% | small, single run |
| off | 6.268121 | 6.268745 | +0.00996% | 1567.029892 | 1567.185123 | +0.00991% | small, single run |

Higher scores are better. Each performance run uses 25,000 iterations with the same profile-guided -O3 binary. CoreMark/MHz uses measured cycles. CoreMark/s uses the frequency measured during that run. Each image has one performance run per L2 mode, so a small difference may be noise. The validation runs check correctness.

### Elapsed time in seconds

| L2 | Workload | Previous median | New median | Time change | Observed variation |
|---|---|---:|---:|---:|---|
| on | Debian login | 34.9 | 32.9 | -5.731% | ranges separate |
| on | GCC | 6.086 | 5.779 | -5.047% | ranges separate |
| on | Python | 2.589 | 2.499 | -3.440% | ranges overlap |
| on | gzip | 4.091 | 2.957 | -27.708% | ranges separate |
| on | SSH | 1.261 | 1.191 | -5.540% | ranges overlap |
| off | Debian login | 46.5 | 36.8 | -20.860% | ranges separate |
| off | GCC | 11.627 | 9.641 | -17.085% | ranges separate |
| off | Python | 3.998 | 3.418 | -14.504% | ranges separate |
| off | gzip | 10.755 | 3.796 | -64.707% | ranges separate |
| off | SSH | 1.654 | 1.554 | -6.059% | ranges overlap |

Negative time changes mean shorter runs. Each program contributes nine elapsed times per mode and image, including the first pass on each of three boots. Login spans SoC release to login prompt across three boots, with 0.1 s resolution. Each row compares the same L2 setting across images.

Small means a change under 1% in magnitude. Overlap compares the two observed minimum-to-maximum intervals. These are descriptive flags. They do not establish statistical significance. IPC is total retired instructions divided by total counted cycles. I and D MPKI are instruction and data cache misses per thousand retired instructions across the nine samples, including kernel activity.
