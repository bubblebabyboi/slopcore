// Stores that write whole lines which are not in the D$, like memset. The out-of-order
// core collects such stores while the bus is busy, and does not fetch a line of which
// all words are written. Whatever comes in between, each word must have its last value:
//   1 whole lines, upwards            6 a device access after four words
//   2 one word of each line left out  7 code: FENCE.I, then run it
//   3 only four bytes of one word     8 vector stores of half a line and of a line
//   4 whole lines, downwards          9 PTEs: a line and half a line of them, then
//   5 loads, AMO and LR/SC after        page walks that also write A and D bits
//     four words of the line
// 96 lines: the first eight sets of twelve pages, so that every line misses and
// replaces one that is written. A word gets its address + s9; s8 is s9 of the values before.
// t0 holds the failing part's number (see tb/cpp/core_tb.cpp).
#if SLOP_VECTOR
    .option arch, +v
#endif
    .option norvc
    .text
    .globl _start

.equ ROUNDS, 2
.equ PAGES,  12
.equ PGROOT, 0x100000
.equ PGL1,   0x101000
.equ PGL0,   0x102000     // part 9: its first eight lines are written
.equ LINES,  0x110000
.equ DATA,   0x120000     // part 9: eight pages, each holds its number
.equ DEV,    0x20000000   // device of core_tb: +8 counts the writes to +16

    // \body for each line: a0 is its address, s6 its number, 8 to 1, in the page
    .macro every body:vararg
    mv a0, s3
    li s5, PAGES
1:  li s6, 8
2:  \body
    addi a0, a0, 64
    addi s6, s6, -1
    bnez s6, 2b
    add a0, a0, s4
    addi s5, s5, -1
    bnez s5, 1b
    .endm
    .macro words from, to
    .if \from <= \to
    addi a2, a1, 8 * \from
    sd a2, 8 * \from(a0)
    words "(\from + 1)", \to
    .endif
    .endm
    .macro whole
    add a1, a0, s9
    words 0, 7
    .endm
    .macro next               // other values
    mv s8, s9
    add s9, s9, s7
    .endm
    .macro start n
    li t0, \n
    li s2, ROUNDS
    .endm
    .macro again label
    addi s2, s2, -1
    bnez s2, \label
    .endm
    .macro want reg, value
    bne \reg, \value, fail
    .endm

    // One word of each line may be another one: \other of word s6 & 7 makes a4 of
    // its new value a4 and its old one a5.
    .macro look other:vararg
    andi a6, s6, 7
    li a7, 0
3:  slli a3, a7, 3
    add a3, a3, a0
    ld a2, 0(a3)
    add a4, a3, s9
    add a5, a3, s8
    bne a7, a6, 4f
    \other
4:  bne a2, a4, fail
    addi a7, a7, 1
    li a3, 8
    bne a7, a3, 3b
    .endm
    .macro low_half           // the upper four bytes are old
    srli a5, a5, 32
    slli a5, a5, 32
    slli a4, a4, 32
    srli a4, a4, 32
    or a4, a4, a5
    .endm

_start:
    la t1, handler_m
    csrw mtvec, t1
    li t1, 0x600                 // mstatus.VS
    csrs mstatus, t1
    li s3, LINES
    li s4, 4096 - 8 * 64
    li s7, 0x0000010000100000
    li s9, 0
    every whole

    start 1
part1: next
    every whole
    every look nop
    again part1

    start 2
part2: next
    every jal ra, all_but_one
    every look mv a4, a5
    next
    every whole                  // and the next round without a load in between
    again part2

    start 3
part3: next
    every jal ra, one_half
    every look low_half
    next
    every whole
    again part3

    start 4
    .macro down
    add a1, a0, s9
    .irp n, 7, 6, 5, 4, 3, 2, 1, 0
    addi a2, a1, 8 * \n
    sd a2, 8 * \n(a0)
    .endr
    .endm
part4: next
    every down
    every look nop
    again part4

    start 5
    .macro with_loads
    add a1, a0, s9
    add a5, a0, s8
    words 0, 3
    ld a3, 8(a0)
    ld a4, 56(a0)
    addi a3, a3, -8
    addi a4, a4, -56
    want a3, a1
    want a4, a5
    li a6, 100
    amoadd.d a3, a6, (a0)        // word 0 is written, word 5 is not
    want a3, a1
    addi a7, a0, 40
    amoadd.d a4, a6, (a7)
    addi a4, a4, -40
    want a4, a5
    words 4, 7
6:  lr.d a3, (a0)
    addi a3, a3, -100
    sc.d a4, a3, (a0)
    bnez a4, 6b
    want a3, a1
    .endm
part5: next
    every with_loads
    every look nop
    again part5

    start 6
    li s10, DEV
    .macro with_device
    add a1, a0, s9
    words 0, 3
    sd a0, 16(s10)
    words 4, 7
    .endm
part6: next
    ld s11, 8(s10)               // writes so far
    every with_device
    ld a3, 8(s10)
    addi s11, s11, 8 * PAGES
    want a3, s11
    every look nop
    again part6

    // A line of code: addi a0, x0, N; 14 times addi a0, a0, 1; ret. N is new in each round.
    start 7
    li t3, 0x0015051300150513
    li t4, 0x0000806700150513
    .macro code
    mv t5, a0
    slli t2, s2, 25              // N = 32 * round + line
    slli a3, s6, 20
    add t2, t2, a3
    li a3, 0x0015051300000513
    add t2, t2, a3
    sd t2, 0(a0)
    sd t3, 8(a0)
    sd t3, 16(a0)
    sd t3, 24(a0)
    sd t3, 32(a0)
    sd t3, 40(a0)
    sd t3, 48(a0)
    sd t4, 56(a0)
    fence.i
    jalr ra, 0(a0)
    slli a3, s2, 5
    add a3, a3, s6
    addi a3, a3, 14
    want a0, a3
    mv a0, t5
    .endm
part7: every code
    again part7
    every whole

#if SLOP_VECTOR
    start 8
    .macro half_vector
    add a1, a0, s9
    vsetivli x0, 4, e64, m2, ta, ma
    vid.v v4
    vsll.vi v4, v4, 3
    addi a2, a1, 32
    vadd.vx v4, v4, a2
    addi a3, a0, 32
    words 0, 3
    vse64.v v4, (a3)
    .endm
    .macro whole_vector
    add a1, a0, s9
    vsetivli x0, 8, e64, m4, ta, ma
    vid.v v4
    vsll.vi v4, v4, 3
    vadd.vx v4, v4, a1
    vse64.v v4, (a0)
    .endm
part8: next
    every half_vector
    every look nop
    next
    every whole_vector
    every look nop
    next
    every whole
    again part8
#endif

    // 9: Sv39, S mode. Eight lines of PTEs for the 2 MiB behind the first ones.
    li t1, PGROOT
    li t2, 0x3000
1:  add t3, t1, t2
    sd x0, -8(t3)
    addi t2, t2, -8
    bnez t2, 1b
    li t2, (PGL1 >> 2) | 0x01
    sd t2, 0(t1)
    li t1, PGL1
    li t2, 0xCF                  // the first 2 MiB: identity
    sd t2, 0(t1)
    li t2, (PGL0 >> 2) | 0x01
    sd t2, 8(t1)
    li t1, DATA
    li t2, 0
    li t3, 8
    li t4, 4096
1:  sd t2, 0(t1)
    add t1, t1, t4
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

    // PTE \n of the line at s10 is for page (\n + \turn) & 7, with the permissions s11
    .macro pte n, turn
    li a2, ((DATA + ((\n + \turn) & 7) * 4096) >> 2)
    add a2, a2, s11
    sd a2, 8 * \n(s10)
    .endm
    // a load, or a store of what is there, of page \n of the line must find page \page
    .macro walk n, page, store
    li a3, \page
    li a4, \n * 4096
    add a4, a4, s1
    .if \store
    sd a3, 0(a4)
    .endif
    ld a5, 0(a4)
    want a5, a3
    .endm
s_main:
    start 9
part9: li s10, PGL0
    li s1, 0x200000
    li s0, 8
91: next
    every whole                  // the line of PTEs leaves the D$
    li s11, 0xC7                 // V R W A D
    andi a2, s0, 1
    beqz a2, 92f
    li s11, 0x07                 // the walk writes A and D
92: .irp n, 0, 1, 2, 3, 4, 5, 6, 7
    pte \n, 3
    .endr
    sfence.vma
    .irp n, 0, 1, 2, 3, 4, 5, 6, 7
    walk \n, "((\n + 3) & 7)", 0
    .endr
    every whole
    .irp n, 2, 3, 4, 5
    pte \n, 6
    .endr
    sfence.vma
    .irp n, 5, 4, 3, 2
    walk \n, "((\n + 6) & 7)", 1
    .endr
    .irp n, 0, 1, 6, 7
    walk \n, "((\n + 3) & 7)", 1
    .endr
    addi s10, s10, 64
    li a2, 0x8000
    add s1, s1, a2
    addi s0, s0, -1
    bnez s0, 91b
    again part9
    li a7, 0
    ecall
fail:
    li a7, 1
    ecall

    // All words of the line but word s6 & 7 (with only its lower four bytes: one_half)
all_but_one:
    li t2, 0
    j 1f
one_half:
    li t2, 1
1:  add a1, a0, s9
    andi a6, s6, 7
    .irp n, 0, 1, 2, 3, 4, 5, 6, 7
    addi a2, a1, 8 * \n
    li a3, \n
    beq a3, a6, 2f
    sd a2, 8 * \n(a0)
    j 3f
2:  beqz t2, 3f
    sw a2, 8 * \n(a0)
3:
    .endr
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
