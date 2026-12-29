// Bare-only core (SLOP_MMU=0). An Sv39 probe with an invalid root must
// leave instruction fetch and data accesses physical. PMP still applies
// to S/U and MPRV, and TVM still controls S-mode satp and SFENCE.VMA.
// Exit store 0 = pass, else t0 = failing test number.
    .option norvc
    .text
    .globl _start
    .equ MPRV, 1 << 17
    .equ TVM, 1 << 20

// Trap at exactly the expected instruction, cause and privilege. ECALL
// returns control to the M-mode test, all other traps resume via MRET.
    .macro expect cause, insn:vararg
    li s1, \cause
    la s0, 1f
1:  \insn
    j fail
    .endm

    .macro enter mode, flags=0
    li s2, \mode
    li t1, (\mode << 11) | \flags
    csrw mstatus, t1
    la t1, 1f
    csrw mepc, t1
    mret
1:
    .endm

_start:
    li t0, 1
    li s0, -1
    la t1, trap
    csrw mtvec, t1
    la a0, denied
    la a1, allowed
    srli t1, a0, 2
    csrw pmpaddr0, t1
    li t1, -1
    csrw pmpaddr1, t1
    li t1, 0x1f18                  // deny one dword, allow everything else
    csrw pmpcfg0, t1
    ld t1, 0(a0)                   // M bypasses the unlocked entry
    li t2, 42
    bne t1, t2, fail

    li t1, 21                      // ITlbMiss, DTlbMiss, Tlb2Hit
    csrw mhpmevent3, t1
    li t1, 22
    csrw mhpmevent4, t1
    li t1, 25
    csrw mhpmevent5, t1
    csrw mhpmcounter3, zero
    csrw mhpmcounter4, zero
    csrw mhpmcounter5, zero

    li t0, 2
    la t1, root
    srli t1, t1, 12
    li a2, 0x8123400000000000      // Sv39, nonzero ASID
    or a2, a2, t1
    li t1, TVM
    csrw mstatus, t1
    csrrw t1, satp, a2
    bnez t1, fail
    sfence.vma
    csrr t1, satp
    bnez t1, fail

    li t0, 3
    li s2, 3
    // A cached permission for the low address must never allow a high alias.
    la t4, root                   // fully allowed, page aligned
    li t3, 1 << 56
    or t3, t3, t4
    ld t1, 0(t4)
    expect 5, ld t1, 0(t3)
    sd zero, 0(t4)                // a trap can clear the last lookup
    expect 7, sd zero, 0(t3)
    li t1, MPRV | (1 << 11)        // data as S
    csrw mstatus, t1
    ld t1, 0(a1)
    li t2, 19
    bne t1, t2, fail
    expect 5, ld t1, 0(a0)
    csrw mstatus, zero

    li t0, 4
    enter 1
    csrw satp, a2
    sfence.vma a1, a2
    csrr t1, satp
    bnez t1, fail
    li t1, 73
    sd t1, 0(a1)
    expect 5, ld t1, 0(a0)
    expect 9, ecall

    li t0, 5
    enter 1, TVM
    expect 2, csrr t1, satp
    expect 2, csrw satp, a2
    expect 2, sfence.vma
    expect 9, ecall

    li t0, 6
    enter 0
    ld t1, 0(a1)
    li t2, 73
    bne t1, t2, fail
    expect 7, sd zero, 0(a0)
    expect 2, csrr t1, satp
    expect 2, csrw satp, a2
    expect 2, sfence.vma
    expect 8, ecall

    li t0, 7
    ld t1, 0(a0)
    li t2, 42
    bne t1, t2, fail
    csrr t1, mhpmcounter3
    bnez t1, fail
    csrr t1, mhpmcounter4
    bnez t1, fail
    csrr t1, mhpmcounter5
    bnez t1, fail
    li t0, 0
fail:
    li t1, 0x10000000
    sd t0, 0(t1)
1:  j 1b

    .balign 4
trap:
    csrr t1, mepc
    bne t1, s0, fail
    csrr t1, mcause
    bne t1, s1, fail
    csrr t1, mstatus
    srli t1, t1, 11
    andi t1, t1, 3
    bne t1, s2, fail
    addi s0, s0, 8                 // skip the probe and j fail
    li t1, 8
    bgeu s1, t1, from_ecall
    csrw mepc, s0
    mret
from_ecall:
    jr s0

    .data
    .balign 8
denied:  .dword 42
allowed: .dword 19
    .balign 4096
root:    .zero 4096
