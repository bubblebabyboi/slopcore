# Compliance matrix

"Compliant" here means: passes the named public test suite with a
stored report. Anything else is marked **not yet claimed**.
Last updated: 2026-12-29. Before that: 2026-10-22 (#20 close-out: in-house FPU TestFloat level-2 mulAdd and the ACT Zalrsc-sc case-level probe; in-house core stages 1–8 since 2026-10-14: RV64 IMABC FD SU + Sv39/PMP, B/Zicond/scalar crypto, Linux boot and integer V).

The rows named "Earlier core" are records of October 2026. The reference core is the
one that the tests compare with ([`VERIFICATION.md`](VERIFICATION.md#the-tests-of-the-out-of-order-core)).

| Block | Suite | Status |
|---|---|---|
| **The core** (2026-12-29) | riscv-tests (rv64ui, um, ua, uf, ud, uc, mi, si) and all claimed ACT suites (the shards of `sw/act4-core/suites.txt`), each on `core_tb_ooo` and `core_tb_ooo_fpga`, without the vector unit (the default) and with it; Linux 6.12 on `soc_rtl_tb` and `soc_rtl_tb_ooo_fpga` | PASS — riscv-tests 123/123 in all four; ACT 665/670 without the vector unit and 2,720/2,729 with it, each with the normal and with the F2 settings, with 5 and 9 [waivers](../sw/act4-core/waivers.txt); Linux to user space in 69,618,281 cycles, 69,844,188 with the F2 settings (69,733,009 and 69,966,257 with the vector unit). ACT and Linux are from one [run](https://github.com/bubblebabyboi/slopcore/actions/runs/52463479606) of `5444064`. The run is marked as failed for two other reasons: a wrong check in the simulation of the FPU, which `core-xinit` found (#441), and a Linux boot of the reference core that was cut off by the time limit |
| Cryptography on the CPU | `sw/soc-tests/cpu_soc_test.c` on `soc_rtl_tb`: SHA-256 (FIPS 180-4, Zknh), AES-128 (FIPS 197, Zkne), X25519 (RFC 7748) | PASS cached and uncached (`make -C sim socrtl`); functional only, no side-channel review |
| SDK crypto library (`slop_crypto_lib.h`) | Examples from FIPS 180-4, FIPS 197, SP 800-38A, RFC 4231 and the GCM specification, and random messages against OpenSSL: 1,592 cases on `soc_rtl_tb`, 6,492 in QEMU | PASS in CI (`make -C sim crypto-lib`); our own checks of branches, addresses and time against secrets, no independent side-channel review |
| ACT4 harness | The self-checking ELFs of riscv-arch-test ACT4, RV64I, on Sail itself (`make compliance`) | 51/51 PASS on Sail — harness validation, **not** a hardware claim |
| Other cores (CVA6, Ara) | riscv-tests, ACT, TestFloat, Spike | Not Slopcore: measured on these third-party cores before our own core existed. The results are in [`evidence/README.md`](evidence/README.md); commit `bbe7767` still has the scripts |
| Earlier core, integer V (stage 8, #23) | Own vec TB (1,014,476 checks) + directed asm; ACT Vx8/16/32/64 + Vls8/16/32/64 self-checking ELFs (Zve32x/Zve64x, VLEN 512) on the core | PASS (integer subset) — 1872/1872 generated ELFs; 34 ordered-indexed tests not generatable (Sail trap-signature overflow) and 9 Vx64 tests deselected (require full V), listed in `docs/evidence/act-vector-core-genfail-2026-10-14.csv`; FP vector (Zve32f/Zve64f/Zve64d) **not implemented / not claimed**; see stage-8 section of `docs/evidence/README.md` |
| OpenROAD macro (B3, #3; the macro was removed on 2026-12-26) | ORFS nangate45, `slop_crypto_top` @ 100 MHz | PASS — detail-route DRC 0, antenna 0, liberty max-cap/slew/fanout 0 (signoff script in repo), setup WS +4.52 ns / hold WS +0.039 ns @ 10 ns, TNS 0; 61,590 cells, 95,431 µm², 20.16 mW; GDS in GitHub release `b3-nangate45-2026-10-13`; see `docs/evidence/b3-openroad-nangate45-2026-10-13.log`. Local Docker (emulated amd64) run, not a foundry signoff |
| Earlier core, scalar+priv (stages 1–6, #18/#21) | Own C++ Verilator TBs + directed asm (`make core-test`), riscv-tests, ACT, OpenSBI/Linux boot in `soc_tb` | PASS — riscv-tests 123/123, ACT 543/544 (1 PA0 waiver), Linux 6.6 to `/init` at 508,905,040 cycles; see stage-6 section of `docs/evidence/README.md` |
| Reference core, riscv-tests (2026-12-27, `main` 5d98f04) | rv64ui, um, ua, uf, ud, uc, mi, si on `core_tb` and on `core_tb_fpga` (`sim/run_riscv_tests.sh`) | PASS — 123/123 on each |
| Reference core, all claimed ACT suites (2026-12-26) | The shards of `sw/act4-core/suites.txt`, self-checking ELFs on `core_tb` and on `core_tb_fpga` in GitHub Actions ([`VERIFICATION.md`](VERIFICATION.md#full-regression)) | PASS — 2,720/2,729 on each, 9 waivers, [run](https://github.com/bubblebabyboi/slopcore/actions/runs/52051027941) of `2152d07`. [`waivers.txt`](../sw/act4-core/waivers.txt) has the reason for each: PA 0 is RAM in the harness (1), WFI below M-mode (4), and SEW > LMUL*ELEN, which the core supports and Sail does not (4). Since the run before, `core_tb` raises interrupts for these tests ([#228](https://github.com/bubblebabyboi/slopcore/issues/228)), and the configuration declares the event counters and all of V. Not claimed: the 34 ordered-indexed vector tests without an ELF (`sw/act4-core/no_elf.txt`) |
| Hypervisor extension (stage 7, #22) | — | Removed on 2026-12-26 (#206), not claimed. Its instructions and CSRs are illegal in every mode (`no_hyp_directed.S`). The results for the core that had it are in the stage-7 section of `docs/evidence/README.md` |
| In-house FPU TestFloat (#32, #20) | Berkeley TestFloat 3e (`a9c849f1`) vectors through `fpu_tb --testfloat` on `slop_fpu`, result bits + all five flags exact vs SoftFloat 3e RISCV: level 1 for all 36 F/D functions in all 5 rounding modes; level 2 `f32_mulAdd` complete stream (RNE) and every 13th grid triple (RTZ/RDN/RUP/RMM), `f64_mulAdd` every 97th grid triple (all 5 modes), plus fmadd/fmsub/fnmsub/fnmadd rotation passes | PASS — level 1 64,648,560/64,648,560 (`docs/evidence/fpu-multicycle-upstream-2026-10-15.log`); level 2 29,952,200,254 cases, 0 mismatches (`docs/evidence/testfloat-l2-muladd-core-2026-10-22.csv`). Complete level 2 is claimed for `f32_mulAdd` RNE only; full f64 level 2 (9.0e11 cases) not run; `roundToInt` not applicable (no Zfa) |
| Earlier core, A: ACT Zalrsc-sc case-level probe (2026-10-22, #20) | ACT `Zalrsc-sc.w`/`sc.d` and no-retry variants (every LR/SC retry budget cut to 1): self-check ELFs plus Sail's signature-mode ELFs on `core_tb`, signatures compared word by word with Sail; default, uncached and 16 randomized bus-timing seeds (cached and uncached) | PASS — 136/136 runs, 1,100/1,100 cases equal to Sail, no timeouts (`docs/evidence/act-zalrsc-sc-probe-core-2026-10-22.csv`); the CVA6-era hang does not reproduce |

Configuration statements (not gaps): the in-house core implements Sv39
only (`satp` MODE is WARL Bare/Sv39), so Sv48/Sv57 are not claimed;
no H, so no RVA23 profile; Zfa is not implemented, so TestFloat `roundToInt` has
no instruction to test and stays unclaimed. See `docs/SPEC.md` §2.

Reproduce locally:

```sh
make test                 # quick unit and host-tool tests
make lint                 # Verilator -Wall clean
make compliance           # ACT4 RV64I on Sail (harness only)
./scripts/testfloat_fpu_vectors.sh   # in-house FPU: TestFloat level 1, 36 F/D functions x 5 rounding modes
./scripts/testfloat_fpu_l2.sh build && ./scripts/testfloat_fpu_l2.sh validate   # in-house FPU: level-2 mulAdd generator check
FMT=32 STRIDE=1 OP=fma RMODES=0 ./scripts/testfloat_fpu_l2.sh run              # ... and a level-2 run (long; see evidence)
EXTENSIONS=Zalrsc ./scripts/build_act4_core.sh && ./scripts/act_zalrsc_sc_probe.sh   # in-house core: ACT Zalrsc-sc case-level probe
make openroad             # ORFS on the whole SoC (long)
```

Pinned sources: riscv-arch-test `6af53584`, Sail 0.15,
berkeley-softfloat-3 `a0c6494c`, berkeley-testfloat-3 `a9c849f1`.
The ACT tests are those of riscv-arch-test, but its framework in Python and
Ruby does not run: our own C++ programs write 2,155 of the 2,729 tests, the
same byte for byte, and choose and build all of them
([`sw/act4-core`](../sw/act4-core/README.md)).
RISCOF is deprecated upstream in favour of ACT4. Archive every future
report under `docs/evidence/`.
