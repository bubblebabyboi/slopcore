// Chains behind loads (#190): whoever needs a load may start before it is
// known that the load has its data. If it has not, nothing of it may be seen.
//
// MIX: random addresses, so that loads hit, miss, find part of their bytes in an
// older store or all of them, need a page that another one has replaced, fault
// and read a device. Behind them, without a gap: chains through both ALUs, data
// of a store, branches, a multiply, AMOs and FP.
// RING: pointers in two rings, one that hits and one that mostly misses. Directly
// behind a load: the address of a load, the address of a store, a jump, FP.
// Nothing in it empties the window but a wrong guess.
//   1: the same at full speed and with a FENCE behind each instruction: the
//      registers agree
//   2: and memory
//   3: every load that must fault did, once
// Convention: t0 = test number, exit store 0 = pass.
.equ EXIT, 0x10000000
.equ IRQ_CTL, 0x10000008
.equ ROUNDS, 60
.equ HOT, 0x400                      // bytes: always in the D$
.equ COLD, 0x8000                    // with the rings twice the D$
.equ RINGS, 0x1000 + COLD            // behind that: 8 nodes that hit, then NODES that miss
.equ NODES, 512                      // of 64 bytes: next node, data, function, places for stores
.equ SAME_SET, 0x40000               // pages at this distance share an entry of a TLB with 64

.macro MIX gap
    slli t1, s0, 13                  // a random number
    xor  s0, s0, t1
    srli t1, s0, 7
    xor  s0, s0, t1
    slli t1, s0, 17
    xor  s0, s0, t1
    andi t1, s0, HOT - 8
    add  t1, t1, s3                  // t1: hits
    srli t2, s0, 20
    and  t2, t2, s5
    add  t2, t2, s4                  // t2: often misses
    srli t4, s0, 30
    and  t4, t4, s5
    add  t4, t4, s4                  // t4: the same, for FP
    srli t3, s0, 40
    andi t3, t3, HOT - 8
    add  t3, t3, s6                  // t3: takes the entry of the page of t1
    \gap
    // A chain, an address behind it, and one behind that.
    ld   a0, 0(t2)
    \gap
    add  a1, a0, s2
    \gap
    xor  a2, a1, a0
    \gap
    sub  s2, a2, s0
    \gap
    andi a3, s2, HOT - 8
    \gap
    add  a3, a3, s3
    \gap
    ld   a4, 0(a3)
    \gap
    andi a4, a4, HOT - 8
    \gap
    add  a4, a4, s3
    \gap
    lbu  a5, 3(a4)
    \gap
    add  s2, s2, a5
    \gap
    // Some bytes are in an older store; then all of them.
    sh   s2, 2(t1)
    \gap
    ld   a0, 0(t1)
    \gap
    addi a1, a0, 1
    \gap
    xor  s2, s2, a1
    \gap
    sd   s2, 0(t1)
    \gap
    lw   a2, 4(t1)
    \gap
    add  s2, s2, a2
    \gap
    // Address and data of a store from one load, and data alone.
    ld   a0, 0(t3)
    \gap
    andi a1, a0, HOT - 8
    \gap
    add  a1, a1, s3
    \gap
    sd   a0, 0(a1)
    \gap
    ld   a2, 0(t2)
    \gap
    sw   a2, 4(t3)
    \gap
    // Branches. The first one has another load behind it on both ways.
    ld   a0, 0(t2)
    \gap
    andi a0, a0, 1
    \gap
    beqz a0, 1f
    ld   s2, 0(t1)
    \gap
1:  lw   a1, 0(a3)
    \gap
    bltz a1, 2f
    xori s2, s2, 0x55
    \gap
    // A load that faults, one from a device.
2:  lw   a0, 1(t1)
    \gap
    add  a1, a0, s2
    \gap
    slli a1, a1, 1
    \gap
    xor  s2, s2, a1
    \gap
    lw   a0, 0(s8)
    \gap
    add  s2, s2, a0
    \gap
    // Units that take several cycles, and the results of an AMO.
    ld   a0, 0(t1)
    \gap
    mul  a1, a0, s0
    \gap
    add  s2, s2, a1
    \gap
    amoadd.d a2, s0, (a3)
    \gap
    xor  s2, s2, a2
    \gap
    fld  fa0, 0(t4)
    \gap
    fadd.d fa2, fa0, fa0
    \gap
    fmv.x.d a0, fa0
    \gap
    xor  s2, s2, a0
    \gap
    fsd  fa2, 8(a3)
    \gap
    fsd  fa0, 0(t1)
    \gap
    fld  fa1, 0(t1)
    \gap
    fmv.x.d a0, fa1
    \gap
    xor  s2, s2, a0
    \gap
    sd   s2, 0(t2)
    \gap
.endm

.macro RING gap
    // s7: the ring that misses, a7: the one that hits
    ld   s7, 0(s7)
    \gap
    ld   s7, 0(s7)                   // address of a load
    \gap
    ld   a0, 8(s7)
    \gap
    add  a1, a0, s2
    \gap
    mul  a2, a1, a0
    \gap
    add  s2, s2, a2
    \gap
    ld   a7, 0(a7)
    \gap
    ld   a3, 0(a7)
    \gap
    sd   s2, 24(a3)                  // address of a store
    \gap
    lw   a4, 28(a3)
    \gap
    add  s2, s2, a4
    \gap
    sb   s2, 24(a3)
    \gap
    ld   a5, 24(a3)                  // one byte is in a store, the others in the one before
    \gap
    sd   a5, 32(a7)
    \gap
    ld   a6, 0(s7)
    \gap
    sd   a5, 32(a6)                  // the same behind a miss
    \gap
    ld   a6, 16(a7)
    \gap
    jalr ra, a6                      // a jump
    \gap
    // The same with a line that is not on its way yet: if the jump before was a wrong
    // guess, nothing goes on until all other lines are there.
    ld   s7, 0(s7)
    \gap
    ld   s7, 0(s7)
    \gap
    ld   a6, 16(s7)
    \gap
    jalr ra, a6
    \gap
    ld   s7, 0(s7)
    \gap
    fld  fa0, 8(s7)                  // FP
    \gap
    fadd.d fa1, fa0, fa0
    \gap
    fsd  fa1, 40(s7)
    \gap
    sw   s2, 40(a7)
    \gap
    fld  fa2, 40(a7)
    \gap
    fadd.d fa3, fa2, fa1
    \gap
    fmv.x.d a0, fa3
    \gap
    xor  s2, s2, a0
    \gap
.endm

// From the same memory: ROUNDS of each kind, then a sum over memory.
.macro RUN gap
    jal  ra, fill
    li   s1, ROUNDS
1:  MIX  \gap
    addi s1, s1, -1
    bnez s1, 1b
    li   s1, ROUNDS
1:  RING \gap
    addi s1, s1, -1
    bnez s1, 1b
    jal  ra, hash
.endm

    .text
    .globl _start
_start:
    la   t1, handler
    csrw mtvec, t1
    li   t1, -1
    csrw pmpaddr0, t1
    li   t1, 0x1f
    csrw pmpcfg0, t1
    li   t1, 0x6000                  // f registers
    csrs mstatus, t1
    la   s3, memory                  // on a page of its own
    li   t1, 0x1000
    add  s4, s3, t1
    li   s5, COLD - 8
    li   t1, SAME_SET
    add  s6, s3, t1
    li   s8, IRQ_CTL
    li   s9, 0                       // faults

    RUN
    mv   s10, s2
    mv   s11, s7
    RUN  fence
    li   t0, 1
    bne  s2, s10, fail
    li   t0, 2
    bne  s7, s11, fail
    li   t0, 3
    li   t1, 2 * ROUNDS
    bne  s9, t1, fail
    li   t0, 0
fail:
    li   t1, EXIT
    sw   t0, 0(t1)
1:  j    1b

// The functions of the nodes: another value each, so that a wrong one is seen.
.macro FUNCTION n
    .balign 16
    slli s2, s2, 1
    addi s2, s2, \n
    ret
.endm
    .balign 16
functions:
    FUNCTION 1
    FUNCTION 3
    FUNCTION 5
    FUNCTION 7

// The same start for both: memory, s0, s2 and the places in the rings.
fill:
    li   s0, 88172645463325252
    li   s2, 0
    li   t3, 0x9e3779b97f4a7c15
    mv   t4, t3
    mv   t1, s3
    li   t2, RINGS + 64 * (8 + NODES)
    add  t2, t2, s3
1:  sd   t4, 0(t1)
    add  t4, t4, t3
    addi t1, t1, 8
    bltu t1, t2, 1b
    mv   t1, s6
    addi t2, s6, HOT
1:  sd   t4, 0(t1)
    add  t4, t4, t3
    addi t1, t1, 8
    bltu t1, t2, 1b
    // Node i leads to 5 * i + 1: that goes through all of them.
    li   a7, RINGS
    add  a7, a7, s3
    addi s7, a7, 8 * 64
    mv   t1, a7
    li   t2, 8 - 1
    j    3f
2:  mv   t1, s7
    li   t2, NODES - 1
3:  mv   t5, t1                      // node i
    li   t3, 0                       // i
4:  slli t4, t3, 2
    add  t4, t4, t3
    addi t4, t4, 1
    and  t4, t4, t2
    slli t4, t4, 6
    add  t4, t4, t1
    sd   t4, 0(t5)
    la   a0, functions
    andi a1, t4, 3 << 6
    srli a1, a1, 2
    add  a0, a0, a1
    sd   a0, 16(t5)
    addi t5, t5, 64
    addi t3, t3, 1
    bleu t3, t2, 4b
    beq  t1, a7, 2b
    ret

// s7: a sum over memory, in which the order counts
hash:
    li   s7, 0
    mv   t1, s3
    li   t2, RINGS + 64 * (8 + NODES)
    add  t2, t2, s3
1:  ld   t3, 0(t1)
    slli t4, s7, 5
    add  s7, s7, t4
    xor  s7, s7, t3
    addi t1, t1, 8
    bltu t1, t2, 1b
    mv   t1, s6
    addi t2, s6, HOT
1:  ld   t3, 0(t1)
    slli t4, s7, 5
    add  s7, s7, t4
    xor  s7, s7, t3
    addi t1, t1, 8
    bltu t1, t2, 1b
    ret

// The misaligned load: its register gets a value that depends on the count.
    .balign 4
handler:
    csrr t5, mcause
    li   t6, 4
    bne  t5, t6, 1f
    addi s9, s9, 1
    slli a0, s0, 3
    csrr t5, mepc
    addi t5, t5, 4
    csrw mepc, t5
    mret
1:  li   t1, EXIT
    li   t0, 99
    sw   t0, 0(t1)
1:  j    1b

    .bss
    .balign 4096
memory:
