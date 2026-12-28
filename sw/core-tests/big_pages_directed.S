// Pages of 2 MiB in the load pipe of the out-of-order core (#399). It keeps them in a table
// of 32 blocks beside its small TLB, so that a page whose block is there needs no question.
// Of that the program must see nothing:
//  1: 64 blocks, two for each place of the table, and in each of them four pages: loads one after
//     another, loads that need the one before, and stores with a load behind them.
//  2: a block without D: loads bring it in. The first store sets D in its PTE, and the loads
//     and stores of other pages of the block behind it get their data.
//  3: a block gets another frame: SFENCE.VMA with an address in another of its pages, and without.
//  4: a block becomes a table with pages of 4 KiB, one in another frame and one that is not there.
//  5: the PMP denies 4 bytes in the middle of a block that has been used: only these trap, and
//     when it allows them again, nothing does.
//  6: a block of the user with SUM on and off, one that can only be executed with MXR on and off,
//     each time after a load that was allowed.
//  7: a block that can only be read: loads, then a store traps.
//  8: another address space maps the same blocks to other frames.
// M runs it, with the translation of S (mstatus.MPRV) for the accesses in question.
// t0 = test number; exit store 0 = pass.
    .option norvc
    .text
    .globl _start

.equ ROOT,  0x100000
.equ ROOT2, 0x101000            // the other address space
.equ L1,    0x102000            // 1 GiB from VA on
.equ L1_2,  0x103000
.equ L0,    0x104000            // for part 4
.equ F0,    0x400000            // frames of 2 MiB. In each of them the pages 0, 5, 256 and 511
.equ F1,    0x600000            // say in their word 2 which they are
.equ VA,    0x40000000
.equ BLOCK, 0x200000
.equ V,     1
.equ R,     2
.equ W,     4
.equ X,     8
.equ U,     16
.equ A,     64
.equ D,     128
.equ MPRV,  1 << 17
.equ SUM,   1 << 18
.equ MXR,   1 << 19

// Block n of VA is at frame, in this table.
.macro MAP table, n, frame, flags
    li t1, ((\frame) >> 2) | V | (\flags)
    li t2, (\table) + 8 * (\n)
    sd t1, 0(t2)
.endm
.macro ON bits
    li t6, \bits
    csrs mstatus, t6
.endm
.macro OFF bits
    li t6, \bits
    csrc mstatus, t6
.endm
// Loads of the four pages of a block, whose frame says `from`.
.macro BLOCK_IS n, from
    li a0, VA + (\n) * BLOCK
    li a1, (\from) >> 12
    jal ra, block_is
.endm
// The next access traps with this cause, or not (0).
.macro CAUSE want
    li t5, \want
    bne s11, t5, fail
    li s11, 0
.endm

_start:
    la t1, trap
    csrw mtvec, t1
    li s11, 0
    li t1, -1
    csrw pmpaddr2, t1
    li t1, 0x1f << 16           // entry 2: everything. 0 and 1 are for part 5
    csrw pmpcfg0, t1
    li t1, 3 << 11
    csrc mstatus, t1
    li t1, 1 << 11              // MPP = S
    csrs mstatus, t1
    // The frames
    li t1, F0
    li t2, 2
1:  srli t3, t1, 12
    sd t3, 16(t1)
    li t4, 5 * 4096
    add t4, t4, t1
    addi t3, t3, 5
    sd t3, 16(t4)
    li t4, 256 * 4096
    add t4, t4, t1
    addi t3, t3, 251
    sd t3, 16(t4)
    li t4, 511 * 4096
    add t4, t4, t1
    addi t3, t3, 255
    sd t3, 16(t4)
    li t3, F1 - F0
    add t1, t1, t3
    addi t2, t2, -1
    bnez t2, 1b
    // The tables: the even blocks are F0, the odd ones F1. In the other space it is the
    // other way round.
    li t1, (L1 >> 2) | V
    li t2, ROOT + 8
    sd t1, 0(t2)
    li t1, (L1_2 >> 2) | V
    li t2, ROOT2 + 8
    sd t1, 0(t2)
    li t1, L1
    li t2, L1_2
    li t3, (F0 >> 2) | V | R | W | A | D
    li t4, (F1 >> 2) | V | R | W | A | D
    li t5, 32
2:  sd t3, 0(t1)
    sd t4, 8(t1)
    sd t4, 0(t2)
    sd t3, 8(t2)
    addi t1, t1, 16
    addi t2, t2, 16
    addi t5, t5, -1
    bnez t5, 2b
    li s8, (8 << 60) | (1 << 44) | (ROOT >> 12)
    li s9, (8 << 60) | (2 << 44) | (ROOT2 >> 12)
    csrw satp, s8
    sfence.vma

    // 1: s2 counts rounds. In every second one all pages are asked for again.
    li t0, 1
    li s2, 4
3:  andi t1, s2, 1
    beqz t1, 4f
    csrw satp, s8
4:  ON MPRV
    li a0, VA
    li a1, BLOCK
    li a2, 32
    li a3, 0                    // the sum of what they say
    li a5, 5 * 4096
    li a6, 256 * 4096
    li a7, 511 * 4096
5:  add t1, a0, a5
    add t2, a0, a6
    add t3, a0, a7
    ld t4, 16(a0)               // four pages of an even block
    ld t5, 16(t1)
    ld t6, 16(t2)
    ld s3, 16(t3)
    add a3, a3, t4
    add a3, a3, t5
    add a3, a3, t6
    add a3, a3, s3
    add a0, a0, a1              // and of an odd one, each where the one before says
    ld t4, 16(a0)
    xor t5, t4, t4
    add t1, a0, a5
    add t1, t1, t5
    ld t5, 16(t1)
    sub t6, t5, t4              // 5
    slli t6, t6, 12
    xor t6, t6, a5              // 0
    add t2, a0, a6
    add t2, t2, t6
    ld t6, 16(t2)
    sub s3, t6, t5
    addi s3, s3, -251           // 0
    add t3, a0, a7
    add t3, t3, s3
    ld s3, 16(t3)
    add a3, a3, t4
    add a3, a3, t5
    add a3, a3, t6
    add a3, a3, s3
    sd a3, 24(a0)               // a store, and loads of what it wrote and of what is beside it
    ld t4, 24(a0)
    sw a2, 28(t3)
    lwu t5, 28(t3)
    ld t6, 16(t3)
    bne t4, a3, fail
    bne t5, a2, fail
    bne t6, s3, fail
    add a0, a0, a1
    addi a2, a2, -1
    bnez a2, 5b
    OFF MPRV
    li t1, 32 * (4 * ((F0 >> 12) + (F1 >> 12)) + 2 * (5 + 256 + 511))
    bne a3, t1, fail
    addi s2, s2, -1
    bnez s2, 3b

    // 2: block 7 and the one with the same place, 39. Loads first, then a store to page 5.
    li t0, 2
    MAP L1, 7, F0, R|W|A
    MAP L1, 39, F1, R|W|A
    sfence.vma
    BLOCK_IS 7, F0
    BLOCK_IS 39, F1
    BLOCK_IS 7, F0
    li s4, L1 + 7 * 8
    ld t1, 0(s4)
    andi t1, t1, D
    bnez t1, fail
    li a0, VA + 7 * BLOCK
    li a5, 5 * 4096
    li a6, 256 * 4096
    add a5, a5, a0
    add a6, a6, a0
    li a2, 0x77
    ON MPRV
    ld t1, 16(a6)
    sd a2, 32(a5)               // the first store
    ld t2, 32(a5)
    sd a2, 40(a6)               // the next one, to another page
    ld t3, 40(a6)
    ld t4, 16(a0)
    OFF MPRV
    bne t2, a2, fail
    bne t3, a2, fail
    li t5, F0 >> 12
    bne t4, t5, fail
    addi t5, t5, 256
    bne t1, t5, fail
    ld t1, 0(s4)
    andi t1, t1, D
    beqz t1, fail
    ld t1, 32 * 8(s4)           // the other one still has none
    andi t1, t1, D
    bnez t1, fail
    li t1, F0 + 5 * 4096
    ld t1, 32(t1)
    bne t1, a2, fail

    // 3
    li t0, 3
    MAP L1, 7, F1, R|W|A|D
    li a0, VA + 7 * BLOCK + 123 * 4096
    sfence.vma a0
    BLOCK_IS 7, F1
    MAP L1, 7, F0, R|W|A|D
    sfence.vma
    BLOCK_IS 7, F0

    // 4: page 256 is that of the other frame, 100 is not there.
    li t0, 4
    li t1, L0
    li t2, (F0 >> 2) | V | R | W | A | D
    li t3, 512
6:  sd t2, 0(t1)
    addi t2, t2, 1 << 10
    addi t1, t1, 8
    addi t3, t3, -1
    bnez t3, 6b
    li t1, L0
    li t2, ((F1 + 256 * 4096) >> 2) | V | R | W | A | D
    li t3, 256 * 8
    add t3, t3, t1
    sd t2, 0(t3)
    sd x0, 100 * 8(t1)
    li t1, (L0 >> 2) | V
    li t2, L1 + 7 * 8
    sd t1, 0(t2)
    li a0, VA + 7 * BLOCK
    sfence.vma
    li a6, 256 * 4096
    add a6, a6, a0
    li a7, 100 * 4096
    add a7, a7, a0
    ON MPRV
    ld t1, 16(a0)
    ld t2, 16(a6)
    OFF MPRV
    li t3, F0 >> 12
    bne t1, t3, fail
    li t3, (F1 >> 12) + 256
    bne t2, t3, fail
    ON MPRV
    ld t1, 16(a7)
    OFF MPRV
    CAUSE 13
    MAP L1, 7, F0, R|W|A|D
    sfence.vma
    BLOCK_IS 7, F0
    ON MPRV
    ld t1, 16(a7)
    OFF MPRV
    CAUSE 0

    // 5: 4 bytes of page 300 of F0. The block is in the table before.
    li t0, 5
    li a0, VA + 8 * BLOCK
    li a4, 300 * 4096 + 0x100
    add a4, a4, a0
    li s2, 3
7:  BLOCK_IS 8, F0
    ON MPRV
    ld t1, 0(a4)
    OFF MPRV
    CAUSE 0
    li t1, (F0 + 300 * 4096 + 0x100) >> 2
    csrw pmpaddr0, t1
    li t1, (0x1f << 16) | 0x10  // NA4, nothing allowed
    csrw pmpcfg0, t1
    BLOCK_IS 8, F0
    ON MPRV
    lw t1, 4(a4)
    lw t2, -4(a4)
    OFF MPRV
    CAUSE 0
    ON MPRV
    lw t1, 0(a4)
    OFF MPRV
    CAUSE 5
    ON MPRV
    sw t1, 0(a4)
    OFF MPRV
    CAUSE 7
    li t1, 0x1f << 16
    csrw pmpcfg0, t1
    addi s2, s2, -1
    bnez s2, 7b
    // The whole block, and nothing beside it. TOR: from entry 0 to entry 1
    li t1, F0 >> 2
    csrw pmpaddr0, t1
    li t1, F1 >> 2
    csrw pmpaddr1, t1
    BLOCK_IS 9, F1
    BLOCK_IS 8, F0
    li t1, (0x1f << 16) | (0x09 << 8)       // R only
    csrw pmpcfg0, t1
    BLOCK_IS 8, F0
    BLOCK_IS 9, F1
    ON MPRV
    sd t1, 0(a4)
    OFF MPRV
    CAUSE 7
    li t1, 0x1f << 16
    csrw pmpcfg0, t1

    // 6
    li t0, 6
    MAP L1, 10, F0, R|W|A|D|U
    MAP L1, 11, F1, X|A|D
    sfence.vma
    li a0, VA + 10 * BLOCK
    li a2, VA + 11 * BLOCK
    li s2, 4
8:  ON (MPRV | SUM | MXR)
    ld t1, 16(a0)
    ld t2, 16(a2)
    li t3, F0 >> 12
    li t4, F1 >> 12
    bne t1, t3, fail
    bne t2, t4, fail
    OFF SUM
    ld t2, 16(a2)               // allowed
    ld t1, 16(a0)               // not allowed
    OFF MPRV
    CAUSE 13
    bne t2, t4, fail
    ON (MPRV | SUM)
    OFF MXR
    ld t1, 16(a0)
    ld t2, 16(a2)
    OFF MPRV
    CAUSE 13
    bne t1, t3, fail
    addi s2, s2, -1
    bnez s2, 8b
    // U does not see the pages of S.
    BLOCK_IS 12, F0
    li t1, 1 << 11
    csrc mstatus, t1
    li a0, VA + 10 * BLOCK
    li a3, VA + 12 * BLOCK
    ON MPRV
    ld t1, 16(a0)
    ld t2, 16(a3)
    OFF MPRV
    CAUSE 13
    bne t1, t3, fail
    li t1, 1 << 11
    csrs mstatus, t1
    BLOCK_IS 12, F0

    // 7
    li t0, 7
    MAP L1, 13, F1, R|A|D
    sfence.vma
    BLOCK_IS 13, F1
    li a0, VA + 13 * BLOCK + 5 * 4096
    li a2, 0x99
    ON MPRV
    sd a2, 48(a0)
    OFF MPRV
    CAUSE 15
    li t1, F1 + 5 * 4096
    ld t1, 48(t1)
    beq t1, a2, fail
    BLOCK_IS 13, F1

    // 8
    li t0, 8
    li s2, 4
9:  csrw satp, s8
    BLOCK_IS 20, F0
    BLOCK_IS 21, F1
    csrw satp, s9
    BLOCK_IS 20, F1
    BLOCK_IS 21, F0
    addi s2, s2, -1
    bnez s2, 9b

    li t0, 0
fail:
    OFF MPRV
    li t1, 0x10000000
    sd t0, 0(t1)
1:  j 1b

// a0 = the block, a1 = the number of its frame. A trap makes one of the four wrong.
block_is:
    li t2, 5 * 4096
    li t3, 256 * 4096
    li t4, 511 * 4096
    add t2, t2, a0
    add t3, t3, a0
    add t4, t4, a0
    ON MPRV
    ld t1, 16(a0)
    ld t2, 16(t2)
    ld t3, 16(t3)
    ld t4, 16(t4)
    OFF MPRV
    addi t2, t2, -5
    addi t3, t3, -256
    addi t4, t4, -511
    bne t1, a1, fail
    bne t2, a1, fail
    bne t3, a1, fail
    bne t4, a1, fail
    ret

    .balign 4
trap:                           // the instruction does nothing
    csrr s11, mcause
    csrr t6, mepc
    addi t6, t6, 4
    csrw mscratch, t6
    li t6, 3 << 11
    csrc mstatus, t6
    li t6, 1 << 11              // as in S again
    csrs mstatus, t6
    csrr t6, mscratch
    jr t6
