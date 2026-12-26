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
