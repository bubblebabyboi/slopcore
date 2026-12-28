// vset* and what is around it (#363). In the out-of-order core an ALU makes the new vl, and
// vl and vtype change later, in the order of the program. Each case with 0 to 8
// instructions in between, three times.
//  1: every form gives the right vl, with an AVL straight from a load, a multiply, a divide,
//     a vector or another vset*
//  2: the form with x0 twice keeps vl, as far as it fits, behind each of the others
//  3: the same behind a fault-only-first load that makes vl shorter, or does not
//  4: a vtype that does not exist: vl = 0, vill, and the next vector instruction traps
//  5: vset* leaves vstart = 0 for the next one
//  6: a vset* behind a wrong guess changes nothing
//  7: a vset* behind a load that traps, an ECALL or an illegal vector instruction changes nothing
//     before the handler has read vl and vtype
//  8: with VS = Off it traps and changes nothing. Else VS is Dirty behind it
//  9: a vset* with a result, and multiplies that keep an ALU from starting
// 10: how long 64 of them take, with an AVL in a register and without, and 64 loads of one word,
//     alone and each behind an addition
// The timer may interrupt it anywhere (core_tb --irq-timer-every). The handler then changes vl
// and vtype, and puts them back.
// With ONLY_RESULTS without 10 (vset_results_directed).
// t0 = test; exit store 0 = pass.
    .option norvc
    .option arch, +v, +zbb
    .text
    .globl _start
.equ EXIT, 0x10000000
.equ E8M1, 0xc0
.equ E8M8, 0xc3
.equ E32M1, 0xd0
.equ E64M1, 0xd8
.equ E64M8, 0xdb

.macro GAP n
    .rept \n
    addi t6, t6, 1
    .endr
.endm
.macro IS reg, value
    li t1, \value
    bne \reg, t1, fail
.endm
.macro VL_IS value, type        // both CSRs
    csrr t3, vl
    csrr t4, vtype
    IS t3, \value
    IS t4, \type
.endm
.macro TRAPS count              // so many since the last time
    IS s7, \count
    li s7, 0
.endm

.macro CASE1 n
    .irp avl, 0, 1, 7, 8, 9, 63, 64, 65, 511, 512, 513, 0x7fffffffffffffff, -1
    li t2, \avl
    sd t2, 0(s1)
    li t5, \avl                 // min(AVL, 8), unsigned
    li t4, 8
    minu t5, t5, t4
    ld a0, 0(s1)
    vsetvli a1, a0, e64, m1, ta, ma
    GAP \n
    csrr t3, vl
    bne a1, t5, fail
    bne t3, t5, fail
    .endr
    li a0, 3
    mul a0, a0, s8
    vsetvli a1, a0, e8, m1, ta, ma
    GAP \n
    vmv.v.i v9, 1
    div a0, a0, s8
    vsetvli x0, a0, e64, m1, ta, ma
    GAP \n
    vmv.v.i v9, 2
    vmv.x.s a0, v9
    vsetvli a2, a0, e64, m1, ta, ma
    GAP \n
    vmv.v.i v9, 7
    vsetvli a3, x0, e64, m8, ta, ma
    vsetvli a4, a3, e32, m1, ta, ma
    GAP \n
    vsetvli a5, a4, e64, m1, ta, ma
    vsetvli a6, a5, e8, m8, ta, ma
    vsetvli a6, a6, e8, m8, ta, ma
    GAP \n
    vcpop.m a7, v5
    vsetivli s10, 31, e8, m1, ta, ma
    vsetivli x0, 9, e8, m1, ta, ma
    GAP \n
    vcpop.m t2, v5
    IS a1, 15
    IS a2, 2
    IS a3, 64
    IS a4, 16
    IS a5, 8
    IS a6, 8
    IS a7, 8
    IS s10, 31
    IS t2, 9
    VL_IS 9, E8M1
    vsetivli x0, 8, e64, m1, ta, ma
    vse64.v v9, (s1)
    ld a1, 0(s1)
    ld a2, 8(s1)
    ld a3, 16(s1)
    IS a1, 7
    IS a2, 7
    IS a3, 2                    // of the second vmv
.endm
.macro CASE2 n
    li a0, 100
    vsetvli a1, a0, e8, m8, ta, ma
    GAP \n
    vsetvli x0, x0, e8, m8, ta, ma
    csrr a2, vl
    IS a2, 100
    vsetvli x0, x0, e64, m1, ta, ma  // the ISA reserves this one. Here vl gets as small as it must
    GAP \n
    vcpop.m a2, v5
    IS a2, 8
    vsetivli x0, 5, e8, m1, ta, ma
    GAP \n
    vsetvli x0, x0, e16, m2, ta, ma
    vsetvli x0, x0, e32, m4, ta, ma
    vsetvli x0, x0, e64, m8, ta, ma
    vcpop.m a2, v5
    IS a2, 5
    VL_IS 5, E64M8
    vsetvli x0, a0, e64, m1, ta, ma
    vsetvl x0, s4, s6           // vl = 4 instead of 8
    GAP \n
    vsetvli x0, x0, e32, mf2, ta, ma
    vcpop.m a2, v5
    IS a2, 4
    vsetvl x0, a0, s6           // and 8 again
    GAP \n
    vsetvli x0, x0, e32, mf2, ta, ma
    vcpop.m a2, v5
    IS a2, 8
    div a3, a0, s4              // 25, late
    vsetvli x0, a3, e8, m1, ta, ma
    vsetvli x0, x0, e16, m2, ta, ma
    GAP \n
    vcpop.m a2, v5
    IS a2, 25
.endm
.macro CASE3 n
    vsetivli x0, 8, e64, m1, ta, ma
    vle64ff.v v8, (s2)          // 3 elements may be read
    GAP \n
    vsetvli x0, x0, e64, m1, ta, ma
    csrr a1, vl
    vsetivli x0, 8, e64, m1, ta, ma
    vle64ff.v v8, (s2)
    vsetvli x0, x0, e32, mf2, ta, ma
    vcpop.m a2, v5
    vsetivli x0, 8, e64, m1, ta, ma
    vle64ff.v v8, (s2)
    GAP \n
    vsetivli a3, 6, e64, m1, ta, ma
    csrr a4, vl
    vle64ff.v v8, (s0)          // all may be read
    vsetvli x0, x0, e32, mf2, ta, ma
    GAP \n
    vcpop.m a5, v5
    vsetivli x0, 8, e64, m1, ta, ma
    vle64ff.v v8, (s2)
    GAP \n
    vcpop.m a6, v5
    vsetvli a7, x0, e64, m1, ta, ma
    IS a1, 3
    IS a2, 3
    IS a3, 6
    IS a4, 6
    IS a5, 6
    IS a6, 3
    IS a7, 8
    TRAPS 0
.endm
.macro CASE4 n
    vsetivli x0, 5, e64, m1, ta, ma
    vsetvli a1, s4, 4          // LMUL = 4 is reserved
    GAP \n
    vadd.vv v8, v8, v8
    csrr a2, vl
    csrr a3, vtype
    TRAPS 1
    IS a1, 0
    IS a2, 0
    IS a3, 0x8000000000000000
    vsetivli x0, 5, e64, m1, ta, ma
    GAP \n
    vsetivli a1, 5, 4
    vle64.v v8, (s0)
    IS a1, 0
    TRAPS 1
    vsetivli x0, 5, e64, m1, ta, ma
    vadd.vv v8, v8, v8
    GAP \n
    vsetvli x0, x0, 0x1d8       // e64, m1, ta, ma, and a bit that is reserved
    vse64.v v8, (s1)
    TRAPS 1
    csrr a2, vl
    IS a2, 0
    vsetvli a1, x0, 4
    vsetvli a1, x0, e64, m1, ta, ma  // only the last one counts
    GAP \n
    vadd.vv v8, v8, v8
    IS a1, 8
    TRAPS 0
.endm
.macro CASE5 n
    vsetivli x0, 6, e64, m1, ta, ma
    csrwi vstart, 3
    vsetivli x0, 5, e64, m1, ta, ma
    GAP \n
    vcpop.m a1, v5              // illegal with vstart
    csrwi vstart, 3
    GAP \n
    vsetvli x0, s4, e64, m1, ta, ma
    vmv.v.i v9, 3
    vmv.x.s a2, v9              // element 0 was written, too
    csrwi vstart, 2
    vsetvli x0, x0, e64, m1, ta, ma
    csrr a3, vstart
    IS a1, 5
    IS a2, 3
    IS a3, 0
    TRAPS 0
.endm
.macro CASE6 n
    mul s3, s3, s9              // a random number, its top bit the way
    addi s3, s3, 0x5b
    srli t3, s3, 63
    vsetivli x0, 7, e64, m1, ta, ma
    li t1, 1
    div t4, t3, t1              // the same, but late
    beqz t4, 1f
    GAP \n
    vsetivli x0, 3, e32, m1, ta, ma
    vsetvli a1, s4, e8, m1, ta, ma
    vsetvli x0, x0, e16, m2, ta, ma
    vsetivli x0, 2, e64, m1, ta, ma
    vsetivli a1, 5, e64, m1, ta, ma
    vsetivli x0, 5, e64, m1, ta, ma
1:  vcpop.m a2, v5
    csrr a3, vl
    slli t3, t3, 1
    li t1, 7
    sub t1, t1, t3
    bne a2, t1, fail
    bne a3, t1, fail
.endm
.macro CASE7 n
    .irp what, "ld t2, 1(s0)", "ecall", "vadd.vv v8, v8, v9"
    li a1, 99
    vsetivli x0, 7, e64, m2, ta, ma  // m2: no v9
    \what
    GAP \n
    vsetivli a1, 3, e32, m1, ta, ma
    vsetivli x0, 4, e8, m1, ta, ma
    csrr a2, vl
    IS s10, 7                   // the handler saw them
    IS s11, 0xd9
    IS a1, 3
    IS a2, 4
    TRAPS 1
    .endr
    vsetivli x0, 7, e64, m1, ta, ma
    vlse64.v v8, (s0), s4       // the second element is not aligned
    GAP \n
    vsetivli x0, 2, e64, m1, ta, ma
    IS s10, 7
    csrr a2, vl
    IS a2, 2
    TRAPS 1
.endm
.macro CASE8 n
    vsetivli x0, 7, e64, m1, ta, ma
    li t2, 0x600
    li a1, 99
    csrc mstatus, t2            // Off
    GAP \n
    vsetivli a1, 5, e64, m1, ta, ma
    vsetvli x0, s4, e8, m1, ta, ma
    csrs mstatus, t2
    csrr a2, vl
    IS a1, 99
    IS a2, 7
    TRAPS 2
    .irp insn, "vsetivli x0, 5, e64, m1, ta, ma", "vsetvli a1, s4, e64, m1, ta, ma", "vsetvli x0, x0, e64, m1, ta, ma"
    li t3, 0x200
    csrc mstatus, t3            // Clean
    GAP \n
    \insn
    GAP \n
    csrr a3, mstatus
    and a3, a3, t2
    bne a3, t2, fail
    .endr
.endm

.macro CASE9 n
    csrr a3, mscratch           // nothing is left in front of it
    GAP \n
    vsetivli a1, 7, e64, m1, ta, ma
    .rept 10
    mul a4, s8, s9              // they read their operands instead of the last ALU
    .endr
    vsetvli a2, x0, e8, m1, ta, ma
    .rept 10
    mulhu a4, s8, s9
    .endr
    add a1, a1, a2
    IS a1, 71
.endm

// 64 times, the second time from a warm cache
.macro TIME most, insns, than=x0
    li s10, 2
1:  fence
    csrr a3, mcycle
    .rept 64
    \insns
    .endr
    csrr a4, mcycle
    addi s10, s10, -1
    bnez s10, 2f
    j 3f
2:  j 1b
3:  sub a4, a4, a3
    li t1, \most
    add t1, t1, \than
    bgtu a4, t1, fail
    mv a5, a4                   // the next one can be measured against this one
.endm

.macro TEST number, macro
    li t0, \number
    li s5, 3
2:  .irp n, 0, 1, 2, 3, 4, 5, 6, 7, 8
    \macro \n
    .endr
    addi s5, s5, -1
    beqz s5, 3f
    j 2b
3:
.endm

    .balign 64
_start:
    la t1, handler
    csrw mtvec, t1
    li t1, 0x2200               // FP and vectors on
    csrs mstatus, t1
    la s0, data
    la s1, words
    la s2, denied - 24
    la t1, denied + 31          // 64 bytes that nobody may read, M neither
    srli t1, t1, 2
    csrw pmpaddr0, t1
    li t1, 0x98
    csrw pmpcfg0, t1
    li s3, 0x1234567
    li s4, 4
    li s6, 0xd8                 // e64, m1, ta, ma
    li s7, 0
    li s8, 5
    li s9, 0x5851f42d4c957f2d
    li t6, 0
    vsetvli t2, x0, e8, m8, ta, ma
    vmv.v.i v0, -1
    vmv.v.i v8, 0
    vsetvli t2, x0, e8, m1, ta, ma
    vmv.v.i v5, -1

    li t1, 0x80                 // the timer
    csrw mie, t1
    csrsi mstatus, 8

    TEST 1, CASE1
    TEST 2, CASE2
    TEST 3, CASE3
    TEST 4, CASE4
    TEST 5, CASE5
    TEST 6, CASE6
    TEST 7, CASE7
    TEST 8, CASE8
    TEST 9, CASE9
    csrci mstatus, 8
#ifndef ONLY_RESULTS
    li t0, 10
    li a0, 100
    TIME 130, "vsetvli a1, a0, e64, m1, ta, ma"
    TIME 90, "vsetivli x0, 1, e64, m1, ta, ma"
    TIME 230, "vle64.v v8, (s0)"
    // The F2 build takes a cycle more for a store, and for the pair. So the limit is relative.
    // The pair takes 6 cycles more than the store, and 7 if the cache does not hear of the first word.
    TIME 290, "vse64.v v8, (s0)"
    TIME 415, "vadd.vv v8, v8, v8; vle64.v v8, (s0)", a5
#endif
    li t0, 0
    j exit

    .balign 64
handler:
    csrw mscratch, t5
    csrr t5, mcause
    bltz t5, interrupt
    csrr t5, mstatus            // go on behind the instruction
    andi t5, t5, 0x600
    beqz t5, 1f                 // these CSRs trap with VS = Off
    csrr s10, vl
    csrr s11, vtype
    csrw vstart, x0
1:  addi s7, s7, 1
    csrr t5, mepc
    addi t5, t5, 4
    csrw mepc, t5
    csrr t5, mscratch
    mret
interrupt:
    csrr t5, mstatus
    andi t5, t5, 0x600
    beqz t5, 1f
    csrr tp, vstart
    csrr gp, vl
    csrr t5, vtype
    vsetvli sp, x0, e16, m2, ta, ma
    vsetivli x0, 9, e8, m1, ta, ma
    vsetvl x0, gp, t5
    csrw vstart, tp
1:  csrr t5, mscratch
    mret
fail:
exit:
    csrci mstatus, 8
    li t1, EXIT
    sd t0, 0(t1)
1:  j 1b

    .data
    .balign 64
data:
    .dword 1, 2, 3, 4, 5, 6, 7, 8
words:
    .fill 8, 8, 0
    .balign 4096                // the PMP splits this page, and not those of the others
    .fill 8, 8, 9
denied:
    .fill 8, 8, 0
