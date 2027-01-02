# Comparing F2 CoreMark runs

Use this offline after independently verifying each release and its
[board logs](../../sw/bench/coremark/check_f2.sh). By default the comparison
accepts two 250 MHz scalar, two-lane Sv39 Small Shell builds with no L2.
All comparisons require the
same GCC 16.2.0 -O3 profile-guided build and 25,000 iterations. The SDK
default measurement in #485 uses different binaries and needs a separate
comparison.

Build from the repository root using C++17 and the same nlohmann/json
headers as the CI tools. Add `-I/opt/homebrew/include` on Apple Silicon
when using Homebrew headers.

```sh
mkdir -p build
c++ -std=c++17 -Wall -Wextra -Werror tools/f2-compare/compare.cpp -o build/f2-compare
bash tools/f2-compare/test.sh
build/f2-compare baseline candidate
```

Each directory must contain the release `manifest.json` and its extracted
`coremark-250-o3-pgo/SHA256SUMS`. Verify both the release checksums and the
extracted kit checksums with `sha256sum -c SHA256SUMS` in their respective
directories first. The tool compares recorded digests for both binaries
and both flags files. By default, if either manifest lists the tested Ubuntu
host executable, the other must list the same digest. The source revision
and routed checkpoint may differ.

## 128 KiB data cache and 4 MiB L2

Use `--d128` for the [64/128 KiB L1 release](../../docs/evidence/f2-250mhz-f79d7c66/README.md)
format. Supply the L2 mode and nominal clocks in Hz, baseline first. Each
clock must be `250000000` or `266666667`. Both manifests must describe the
same cache sizes, include the two seed sets in **both** cache modes, report
the tested host digest, and show a matching route period with no timing
or routing failures. The tool compares only the selected L2 mode.

```sh
build/f2-compare --d128 on 250000000 250000000 baseline candidate
build/f2-compare --d128 off 250000000 266666667 --exact-cycles baseline candidate
```

For a different nominal clock, a new host may be needed to identify the
MMCM setting. Only for that case, pass `--host-pins BASE_SHA256 CANDIDATE_SHA256`
before the directory names to require two independently verified executable
digests. Use the same extracted benchmark kit in both directories.

The MMCM ratio is fixed in the routed design. A comparison between different
nominal clocks requires distinct routed DCP and package hashes, AGFIs and
regional AFIs. Each manifest's optional `board.calibration_hz` must agree
with its `board.measured_hz`. Same-clock comparisons still allow the same
image on both sides.

To verify raw logs for a candidate at the higher clock, invoke the current
repository checker from inside the extracted kit. Provide an absolute log
directory with the `.host`, `.info` and `.uart` files for each PGO binary.
Capture each `.info` with `slop_host --info` so it records the nominal
MMCM frequency. Keep the independent calibration in a separate record.
Adding `--calibrate` to `--info` replaces `core_clk_hz` with the measured
value and invalidates the nominal-clock check.

```sh
bash "$REPO/sw/bench/coremark/check_f2.sh" --release on --clock-hz 266666667 "$AGFI" "$LOGS"
```

Choose `off` for L2 bypass. Omitting `--clock-hz` selects 250 MHz. The
unmodified binaries convert cycles into UART seconds using their
compiled-in 250 MHz clock. The checker validates that conversion separately
and computes throughput using the measured host frequency. The higher-clock
examples illustrate the interface and make no hardware performance claim.

## Comparison criteria

The board check requires zero traps. With matching bare-metal binaries,
the two validation runs must retire the same number of instructions, as
must the two performance runs. The seed sets differ, so validation and
performance can have different counts. Add `--exact-cycles` to exit with
an error if even one cycle differs for either seed set. This strict check
can detect run-to-run variation as well as a design change.

Both validation and performance must meet the ten-second minimum including
clock uncertainty. Only performance contributes to the score. The tool
recomputes CoreMark/MHz as 25,000 × 10⁶ / mcycle and CoreMark/s as
25,000 × measured Hz / mcycle, and checks the six-decimal published values.
The final row gives percentage changes relative to the first directory.

A successful comparison only establishes consistency of these records.
Release review still needs the actual payload and image identities, CRCs,
clock evidence, timing, boot and board checks in #485.
