// What floating-point instructions do beside their result: fflags, FS and
// the rounding mode (#192).
//  1: a raised flag makes FS = Dirty, also when the result goes to an x
//     register; without a flag FS stays Clean
//  2: wrong guesses with an instruction on the wrong path that would raise
//     a flag, and a branch that waits for a divide: only the right path
//     changes fflags and FS
//  3: behind a load or store that traps: the same
//  4: frm 0 to 4 with dynamic rounding, and a static mode that differs
//  5: frm 5 to 7: only dynamic rounding traps, and changes nothing
//  6: static modes 5 and 6 trap
//  7: results of the FPU and of multiplies and divides that come at the
//     same time: 0 to 11 cycles between their starts, and in a row
// t0 = test; exit store 0 = pass.
    .option norvc
    .text
    .globl _start
.equ EXIT, 0x10000000
.equ FS_CLEAN, 0x4000
.equ FS_DIRTY, 0x6000
.equ NV, 16
.equ DZ, 8
.equ NX, 1

.macro CLEAN                    // no flags, FS = Clean
    csrw fflags, zero
    csrc mstatus, s8
    csrs mstatus, s9
.endm
.macro WANT flags, fs           // reading fflags does not change FS
    csrr a1, mstatus
    csrr a2, fflags
    li t1, \flags
    bne a2, t1, fail
    and t2, a1, s8
    li t1, \fs
    bne t2, t1, fail
.endm
// 1: right behind the instruction, then a few cycles later
.macro ONLY flags, fs, insn:vararg
    CLEAN
    \insn
    WANT \flags, \fs
    CLEAN
    \insn
    .rept 12
    nop
    .endr
    WANT \flags, \fs
.endm
// 2: s3 is a random number, its top bit the way of the branch
.macro GUESS flags, insn:vararg
    li s4, 100
1:  CLEAN
    mul s3, s3, s5
    addi s3, s3, 0x5b
    srli t3, s3, 63
    div t4, t3, s6              // s6 = 1: the same bit, but late
    beqz t4, 2f
    \insn
2:  csrr a1, mstatus
    csrr a2, fflags
    li t1, \flags
    mul t1, t1, t3
    bne a2, t1, fail
    and t2, a1, s8
    xor t2, t2, s9              // 0 = Clean, 0x2000 = Dirty
    slli t1, t3, 13
    bne t2, t1, fail
    addi s4, s4, -1
    bnez s4, 1b
.endm
// 3: the handler goes on behind both instructions
.macro BEHIND nops, access, reg, insn:vararg
    CLEAN
    li s7, 0
    li s10, 8 + 4 * \nops
    \access \reg, 0(s11)        // PA >= 2^56: access fault
    .rept \nops
    nop
    .endr
    \insn
    li t1, 1
    bne s7, t1, fail
    bnez a4, fail               // fflags in the handler
    WANT 0, FS_CLEAN
.endm
.macro ROUNDS mode, plus, minus // 2.5 and -2.5 to integers
    csrwi frm, \mode
    fcvt.w.d a1, fs5, dyn
    fcvt.w.d a2, fs6, dyn
    li t1, \plus
    bne a1, t1, fail
    li t1, \minus
    bne a2, t1, fail
    fcvt.w.d a1, fs5, rup
    fcvt.w.d a2, fs5, rtz
    li t1, 3
    bne a1, t1, fail
    li t1, 2
    bne a2, t1, fail
.endm
.macro TRAPS insn:vararg        // illegal, and nothing has changed
    CLEAN
    li s7, 0
    li s10, 4
    \insn
    li t1, 1
    bne s7, t1, fail
    WANT 0, FS_CLEAN
    fmv.x.d a1, ft0
    fmv.x.d a2, fs0
    bne a1, a2, fail
.endm

// 7: s7 = 4 is late, then \nops more cycles until the multiplies start
.macro MEET nops, op, want, insn:vararg
    fmv.d ft0, fs1
    div s7, s10, s6             // s10 = 4, s6 = 1
    fcvt.d.w ft2, s7            // the FPU starts behind it, too
    mv a3, s7
    .rept \nops
    addi a3, a3, 0
    .endr
    sub a3, a3, s10             // 0
    add a3, a3, s3
    \op a4, a3, s4
    \op a5, a3, s4
    \op a6, a3, s4
    \insn
    fadd.d ft1, ft0, fs1
    \insn
    fmv.x.d a1, ft0
    fmv.x.d a2, ft1
    fmv.x.d t1, ft2             // 4.0, as the result of all of them
    bne a1, t1, fail
    bne a2, t1, fail
    li t1, \want
    bne a4, t1, fail
    bne a5, t1, fail
    bne a6, t1, fail
.endm

_start:
    la t1, handler
    csrw mtvec, t1
    li t1, -1
    csrw pmpaddr0, t1
    li t1, 0x1f
    csrw pmpcfg0, t1
    li s8, FS_DIRTY             // the whole field
    li s9, FS_CLEAN
    csrs mstatus, s8
    csrw frm, zero
    la t1, numbers
    fld fs0, 0(t1)              // 1.0
    fld fs1, 8(t1)              // 0.0
    fld fs2, 16(t1)             // 3.0
    fld fs3, 24(t1)             // a signaling NaN
    fld fs4, 32(t1)             // 1e300
    fld fs5, 40(t1)             // 2.5
    fld fs6, 48(t1)             // -2.5
    fld fs7, 56(t1)             // 12.0

    li t0, 1
    ONLY NV, FS_DIRTY, feq.d a0, fs3, fs0
    ONLY NV, FS_DIRTY, flt.d a0, fs0, fs3
    ONLY NV, FS_DIRTY, fcvt.l.d a0, fs4, rtz
    ONLY NX, FS_DIRTY, fcvt.w.d a0, fs5, rtz
    ONLY NX, FS_DIRTY, fcvt.w.d x0, fs5, rtz
    ONLY DZ, FS_DIRTY, fdiv.d ft0, fs0, fs1
    ONLY 0, FS_DIRTY, fadd.d ft0, fs0, fs1
    ONLY 0, FS_CLEAN, feq.d a0, fs0, fs1
    ONLY 0, FS_CLEAN, fcvt.w.d a0, fs2, rtz
    ONLY 0, FS_CLEAN, fclass.d a0, fs3
    ONLY 0, FS_CLEAN, fmv.x.d a0, fs3

    li t0, 2
    li s3, 0x1234567
    li s5, 0x5851f42d4c957f2d
    li s6, 1
    GUESS NV, feq.d a0, fs3, fs0
    GUESS NX, fcvt.w.d a0, fs5, rtz
    GUESS NX, fdiv.d ft0, fs0, fs2
    GUESS DZ, fdiv.d ft0, fs0, fs1
    GUESS NX, fmadd.d ft0, fs4, fs0, fs2

    li t0, 3
    li s11, 1
    slli s11, s11, 60
    BEHIND 0, ld, t4, feq.d a0, fs3, fs0
    BEHIND 1, ld, t4, fcvt.w.d a0, fs5, rtz
    BEHIND 2, ld, t4, fdiv.d ft0, fs0, fs1
    BEHIND 0, fld, ft1, fdiv.d ft0, fs0, fs1
    BEHIND 0, sd, t4, feq.d a0, fs3, fs0
    BEHIND 1, sd, t4, fdiv.d ft0, fs0, fs1

    li t0, 4
    csrs mstatus, s8
    ROUNDS 0, 2, -2
    ROUNDS 1, 2, -2
    ROUNDS 2, 2, -3
    ROUNDS 3, 3, -2
    ROUNDS 4, 3, -3

    li t0, 5
    fmv.d ft0, fs0
    li s4, 5
5:  csrw frm, s4
    TRAPS fadd.d ft0, fs2, fs2, dyn
    TRAPS fmadd.d ft0, fs2, fs2, fs2, dyn
    TRAPS fsqrt.d ft0, fs2, dyn
    TRAPS fcvt.w.d a0, fs2, dyn
    li s7, 0                    // these do not round, or say how
    fadd.d ft1, fs0, fs1, rne
    fsgnjx.d ft1, ft1, fs6
    fsgnjn.d ft1, ft1, ft1
    fmax.d ft1, ft1, fs1
    feq.d a1, ft1, fs0
    flt.d a2, fs1, ft1
    fclass.d a3, ft1
    beqz a1, fail
    beqz a2, fail
    li t1, 64                   // a positive number
    bne a3, t1, fail
    bnez s7, fail
    addi s4, s4, 1
    li t1, 8
    bne s4, t1, 5b

    li t0, 6
    csrw frm, zero
    TRAPS .insn r 0x53, 5, 0x01, ft0, fs2, fs2      // fadd.d
    TRAPS .insn r 0x53, 6, 0x0d, ft0, fs2, fs2      // fdiv.d

    li t0, 7
    li s3, 3
    li s4, 5
    li s10, 4
    .irp n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11
    MEET \n, mul, 15, fadd.d ft0, fs0, fs2
    MEET \n, mul, 15, fmadd.d ft0, fs0, fs2, fs0
    MEET \n, mul, 15, fdiv.d ft0, fs7, fs2
    MEET \n, mul, 15, fcvt.d.w ft0, s7
    MEET \n, divu, 0, fadd.d ft0, fs0, fs2
    .endr
    li t0, 0
    j exit

    .balign 64
handler:                        // goes on s10 bytes behind the start of the trap
    csrr a4, fflags
    addi s7, s7, 1
    csrr t5, mcause
    li t6, 2
    beq t5, t6, 1f              // illegal
    li t6, 5
    beq t5, t6, 1f              // load access fault
    li t6, 7
    bne t5, t6, fail            // store access fault
1:  csrr t5, mepc
    add t5, t5, s10
    csrw mepc, t5
    mret
fail:
exit:
    li t1, EXIT
    sd t0, 0(t1)
1:  j 1b

    .data
    .align 3
numbers:
    .double 1.0, 0.0, 3.0
    .dword 0x7ff0000000000001
    .double 1e300, 2.5, -2.5, 12.0
