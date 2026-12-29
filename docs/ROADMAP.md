# Roadmap

Open work: [TASKS.md](TASKS.md).

## Phase 0 — Foundation (2026-10-12) ✅
- [x] Repo scaffold, spec, locked decisions (RV64GCV / dual-curve / simulation)
- [x] SHA-256 + SHA-512 block cores, Keccak-f1600, EC field unit + KATs
- [x] AXI-Lite `slop_crypto` top, Verilator lint clean
- [x] Ed25519 (RFC 8032) + secp256k1 (ECDSA) reference ops over field primitives
- [x] Toolchain, ACT4 harness, arch-test at a pinned commit

## Baseline gates ✅
- [x] **B1/B2** Smoke tests and regression on the third-party core CVA6,
      before our own core existed (removed on 2026-12-27, #256)
- [x] **B4** SoC integration on the in-house core (#4): synthesizable SoC
      and on-core secp256k1 + Ed25519 verify with tamper rejects (W1)

## Phase 1 — In-house RV64GCV core ✅
- [x] Stages 1–9 in `docs/CORE.md`: scalar IMABC, F/D, B/Zicond/scalar
      crypto, Sv39/PMP, Linux 6.6 + OpenSBI boot, integer + FP vector
      (RVV 1.0, VLEN 512); riscv-tests 123/123, ACT 2577/2578 (one PA0
      platform waiver)
- [x] Timing-closure refactors (PRs #33–#50): multi-cycle FPU/M, L1
      caches, element-serial vector and synchronous memory arrays

## Phase 2 — Hardened crypto: dropped
The hash and field engine was removed on 2026-12-26 (#25, #5 and #12
closed as not planned). SSH and HTTPS run on the CPU's AES, SHA-2 and
multiply instructions; a faster multiplier is part of #61.

## Phase 3 — Verification hardening ✅
- [x] riscv-dv random regression + branch protection (#8)
- [x] ISA follow-ups and legacy waivers (#20)

## Phase 4 — FPGA
- [x] FPGA: AWS F2, 100 MHz, bare metal and Debian (#32)

## Next
The open epics are in [TASKS.md](TASKS.md).
