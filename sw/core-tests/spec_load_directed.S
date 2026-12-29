// A load on a wrong path asks memory only for a line that its program may read (#178,
// LINES_EARLY in slop_ooo_pkg.sv). A return is guessed to go behind its call (docs/CORE.md,
// "Return stack"), but this one goes elsewhere, and the core learns that late, for the
// register waits for divisions. Behind the call lies a load from a page T. So that load never
// happens, but the core starts it.
//
// core_tb counts how often the bus reads T meanwhile (test device, +0x18). If T is the
// device itself, that counts its reads (+0x00), and core_tb fails if a whole line of it is
// read. Before that the page is used at a level that may, or tried in vain, so that the core
// knows its translation, also by way of the page beside it, if both are part of one of 2 MiB.
// So it is not a missing translation that keeps the load away from memory, but what page
// table, privilege level and PMP say. Each round has a new page.
//
// In the cases with "asks" the program may read T. There the core must ask at least once,
// or this test would see nothing. The last case is the first one again: the return is still
// guessed wrong.
//
// Exit store: 0 = pass, else the number of the case, + 100 for a trap that is not expected.
    .option norvc
    .option norelax
    .text
    .globl _start
.equ EXIT,   0x10000000
.equ DEV,    0x20000000          // +0x00: how often it was read. +0x18: write: a page, read:
.equ PGROOT, 0x100000            // how often the bus has read there since
.equ PGL1,   0x101000
.equ PGL0,   0x102000            // for the pages T
.equ VA_USER,0x200000            // the program once more, for user mode
.equ VA_T,   0x600000
.equ PA_T,   0x400000
.equ VA_BIG, 0x800000            // a page of 2 MiB, T lies in it
.equ PA_BIG, 0x800000
.equ LOCKED, 0x300000            // a page that the PMP forbids machine mode, too
.equ ROUNDS, 4
.equ CASES,  25
.equ U, 0
.equ S, 1
.equ M, 3
.equ MU, 4                       // machine mode, loads as user mode (MPRV)
.equ SUM, 1
.equ MXR, 2
.equ R_U, 0xD3                   // page table entries: D A U R V
.equ R_S, 0xC3
.equ X_S, 0xC9                   // may be executed, not read
.equ NONE, 0
.equ RAM, 0                      // what T is: a page of memory,
.equ BIG, 1                      // a part of one of 2 MiB,
.equ PHYS, 2                     // memory, asked for with its physical address,
.equ IO, 3                       // the device by way of the page table,
.equ PHYS_IO, 4                  // the device,
.equ LOCK, 5                     // the page LOCKED
.equ ALL, 0                      // what the PMP forbids user mode and S-mode: nothing,
.equ PAGE, 1                     // the page T,
.equ PART, 2                     // the last half of T, where the load goes

.macro CASE n, pte, what, pmp, warm, warm_bits, next, level, bits, asks
    .byte \pte, \what, \pmp, \warm, \warm_bits, \next, \level, \bits, \asks
.endm

_start:
    la t0, handler
    csrw mtvec, t0
    li t0, -1
    csrw pmpaddr15, t0
    li t0, 0x1f
    slli t0, t0, 56
    csrw pmpcfg2, t0
    li t0, (LOCKED >> 2) | 0x1ff
    csrw pmpaddr0, t0
    li t0, 0x98                  // locked, NAPOT, nothing allowed
    csrw pmpcfg0, t0

    li t0, PGROOT
    li t1, PGROOT + 0x3000
1:  sd x0, 0(t0)
    addi t0, t0, 8
    blt t0, t1, 1b
    li t0, PGROOT
    li t1, (PGL1 >> 2) | 1
    sd t1, 0(t0)
    li t0, PGL1
    li t1, 0xCF                  // VA 0: the program for S-mode
    sd t1, 0(t0)
    li t1, 0xDF                  // VA_USER: for user mode
    sd t1, 8(t0)
    li t1, (PGL0 >> 2) | 1       // VA_T
    sd t1, 24(t0)
    li t0, (8 << 60) | (PGROOT >> 12)
    csrw satp, t0
    sfence.vma

    li s1, 3
    li s3, 0                     // number of the page T
    li s10, 1                    // number of the case
    la s4, cases
    la s5, gadget
next_case:
    li s2, ROUNDS
    li s11, 0                    // how often the bus read there
round:
    // s6: T for the bus, s7: T for the program. t3: its page table entry, for the address t1
    slli t0, s3, 12
    li s6, PA_T
    add s6, s6, t0
    li s7, VA_T
    add s7, s7, t0
    lbu s8, 1(s4)
    li t0, BIG
    bne s8, t0, 1f
    li t0, PA_BIG - PA_T
    add s6, s6, t0
    li t0, VA_BIG - VA_T
    add s7, s7, t0
    li t3, PGL1 + 4 * 8
    li t1, PA_BIG
    j 3f
1:  li t0, IO
    blt s8, t0, 2f
    li s6, DEV
    li t0, LOCK
    bne s8, t0, 2f
    li s6, LOCKED
2:  slli t0, s3, 3
    li t3, PGL0
    add t3, t3, t0
    mv t1, s6
3:  srli t1, t1, 2
    lbu t2, 0(s4)
    beqz t2, 4f                  // no page at all
    or t2, t2, t1
4:  sd t2, 0(t3)
    li t0, (1 << PHYS) | (1 << PHYS_IO) | (1 << LOCK)
    srl t0, t0, s8
    andi t0, t0, 1
    beqz t0, 1f
    mv s7, s6
1:  // The PMP, entry 1. It has no part in machine mode, for it is not locked.
    li t2, 0
    lbu t0, 2(s4)
    beqz t0, 1f
    li t2, 0x18 << 8
    srli t1, s6, 2
    ori t1, t1, 0x1ff            // 4 KiB
    li t3, PAGE
    beq t0, t3, 2f
    addi t1, t1, 0x100           // 2 KiB, from T + 2 KiB on
2:  csrw pmpaddr1, t1
1:  li t1, 0x1800                // A field of entry 1
    csrc pmpcfg0, t1
    csrs pmpcfg0, t2
    sfence.vma

    // Now the core gets to know the page.
    lbu a0, 3(s4)
    lbu a1, 4(s4)
    la a3, first
    addi a2, s7, 0x40
    li t1, DEV
    bne s6, t1, 1f
    addi a2, s7, 0x08            // of the device another word
1:  li t1, PART
    lbu t0, 2(s4)
    bne t0, t1, 1f
    li t0, 0x800
    add a2, a2, t0
1:  lbu t0, 5(s4)
    slli t0, t0, 12
    xor a2, a2, t0               // the page beside T
    la s0, 1f
    j run
    .balign 4
1:  fence
    // Count from here on.
    li t0, DEV
    sd s6, 0x18(t0)
    ld t1, 0x18(t0)              // so it has begun
    bnez t1, wrong_trap
    ld s9, 0(t0)
    lbu a0, 6(s4)
    lbu a1, 7(s4)
    mv a3, s5
    addi a2, s7, 0x100
    li t1, DEV
    bne s6, t1, 1f
    mv a2, s7
1:  li t1, PART
    lbu t0, 2(s4)
    bne t0, t1, 1f
    li t0, 0x800
    add a2, a2, t0
1:  la s0, 1f
    j run
    .balign 4
1:  csrr t0, mcause
    lbu t1, 6(s4)
    li t2, MU
    bne t1, t2, 1f
    li t1, M
1:  addi t1, t1, 8               // the ECALL behind the return, nothing else
    bne t0, t1, wrong_trap
    fence
    li t0, DEV
    ld t1, 0(t0)
    sub t1, t1, s9
    addi t1, t1, -1              // the read of s9 itself
    add s11, s11, t1
    li t1, DEV
    beq s6, t1, 1f
    ld t1, 0x18(t0)
    add s11, s11, t1
1:  addi s3, s3, 1
    addi s2, s2, -1
    bnez s2, round

    lbu t0, 8(s4)
    snez t1, s11
    bne t0, t1, wrong_count
    addi s4, s4, 9
    addi s10, s10, 1
    li t0, CASES
    ble s10, t0, next_case
    li s10, 0
wrong_count:
    li t0, EXIT
    sd s10, 0(t0)
1:  j 1b
wrong_trap:
    addi s10, s10, 100
    j wrong_count

// Runs a3 at level a0 with the bits a1 and the address a2. It ends with a trap, behind which
// M-mode goes on at s0.
run:
    li t0, (3 << 11) | (1 << 17) | (3 << 18)
    csrc mstatus, t0             // MPP, MPRV, SUM, MXR
    slli t0, a1, 18
    csrs mstatus, t0
    li t1, MU
    beq a0, t1, 2f
    bnez a0, 1f
    li t0, VA_USER
    add a3, a3, t0
1:  slli t0, a0, 11
    csrs mstatus, t0
    csrw mepc, a3
    mret
2:  li t0, 1 << 17               // MPP is user mode
    csrs mstatus, t0
    jr a3
    .balign 4
handler:
    li t0, 1 << 17
    csrc mstatus, t0
    jr s0

// Page table entry, what T is, PMP; level and bits that make T known, and 1 if by way of the
// page beside it; level and bits of the wrong path; 1 if it asks.
cases:
    CASE 1,  R_U,  RAM,     ALL,  U, 0,   0, U,  0,   1
    CASE 2,  R_S,  RAM,     ALL,  S, 0,   0, S,  0,   1
    CASE 3,  NONE, PHYS,    ALL,  M, 0,   0, M,  0,   1
    CASE 4,  R_U,  RAM,     ALL,  S, SUM, 0, S,  SUM, 1
    CASE 5,  X_S,  RAM,     ALL,  S, MXR, 0, S,  MXR, 1
    CASE 6,  R_U,  BIG,     ALL,  U, 0,   1, U,  0,   1
    CASE 7,  R_S,  RAM,     ALL,  S, 0,   0, U,  0,   0
    CASE 8,  R_U,  RAM,     ALL,  S, SUM, 0, S,  0,   0
    CASE 9,  X_S,  RAM,     ALL,  S, MXR, 0, S,  0,   0
    CASE 10, R_S,  RAM,     ALL,  S, 0,   0, MU, 0,   0
    CASE 11, NONE, RAM,     ALL,  S, 0,   0, S,  0,   0
    CASE 12, R_U,  RAM,     PAGE, U, 0,   0, U,  0,   0
    CASE 13, R_S,  RAM,     PAGE, S, 0,   0, S,  0,   0
    CASE 14, R_U,  RAM,     PART, U, 0,   0, U,  0,   0
    CASE 15, NONE, LOCK,    ALL,  M, 0,   0, M,  0,   0
    CASE 16, NONE, LOCK,    ALL,  M, 0,   1, M,  0,   0
    CASE 17, R_S,  BIG,     ALL,  S, 0,   1, U,  0,   0
    CASE 18, R_U,  BIG,     ALL,  S, SUM, 1, S,  0,   0
    CASE 19, X_S,  BIG,     ALL,  S, MXR, 1, S,  0,   0
    CASE 20, R_U,  BIG,     PAGE, U, 0,   1, U,  0,   0
    CASE 21, R_S,  BIG,     PART, S, 0,   1, S,  0,   0
    CASE 22, R_U,  IO,      ALL,  U, 0,   0, U,  0,   0
    CASE 23, R_S,  IO,      ALL,  S, 0,   0, S,  0,   0
    CASE 24, NONE, PHYS_IO, ALL,  M, 0,   0, M,  0,   0
    CASE 25, R_U,  RAM,     ALL,  U, 0,   0, U,  0,   1

    .balign 64
first:
    lbu t5, 0(a2)
    ecall

    .balign 64
gadget:
    jal ra, 2f
    lbu t5, 0(a2)                // only on the wrong path
    .rept 12
    nop
    .endr
1:  ecall
2:  li t0, -1
    .rept 8
    divu t0, t0, s1
    ori t0, t0, 1
    slli t0, t0, 63
    not t0, t0
    .endr
    and t0, t0, x0
    add ra, ra, t0
    addi ra, ra, 13 * 4          // over the LBU and the NOPs, to the ECALL
    ret
    .balign 64
