// Masked stores that trap inside a 64-bit word whose first elements are
// inactive (#149). The elements of a word move together, so the trap must name
// the first active one that faults, not the first one of the word.
// Each case stores into a window of 64 bytes, in one of two ways:
//   PMP:  4 bytes of the window are denied. They begin or end in the middle of
//         a word, so the other half of it may be written.
//   page: the second half of the window is a page that is not mapped.
// The trap handler checks nothing, but keeps cause, tval, vstart, mepc and a copy of
// the window. Then it allows or maps all, and returns to the store. Checked are
// what it kept, that only the elements before vstart were written by then, and
// that at the end all active ones are. In some cases no active element is denied:
// they must not trap.
// Exit value: 0 = pass, else the number of the failing case, from 1.
    .option arch, +v
    .option norvc
    .text
    .globl _start
.equ EXIT, 0x10000000
.equ VA,   0x40000000
.equ OLD,  0xee                   // the window before the store
.equ NONE, 99                     // no element faults
.equ OPEN, 0x1f << 8              // PMP entry 1 allows all, entry 0 is off

// s0 case, s1 window, s2 the same as the store sees it, s3 where element 0
// goes in it, s4 log2 size, s5 vl, s6 mask, s7 element that faults,
// s8 bytes that are denied, 0: page, s9 next case, s10 the store, s11 MPRV
_start:
    la t1, trap
    csrw mtvec, t1
    li t1, (1 << 9)               // VS = Initial
    csrs mstatus, t1
    li s11, (1 << 17)             // MPRV with MPP = U
    li t1, -1
    csrw pmpaddr1, t1
    // Data: byte i is i + 1.
    la t0, src
    li t1, 1
1:  sb t1, 0(t0)
    addi t0, t0, 1
    addi t1, t1, 1
    li t2, 64
    ble t1, t2, 1b
    li t1, 64
    vsetvli zero, t1, e8, m1, ta, ma
    la t0, src
    vle8.v v4, (t0)
    // VA is the first of two pages. The handler maps the second one.
    la t0, root
    la t1, l1
    srli t1, t1, 2
    ori t1, t1, 1
    sd t1, 8(t0)
    la t0, l1
    la t1, l0
    srli t1, t1, 2
    ori t1, t1, 1
    sd t1, 0(t0)
    la t0, l0
    la t1, pages
    srli t1, t1, 2
    ori t1, t1, 0xd7              // V R W U A D
    sd t1, 0(t0)
    li s0, 0
    la s9, cases

next_case:
    addi s0, s0, 1
    lbu s8, 0(s9)
    lbu s4, 1(s9)
    lbu s3, 2(s9)
    lbu s5, 3(s9)
    lw s7, 4(s9)
    lwu s6, 8(s9)
    addi s9, s9, 12
    beqz s5, pass
    beqz s8, 1f
    // PMP: entry 0 (NA4) denies 4 bytes to U.
    la s1, pbuf
    mv s2, s1
    add t1, s1, s8
    srli t1, t1, 2
    csrw pmpaddr0, t1
    li t1, OPEN | 0x10
    csrw pmpcfg0, t1
    csrw satp, zero
    j 2f
    // Page: the second one is not there.
1:  la s1, pages + 4096 - 32
    li s2, VA + 4096 - 32
    li t1, OPEN
    csrw pmpcfg0, t1
    la t0, l0
    sd zero, 8(t0)
    la t1, root
    srli t1, t1, 12
    li t2, 8
    slli t2, t2, 60
    or t1, t1, t2
    csrw satp, t1
2:  sfence.vma
    li t1, OLD
    li t2, 64
3:  addi t2, t2, -1
    add t3, s1, t2
    sb t1, 0(t3)
    bnez t2, 3b

    vsetivli zero, 1, e64, m1, ta, ma
    vmv.s.x v0, s6
    add a0, s2, s3
    li a6, 0
.macro STORE eew
    vsetvli zero, s5, e\eew, m1, ta, ma
    la s10, 9f
    csrs mstatus, s11
9:  vse\eew\().v v4, (a0), v0.t
    csrc mstatus, s11
.endm
    li t1, 1
    beq s4, t1, 1f
    bgt s4, t1, 2f
    STORE 8
    j 3f
1:  STORE 16
    j 3f
2:  STORE 32
3:  csrr t1, vstart
    bnez t1, fail

    li t1, NONE
    beq s7, t1, 1f
    li t1, 1
    bne a6, t1, fail
    li t1, 7                      // access fault or page fault of a store
    bnez s8, 2f
    li t1, 15
2:  bne a2, t1, fail
    sll t1, s7, s4
    add t1, t1, a0
    bne a3, t1, fail
    bne a4, s7, fail
    bne a5, s10, fail
    la a0, seen
    mv a1, s7
    call check
    j 3f
1:  bnez a6, fail
3:  mv a0, s1
    mv a1, s5
    call check
    j next_case

pass:
    li t1, EXIT
    sd zero, 0(t1)
1:  j 1b
fail:
    li t1, EXIT
    sd s0, 0(t1)
1:  j 1b

// Are in the window at a0 the active elements below a1, and else the old bytes?
check:
    li t0, 0
    la t6, src
1:  li t1, OLD
    blt t0, s3, 2f
    sub t2, t0, s3
    srl t3, t2, s4                // element
    bge t3, a1, 2f
    srl t4, s6, t3
    andi t4, t4, 1
    beqz t4, 2f
    add t1, t6, t2
    lbu t1, 0(t1)
2:  add t2, a0, t0
    lbu t2, 0(t2)
    bne t1, t2, fail
    addi t0, t0, 1
    li t2, 64
    blt t0, t2, 1b
    ret

// Keep what is to be checked, repair, and go back to the store.
    .balign 4
trap:
    csrr a2, mcause
    csrr a3, mtval
    csrr a4, vstart
    csrr a5, mepc
    addi a6, a6, 1
    li t1, 1
    bne a6, t1, fail              // the repair did not help
    la t0, seen
    addi t2, s1, 64
    mv t1, s1
1:  lw t3, 0(t1)                  // 8 bytes would lie only in part in entry 0: that is
    sw t3, 0(t0)                  // denied to M, too
    addi t0, t0, 4
    addi t1, t1, 4
    blt t1, t2, 1b
    li t1, OPEN
    csrw pmpcfg0, t1
    la t0, l0
    la t1, pages + 4096
    srli t1, t1, 2
    ori t1, t1, 0xd7
    sd t1, 8(t0)
    sfence.vma
    mret

    .data
// Byte b of the window is in the word b / 8. deny: first of the 4 bytes that the
// PMP denies, 0: bytes 32..63 are on the other page.
.macro CASE deny, size, at, vl, fault, mask
    .byte \deny, \size, \at, \vl
    .word \fault, \mask
.endm
    .balign 4
cases:
    // vse8.v. Bytes 8..11 may be written, 12..15 not: element 10 is, 13 faults.
    CASE 12, 0, 0, 24, 13, 0xc3a4a5
    CASE 12, 0, 0, 24, NONE, 0x5a0633
    // 16..19 not, 20..23 may: element 18 faults, 20 waits for the handler.
    CASE 16, 0, 0, 24, 18, 0x945a3c
    CASE 16, 0, 0, 24, NONE, 0xb0817e
    // The word in memory begins in the middle of one of the register.
    CASE 16, 0, 3, 24, 15, 0x35926b
    // vse16.v
    CASE 12, 1, 0, 16, 7, 0x5aa5
    CASE 16, 1, 0, 16, 9, 0x2699
    CASE 16, 1, 0, 16, NONE, 0x9c66
    CASE 16, 1, 6, 13, 6, 0x054a
    // vse32.v
    CASE 12, 2, 0, 8, 3, 0x69
    CASE 16, 2, 0, 8, NONE, 0xa6
    CASE 20, 2, 4, 8, 4, 0x55
    // The first word of the page that is not mapped
    CASE 0, 0, 24, 20, 10, 0x0fd45b
    CASE 0, 0, 27, 16, 7, 0x368b
    CASE 0, 0, 27, 16, 9, 0xb213
    CASE 0, 0, 24, 20, NONE, 0x0000e7
    CASE 0, 1, 16, 15, 10, 0x5469
    CASE 0, 1, 20, 12, 7, 0x028d
    CASE 0, 2, 16, 8, 5, 0xa6
    CASE 0, 2, 20, 7, 4, 0x51
    CASE 0, 0, 0, 0, 0, 0         // the end
    .balign 64
src:   .zero 64
seen:  .zero 64
pbuf:  .zero 64
    .balign 4096
root:  .zero 4096
l1:    .zero 4096
l0:    .zero 4096
pages: .zero 2 * 4096
