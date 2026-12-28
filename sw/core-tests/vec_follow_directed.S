// Vector instructions right behind others (#192). The out-of-order core reads
// the operands of the next one while the last one still works, and some are
// done in one cycle. Each case with 0 to 8 instructions in between, three times.
//  1: vset* with a result, then one without: both are right
//  2: vset* with a result, then an illegal vector instruction
//  3: an FP result that is there at once (NaN, infinity, division by 0), then
//     vector instructions with vl = 0, without and with a scalar result
//  4: five scalar results in a row
//  5: a load that traps at an element: what is behind it runs once
//  6: operands that come straight from a load, behind a long instruction
//  7: legal or not depends on the vset* just before, not on the one before that
//     The same for one that waits while a long instruction runs
//  8: a wrong guess removes a vector instruction that has read its operands
//  9: scalar stores, a vector load of them, a vector store, scalar loads of it
// 10: vector FP raises a flag: FS is Dirty. Without a flag only the trace shows it
// 11: legal or not depends on vstart, frm or a vtype from a register, changed just before
// t0 = test; exit store 0 = pass.
    .option norvc
    .option arch, +v
    .text
    .globl _start
.equ EXIT, 0x10000000

.macro GAP n
    .rept \n
    addi t6, t6, 1
    .endr
.endm
.macro ALL_GAPS macro
    .irp n, 0, 1, 2, 3, 4, 5, 6, 7, 8
    \macro \n
    .endr
.endm
.macro IS reg, value
    li t1, \value
    bne \reg, t1, fail
.endm
.macro TRAPS count              // so many since the last time
    IS s7, \count
    li s7, 0
.endm

.macro CASE1 n
    vsetvli a1, a0, e64, m1, ta, ma
    GAP \n
    vsetivli x0, 3, e64, m1, ta, ma
    csrr a2, vl
    IS a1, 5
    IS a2, 3
.endm
.macro CASE2 n
    vsetvli a1, a0, e64, m2, ta, ma
    GAP \n
    vadd.vv v8, v8, v9          // m2: no v9
    IS a1, 5
    TRAPS 1
.endm
.macro CASE3 n
    vsetivli x0, 0, e64, m1, ta, ma
    fmadd.s fa1, fs0, fs1, fs1
    GAP \n
    vmsif.m v4, v6
    fmv.x.d a1, fa1
    fmul.d fa2, fs2, fs2
    GAP \n
    vcpop.m a2, v6
    fmv.x.d a3, fa2
    fdiv.d fa3, fs1, fs3
    GAP \n
    vfirst.m a4, v6
    fmv.x.d a5, fa3
    fadd.s fa4, fs0, fs0
    GAP \n
    vadd.vv v8, v8, v8
    fmv.x.d a6, fa4
    IS a1, 0xffffffff7fc00000
    IS a2, 0
    IS a3, 0x7ff0000000000000
    IS a4, -1
    IS a5, 0x7ff0000000000000
    IS a6, 0xffffffff7fc00000
.endm
.macro CASE4 n
    vsetvli a1, a0, e64, m1, ta, ma
    GAP \n
    vcpop.m a2, v5              // of 5 ones
    GAP \n
    vmv.x.s a3, v7
    vsetvli a4, x0, e8, m8, ta, ma
    GAP \n
    vfirst.m a5, v5
    vsetivli a6, 0, e64, m1, ta, ma
    vcpop.m a7, v5
    IS a1, 5
    IS a2, 5
    IS a3, 77
    IS a4, 512
    IS a5, 0
    IS a6, 0
    IS a7, 0
.endm
.macro CASE5 n
    vsetivli x0, 4, e64, m1, ta, ma
    vmv.v.i v10, 0
    vlse64.v v8, (s0), s4       // the second element is not aligned
    GAP \n
    vadd.vi v10, v10, 1
    vlse64.v v8, (s0), s4
    vse64.v v10, (s1)
    ld a1, 0(s1)
    ld a2, 24(s1)
    IS a1, 1
    IS a2, 1
    TRAPS 2
.endm
.macro CASE6 n
    vsetvli t2, x0, e64, m8, ta, ma
    addi s5, s5, 13
    sd s5, 0(s1)
    vadd.vv v16, v16, v24       // long: 64 elements
    ld a1, 0(s1)
    vsetivli x0, 2, e64, m1, ta, ma
    GAP \n
    vmv.v.x v8, a1
    ld a2, 0(s0)
    vadd.vx v8, v8, a2
    fld fa1, 0(s1)
    vfmv.v.f v9, fa1
    ld a3, 0(s1)
    vsrl.vx v9, v9, a3          // by the low 6 bits
    vmv.x.s a4, v8
    vmv.x.s a5, v9
    ld a2, 0(s0)
    add t2, s5, a2
    bne a4, t2, fail
    srl t2, s5, s5
    bne a5, t2, fail
.endm
.macro CASE7 n
    vsetvli t2, x0, e64, m8, ta, ma
    vadd.vv v16, v16, v24
    vsetivli x0, 4, e64, m1, ta, ma
    GAP \n
    vadd.vv v9, v9, v9          // not with m8
    vsetvli t2, x0, e64, m8, ta, ma
    vadd.vv v16, v16, v24
    vsetivli x0, 4, e64, m1, ta, ma
    GAP \n
    vle64.v v9, (s0)            // the same for a load, and a store
    vsetvli t2, x0, e64, m8, ta, ma
    vadd.vv v16, v16, v24
    vsetivli x0, 4, e64, m1, ta, ma
    GAP \n
    vse64.v v9, (s1)
    TRAPS 0
    IS t2, 64                   // so many elements: they were long
    vsetivli x0, 4, e64, m1, ta, ma
    vadd.vv v9, v9, v9
    vsetvli t2, x0, e64, m8, ta, ma
    GAP \n
    vle64.v v9, (s0)
    vadd.vv v9, v9, v9
    TRAPS 2
    vsetivli x0, 4, e64, m1, ta, ma
    vwadd.vv v8, v9, v9         // not with e64. Behind its trap nothing runs,
    vsetvli t2, x0, e64, m8, ta, ma  // so this one starts at once
    GAP \n
    vle64.v v9, (s0)
    TRAPS 2
    vsetvli t2, x0, e64, m8, ta, ma
    vadd.vv v16, v16, v24       // the next one waits for it, and is judged meanwhile
    GAP \n
    vle64.v v9, (s0)
    vadd.vv v16, v16, v24
    GAP \n
    vse64.v v9, (s1)
    vadd.vv v16, v16, v24
    GAP \n
    vadd.vv v9, v9, v9
    TRAPS 3
    vsetvl x0, x0, s6           // no such vtype
    GAP \n
    vadd.vv v8, v8, v8
    vse64.v v8, (s1)
    vsetivli x0, 4, e64, m1, ta, ma
    vadd.vv v8, v8, v8
    TRAPS 2
.endm
.macro CASE8 n
    mul s3, s3, s8              // a random number, its top bit the way
    addi s3, s3, 0x5b
    srli t3, s3, 63
    add s9, s9, t3
    vsetvli t2, x0, e64, m8, ta, ma
    vadd.vv v16, v16, v24
    vsetivli x0, 4, e64, m1, ta, ma
    li t1, 1
    div t4, t3, t1              // the same, but late
    beqz t4, 1f
    GAP \n
    vadd.vx v10, v10, t1
    vle64.v v11, (s0)
1:  vmv.x.s a1, v10
    bne a1, s9, fail
.endm
.macro CASE9 n
    vsetivli x0, 4, e64, m1, ta, ma
    addi s5, s5, 7
    sd s5, 0(s1)
    sd s7, 8(s1)
    sw s5, 16(s1)
    sw s5, 20(s1)
    sd s5, 24(s1)
    GAP \n
    vle64.v v8, (s1)
    vadd.vi v8, v8, 1
    vse64.v v8, (s2)
    GAP \n
    ld a1, 0(s2)
    ld a2, 8(s2)
    lw a3, 20(s2)
    ld a4, 24(s2)
    addi t1, s5, 1
    bne a1, t1, fail
    bne a4, t1, fail
    bne a3, s5, fail
    IS a2, 1
.endm

.macro CASE10 n
    vsetivli x0, 2, e64, m1, ta, ma
    vfmv.v.f v8, fs1
    li t2, 0x6000               // FS
    li t3, 0x2000
    .irp other, fs2, fs1        // 1.0 + 1e300, 1.0 + 1.0
    csrw fflags, x0
    csrc mstatus, t3            // Clean
    GAP \n
    vfadd.vf v9, v8, \other
    GAP \n
    csrr a1, mstatus
    csrr a2, fflags
    .ifc \other, fs2
    and a1, a1, t2
    bne a1, t2, fail
    IS a2, 1
    .else
    IS a2, 0
    .endif
    .endr
.endm

.macro CASE11 n
    vsetivli x0, 4, e64, m1, ta, ma
    csrwi vstart, 1
    GAP \n
    vredsum.vs v9, v8, v8       // needs vstart = 0
    csrwi vstart, 1
    fadd.d fa1, fs1, fs1
    GAP \n
    vcpop.m a1, v5              // the same behind the FPU
    TRAPS 2
    csrwi vstart, 1
    vadd.vv v9, v9, v9          // leaves 0
    GAP \n
    vcpop.m a1, v5
    csrwi vstart, 1
    vse64.v v9, (s1)            // so does this
    GAP \n
    vcpop.m a2, v5
    csrwi vstart, 1
    vsetivli x0, 3, e64, m1, ta, ma  // and this
    GAP \n
    vcpop.m a3, v5
    IS a1, 4
    IS a2, 4
    IS a3, 3
    csrwi frm, 5
    GAP \n
    vfadd.vv v9, v8, v8         // no such rounding mode
    csrwi frm, 0
    GAP \n
    vfadd.vv v9, v8, v8
    TRAPS 1
    vsetvl x0, x0, s6           // no such vtype
    GAP \n
    vl1re64.v v9, (s0)          // needs none
    vsetvl x0, x0, s6
    GAP \n
    vle64.v v9, (s0)
    TRAPS 1
    vsetvl x0, a0, s10
    GAP \n
    vle64.v v9, (s0)
    vsetvl x0, a0, s6
    vsetvl x0, a0, s10          // the last one counts
    GAP \n
    vadd.vv v9, v9, v9
    vmv.x.s a1, v9
    IS a1, 2
    TRAPS 0
.endm

.macro TEST number, macro
    li t0, \number
    li s11, 3
2:  ALL_GAPS \macro
    addi s11, s11, -1
    beqz s11, 3f
    j 2b
3:
.endm

    .balign 64
_start:
    la t1, handler
    csrw mtvec, t1
    li t1, 0x2200               // FP and vectors on
    csrs mstatus, t1
    la t1, numbers
    flw fs0, 0(t1)
    fld fs1, 8(t1)
    fld fs2, 16(t1)
    fld fs3, 24(t1)
    la s0, data
    la s1, words
    la s2, words2
    li s3, 0x1234567
    li s4, 12
    li s5, 1000
    li s6, 4                    // LMUL = 4 is reserved
    li s7, 0
    li s8, 0x5851f42d4c957f2d
    li s9, 0
    li s10, 0xd8                // e64, m1, ta, ma
    li t6, 0
    li a0, 5
    vsetvli t2, x0, e8, m8, ta, ma
    vmv.v.i v0, -1
    vmv.v.i v8, 0
    vmv.v.i v16, 0
    vmv.v.i v24, 1
    vsetivli x0, 8, e64, m1, ta, ma
    vmv.v.i v5, -1
    li t1, 77
    vmv.v.x v7, t1

    TEST 1, CASE1
    TEST 2, CASE2
    TEST 3, CASE3
    TEST 4, CASE4
    TEST 5, CASE5
    TEST 6, CASE6
    TEST 7, CASE7
    vsetivli x0, 4, e64, m1, ta, ma
    vmv.v.i v10, 0
    TEST 8, CASE8
    TEST 9, CASE9
    TEST 10, CASE10
    TEST 11, CASE11
    li t0, 0
    j exit

    .balign 64
handler:                        // illegal, or a load that is not aligned: go on behind it
    csrr t5, mcause
    li t2, 2
    beq t5, t2, 1f
    li t2, 4
    bne t5, t2, fail
1:  csrw vstart, x0
    addi s7, s7, 1
    csrr t5, mepc
    addi t5, t5, 4
    csrw mepc, t5
    mret
fail:
exit:
    li t1, EXIT
    sd t0, 0(t1)
1:  j 1b

    .data
    .balign 64
data:
    .dword 1, 2, 3, 4, 5, 6, 7, 8
words:
    .fill 8, 8, 0
words2:
    .fill 8, 8, 0
numbers:
    .word 0x7fc00001, 0
    .double 1.0
    .double 1e300
    .double 0.0
