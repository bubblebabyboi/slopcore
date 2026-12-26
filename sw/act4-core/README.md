# ACT4 DUT config: Slopcore in-house core

DUT configuration for running riscv-arch-test (ACT4) against
the in-house RV64 core in `rtl/core/` (issue #18 stage 3d).
The canonical copies live here; `scripts/build_act4_core.sh`
syncs them into `third_party/riscv-arch-test/config/cores/
slop-core/` before generating ELFs, and
`sim/run_act_core.sh` executes them on the core through
`tb/cpp/core_tb.cpp` (ELF/HTIF mode).

- `slop-core.yaml` — UDB configuration. Every value was
  read out of the RTL (citations inline). Declared scope:
  RV64IM + Zicsr/Zifencei/Zicntr, M/S/U, Sv39+Svbare+Svnapot+
  Svadu, PMP16, IALIGN=32.
- `sail.json` — Sail reference configuration, derived from
  `sw/act4-cva6/sail.json` with only these overrides:
  mcountinhibit/mcounteren/scounteren writable-bit masks
  (0x5 / 0x7 / 0x7), no writable HPM counters, hpmevent
  width 64, mtvec/stvec vectored base alignment 2²,
  medeleg delegatable bits 0xB35D, mstatus FS legal = Off,
  PMP {grain 0, count 16, usable 16, NA4 on}, platform
  vendorid 0 / archid 0x534C4F50 / impid 0x30000,
  `wfi_is_nop` and `wfi_available_to_user_mode` true, and
  extensions flipped off (A, F, D, B, Zaamo, Zalrsc,
  Zicond, Zihpm, Zca/Zcb/Zcd, Zba/Zbb/Zbs/Zbc, Zbkb/Zbkc,
  Zknd/Zkne/Zknh, Svade) with Svadu flipped on, and the V
  `support_level` set to `Float_double` (Zve64d, stage 9;
  was `Integer` for stages <= 8). Everything
  else (memory regions, misaligned policy, platform) is
  inherited unchanged.
- `link.ld`, `rvmodel_macros.h` — copied from
  `sw/act4-cva6/` with header notes rewritten; the HTIF
  tohost halt convention is identical in this harness.

- `suites.txt` — the ACT suites the core claims, in shards. The only
  list: CI and the build script read it.
- `no_elf.txt` — 34 vector tests that Sail cannot generate; the build
  script leaves them out, because one failure blocks every other ELF.
- `waivers.txt` — tests that may fail on the core, with the reason.

Generate and run one shard (`vector-fp` takes about 2 minutes to
generate on 4 CPUs), or some suites with `EXTENSIONS=Zba,Zbb` instead of
`SHARD`:

```bash
SHARD=vector-fp ./scripts/build_act4_core.sh
make -C sim COV=0 ../build/sim/core_tb       # or core_tb_fpga
bash sim/run_act_core_par.sh build/sim/core_tb act.csv \
  third_party/riscv-arch-test/work/slop-core/elfs 4
```

The `full-regression.yml` workflow does this for every shard on both
cores ([`docs/VERIFICATION.md`](../../docs/VERIFICATION.md)).

Warning: the ACT make does not track DUT config files as
dependencies. After changing `slop-core.yaml`/`sail.json`
in a way that alters architectural parameters (e.g. adding
C changes IALIGN 32→16 and every trap-signature
expectation), delete the affected suites under
`third_party/riscv-arch-test/work/slop-core/{build,elfs}/`
and regenerate, or stale ELFs will silently test the old
configuration. This bit stage 5: `ExceptionsSv` appeared to
fail against pre-C signatures until `build/priv` and
`elfs/priv` were regenerated.
