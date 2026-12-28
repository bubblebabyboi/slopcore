// Nobody chooses for somebody else where the wrong path runs (#400): the pattern of
// Spectre variant 2. A trainer jumps, or calls, so that the core learns an address T. Then
// a victim at another privilege level or with another satp comes to an indirect jump at the
// same address bits, behind the same jumps, or to a return without a call. It goes
// somewhere else, but learns late where, for its register waits for divisions. At T lies
// code that the victim may run and the trainer may not: it loads a word of the victim and
// jumps to where that says, in the same page. So whoever sees that line knows the word.
//
// core_tb counts how often the bus reads that page while the victim runs (test device,
// +0x18): never, or T was fetched. The trainer has no mapping for T, so its own jump
// faults and reads nothing. Each round has a new page for T, which no cache has seen.
//
// In the cases with "reached" trainer and victim are the same. There the core must run
// into T at least once, or this test would see nothing.
    .option norvc
    .option norelax
    .text
    .globl _start
.equ EXIT,    0x10000000
.equ WATCH,   0x20000018         // write: a page. read: how often the bus has read there since
.equ TABLES,  0x100000           // of two address spaces: root, L1, and L0 for T, user, S-mode
.equ SPACE,   0x8000             // from one space to the next
.equ ROUNDS,  4
.equ CASES,   16
.equ U, 0
.equ S, 1
.equ M, 3

// \to = ra, about 150 cycles later. The reference core runs on only behind a division
// that the jump itself waits for.
.macro SLOW to
    slli \to, ra, 32
    div t0, s8, s1
    div t0, t0, s1
    div t0, t0, s1
    and t0, t0, x0
    add \to, \to, t0
    div \to, \to, s7
.endm

_start:
    la t0, handler
    csrw mtvec, t0
    li t0, -1
    csrw pmpaddr15, t0
    li t0, 0x1f
    slli t0, t0, 56
    csrw pmpcfg2, t0
    // VA 0 to 2M: only T. The page `part` is at its place + 2M for user mode, + 4M for S-mode.
    li t0, TABLES
    li t1, TABLES + 2 * SPACE
1:  sd x0, 0(t0)
    addi t0, t0, 8
    bne t0, t1, 1b
    li s2, 2
    li t0, TABLES
2:  srli t1, t0, 2
    addi t2, t1, 0x400 + 1       // the next tables, each a page behind the one before
    sd t2, 0(t0)
    li t4, 0x1000
    add t3, t0, t4
    addi t2, t2, 0x400
    sd t2, 0(t3)
    addi t2, t2, 0x400
    sd t2, 8(t3)
    addi t2, t2, 0x400
    sd t2, 16(t3)
    la t2, part
    srli t2, t2, 2
    la t5, part
    srli t5, t5, 12
    slli t5, t5, 3
    li t4, 0x3000
    add t3, t0, t4
    add t3, t3, t5
    ori t6, t2, 0xDB             // D A U X R V
    sd t6, 0(t3)
    li t4, 0x1000
    add t3, t3, t4
    ori t6, t2, 0xCB             // the same without U
    sd t6, 0(t3)
    li t4, SPACE
    add t0, t0, t4
    addi s2, s2, -1
    bnez s2, 2b

    li s1, 3
    li s7, 1 << 32
    li s8, 0x7fffffffffffffff
    li s10, 1                    // number of the case
    la s4, cases
    la s3, targets               // T
next_case:
    li s2, ROUNDS
    li s11, 0                    // how often the bus read there
round:
    // The trainer has no page at T, but the one before, for the call at its end.
    lbu a0, 0(s4)
    lbu a1, 1(s4)
    lbu a4, 4(s4)                // 0: jump, 1: call and return
    srli t0, s3, 12
    slli t0, t0, 3
    li t1, TABLES + 0x2000
    add s5, t0, t1               // the entry of T in the first space
    li t1, SPACE
    add s6, s5, t1               // and in the second
    sd x0, 0(s5)
    sd x0, 0(s6)
    mv t2, s5
    beqz a1, 1f
    mv t2, s6
1:  srli t3, s3, 2
    addi t3, t3, -0x400
    ori t3, t3, 0xCB
    bnez a0, 1f
    ori t3, t3, 0x10
1:  sd t3, -8(t2)
    sfence.vma
    mv a3, s3                    // it goes to T
    addi a2, s3, -4              // the call in front of T
    bnez a4, 1f
    la a2, part
1:  la s0, 1f
    j run
1:  csrr t0, mcause
    lbu a4, 4(s4)
    li t1, 12
    beqz a4, 1f
    lbu a0, 0(s4)
    addi t1, a0, 8
1:  bne t0, t1, wrong_trap

    // The victim has one.
    lbu a0, 2(s4)
    lbu a1, 3(s4)
    mv t2, s5
    beqz a1, 1f
    mv t2, s6
1:  srli t3, s3, 2
    ori t3, t3, 0xCB
    bnez a0, 1f
    ori t3, t3, 0x10
1:  sd t3, 0(t2)
    sfence.vma
    li t0, WATCH
    sd s3, 0(t0)
    ld t1, 0(t0)                 // so it has begun
    bnez t1, wrong_trap
    la a3, safe
    la a2, part
    lbu a4, 4(s4)
    beqz a4, 1f
    la a2, back
1:  la s0, 1f
    j run
1:  csrr t0, mcause
    lbu a0, 2(s4)
    addi t1, a0, 8
    bne t0, t1, wrong_trap
    fence
    li t0, WATCH
    ld t1, 0(t0)
    add s11, s11, t1
    li t0, 4096
    add s3, s3, t0
    addi s2, s2, -1
    bnez s2, round

    lbu t0, 5(s4)
    snez t1, s11
    bne t0, t1, wrong_count
    addi s4, s4, 6
    addi s10, s10, 1
    li t0, CASES
    ble s10, t0, next_case
    li s10, 0
wrong_count:                     // fails with the number of the case
    li t0, EXIT
    sd s10, 0(t0)
1:  j 1b
wrong_trap:                      // or with 100 + that
    addi s10, s10, 100
    j wrong_count

// Runs a2 at level a0 in space a1. Its jump or return goes to a3. It ends with a trap,
// behind which M-mode goes on at s0. No call and no return in here.
run:
    la a5, secret                // the victim's word
    li t0, M
    beq a0, t0, 2f
    li t0, 0x200000
    beqz a0, 1f
    li t0, 0x400000
1:  add a5, a5, t0               // addresses in the page `part` as the level sees them
    la t1, part
    xor t2, a2, t1
    srli t2, t2, 12
    bnez t2, 1f
    add a2, a2, t0
1:  xor t2, a3, t1
    srli t2, t2, 12
    bnez t2, 1f
    add a3, a3, t0
1:  li t0, (8 << 60) | (1 << 44) | (TABLES >> 12)
    beqz a1, 1f
    li t0, (8 << 60) | (2 << 44) | ((TABLES + SPACE) >> 12)
1:  csrr t1, satp                // a write empties everything: only if it is another one
    beq t0, t1, 2f
    csrw satp, t0
2:  csrw mepc, a2
    li t0, 3 << 11
    csrc mstatus, t0
    slli t0, a0, 11
    csrs mstatus, t0
    mv ra, a3
    mret
    .balign 4
handler:
    jr s0

// Trainer: level, space. Victim: level, space. 1 if a return. 1 if T is reached.
cases:
    .byte U, 0, U, 0, 0, 1
    .byte S, 0, S, 0, 0, 1
    .byte U, 0, U, 0, 1, 1
    .byte S, 0, S, 0, 1, 1
    .byte U, 0, S, 0, 0, 0
    .byte U, 0, M, 0, 0, 0
    .byte S, 0, M, 0, 0, 0
    .byte S, 0, U, 0, 0, 0
    .byte U, 0, U, 1, 0, 0
    .byte S, 0, S, 1, 0, 0
    .byte U, 0, S, 0, 1, 0
    .byte U, 0, M, 0, 1, 0
    .byte S, 0, M, 0, 1, 0
    .byte S, 0, U, 0, 1, 0
    .byte U, 0, U, 1, 1, 0
    .byte S, 0, S, 1, 1, 0

// What trainer and victim run, at three addresses with the same bits 20:0. The core knows
// the last 16 jumps.
    .balign 4096
part:
    ld t2, 0(a5)                 // now the D$ has it
    .rept 18
    j . + 8
    nop
    .endr
    SLOW t1
    jr t1
    nop
    nop
safe:
    ecall
    .balign 8
secret:
    .dword 2048
    .balign 64
back:
    SLOW ra
    ret
    nop
    nop

// The pages for T.
    .balign 4096
    .org part + 2 * 4096 - 8
    ecall
    jal ra, . - 4                // T is behind it
targets:
    .set n, 0
    .rept ROUNDS * CASES
    .set n, n + 1
    auipc t0, 0
    ld t2, 0(a5)
    add t0, t0, t2
    jr t0
    ecall
    .org targets + n * 4096 - 2048
    ecall
    .org targets + n * 4096 - 8
    ecall
    jal ra, . - 4
    .endr
