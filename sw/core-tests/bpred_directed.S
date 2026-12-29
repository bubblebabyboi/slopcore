// Direction predictor (#180): branches that can only be guessed from the
// branches before them, with everything in between that makes the core
// throw away guessed instructions.
//
// A 3-bit shift register gives the bits: a sequence that repeats after 7
// steps. Each site branches on two of its bits (A, B), then something
// happens, then two more branches follow (C on the bit of A; D on A
// exclusive-or B). One counter per branch gets about half of them wrong.
// With the right history the predictor knows them all after some rounds,
// so in the later rounds few wrong guesses are left: 3 with empty tables, and 245 on the
// reference core. With random tables (core-xinit) branches can keep taking an entry from
// each other, so the limit is far higher. (Every simulation also checks the history
// itself, in every cycle: slop_bpred.sv.)
//   1: the branches went where the bits say (a sum without branches agrees)
//   2: every trap came, and interrupts too
//   3: few wrong guesses in the later rounds
// Convention: t0 = test number, exit store 0 = pass.
.equ EXIT, 0x10000000
.equ IRQ_CTL, 0x10000008             // bit 3: machine software interrupt
.equ STEPS, 7                        // of the shift register until it repeats
.equ TAPS, 6
.equ WARM, 60                        // times it repeats, to learn
.equ ROUNDS, 60                      // and while wrong guesses count
.equ LIMIT, 1722                     // wrong guesses in them: 10% of 17,220

.macro STEP                          // s0: 1 to 7
    slli t1, s0, 63
    srai t1, t1, 63
    andi t1, t1, TAPS
    srli s0, s0, 1
    xor  s0, s0, t1
.endm

// Two branches, the event, two branches. The nops move them against the
// 8 bytes of a fetch: together, apart, and across two of them.
.macro SITE nops, event:vararg
    STEP
    STEP
    andi a0, s0, 1
    andi a1, s0, 2
    srli a2, a1, 1
    xor  a2, a2, a0
    add  s4, s4, a0
    add  s4, s4, a1
    add  s4, s4, a2
    .balign 8
    .rept \nops
    c.nop
    .endr
    c.beqz a0, 1f
    addi s3, s3, 1
1:  c.beqz a1, 1f
    addi s3, s3, 2
1:  \event
    beqz a0, 1f
    c.nop
1:  c.beqz a2, 1f
    addi s3, s3, 1
1:
.endm

    .text
    .globl _start
_start:
    la t1, handler + 1               // vectored
    csrw mtvec, t1
    li t1, -1
    csrw pmpaddr0, t1
    li t1, 0x1f
    csrw pmpcfg0, t1
    li s0, 1                         // the shift register
    li s3, 0                         // sum by branches
    li s4, 0                         // sum without
    li s5, 0                         // exceptions
    li s6, 0                         // interrupts
    li s7, IRQ_CTL
    li s8, 1 << 56                   // no such address: access fault
    li s9, 8
    la s11, value
    li t1, 8
    csrw mie, t1
    csrsi mstatus, 8
    li s1, WARM * STEPS
    call rounds
    li t1, 2                         // wrong guesses
    csrw mhpmevent3, t1
    csrw mhpmcounter3, zero
    li s1, ROUNDS * STEPS
    call rounds
    .rept 12
    nop
    .endr
    csrr s2, mhpmcounter3

    li t0, 1
    bne s3, s4, fail
    li t0, 2
    li t1, (WARM + ROUNDS) * STEPS * 5
    bne s5, t1, fail
    beqz s6, fail
    li t0, 3
    li t1, LIMIT
    bgtu s2, t1, fail
    li t0, 0
fail:
    li t1, EXIT
    sd t0, 0(t1)
1:  j 1b

    .balign 64
rounds:
    SITE 0, nop
    SITE 1, ecall
    SITE 2, fence.i
    SITE 3, .word 0                  // illegal instruction
    SITE 0, ld t2, 0(s8)             // traps behind a memory access
    SITE 1, csrw mscratch, s0        // a CSR write: fetch starts again
    SITE 2, sd t2, 0(s8)
    SITE 3, .word 0x00100073         // ebreak
    SITE 0, sw s9, 0(s7)             // interrupt, some cycles later
    SITE 1, divu t2, s4, s9          // EX waits
    c.addi s1, -1
    c.beqz s1, 1f
    j rounds
1:  ret

// Vectored, so without a branch: the branches behind a trapping
// instruction keep their place in the history when they run again.
    .balign 256
    .option push
    .option norvc
handler:
    j exception
    .rept 2
    j fail
    .endr
interrupt:                           // 3: machine software
    addi s6, s6, 1
    sw zero, 0(s7)
    lw zero, 0(s11)
    mret
exception:
    addi s5, s5, 1
    csrr t3, mepc
    addi t3, t3, 4
    csrw mepc, t3
    mret
    .option pop

    .balign 8
value: .dword 0
