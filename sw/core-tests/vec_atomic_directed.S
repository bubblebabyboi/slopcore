// An atomic or a CSR instruction that starts in the last cycle of a vector load or store,
// and a younger load or store that has to wait for it. Then an LR of the word right behind a
// vector load, which the data cache has read already, and an instruction for the head behind it.
// Meant for the "same" list, too.
    .option norvc
    .option arch, +v
    .text
    .globl _start
_start:
    li t1, 3 << 9 | 3 << 13
    csrs mstatus, t1
    la s2, data
    la s3, data + 1024
    li a1, 7
    li s11, 6
    vsetivli x0, 4, e64, m1, ta, ma
    vle64.v v1, (s2)
1:
    .irp vl, 1, 2, 4, 8
    .irp g, 0, 1, 2, 3, 4, 6
    .irp op, 0, 1, 2, 3, 4
    .irp v, 0, 1
    vsetivli x0, \vl, e64, m4, ta, ma
    .if \v
    vse64.v v4, (s3)
    .else
    vle64.v v4, (s3)
    .endif
    .if \op == 0
    amoadd.d a0, a1, (s2)
    .elseif \op == 1
    amoswap.d x0, a7, (s2)
    .elseif \op == 2
    lr.d a0, (s2)
    sc.d a2, a7, (s2)
    .elseif \op == 3
    vle64.v v8, (s3)
    amoxor.d a0, a1, (s2)
    .else
    addi a7, a7, 3
    amoadd.d a0, a7, (s2)
    amoadd.d a3, a0, (s2)
    .endif
    .rept \g
    addi a7, a7, 1
    .endr
    ld a4, 0(s2)
    sb a7, 1(s2)
    ld a5, 0(s2)
    .endr
    .endr
    .endr
    .endr
    .irp vl, 1, 2, 3, 4, 7, 8
    .irp op, 0, 1, 2, 3, 4
    addi s4, s3, 8 * \vl
    sd a7, 0(s4)
    fence rw, rw
    vsetivli x0, \vl, e64, m4, ta, ma
    vle64.v v4, (s3)
    lr.d a0, (s4)
    .if \op == 0
    csrr a2, mscratch
    .elseif \op == 1
    sc.d a2, a1, (s4)
    .elseif \op == 2
    amoadd.d a2, a1, (s4)
    .elseif \op == 3
    vle64.v v8, (s2)
    .else
    addi a7, a7, 1
    csrrw a2, mscratch, a7
    .endif
    add a3, a3, a0
    .endr
    .endr
    addi s11, s11, -1
    beqz s11, 2f
    la t5, 1b
    jr t5
2:  li t5, 0x10000000
    sd x0, 0(t5)
3:  j 3b
    .data
    .align 6
data: .space 2048
