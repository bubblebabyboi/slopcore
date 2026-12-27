// The queue of the front end is full when a jump turns out to lead somewhere else
// than its tables say (#155). The program swaps the target of one C.J, so the tables
// always know the other one. In front of it are slow divides and a call to a new
// place, a wrong guess: nothing leaves the queue until they are done, and it fills up
// with the instructions between the call and the C.J, 0 to 63 of them.
    .equ EXIT, 0x10000000
    .text
    .globl _start

// 79 C.ADDI and a C.J, 20 doublewords
.macro BLOCK name, to
    .balign 8
\name\()_run:
    .rept 79
    c.addi s2, 1
    .endr
\name\()_jump:
    c.j \name\()_\to
    .rept 9
    c.addi s3, 1                // never
    .endr
\name\()_a:
    c.addi s4, 1
    c.jr ra
\name\()_b:
    c.addi s5, 1
    c.jr ra
.endm

    .option push
    .option norelax
_start:
    la t1, fail
    csrw mtvec, t1
    la s6, x_jump
    la s7, y_jump
    lhu s8, 0(s6)               // C.J to a
    lhu s9, 0(s7)               // C.J to b
    li s10, 4                   // rounds
round:
    li s11, 0                   // instructions in front of the C.J
trial:
    // The other target
    andi t1, s11, 1
    andi t2, s10, 1
    xor s0, t1, t2              // 0: to a
    mv t3, s8
    beqz s0, 1f
    mv t3, s9
1:  sh t3, 0(s6)
    fence.i
    li s2, 0
    li s3, 0
    li s4, 0
    li s5, 0
    slli t1, s11, 1
    sub t0, s6, t1
    li a0, -1
    li a1, 3
    .rept 4
    divu a0, a0, a1
    .endr
    jalr ra, 0(t0)
    // What ran?
    li a7, 1
    bne s2, s11, bad
    li a7, 2
    bnez s3, bad
    li a7, 3
    bne s5, s0, bad
    li a7, 4
    xori t1, s0, 1
    bne s4, t1, bad
    addi s11, s11, 1
    li t1, 64
    blt s11, t1, trial
    addi s10, s10, -1
    bnez s10, round
    li t1, EXIT
    sd x0, 0(t1)
1:  j 1b
    .balign 4
fail:
    li a7, 9
bad:
    li t1, EXIT
    sd a7, 0(t1)
1:  j 1b

    BLOCK x, a
    BLOCK y, b
    .option pop
