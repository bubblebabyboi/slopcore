# ACT4 DUT config: Slopcore in-house core

DUT configuration for running riscv-arch-test (ACT4) against
the in-house RV64 core in `rtl/core/` (issue #18 stage 3d).
`scripts/build_act4_core.sh` builds the tests for it, and
`sim/run_act_core_par.sh` executes them on the core through
`tb/cpp/core_tb.cpp` (ELF/HTIF mode).

- `slop-core.yaml` — UDB configuration. Every value was
  read out of the RTL (citations inline). It declares all the
  core has: RV64 IMAFDCBV, scalar crypto, M/S/U, Sv39, 16 PMP
  entries, eight event counters.
- `sail.json` — Sail reference configuration, derived from the
  one we had for the CVA6 core (`sw/act4-cva6/sail.json` in
  commit `bbe7767`) with only these overrides:
  mcountinhibit/mcounteren/scounteren writable-bit masks
  (0x7FD / 0x7FF / 0x7FF), writable HPM counters 3 to 10,
  hpmevent width 5, mtvec/stvec vectored base alignment 2²,
  medeleg delegatable bits 0xB35D, mstatus FS legal = Off,
  PMP {grain 0, count 16, usable 16, NA4 on}, platform
  vendorid 0 / archid 0x534C4F50 / impid 0x30000,
  `wfi_is_nop` and `wfi_available_to_user_mode` true, and
  extensions flipped off (A, F, D, B, Zaamo, Zalrsc,
  Zicond, Zca/Zcb/Zcd, Zba/Zbb/Zbs/Zbc, Zbkb/Zbkc,
  Zknd/Zkne/Zknh, Svade) with Svadu and the machine timer
  interrupt flipped on, and the V `support_level` set to
  `Full`. Everything else (memory regions, misaligned policy, platform) is
  inherited unchanged.
- `link.ld`, `rvmodel_macros.h` — from riscv-arch-test's own
  CVA6 configuration (`6af53584`) with header notes rewritten; the
  HTIF tohost halt convention is identical in this harness. The
  interrupt macros are our own: they use the interrupt and
  timer registers of `core_tb.cpp`.

- `suites.txt` — the ACT suites the core claims, in shards. The only
  list: CI and the build script read it.
- `no_elf.txt` — 34 vector tests that Sail cannot generate; they are left
  out of the build.
- `waivers.txt` — tests that may fail on the core, with the reason.

Build and run one shard, or some suites with `EXTENSIONS=Zba,Zbb` instead
of `SHARD`:

```bash
SHARD=vector-fp ./scripts/build_act4_core.sh
make -C sim COV=0 ../build/sim/core_tb       # or core_tb_fpga
bash sim/run_act_core_par.sh build/sim/core_tb act.csv \
  third_party/riscv-arch-test/work/slop-core/elfs 4
```

The `full-regression.yml` workflow does this for every shard on both
cores ([`docs/VERIFICATION.md`](../../docs/VERIFICATION.md)).

## How the tests are built

riscv-arch-test brings a framework in Python and Ruby. We do not use it:
`tools/act-tests`, one C++ file, does what it did for our core. It

1. reads the first lines of every test in the wanted suites, where the test
   says which extensions and parameters it needs, and compares them with
   `slop-core.yaml`. A listed suite without a test for our core is an error;
2. builds each chosen test for Sail, which writes down the expected results;
3. builds it again with these results inside.

It chooses the same tests as the framework of the pinned version and makes
the same ELFs, byte for byte, except for the random name of a temporary file
that GCC writes into the symbol table. Every build starts from nothing, so
no ELF of an older configuration is left.

One thing is gone with the framework: it checked `slop-core.yaml` against
the RISC-V configuration schema (that D needs F, for example). The present
file passed that check. After a change, look at the list of tests:

```bash
build/tools/act-tests third_party/riscv-arch-test sw/act4-core Sm,Zba
```

## Generated tests

574 of our 2,729 tests are files in riscv-arch-test. The others, all vector
suites and 26 privileged ones, are not: only its own generator, in Python,
writes them. `scripts/generate_act_tests.sh` runs it, with `mise`, for the
suites that are missing. For suites like I and M it does nothing, and no
Python is needed.

CI keeps the generated tests in a cache (`.github/actions/act4-generated`).
Only a new version of riscv-arch-test or a change of the shard's suites starts
the generator again. Our own generator in C++ will replace this step
([#255](https://github.com/bubblebabyboi/slopcore/issues/255)).
