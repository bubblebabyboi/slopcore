// CSR instructions close to loads, stores, atomics and FP arithmetic, in random order
// (the assembler decides it, so each run is the same):
//   - CSRs that only traps and other CSR instructions look at, read and written in
//     every way, also behind values that come late and on wrong paths;
//   - SUM, MXR, MPRV and MPP, which decide whether a load or store beside them traps;
//   - FS and VS, which an FP load, an FP or a vector operation before it makes Dirty
//     (without the vector unit the vector operations trap);
//   - an interrupt that a program makes for itself: it comes before the next instruction;
//   - mtvec, and CSR instructions that trap.
// Meant for the "same" list (sim/ooo_tests.txt): every value and every trap is compared
// with the in-order core. t0 = test number; exit store 0 = pass.
// ra and sp count traps, gp = SUM, tp = MXR, s1 = MPRV, t2 = the other trap handler,
// t1 = memory that is not in the cache.
    .option norvc
    .option arch, +v
    .text
    .globl _start
#include "window_ops.h"

.set seed, 777
.macro put_csr f3, rd, no, rs1
    .word (\no << 20) | (\rs1 << 15) | (\f3 << 12) | (\rd << 7) | 0x73
.endm
// A CSR that no trap handler needs: sscratch, sepc, scause, stval, mscratch, mcause,
// mtval, stvec. (mepc is written, too, but a trap in between overwrites it.)
.macro any_number to
    rnd \to, 9
    .if \to < 4
        .set \to, \to + 0x140
    .elseif \to < 8
        .set \to, \to - 4 + 0x340
    .else
        .set \to, 0x105
    .endif
.endm
.macro any_csr
    any_number _n
    value _r
    value _s
    rnd _k, 12
    .if _k < 3
        put_csr 1, _r, _n, _s                // csrrw
    .elseif _k == 3
        put_csr 1, 0, _n, _s                 // csrw
    .elseif _k == 4
        put_csr 1, _r, _n, 0                 // csrrw from x0
    .elseif _k == 5
        put_csr 2, _r, _n, _s                // csrrs
    .elseif _k == 6
        put_csr 3, _r, _n, _s                // csrrc
    .elseif _k == 7
        put_csr 6, _r, _n, 21                // csrrsi
    .elseif _k == 8
        put_csr 7, 0, _n, 9                  // csrrci
    .elseif _k == 9
        put_csr 5, _r, _n, 13                // csrrwi
    .else
        put_csr 2, _r, _n, 0                 // csrr
    .endif
.endm
// What changes how a load or store beside it goes.
.macro any_mode
    rnd _k, 12
    .if _k < 3
        csrs sstatus, gp
    .elseif _k < 5
        csrc sstatus, gp
    .elseif _k == 5
        csrs sstatus, tp
    .elseif _k == 6
        csrc sstatus, tp
    .elseif _k == 7
        csrs mstatus, s1
    .elseif _k == 8
        csrc mstatus, s1
    .elseif _k == 9
        li t4, 1 << 11                       // MPP: S, if it was U
        csrs mstatus, t4
    .elseif _k == 10
        li t4, 3 << 11                       // U
        csrrc t4, mstatus, t4
    .else
        value _r
        csrr t4, mstatus
        xor t4, t4, gp
        put_csr 1, _r, 0x300, 29             // csrrw reg, mstatus, t4
    .endif
.endm
// A page is known for one mode, then the mode changes behind an access that takes long, and
// the page is not allowed any more, or is a different one.
.macro any_flip
    li t4, 1 << 19 | 1 << 18 | 1 << 17 | 1 << 11
    csrs mstatus, t4                         // MXR, SUM, MPRV, MPP = S
    ld a0, 0(s4)
    ld a1, 0(s5)
    sd a0, 0x20(s4)
    rnd _k, 3
    .if _k == 0
        cold_load
    .elseif _k == 1
        cold_store
    .endif
    ld a2, 8(s4)
    rnd _k, 5
    .if _k < 2
        csrc sstatus, gp
    .elseif _k == 2
        csrc sstatus, tp
    .elseif _k == 3
        csrc mstatus, s1
    .else
        csrrw a3, mstatus, x0
    .endif
    rnd _k, 4
    .if _k == 0
        sd a4, 0x10(s4)
        ld a5, 0x10(s4)
    .elseif _k == 1
        ld a5, 0(s4)
        sw a5, 0x18(s4)
    .elseif _k == 2
        ld a6, 0(s5)
        amoadd.d a5, a4, (s4)
    .else
        addi a7, a7, 1
        sb a7, 0x11(s4)
        lbu a6, 1(s5)
    .endif
.endm
// FS and VS: reads of them behind FP loads and arithmetic and vectors, sometimes from
// Initial.
.macro any_fp
    rnd _k, 9
    .if _k < 2
        li t4, 3 << 13 | 3 << 9
        csrc mstatus, t4
        li t4, 1 << 13 | 1 << 9
        csrs mstatus, t4
    .elseif _k == 6
        vsetivli x0, 4, e32, m1, ta, ma
        csrr t4, sstatus
    .elseif _k == 7
        vadd.vi v1, v2, 3
        csrr t4, mstatus
    .elseif _k == 8
        vmv.x.s a4, v1
        csrrci t4, sstatus, 2
    .elseif _k == 5
        fld ft0, 0(s0)
        csrr t4, sstatus
    .elseif _k == 2
        fadd.d ft1, ft0, ft1
        csrrci t4, sstatus, 2
    .elseif _k == 3
        csrr t4, sstatus
        fmv.d.x ft1, a0
    .elseif _k == 4
        fsd ft1, 8(s0)
        csrr t4, mstatus
    .else
        fdiv.d ft0, ft1, ft0
        flw ft1, 0(s0)
        csrr t4, mstatus
    .endif
.endm
// An interrupt: SSIP, SSIE and MIE. All three on: it comes at once.
.macro any_irq
    rnd _k, 8
    .if _k == 0
        csrsi mip, 2
    .elseif _k == 1
        csrsi mie, 2
    .elseif _k == 2
        csrci mie, 2
    .elseif _k == 3
        csrsi mstatus, 8
    .elseif _k == 4
        csrci mstatus, 8
    .elseif _k == 5
        csrrci a0, mstatus, 8
    .elseif _k == 6
        csrrsi a1, mip, 2
    .else
        li t4, 8
        csrrs a2, mstatus, t4
    .endif
.endm
.macro any_trap
    rnd _k, 5
    .if _k == 0
        ecall
    .elseif _k == 1
        csrw time, a0                        // read-only
    .elseif _k == 2
        csrrs a1, 0x145, a0                  // there is none
    .elseif _k == 3
        csrrw t2, mtvec, t2                  // the other handler
    .else
        lw a3, 1(s0)
    .endif
.endm
.macro any_window
    rnd _w, 18
    .if _w >= 16
        any_flip
    .elseif _w < 5
        any_op
    .elseif _w < 9
        any_csr
    .elseif _w < 12
        any_mode
    .elseif _w == 12
        any_fp
    .elseif _w == 13
        any_irq
    .elseif _w == 14
        any_trap
    .else
        value _r                             // a branch that nobody can guess, and a
        .word (7 << 20) | (_r << 15) | (7 << 12) | (28 << 7) | 0x13   // CSR on the wrong path
        slti t3, t3, 4
        beqz t3, skip_\@
        any_csr
        any_mode
        any_op
skip_\@:
    .endif
.endm
.macro set_up
    li a0, 1
    li a1, -2
    li a2, 0x12345678
    li a3, 0x7FFFFFFF
    li a4, 5
    li a5, -77
    li a6, 0x0123456789ABCDEF
    li a7, 9
    li gp, 1 << 18
    li tp, 1 << 19
    li s1, 1 << 17
    la t2, handler2
    li t4, 1 << 13 | 1 << 9                  // FS, VS = Initial
    csrs mstatus, t4
.endm

_start:
    li ra, 0
    li sp, 0
    la t1, handler
    csrw mtvec, t1
    li t1, -1
    csrw pmpaddr0, t1
    li t1, 0x1F                              // NAPOT, RWX
    csrw pmpcfg0, t1
    la s0, floats
    set_up
    // 1: without translation. Only the values count.
    li t0, 1
    la s2, near
    addi s3, s2, 8
    la s4, far
    addi s5, s4, 8
    addi s6, s2, 0x48
    addi s7, s4, 0x48
    addi s8, s2, 0x100
    addi s9, s2, 4
    addi s10, s4, 12
    addi s11, s2, 0x4C
    li t1, COLD
    .rept 500
    any_window
    .endr
    // 2: with MPRV, on pages that allow different things: SUM decides about the pages of
    //    U-mode for S-mode, and MXR about a page that can only be executed.
    li t0, 2
    csrw mie, x0
    csrc mstatus, s1
    la t1, table1
    srli t1, t1, 2
    ori t1, t1, 1
    la t3, table2
    sd t1, 8(t3)                             // 0x40000000
    la t1, table0
    srli t1, t1, 2
    ori t1, t1, 1
    la t3, table1
    sd t1, 0(t3)
    li t1, COLD >> 2 | 0xD7                  // 0x40200000: U, RW
    sd t1, 8(t3)
    la t3, table0
    la t1, near
    srli t1, t1, 2
    ori t4, t1, 0x07                         // S, RW; A and D come later
    sd t4, 0(t3)
    ori t4, t1, 0xD7                         // U, RW
    sd t4, 8(t3)
    ori t4, t1, 0x49                         // S, X only
    sd t4, 16(t3)
    la t1, far
    srli t1, t1, 2
    ori t4, t1, 0xD3                         // U, R only
    sd t4, 24(t3)
    la t1, table2
    srli t1, t1, 12
    li t3, 8 << 60
    or t1, t1, t3
    csrw satp, t1
    sfence.vma
    li t1, 0x40300000
    li s2, 0x40000000
    li s3, 0x40001008
    li s4, 0x40001000
    li s5, 0x40002008
    li s6, 0x40001048
    li s7, 0x40003048
    li s8, 0x40000100
    li s9, 0x40001004
    li s10, 0x4000200C
    li s11, 0x4000304C
    set_up
    .rept 700
    any_window
    .endr
    // 3: with MPRV and MPP = S, SIE alone changes behind a load that is not over. FS and VS
    //    are Dirty, so that nobody waits for them.
    li t0, 3
    li t4, 1 << 18 | 1 << 17 | 1 << 11 | 3 << 13 | 3 << 9   // SUM, too: the pages are those of U-mode
    csrs mstatus, t4
    li a7, 3                                 // from the second time on all of it is in the I$
2:
    .irp op, "csrsi sstatus, 2", "csrrci a4, sstatus, 2", "csrs sstatus, a6", "csrrc a4, sstatus, a6"
    li a6, 2
    addi t1, t1, 64                          // a miss each time
    .rept 12
    nop
    .endr
    ld a0, 0(t1)
    \op
    add a0, a0, a4
    fence
    .endr
    addi a7, a7, -1
    bnez a7, 2b
    csrc mstatus, s1
    csrci mstatus, 8
    // What the traps have counted.
    li t0, 4
    beqz ra, fail
    beqz sp, fail
    li t0, 0
fail:
    li t1, 0x10000000
    sd t0, 0(t1)
1:  j 1b

    // Two handlers that count in different registers. An exception skips its instruction,
    // an interrupt takes SSIP back.
.macro trap_handler counter, step
    csrr t5, mcause
    bltz t5, 1f
    csrr t6, mepc
    addi t6, t6, 4
    csrw mepc, t6
    addi \counter, \counter, \step
    csrr t6, mtval
    mret
1:  csrci mip, 2
    addi \counter, \counter, 1
    mret
.endm
    .align 2
handler:
    trap_handler ra, 16
    .align 2
handler2:
    trap_handler sp, 16

    .data
    .align 12
near:   .space 4096
far:    .space 4096
floats: .double 1.5, 0.25
    .align 12
table0: .space 4096
table1: .space 4096
table2: .space 4096
