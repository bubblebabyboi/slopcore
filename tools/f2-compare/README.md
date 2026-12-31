# Comparing 250 MHz F2 CoreMark runs

Use this offline after independently verifying each release and its
[board logs](../../sw/bench/coremark/check_f2.sh). The comparison is for
two scalar, two-lane Sv39 Small Shell builds with L2 off. It requires the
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
and both flags files. If either manifest lists the tested Ubuntu host
executable, the other must list the same digest. The source revision and
routed checkpoint may differ.

The board check requires zero traps. With matching bare-metal binaries,
the two validation runs must retire the same number of instructions, as
must the two performance runs. The seed sets differ, so validation and
performance can have different counts. Cycle counts can vary in both modes.

Both validation and performance must meet the ten-second minimum including
clock uncertainty. Only performance contributes to the score. The tool
recomputes CoreMark/MHz as 25,000 × 10⁶ / mcycle and CoreMark/s as
25,000 × measured Hz / mcycle, and checks the six-decimal published values.
The final row gives percentage changes relative to the first directory.

A successful comparison only establishes consistency of these records.
Release review still needs the actual payload and image identities, CRCs,
clock evidence, timing, boot and board checks in #485.
