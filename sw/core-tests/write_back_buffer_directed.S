// The D$'s write-back buffer (issue #275). A dirty line that has to make room
// waits in the buffer until the new line is there, and is on its way to memory
// while the program runs on. Whatever the program does with it now must see its
// last value:
//   1 loads                          5 device accesses in between
//   2 byte stores                    6 FENCE.I, then run code from it
//   3 AMOs                           7 vector loads and stores with a stride
//   4 LR/SC, also with the line      8 page walks that read a PTE from it and
//     replaced between the two         write its A and D bits
// Each round makes eight lines of one set dirty (`fill`), one for each way of the
// D$, loads a ninth one, which replaces one of them, and then goes through the
// first four at once. Which one is replaced changes from round to round, and each
// access to a line that is gone replaces the next dirty one while the buffer is
// still full.
// t0 holds the failing part's number (see tb/cpp/core_tb.cpp).
#if SLOP_VECTOR
    .option arch, +v
#endif
    .option norvc
    .text
    .globl _start

.equ ROUNDS, 32
.equ WAYS,   8
.equ PGROOT, 0x100000
.equ PGL1,   0x101000
.equ LINES,  0x110400     // the lines, one set: 4 KiB apart. Part 8: PTEs
.equ OTHERS, LINES + WAYS * 0x1000  // four more of the same set
.equ PAGES,  0x120000     // part 8: two times four pages with data
.equ DEV,    0x20000000   // device of core_tb: +0 counts reads, +8 the writes to +16
.equ VA,     0x280000     // part 8: page 0x80 of the 2 MiB behind the first ones

    // one round: \v is the value of the first line, the next ones get \step more.
    // The lines are PTEs in part 8: SFENCE.VMA before the load, not behind it.
    .macro round v, step, ptes=0
    mv a0, \v
    li a1, \step
    jal ra, fill
    .if \ptes
    sfence.vma
    .endif
    andi a2, s8, 3
    slli a2, a2, 12
    add a2, a2, s7
    ld a3, 0(a2)
    .endm
    .macro want reg, value
    li a7, \value
    add a7, a7, s9
    bne \reg, a7, fail
    .endm
    .macro start n
    li t0, \n
    li s8, ROUNDS
    li s9, 0x1000 * \n
    .endm
    .macro again label
    addi s9, s9, 16
    addi s8, s8, -1
    bnez s8, \label
    .endm

_start:
    la t1, handler_m
    csrw mtvec, t1
    li t1, 0x600                 // mstatus.VS
    csrs mstatus, t1
    li s3, LINES
    li s1, 4096
    add s4, s3, s1
    add s5, s4, s1
    add s6, s5, s1
    li s7, OTHERS

    start 1
1:  round s9, 1
    ld a2, 0(s3)
    ld a3, 56(s4)
    ld a4, 0(s5)
    ld a5, 56(s6)
    want a2, 0
    want a3, 1
    want a4, 2
    want a5, 3
    again 1b

    start 2
2:  round s9, 1
    li a6, 0x5a
    sb a6, 7(s6)
    sb a6, 63(s5)
    sb a6, 7(s4)
    sb a6, 63(s3)
    ld a2, 56(s3)
    ld a3, 0(s4)
    ld a4, 56(s5)
    ld a5, 0(s6)
    slli a6, a6, 56
    xor a2, a2, a6
    xor a3, a3, a6
    xor a4, a4, a6
    xor a5, a5, a6
    want a2, 0
    want a3, 1
    want a4, 2
    want a5, 3
    again 2b

    start 3
3:  round s9, 1
    li a6, 100
    amoadd.d a2, a6, (s3)
    amoadd.d a3, a6, (s4)
    amoadd.w a4, a6, (s5)
    amoadd.d a5, a6, (s6)
    want a2, 0
    want a3, 1
    want a4, 2
    want a5, 3
    ld a2, 0(s3)
    ld a3, 0(s4)
    ld a4, 0(s5)
    ld a5, 0(s6)
    want a2, 100
    want a3, 101
    want a4, 102
    want a5, 103
    again 3b

    start 4
4:  round s9, 1
    .irp line, s3, s4, s5, s6
41: lr.d a2, (\line)
    addi a2, a2, 100
    sc.d a3, a2, (\line)
    bnez a3, 41b
    .endr
    round s9, 1
    mv a4, s7
    .irp line, s3, s4, s5, s6
42: lr.d a2, (\line)
    addi a2, a2, 200
    ld a3, 0(a4)                 // may replace the line
    sc.d a3, a2, (\line)
    bnez a3, 42b
    add a4, a4, s1
    .endr
    ld a2, 0(s3)
    ld a3, 0(s4)
    ld a4, 0(s5)
    ld a5, 0(s6)
    want a2, 200
    want a3, 201
    want a4, 202
    want a5, 203
    again 4b

    start 5
    li s10, DEV
5:  ld s11, 8(s10)               // writes so far
    round s9, 1
    sd s9, 16(s10)
    ld a6, 8(s10)
    addi s11, s11, 1
    bne a6, s11, fail
    round s9, 1
    ld a5, 0(s10)
    ld a6, 0(s10)
    addi a5, a5, 1
    bne a6, a5, fail
    ld a2, 0(s3)
    ld a3, 0(s4)
    ld a4, 0(s5)
    ld a5, 0(s6)
    want a2, 0
    want a3, 1
    want a4, 2
    want a5, 3
    again 5b

    // The lines get `addi a0, x0, N; ret` with N = round number * 4 + 0..3.
    start 6
6:  li s10, 0x0000806700000513
    slli a2, s8, 22
    add s10, s10, a2
    round s10, 0x100000
    fence.i
    slli s11, s8, 2
    .irp line, s3, s4, s5, s6
    jalr ra, 0(\line)
    bne a0, s11, fail
    addi s11, s11, 1
    .endr
    again 6b

#if SLOP_VECTOR
    start 7
    vsetivli x0, 4, e64, m2, ta, ma
7:  round s9, 1
    vlse64.v v4, (s3), s1
    vadd.vi v4, v4, 10
    round s9, 1
    vsse64.v v4, (s3), s1
    ld a2, 0(s3)
    ld a3, 0(s4)
    ld a4, 0(s5)
    ld a5, 0(s6)
    want a2, 10
    want a3, 11
    want a4, 12
    want a5, 13
    round s9, 1
    .irp line, s3, s4, s5, s6
    vsetivli x0, 8, e64, m4, ta, ma
    vle64.v v8, (\line)          // the whole line
    vadd.vi v8, v8, 5
    vse64.v v8, (\line)
    .endr
    vsetivli x0, 4, e64, m2, ta, ma
    ld a2, 56(s3)
    ld a3, 0(s4)
    ld a4, 56(s5)
    ld a5, 0(s6)
    want a2, 5
    want a3, 6
    want a4, 7
    want a5, 8
    again 7b
#endif

    // 8: Sv39, S mode. The lines are PTEs in four tables: page 0x80 of the
    // second to fifth 2 MiB. They point to the first or the second four pages.
    li t1, PGROOT
    li t2, 0x2000
1:  add t3, t1, t2
    sd x0, -8(t3)
    addi t2, t2, -8
    bnez t2, 1b
    li t2, (PGL1 >> 2) | 0x01
    sd t2, 0(t1)
    li t1, PGL1
    li t2, 0xCF                  // the first 2 MiB: identity
    sd t2, 0(t1)
    li t2, ((LINES & ~4095) >> 2) | 0x01
    li t3, 4
1:  addi t1, t1, 8
    sd t2, 0(t1)
    addi t2, t2, 1024
    addi t3, t3, -1
    bnez t3, 1b
    li t1, PAGES
    li t2, 0
    li t3, 8
1:  sd t2, 0(t1)                 // each page holds its number
    add t1, t1, s1
    addi t2, t2, 1
    blt t2, t3, 1b
    li t1, -1
    csrw pmpaddr15, t1
    li t1, 0x1f << 56
    csrw pmpcfg2, t1
    li t1, (8 << 60) | (PGROOT >> 12)
    csrw satp, t1
    sfence.vma
    la t1, s_main
    csrw mepc, t1
    li t1, 1 << 11
    csrs mstatus, t1
    mret
s_main:
    start 8
    li s2, 0x200000
8:  andi s11, s8, 1
    slli s11, s11, 2             // number of the first page
    slli s10, s11, 10
    li a2, (PAGES >> 2) | 0x07   // V R W, A and D clear
    add s10, s10, a2
    round s10, 1024, 1
    li a6, VA
    .irp line, s3, s4, s5, s6
    ld a2, 0(a6)                 // the walk reads the PTE and sets A
    bne a2, s11, fail_s
    ld a3, 0(\line)
    addi a4, s10, 0x40
    bne a3, a4, fail_s
    add a6, a6, s2
    addi s10, s10, 1024
    addi s11, s11, 1
    .endr
    li a3, -4096
    add s10, s10, a3
    addi s11, s11, -4
    round s10, 1024, 1
    li a6, VA
    .irp line, s3, s4, s5, s6
    sd s11, 0(a6)                // the walk sets A and D
    ld a3, 0(\line)
    addi a4, s10, 0xc0
    bne a3, a4, fail_s
    add a6, a6, s2
    addi s10, s10, 1024
    addi s11, s11, 1
    .endr
    again 8b
    li a7, 0
    ecall
fail:
fail_s:
    li a7, 1
    ecall

// Makes the lines dirty with a0, a0 + a1, ... in their first and last word.
// Once around puts all of them in, and in another order of ways each time.
fill:
    mv t2, s3
    li t3, WAYS
    mv t4, a0
2:  sd t4, 0(t2)
    sd t4, 56(t2)
    add t4, t4, a1
    add t2, t2, s1
    addi t3, t3, -1
    bnez t3, 2b
    ret

    .align 2
handler_m:
    csrr t1, mcause
    li t2, 9                     // ecall from S, or from M when a part fails
    bne t1, t2, 1f
    bnez a7, 1f
    li t0, 0
1:  li t1, 0x10000000
    sd t0, 0(t1)
2:  j 2b
