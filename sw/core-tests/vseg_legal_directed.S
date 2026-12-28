// Which segment loads and stores are legal (#387): NFIELDS * EMUL is at most 8, and
// the registers end at v31. Each number of fields with each LMUL, as unit-stride and
// strided load, unit-stride and indexed store, in the last registers that it can have:
//  1: a legal one does not trap there, and traps EMUL registers further
//  2: one with more than 8 registers traps
// t0 = test; exit store 0 = pass.
    .option norvc
    .option arch, +v
    .text
    .globl _start
.equ EXIT, 0x10000000
.equ VLSEG,   0x02046007        // of 32 bits, address in s0
.equ VLSSEG,  0x0a946007        // stride in s1
.equ VSSEG,   0x02046027
.equ VSUXSEG, 0x06046027        // index in v0

.macro ONE op, fields, reg, traps
    li s7, 0
    .4byte \op | ((\fields) - 1) << 29 | (\reg) << 7
    li t1, \traps
    bne s7, t1, fail
.endm
.macro FIELDS op, fields, emul
    .if (\fields) * (\emul) <= 8
    li t0, 1
    ONE \op, \fields, 32 - (\fields) * (\emul), 0
    .if (\fields) > 1
    ONE \op, \fields, 32 - (\fields) * (\emul) + (\emul), 1
    .endif
    .else
    li t0, 2
    ONE \op, \fields, 8, 1
    .endif
.endm
.macro SIZE lmul, emul
    vsetivli x0, 1, e32, \lmul, ta, ma
    .irp op, VLSEG, VLSSEG, VSSEG, VSUXSEG
    .irp fields, 1, 2, 3, 4, 5, 6, 7, 8
    FIELDS \op, \fields, \emul
    .endr
    .endr
.endm

_start:
    la t1, handler
    csrw mtvec, t1
    li t1, 0x6600               // FS and VS on
    csrs mstatus, t1
    la s0, data
    li s1, 32
    vsetivli x0, 1, e32, m1, ta, ma
    vmv.v.i v0, 0
    SIZE mf2, 1
    SIZE m1, 1
    SIZE m2, 2
    SIZE m4, 4
    SIZE m8, 8
    li t0, 0
    j exit

    .balign 64
handler:                        // illegal: count it, go on behind it
    csrr t5, mcause
    li t2, 2
    bne t5, t2, fail
    addi s7, s7, 1
    csrr t5, mepc
    addi t5, t5, 4
    csrw mepc, t5
    mret
fail:
    bnez t0, exit
    li t0, 99
exit:
    li t1, EXIT
    sd t0, 0(t1)
1:  j 1b

    .data
    .balign 64
data:
    .fill 8, 8, 0
