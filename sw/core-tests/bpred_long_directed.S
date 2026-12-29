// Direction predictor (#171): loops of 10, 40 and 100 rounds. Inside a loop the last
// branches all went the same way, so only a history that reaches back to the last exit says
// when the next one comes. The four tables see 6, 17, 47 and 130 branches: each loop needs
// a longer one, and the longest loop the last.
// First all three run often enough to learn. Then the wrong guesses count: 2 with empty
// tables, and 43 with only the two tables of 11 and 64 branches that there were before. The
// branch of a round comes many cycles behind the one before, so the tables have answered.
// (The lengths matter: the two longest histories are folded into 13 bits, and there two exits
// cancel if a multiple of 13 branches lies between them. With 12 rounds in the first loop
// the predictor therefore never learns the exit of the last one.)
// t0 = 1: too many wrong guesses; exit store 0 = pass.
.equ WARM, 40
.equ ROUNDS, 40
.equ LIMIT, ROUNDS / 2

.macro LOOP n
    li t1, \n
1:  .rept 4
    mul t2, t2, t1                   // one after the other
    .endr
    addi t1, t1, -1
    bnez t1, 1b
.endm

    .text
    .globl _start
_start:
    li t1, 2                         // wrong guesses
    csrw mhpmevent3, t1
    li t2, 3
    li s1, WARM
    call rounds
    csrw mhpmcounter3, zero
    li s1, ROUNDS
    call rounds
    .rept 12
    nop
    .endr
    csrr s2, mhpmcounter3
    li t0, 0
    li t1, LIMIT
    bleu s2, t1, 1f
    li t0, 1
1:  li t1, 0x10000000
    sd t0, 0(t1)
1:  j 1b

rounds:
    LOOP 10
    LOOP 40
    LOOP 100
    addi s1, s1, -1
    bnez s1, rounds
    ret
