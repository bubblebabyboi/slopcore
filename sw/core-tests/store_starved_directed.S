// Loads that try again and again must leave a cycle for the store they wait for.
//
// A divide holds back a store of one byte. The loads behind it read that byte and
// seven others, so they have to wait until the store is in the cache, and the
// data of a second store come from the first of these loads. If the loads and the
// data of that store woke each other, the loads would take every cycle of the
// cache, and the first store would never get in (review of the early wakeup, #343).
//   1 to 4: the last load has the byte of the store, with 5 to 8 loads
// It fails by not ending. Convention: t0 = test number, exit store 0 = pass.
.equ EXIT, 0x10000000

.macro ROUNDS test, loads
    li   t0, \test
    li   s1, 20
1:  div  t3, s2, s3                  // nothing behind it commits for a while
    sb   s4, 1(s0)
    ld   a0, 0(s0)
    sd   a0, 64(s0)
    .rept \loads - 1
    ld   a1, 0(s0)
    .endr
    srli a1, a1, 8
    xor  a1, a1, s4
    andi a1, a1, 0xff
    bnez a1, fail
    add  s4, s4, t3
    addi s4, s4, 1
    addi s1, s1, -1
    bnez s1, 1b
.endm

    .text
    .globl _start
_start:
    li   t1, -1
    csrw pmpaddr0, t1
    li   t1, 0x1f
    csrw pmpcfg0, t1
    la   s0, memory
    sd   s0, 0(s0)                   // page and lines are there
    ld   t2, 0(s0)
    ld   t2, 64(s0)
    fence
    li   s2, 0x7fffffffffffffff
    li   s3, 3
    li   s4, 0x5a
    ROUNDS 1, 5
    ROUNDS 2, 6
    ROUNDS 3, 7
    ROUNDS 4, 8
    li   t0, 0
fail:
    li   t1, EXIT
    sw   t0, 0(t1)
1:  j    1b

    .bss
    .balign 4096
memory:
