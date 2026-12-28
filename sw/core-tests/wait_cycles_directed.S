// What must not wait longer than it has to (#399), measured with mcycle on lines that are in
// the cache:
//  1: a compare and swap as the kernel's cmpxchg(), one after another
//  2: LR, an addition and SC, one after another
//  3: the same, and in between loads of another line
//  4: an AMO, and an addition that needs its result
//  5: a list over 128 pages of 4 KiB: each load needs the one before
//  6: the same in pages of 2 MiB: 128 times 4 KiB of one
// Most cycles for one round are given below. Only for the out-of-order core (the list "own" in
// sim/ooo_tests.txt). t0 = test number; exit store 0 = pass.
    .option norvc
    .text
    .globl _start

.equ ROOT,  0x100000
.equ L1,    0x101000            // 1 GiB from VA on: pages of 2 MiB, but the last entry is
.equ L0,    0x102000            // a table: pages of 4 KiB
.equ FRAME, 0x400000            // all pages are here. Nothing else is, so every load gives 0
.equ VA,    0x40000000
.equ SMALL, VA + 511 * 0x200000
.equ PAGES, 128
.equ RW,    0xC7                // V R W A D
.equ MPRV,  1 << 17
.equ ROUNDS, 256

// From here to TOOK: mcycle. The code before it is done first.
.macro BEGIN
    fence
    csrr s10, mcycle
.endm
.macro TOOK most
    csrr s11, mcycle
    sub s11, s11, s10
    li t1, (\most) * ROUNDS
    bgtu s11, t1, fail
.endm
// The same code runs twice, and the second time counts.
.macro TWICE
    li s9, 2
9:  li s8, ROUNDS
    BEGIN
.endm
.macro AGAIN most
    addi s8, s8, -1
    bnez s8, 1b
    addi s9, s9, -1
    bnez s9, 9b
    TOOK \most
.endm

_start:
    la t1, fail
    csrw mtvec, t1
    li t1, -1
    csrw pmpaddr0, t1
    li t1, 0x1f
    csrw pmpcfg0, t1
    li t1, 3 << 11
    csrc mstatus, t1
    li t1, 1 << 11              // MPP = S
    csrs mstatus, t1
    li a0, FRAME + 0x100000
    li a5, FRAME + 0x100080

    li t0, 1
    li a1, 0
    TWICE
    .balign 32
1:  lr.d a3, (a0)
    bne a3, a1, 2f
    sc.d.rl a4, a1, (a0)
    bnez a4, 1b
    fence rw, rw
2:  AGAIN 20

    li t0, 2
    TWICE
    .balign 32
1:  lr.d a3, (a0)
    addi a3, a3, 1
    sc.d a4, a3, (a0)
    bnez a4, 1b
    AGAIN 19

    li t0, 3
    TWICE
    .balign 32
1:  lr.d a3, (a0)
    addi a3, a3, 1
    sc.d a4, a3, (a0)
    bnez a4, 1b
    ld a6, 0(a5)
    add a6, a6, a4
    AGAIN 20

    li t0, 4
    TWICE
    .balign 32
1:  amoadd.d a3, a1, (a0)
    add a1, a3, a1
    xor a1, a1, a1
    AGAIN 10

    li t1, (L1 >> 2) | 1
    li t2, ROOT + 8 * (VA >> 30)
    sd t1, 0(t2)
    li t1, (FRAME >> 2) | RW
    li t2, L1
    li t3, L0
    li t4, PAGES
1:  sd t1, 0(t2)
    sd t1, 0(t3)
    addi t2, t2, 8
    addi t3, t3, 8
    addi t4, t4, -1
    bnez t4, 1b
    li t1, (L0 >> 2) | 1
    li t2, L1 + 511 * 8
    sd t1, 0(t2)
    li t1, (8 << 60) | (ROOT >> 12)
    csrw satp, t1
    sfence.vma

    li t0, 5
    li a1, SMALL
    li a2, 4096
    li a4, 7
    jal ra, list
    li t0, 6
    li a1, VA
    li a2, 4096
    li a4, 6
    jal ra, list

    li t0, 0
fail:
    li t1, MPRV
    csrc mstatus, t1
    li t1, 0x10000000
    sd t0, 0(t1)
1:  j 1b

// PAGES loads from a1 on, a2 apart, and two words further in each page, so that they are not
// all in one line. The fourth time they may take a4 cycles each.
list:
    li s9, 4
    li t1, MPRV
    csrs mstatus, t1
2:  mv t2, a1
    li t3, PAGES
    li a3, 0
    BEGIN
    .balign 32
1:  ld t4, 0(t2)
    add t2, t2, a2
    add t2, t2, t4
    addi t2, t2, 16
    addi t3, t3, -1
    bnez t3, 1b
    csrr s11, mcycle
    addi s9, s9, -1
    bnez s9, 2b
    csrc mstatus, t1
    sub s11, s11, s10
    li t2, PAGES
    mul t2, t2, a4
    bgtu s11, t2, fail
    ret
