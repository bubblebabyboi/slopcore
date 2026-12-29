// Vector encodings that the manual reserves, each one bit or one field away from an
// instruction (#318): vsub, vminu, vmin, vmaxu, vmax, vmsltu, vsbc and vmsbc with an
// immediate, vmv<nr>r.v and the moves of element 0 with a mask, and vs<nr>r.v with a
// width other than 8. With one register and with groups of eight:
//  1: each traps, with the instruction in mtval
//  2: they have changed nothing: vl, a0, fa0, v8 to v15, memory
//  3: the instructions next to them do not trap
// Exit store: 0 = pass, else 16 * the number of the encoding + the test.
    .option norvc
    .option arch, +v
    .text
    .globl _start
.equ EXIT, 0x10000000

// vd or vs3 = v8, vs2 = v16, vs1, rs1 or immediate = 1, or 10; memory at a2
.macro RESERVED insn
    addi s1, s1, 1
    li s7, 0
    li s8, \insn
    .4byte \insn
    bne s7, s8, fail
.endm
.macro LEGAL insn
    addi s1, s1, 1
    li s7, 0
    .4byte \insn
    bnez s7, fail
.endm

.macro ALL sew, lmul
    vsetivli x0, 8, e8, m1, ta, ma
    la t1, pattern
    vl8re8.v v8, (t1)
    vl8re8.v v16, (t1)
    vmv.v.i v0, 5
    li t1, 0x1234
    mv a0, t1
    fmv.d.x fa0, t1
    vsetivli x0, 5, \sew, \lmul, ta, ma

    li t0, 1
    li s1, 0
    .irp insn, 0x0b00b457, 0x0900b457, 0x1300b457, 0x1100b457, 0x1700b457, 0x1500b457, 0x1b00b457, 0x1900b457
    RESERVED \insn              // vsub.vi, vminu.vi, vmin.vi, vmaxu.vi, without and with a mask
    .endr
    .irp insn, 0x1f00b457, 0x1d00b457, 0x6b00b457, 0x6900b457, 0x4900b457, 0x4f00b457, 0x4d00b457
    RESERVED \insn              // vmax.vi, vmsltu.vi, vsbc.vim, vmsbc.vi, vmsbc.vim
    .endr
    .irp insn, 0x9d003457, 0x9d00b457, 0x9d01b457, 0x9d03b457, 0x41002557, 0x40056457, 0x41001557, 0x40055457
    RESERVED \insn              // with a mask: vmv1r to vmv8r, vmv.x.s, vmv.s.x, vfmv.f.s, vfmv.s.f
    .endr
    .irp insn, 0x02865427, 0x02866427, 0x02867427, 0x22865427, 0x22866427, 0x22867427
    RESERVED \insn              // vs1r, vs2r with widths of 16, 32 and 64
    .endr
    .irp insn, 0x62865427, 0x62866427, 0x62867427, 0xe2865427, 0xe2866427, 0xe2867427
    RESERVED \insn              // vs4r, vs8r
    .endr

    li t0, 2
    csrr t1, vl
    li t2, 5
    bne t1, t2, fail
    li t2, 0x1234
    bne a0, t2, fail
    fmv.x.d t1, fa0
    bne t1, t2, fail
    li t1, 512
    mv t3, a2
1:  ld t2, 0(t3)                // nothing was stored
    bnez t2, fail
    addi t3, t3, 8
    addi t1, t1, -8
    bnez t1, 1b
    la t3, copy
    la t4, pattern
    vs8r.v v8, (t3)
    li t1, 512
1:  ld t2, 0(t3)
    ld t5, 0(t4)
    bne t2, t5, fail
    addi t3, t3, 8
    addi t4, t4, 8
    addi t1, t1, -8
    bnez t1, 1b

    li t0, 3
    li s1, 0
    .irp insn, 0x0b00c457, 0x0900c457, 0x1300c457, 0x1100c457, 0x1700c457, 0x1500c457, 0x1b00c457, 0x1900c457
    LEGAL \insn                 // the same with .vx
    .endr
    .irp insn, 0x1f00c457, 0x1d00c457, 0x6b00c457, 0x6900c457, 0x4900c457, 0x4f00c457, 0x4d00c457
    LEGAL \insn
    .endr
    .irp insn, 0x9f003457, 0x9f00b457, 0x9f01b457, 0x9f03b457, 0x43002557, 0x42056457, 0x43001557, 0x42055457
    LEGAL \insn                 // the same without a mask
    .endr
    .irp insn, 0x02865407, 0x02866407, 0x02867407, 0x22865407, 0x62866407, 0xe2867407
    LEGAL \insn                 // vl1re16, vl1re32, vl1re64, vl2re16, vl4re32, vl8re64
    .endr
    .irp insn, 0x02860427, 0x22860427, 0x62860427, 0xe2860427
    LEGAL \insn                 // vs1r, vs2r, vs4r, vs8r
    .endr
    li t1, 512
    mv t3, a2
1:  sd x0, 0(t3)
    addi t3, t3, 8
    addi t1, t1, -8
    bnez t1, 1b
.endm

_start:
    la t1, handler
    csrw mtvec, t1
    li t1, 0x6600               // FS and VS on
    csrs mstatus, t1
    la a2, data
    li ra, 3
    ALL e32, m1
    ALL e64, m8
    li t0, 0
    li s1, 0
    j exit

    .balign 64
handler:                        // illegal: keep the instruction, go on behind it
    csrr t5, mcause
    li t2, 2
    bne t5, t2, fail
    csrr s7, mtval
    csrr t5, mepc
    addi t5, t5, 4
    csrw mepc, t5
    mret
fail:
    bnez t0, exit
    li t0, 15
exit:
    slli s1, s1, 4
    or t0, t0, s1
    li t1, EXIT
    sd t0, 0(t1)
1:  j 1b

    .data
    .balign 64
data:
    .fill 64, 8, 0
copy:
    .fill 64, 8, 0
pattern:
    .set i, 0
    .rept 64
    .dword 0x0123456789abcdef + 0x1111111111111111 * (i & 7) + i
    .set i, i + 1
    .endr
