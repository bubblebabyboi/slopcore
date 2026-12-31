# Linux workloads on a physical Slopcore F2

Use this to compare two FPGA builds on the same Debian workloads (#172).
Use a dedicated, single-hart F2 boot. The counters cover **all work on CPU 0**,
including the kernel, the local SSH server, other tasks, launch and wait.
Run without other guest activity. Leave the board configuration, guest input
files, program order and compiler unchanged when comparing images.

## Prepare a disposable disk

On the F2 host, follow the [board setup](../../../docs/LINUX.md#41-one-command-slop-linux)
and use a checkout of this repository. Get the
[compressed 250 MHz Debian disk](https://github.com/bubblebabyboi/slopcore/releases/download/slop-linux-f2-250-2026-12-30/slop-debian-13-riscv64.ext4.zst).
The preparation script needs Bash, curl, zstd, sha256sum and debugfs.
It checks the compressed and decompressed image and the ten pinned Debian
packages, writes a new disk and reads back every file. It refuses to replace
an existing destination. Use an output location with room for 8 GiB.

```sh
tools/core-model/f2/prepare.sh slop-debian-13-riscv64.ext4.zst "$HOME/bench.ext4"
SLOP_AGFI=agfi-0137d4febc74b170c ~/bin/slop-linux \
  --tag slop-linux-f2-250-2026-12-30 --disk "$HOME/bench.ext4"
```

## Run in the guest

Log in as root. Use the measured whole-Hz frequency for this load when
available. The default is 250,000,000 Hz.

```sh
cd /root/real-programs
SLOP_CLOCK_HZ=250000000 sh bench.sh
```

The first invocation installs the pinned packages, builds the C runner and
records input hashes. The benchmark masks the guest SSH service and socket,
and starts an isolated server on 127.0.0.1 with a temporary key. Restrict
this setup to the disposable benchmark guest. `MODE=prepare sh bench.sh`
only prepares the files. `MODE=run sh bench.sh` checks the saved inputs and
reruns without installation. Power off the guest when done and stop the F2.

For each of three passes, the script compiles the same C file, runs the
text and JSON workload, compresses and checks the text, then logs in to
the same guest over loopback. It takes the first three bodies from
[`guest.sh`](../guest.sh). It validates outputs and compares the artifact
digests across the three passes. Keep the first pass, including cold starts.

## Read the counters

`slop-count LABEL RUN COMMAND [ARG...]` preserves the command's stdout and
writes one `SLOP_COUNT` record to stderr. It opens a pinned perf group
for CPU cycles, retired instructions, branches, wrong direction and jump
predictions, instruction and data cache misses, and instruction and data
translation waits. See [the event definitions](../../../docs/CSRS.md#mhpmevent).
The `itlb_misses` and `dtlb_misses` fields use events 21 and 22. A wait
may be resolved in a translation cache. Neither value is a page-walk count.
Event 4 includes jumps whose target was unavailable in time.
It rejects unscheduled or multiplexed groups. An unavailable PMU still
allows the command to run once and returns failure with diagnostics.
A failed command never contributes a successful result.

The monotonic raw clock brackets process creation and wait. `wall_cycles`
converts that interval using `SLOP_CLOCK_HZ`. The optional `block_cycles`
comes from CSR `0xCC0`, with the minimum of four empty pairs subtracted.
The perf group includes the timer reads. These different boundaries can
produce small differences in cycle counts. A guest-clock conversion alone
cannot verify the physical clock.

Save only lines beginning with `SLOP_COUNT ` or `SLOP_BENCH ` from the
guest console. Keep private login transcripts off GitHub.

On the host, summarize the saved measurements and check the parser.

```sh
LC_ALL=C awk -f tools/core-model/f2/summarize.awk < guest.log > summary.tsv
sh tools/core-model/f2/summarize_test.sh
```

The parser requires 12 successful measurements, matching output digests
across runs of each workload, a single clock rate, no counter multiplexing
and a successful final marker. It prints minimum, median and maximum per
metric. Spread is 100 × (maximum − minimum) / median. A zero median gives
`NA`. Compare counts as well as elapsed time before drawing a conclusion
about clock or cache changes.

Boot is a separate measurement. Record host times at the SoC release and
the login prompt on each fresh load. The guest command runner starts after
login and cannot count events during early kernel startup.

## Compare matching passes across boots

For #172, boot three fresh copies of the same disposable disk on one FPGA
load. Use the same measured clock and run the full benchmark once after each
login. Save the measurement lines in three separate files, in console order.

```sh
LC_ALL=C awk -v by_pass=1 -f tools/core-model/f2/summarize.awk \
  boot1.log boot2.log boot3.log > passes.tsv
```

Each row uses three observations, one from each boot. Compare pass 1
across boots to see whether the first invocation repeats within 2%. Passes
2 and 3 have separate rows so a change after the first invocation stays
visible. The first invocation can already benefit from package installation
and earlier workloads. The pass number alone cannot establish cache state.

The parser requires the original workload order, identical output hashes,
the same clock and the same counter set. It rejects identical sets of
measurements even if the surrounding console text differs. Keep separate
boot evidence to establish which disk and image each run used.

The [December 31 hardware results](../../../docs/evidence/f2-250mhz-phase1-2026-12-31/)
include the three guest logs and the full comparison. GCC, Python and gzip
met the 2% wall-time target in every pass. Loopback SSH varied by 3.22–4.43%.

## Fixed workload results

The 4,000,000-byte text from the pinned guest has SHA-256
`8d0d67934cc9728ebfa45553896abed1dcc0f2a331bcac10d5e0aa9824164b2d`.
The summary checks the exact SHA-256 of these two output lines, each
with one final LF. The first can be checked independently by indexing
identifiers in the first 12,000 lines, sorting by count and spelling,
and computing the JSON length and three most common word lengths.
The second must be the unprivileged login name.

```text
REAL PROGRAMS: python 4145 self 386992 [(7, 477), (6, 426), (8, 421)]
slop
```

The compiler artifact must run its help command. Compression must
round-trip to the original bytes and pass the gzip integrity test.
The two generated files must each be identical across all three runs.

Each fresh disk creates `text` at a different time. When standard input
is a regular file, GNU gzip can store that time in the archive header.
The timed command uses `gzip -n` to omit the timestamp and file name.
Keep comparing the full archive digest across boots. Regenerate the
workload scripts on any disk prepared before this change.
