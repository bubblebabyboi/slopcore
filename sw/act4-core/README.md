# ACT4 DUT config: Slopcore in-house core

DUT configuration for running riscv-arch-test (ACT4) against
the in-house RV64 core in `rtl/ooo/` and `rtl/core/` (issue #18 stage 3d).
`scripts/build_act4_core.sh` builds the tests for it, and
`sim/run_act_core_par.sh` executes them on the core through
`tb/cpp/core_tb.cpp` (ELF/HTIF mode).

- `slop-core.yaml` — UDB configuration. Every value was
  read out of the RTL (citations inline). It declares all that the
  core with the vector unit has: RV64 IMAFDCBV, scalar crypto, M/S/U, Sv39, 16 PMP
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

For a core without the vector unit (`VECTOR=0`) the build script takes V out of copies of
the first two files, in `build/act4-core-v0`: no `V`, `Zve*` and `Zvl*`, no parameters of
vectors, and `mstatus.VS` is always 0. Only the shard `scalar` fits such a core.

Build and run one shard, or some suites with `EXTENSIONS=Zba,Zbb` instead
of `SHARD`:

```bash
export VECTOR=1                                # or 0: without the vector unit
SHARD=vector-fp ./scripts/build_act4_core.sh
make -C sim COV=0 ../build/sim-v1/core_tb       # or core_tb_fpga
bash sim/run_act_core_par.sh build/sim-v1/core_tb act.csv \
  third_party/riscv-arch-test/work/slop-core-v1/elfs 4
```

The `full-regression.yml` workflow does this for every shard on the core
and on the reference core of the tests ([`docs/VERIFICATION.md`](../../docs/VERIFICATION.md)).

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

574 of our 2,729 tests are files in riscv-arch-test. The other 2,155, all
vector suites and 26 privileged ones, are not: there they exist only as a
generator in Python (`generators/testgen`). We wrote the parts of it that our
suites need in C++: `tools/act-generator`. It reads the test plans of
riscv-arch-test (`testplans/*.csv`) and writes the same files, byte for byte.
35 of its 2,190 files are not built: the 34 in `no_elf.txt`, and one for Sv32.

`scripts/build_act4_core.sh` calls it through `scripts/generate_act_tests.sh`.
All suites take a few seconds, so CI writes them again each time instead of
storing them. Three checks see to it that no test is wrong or missing:

- `tools/act-generator/checksums.txt` has the number of files and a checksum
  for each suite, made from the files of the original. The script compares
  them every time.
- The program stops at an instruction type, a coverpoint or a suite that it
  does not know.
- Its random numbers must be those of Python (`make -C tools/act-generator
  check`, part of `make host-tools-check` on every pull request).

## A newer version of riscv-arch-test

The program knows one version, and the script refuses any other. Moving on is
work, and it needs Python once, on your own computer, never in CI:

1. Put the new commit into `scripts/setup.sh`. Run
   `git -C third_party/riscv-arch-test fetch`, then `scripts/setup.sh --fetch-act`.
2. Let riscv-arch-test write its tests once. It needs
   [mise](https://mise.jdx.dev), which installs the rest:

   ```bash
   cd third_party/riscv-arch-test
   mise trust && mise install
   rm -f work/stamps/*.stamp     # or a second call writes nothing
   mise exec -- make tests EXTENSIONS=Vx8,Vx16,Sm     # all in checksums.txt
   mv tests ../act-reference && git checkout tests
   ```
3. See what has changed in the generator
   (`git diff 6af53584 -- generators/testgen testplans`) and change ours until
   every file is the same. This shows the first difference in each suite:

   ```bash
   make -C tools/act-generator compare REFERENCE=../../third_party/act-reference
   ```

   A new kind of test has to be written in C++ here. That can be a few lines
   or a few hundred.
4. Write the new checksums, from the files of the original, and the new commit
   at the top of the list:

   ```bash
   tools/act-generator/checksums.sh third_party/act-reference Vx8 Vx16 Sm
   ```
5. Run the `full-regression.yml` workflow and go through `no_elf.txt` and
   `waivers.txt`.
