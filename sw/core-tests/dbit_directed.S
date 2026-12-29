// The D bit changes in program order (#367): a load of a PTE sees the D bit that a store
// or an atomic before it has set, however close it is, and none that was not set. Each
// case runs with 0 to 5 instructions between the two:
//  1: a store, also of an f register; 2: AMOs; 3: an SC that writes, 4: one that fails;
//  5: vector stores; 6: stores and AMOs in uncached memory;
//  7: an access that the PMP refuses: it traps, and what happens to D is compared with
//     the in-order core; 8: an AMO, a store and an SC in a page that is only for reading;
//  9: the A bit behind an LR or a vector load, and a FENCE;
//  10: an atomic behind a store to the PTE that its page walk writes.
// M-mode with MPRV, so only loads and stores are translated. The table is mapped, too.
// Meant for the "same" list (sim/ooo_tests.txt). t0 = test number; exit store 0 = pass.
    .option norvc
#if SLOP_VECTOR
    .option arch, +v
#endif
    .text
    .globl _start

.equ EXIT, 0x10000000
.equ NC_BASE, 0x20008000        // uncached RAM in core_tb's map
.equ PLAIN, 0x40000000          // the pages, by index in the table
.equ DENIED, 0x40001000
.equ FIXED, 0x40002000          // W = 0
.equ UNCACHED, 0x40003000
.equ TABLE, 0x40004000
.equ BUSY, 0x40005000           // each line of it is read once

// One access to page \page of the table. s1 is its PTE without D, D has to be \want
// behind it; 2: only the trace says. \before runs after the PTE is written.
.macro CASE page, want, before, op:vararg
    .set _gap, 0
    .rept 6
    ld s1, 8 * \page(s0)
    andi s1, s1, ~0x80
    sd s1, 8 * \page(s0)
    sfence.vma
    ld a0, 8 * \page(s0)        // the page of the table and the line are there
    \before
    ld a1, 0(s0)
    \op
    .rept _gap
    addi a2, a2, 1
    .endr
    ld a1, 8 * \page(s0)
    andi a3, a1, 0x80
    .if \want == 1
    beqz a3, fail
    .elseif \want == 0
    bnez a3, fail
    .endif
    .set _gap, _gap + 1
    .endr
.endm

// The same with a PTE without A, and a FENCE that orders loads before \op and the PTE.
.macro CASE_A fence, op:vararg
    .set _gap, 0
    .rept 6
    ld s1, 0(s0)
    andi s1, s1, ~0xC0
    sd s1, 0(s0)
    sfence.vma
    ld a0, 0(s0)
    ld a1, 0(s0)
    \op
    .rept _gap
    addi a2, a2, 1
    .endr
    \fence
    ld a1, 0(s0)
    andi a3, a1, 0x40
    beqz a3, fail
    .set _gap, _gap + 1
    .endr
.endm

// A new PTE without D is stored right before an atomic that needs D. The store waits
// behind a load from memory and long divisions. If the walk does not wait for it, the
// walk writes the old PTE with D, and then the store writes the new one without.
.macro CASE_PTE op:vararg
    .set _gap, 0
    .rept 6
    ld s1, 0(s0)
    andi s1, s1, ~0x80
    sd s1, 0(s0)
    sfence.vma
    ld a0, 0(s0)
    ld a1, 0(s8)
    xori s7, s1, 0x100          // the new one differs in RSW, too
    div s9, s10, a4
    div s9, s9, a4
    div s9, s9, a4
    sd s7, 0(s0)
    .rept _gap
    addi a2, a2, 1
    .endr
    \op
    fence rw, rw
    ld a1, 0(s0)
    ori a3, s7, 0x80
    bne a1, a3, fail
    addi s8, s8, 256
    .set _gap, _gap + 1
    .endr
.endm

_start:
    la t1, handler
    csrw mtvec, t1
    la t1, denied               // 0: this page, nothing allowed; 1: all the rest
    srli t1, t1, 2
    ori t1, t1, 0x1FF
    csrw pmpaddr0, t1
    li t1, -1
    csrw pmpaddr1, t1
    li t1, 0x1F18
    csrw pmpcfg0, t1
    // V1 R2 W4 X8 U16 A64 D128
    la t3, table0
.macro PTE index, page, flags
    la t1, \page
    srli t1, t1, 2
    ori t1, t1, \flags
    sd t1, 8 * \index(t3)
.endm
    PTE 0, plain, 0x47
    PTE 1, denied, 0x47
    PTE 2, plain, 0x43
    li t1, NC_BASE >> 2 | 0x47
    sd t1, 24(t3)
    PTE 4, table0, 0xC7
    PTE 5, busy, 0xC7
    la t3, table1
    PTE 0, table0, 1
    la t3, table2
    PTE 1, table1, 1
    la t1, table2
    srli t1, t1, 12
    li t2, 8 << 60
    or t1, t1, t2
    csrw satp, t1
    li t1, 1 << 17 | 1 << 11 | 1 << 13 | 1 << 9    // MPRV, MPP = S, FS, VS
    csrs mstatus, t1
    sfence.vma
    li s0, TABLE
    li s2, PLAIN + 0x100        // not the offset of a PTE: loads of the same offset wait
    li s3, DENIED + 0x100
    li s4, FIXED + 0x100
    li s5, UNCACHED + 0x100
    li a4, 5
    li a5, 0
    li a2, 0
    li a6, 8
#if SLOP_VECTOR
    vsetivli x0, 4, e32, m1, ta, ma
    vmv.v.i v1, 3
#endif
    fcvt.d.l fa0, a4

    li t0, 1
    CASE 0, 1, nop, sd a4, 0(s2)
    CASE 0, 1, nop, sb a4, 9(s2)
    CASE 0, 1, nop, fsd fa0, 16(s2)
    li t0, 2
    CASE 0, 1, nop, amoadd.d a5, a4, (s2)
    CASE 0, 1, nop, amoswap.w.aqrl a5, a4, (s2)
    CASE 0, 1, nop, amomaxu.d x0, a4, (s2)
    CASE 0, 1, "amoadd.w a5, a4, (s2)", amoadd.w a5, a4, (s2)
    li t0, 3
    CASE 0, 1, "lr.d a5, (s2)", sc.d a5, a4, (s2)
    CASE 0, 1, "lr.w a5, (s2)", sc.w x0, a4, (s2)
    li t0, 4
    sc.d a5, a4, (s2)
    CASE 0, 2, nop, sc.d a5, a4, (s2)
    CASE 0, 2, nop, sc.w x0, a4, (s2)
#if SLOP_VECTOR
    li t0, 5
    CASE 0, 1, nop, vse32.v v1, (s2)
    CASE 0, 1, nop, vsse32.v v1, (s2), a6
#endif
    li t0, 6
    CASE 3, 1, nop, sd a4, 0(s5)
    CASE 3, 1, nop, amoadd.d a5, a4, (s5)
    li t0, 7
    li s6, 0
    CASE 1, 2, nop, amoadd.d a5, a4, (s3)
    CASE 1, 2, nop, sd a4, 0(s3)
    CASE 1, 2, nop, sc.d a5, a4, (s3)
    li t1, 12
    blt s6, t1, fail            // the SC may fail instead
    li t0, 8
    CASE 2, 0, nop, amoadd.d a5, a4, (s4)
    CASE 2, 0, nop, sd a4, 0(s4)
    CASE 2, 0, "lr.d a5, (s4)", sc.d a5, a4, (s4)
    li t0, 9
    .irp f, "fence r, r", "fence rw, rw", "fence.tso"
    CASE_A "\f", lr.d a5, (s2)
    CASE_A "\f", lr.w.aq x0, (s2)
#if SLOP_VECTOR
    CASE_A "\f", vle32.v v1, (s2)
    CASE_A "\f", vlse32.v v1, (s2), a6
    CASE_A "\f", vle32ff.v v1, (s2)
#endif
    .endr
    li t0, 10
    li s8, BUSY
    li s10, -1
    srli s10, s10, 1
    CASE_PTE amoadd.d a5, a4, (s2)
    CASE_PTE amoswap.w x0, a4, (s2)
    li t0, 0
fail:
    li t1, 1 << 17
    csrc mstatus, t1
    li t1, EXIT
    sd t0, 0(t1)
1:  j 1b

    // Counts and goes on behind the instruction. No MRET, so that MPP is S again.
    .align 2
handler:
    addi s6, s6, 1
    li t5, 1 << 12
    csrc mstatus, t5
    csrr t6, mepc
    jr 4(t6)

    .data
    .align 12
plain:  .space 4096
busy:   .space 4096
denied: .space 4096
table0: .space 4096
table1: .space 4096
table2: .space 4096
