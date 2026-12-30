# Slopcore CoreMark 1.0 for AWS F2 at 250 MHz

The release uses bare-metal GCC 16.2.0 with `-O3`, the FROST compiler
settings and five branch profiles. Both binaries run 25,000 iterations
with stack data in DDR4. The `.flags` files record the code generation flags.
The [F2 run records](https://github.com/bubblebabyboi/slopcore/tree/slop-linux-f2-250-2026-12-30/docs/evidence/f2-250mhz-coremark-2026-12-30)
include both validation and performance CRCs and the binary hashes.

## Run on a dedicated F2

Each run resets the SoC and overwrites guest memory. Shut down any guest
first. Follow the [250 MHz release instructions](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-250-2026-12-30)
to load the image into an empty slot 0. Use the matching `slop_host`.
To build it from the release source with an initialized AWS FPGA SDK,
run `make -C fpga/host SDK_DIR="$HOME/aws-fpga/sdk"` in the Slopcore checkout.
Set `HOST` to the absolute path of `fpga/host/slop_host`.

Verify [the archive checksum](https://github.com/bubblebabyboi/slopcore/releases/download/slop-linux-f2-250-2026-12-30/coremark-250-o3-frost.tar.gz.sha256)
before extraction. From the extracted directory run this in Bash with
a new log directory and permission to run the host via `sudo -n`.

```bash
set -euo pipefail
AGFI=agfi-0137d4febc74b170c
sha256sum -c SHA256SUMS
mkdir logs
for name in frost-validation frost-performance; do
    sudo -n "$HOST" --info >"logs/$name.info" 2>"logs/$name.info.host"
    for field in slot=0 "afi=$AGFI" vector_bits=0 l2_kib=0 build_clk_khz=250000 core_clk_hz=250000000 core_clk_khz=250000; do
        grep -Fxq "$field" "logs/$name.info"
    done
    sudo -n "$HOST" --bin "$name.bin" --verify --on-reboot exit --timeout 120 \
        --exit 'SLOP TEST PASS coremark' >"logs/$name.uart" 2>"logs/$name.host"
done
bash check_f2.sh --release "$AGFI" logs
```

Keep the logs. The last command works offline. It checks the image, clocks,
duration, readback, compiler flags and CRCs of both runs before reporting
the performance score. The hardware includes Sv39. These programs run in
M-mode with translation inactive, L1 caches on, L2 and vectors off.

## Sources and notices

CoreMark 1.0 is copyright 2018 Embedded Microprocessor Benchmark Consortium
(EEMBC). See [upstream source](https://github.com/eembc/coremark/tree/b56889a7bd9d5624fbeff2a73ba69878e6a9c146)
and `LICENSE.md` in the kit. The [Slopcore SDK and benchmark port](https://github.com/bubblebabyboi/slopcore/tree/slop-linux-f2-250-2026-12-30/sw)
provide the runtime, counter measurement, CRC checks and UART output.
See `LICENSE-SLOPCORE` in the kit.

To reproduce the binaries, use the [tagged comparison build](https://github.com/bubblebabyboi/slopcore/tree/slop-linux-f2-250-2026-12-30/sw/bench/coremark#scalar-f2-comparison-at-250-mhz-194)
and the five [FROST profiles](https://github.com/twosigma/frost/tree/b19ce5990686354afcd169d1aa1e7ee79a63bce3/sw/apps/coremark).
Compare the two `frost-*.bin` hashes with [the hardware records](https://github.com/bubblebabyboi/slopcore/blob/slop-linux-f2-250-2026-12-30/docs/evidence/f2-250mhz-coremark-2026-12-30/binaries.sha256).
The profile files stay on the build machine.
