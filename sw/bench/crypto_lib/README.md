# Speed of the crypto library

Compares every group of functions in
[`slop_crypto_lib.h`](../../sdk/include/slop_crypto_lib.h) with plain C, on
messages of 64 bytes, 1 KiB and 8 KiB. The results are in
[`docs/PROGRAMMING.md`](../../../docs/PROGRAMMING.md#91-ready-made-functions).

```sh
make -C sim perf BENCHES=crypto_lib MEM=soc     # report in build/perf/run/
make -C sw/bench/crypto_lib run                 # only the cycles
```

- **What is measured:** whole calls, with aligned buffers, after one call
  that fills the caches. AES keys are set up before.
- **Plain C** is the library's own source, compiled with
  [`c_crypto.h`](c_crypto.h) in place of `slop_crypto.h`: each instruction is
  replaced by C. For AES these are the usual lookup tables (4 KiB for the
  rounds). GHASH and CRC-32 work differently without a carry-less multiply, so
  `main.c` has them with the usual tables: 4 bits at a time (Shoup) and 8
  bytes at a time (as in zlib).
- **Check:** both sides must give the same results. That they are right is
  tested by `sw/sdk/tests/crypto_lib`.
- Regions: `6 * function + 2 * length` is plain C, one more is the library.

## Scalar baseline for #216

The optional `baseline` target keeps the same whole-call comparisons, including
SHA-256, AES-CTR and AES-GCM with both AES key sizes. It uses **64 B, 1 KiB
and 64 KiB** with vectors disabled. Each measured region contains four calls
after one warm-up. The largest buffers can exceed L1 capacity. GCM has no
additional authenticated data and the byte count excludes the tag.

From this directory, build the firmware and the host report tool, then run
the offline parser tests.

```sh
make baseline
c++ -std=c++17 baseline.cpp -o build/report
bash baseline_test.sh
```

Load `build/baseline/crypto_lib_64k.bin` on the scalar target and save just
one raw UART run in `uart.log`. Keep the target revision, cache configuration,
firmware digest and compiler flags (`build/baseline/march`) with each log.
`build/report <uart.log` requires all 48 regions in order, positive counters,
the size and iteration marker, agreement on every output and a final SDK pass.
It prints cycles divided by four times the message length, and the ratio of
C cycles to SDK cycles. Keep the default `bench.json` harness for 8 KiB runs.
This baseline alone cannot predict vector throughput or choose an implementation.
