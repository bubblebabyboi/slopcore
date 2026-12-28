// Atomics close to other loads and stores: of the same bytes, of others in the
// same 8 bytes, and at the same offset of another page; with data and addresses that
// come late, on wrong paths, on lines that are not in the cache, and in uncached memory.
// What is done where is random, but the assembler decides it, so each run is the same.
// Meant for the "same" list (sim/ooo_tests.txt): every value is compared with the
// in-order core. Here only the sums at the end are looked at.
// t0 = test number; exit store 0 = pass.
    .option norvc
    .text
    .globl _start

.equ NC_BASE, 0x20008000     // uncached RAM in core_tb's map
#include "window_ops.h"

.macro addresses first, second
    la s2, \first
    la s3, \first + 8
    la s4, \second
    la s5, \second + 8
    la s6, \first + 0x48
    la s7, \second + 0x48
    la s8, \first + 0x100
    la s9, \first + 4
    la s10, \second + 12
    la s11, \first + 0x4C
.endm

// A PTE is written without A and D, and an atomic on its page sets them again: that must
// come behind the store, which waits for a line or for a division before it. The address
// of the table is that of part 5.
.macro any_pte
    rnd _late, 2
    rnd _k, 3
    li t4, 0x40004000
    li t2, -1
    ld t3, 8 * _k(t4)
    andi t3, t3, ~0xC0
    sfence.vma
    sb t3, 0x7F8(t4)                         // brings the page of the table back
    .if _late
        cold_store
    .else
        divu t2, t2, s0
    .endif
    sd t3, 8 * _k(t4)
    .if _k == 0
        amoadd.d a0, a1, (s2)
    .elseif _k == 1
        amoswap.d a0, a1, (s3)
    .else
        amoxor.w a0, a1, (s4)
    .endif
    ld t3, 8 * _k(t4)
.endm

_start:
    li s0, 6
    li a0, 1
    li a1, -2
    li a2, 0x12345678
    li a3, 0x7FFFFFFF
    li a4, 5
    li a5, -77
    li a6, 0x0123456789ABCDEF
    li a7, 9
    li t5, COLD
    // 1: in the cache. Every second round begins without the lines.
    li t0, 1
1:  addresses near, far
    andi t1, s0, 1
    bnez t1, 2f
    la t1, far + 4096                        // 9 other lines of each set that counts
    li t2, 9
    li t3, 4096
3:  sd t2, 0(t1)
    sd t2, 0x40(t1)
    sd t2, 0x100(t1)
    add t1, t1, t3
    addi t2, t2, -1
    bnez t2, 3b
2:  mv t1, t5
    .rept 250
    any_op
    .endr
    mv t5, t1
    addi s0, s0, -1
    beqz s0, 4f
    la t1, 1b
    jr t1
4:
    // 2: the same with an uncached page beside a cached one.
    li t0, 2
    li s0, 2
5:  la s2, near
    addi s3, s2, 8
    li s4, NC_BASE
    addi s5, s4, 8
    addi s6, s2, 0x48
    addi s7, s4, 0x48
    addi s8, s2, 0x100
    addi s9, s2, 4
    addi s10, s4, 12
    addi s11, s2, 0x4C
    sd x0, 0(s4)
    sd x0, 8(s4)
    sd x0, 0x48(s4)
    mv t1, t5
    .rept 120
    any_op
    .endr
    mv t5, t1
    addi s0, s0, -1
    beqz s0, 6f
    la t1, 5b
    jr t1
6:
    // 3: a counter that everybody adds to: atomics, and plain code around them.
    li t0, 3
    la s2, near
    sd x0, 0(s2)
    li s0, 200
    li a1, 1
7:  ld a2, 0(s2)
    addi a2, a2, 1
    sd a2, 0(s2)
    amoadd.d a3, a1, (s2)
    ld a4, 0(s2)
    addi a4, a4, 1
    sw a4, 0(s2)
    lr.d a5, (s2)
    addi a5, a5, 1
    sc.d a6, a5, (s2)
    bnez a6, fail
    lhu a7, 0(s2)
    sb a7, 0(s2)
    amoadd.w.aqrl a3, a1, (s2)
    addi s0, s0, -1
    bnez s0, 7b
    ld a2, 0(s2)
    li a3, 1000
    // The byte store writes back what it read, so nothing is lost.
    bne a2, a3, fail
    // 4: an SC does not survive an older store of its bytes, also one that is not in
    //    the cache yet, but it survives one beside them.
    li t0, 4
    li s0, 50
8:  lr.d a2, (s2)
    sd s0, 16(s2)
    sc.d a3, a2, (s2)
    bnez a3, fail
    lr.d a2, (s2)
    sb s0, 7(s2)
    sc.d a3, a2, (s2)
    beqz a3, fail
    lr.w a2, (s2)
    sw s0, 4(s2)
    sc.w a3, a2, (s2)
    bnez a3, fail
    addi s0, s0, -1
    bnez s0, 8b
    // 5: with translation: two addresses of the same page, an uncached page, and
    //    SFENCE.VMA in between, so that an atomic needs the page tables while older
    //    stores are not written yet, one of them perhaps to such a table. The first store
//    to a page sets A and D.
    li t0, 5
    li t1, -1
    csrw pmpaddr0, t1
    li t1, 0x1F                              // NAPOT, RWX
    csrw pmpcfg0, t1
    la t1, table1
    srli t1, t1, 2
    ori t1, t1, 1
    la t2, table2
    sd t1, 8(t2)                             // 0x40000000
    la t1, table0
    srli t1, t1, 2
    ori t1, t1, 1
    la t2, table1
    sd t1, 0(t2)
    li t1, COLD >> 2 | 0xC7
    sd t1, 8(t2)                             // 0x40200000
    la t1, table2
    srli t1, t1, 12
    li t2, 8 << 60
    or t1, t1, t2
    csrw satp, t1
    li s0, 3
    li t1, 0x40200000 - COLD
    add t5, t5, t1
10: li t2, 1 << 17                           // MPRV
    csrc mstatus, t2
    la t3, table0
    la t1, near
    srli t1, t1, 2
    ori t1, t1, 0x07                         // RW, not A, not D
    sd t1, 0(t3)
    sd t1, 16(t3)                            // the same page again
    la t1, far
    srli t1, t1, 2
    ori t1, t1, 0x07
    sd t1, 8(t3)
    li t1, NC_BASE >> 2 | 0x07
    sd t1, 24(t3)
    la t1, table0
    srli t1, t1, 2
    ori t1, t1, 0xC7
    sd t1, 32(t3)
    li t1, 1 << 11                           // as in S-mode
    csrs mstatus, t1
    slli t1, t1, 1
    csrc mstatus, t1
    csrs mstatus, t2
    sfence.vma
    li s2, 0x40000000
    li s3, 0x40001008
    li s4, 0x40002000
    li s5, 0x40002008
    li s6, 0x40000048
    li s7, 0x40003000
    li s8, 0x40000008
    li s9, 0x40000004
    li s10, 0x4000200C
    li s11, 0x4000304C
    mv t1, t5
    .rept 160
    any_op
    rnd _w, 8
    .if _w == 7
        any_pte
    .elseif _w == 0
        sfence.vma
    .elseif _w == 1
        wide _b
        .word (9 << 25) | (_b << 15) | 0x73  // sfence.vma address
    .endif
    .endr
    mv t5, t1
    addi s0, s0, -1
    beqz s0, 11f
    la t1, 10b
    jr t1
11:
    li t0, 0
fail:
    li t1, 1 << 17
    csrc mstatus, t1
    li t1, 0x10000000
    sd t0, 0(t1)
9:  j 9b

    .data
    .align 12
near:   .space 4096
far:    .space 4096 * 11
table0: .space 4096
table1: .space 4096
table2: .space 4096
