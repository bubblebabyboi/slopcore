// The instruction cache holds 64 KiB: 56 KiB of code, seven lines for each set, run
// twice. The second time nothing is missing. (The eighth line of a set is for the
// code around it.) Without caches there are no misses at all.
// t0 = test number; exit store 0 = pass.
    .option norvc
    .text
    .globl _start
.equ LINES, 896

_start:
    li t0, 1
    li t1, 1 << 3                     // counter 3
    csrs mcountinhibit, t1
    li t2, 17                         // ICacheMiss
    csrw mhpmevent3, t2
    li s0, 2
again:
    csrw mhpmcounter3, x0
    csrc mcountinhibit, t1
    j lines
    .balign 64
back:
    csrs mcountinhibit, t1
    csrr a0, mhpmcounter3
    addi s0, s0, -1
    beqz s0, 2f
    mv s1, a0                         // the first time
    j again

2:  beqz s1, pass                     // no cache
    li a1, LINES - 16                 // guesses may bring in a few lines early,
    blt s1, a1, fail
    li t0, 2
    li a1, 16                         // or a few others
    bge a0, a1, fail
pass:
    li t1, 0x10000000
    sd x0, 0(t1)
1:  j 1b
fail:
    li t1, 0x10000000
    sd t0, 0(t1)
1:  j 1b

    .balign 64
lines:
    .rept LINES - 1
    j . + 64
    .balign 64
    .endr
    j back
