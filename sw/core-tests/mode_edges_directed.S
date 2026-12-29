// Mode changes that csr_window_directed does not have, each with 0 to 9 instructions in
// between. Meant for the "same" list (sim/ooo_tests.txt): the in-order core tells what is
// right. FS and VS off and on beside FP and vector instructions (without the vector unit
// each of these traps, whatever VS was set to); MPP between U and S with
// MPRV; csrrwi of sstatus; interrupts made possible by CSRRW of mie, mip and mstatus.
    .option norvc
    .option arch, +v
    .text
    .globl _start
.macro gaps n
    .rept \n
    addi a7, a7, 1
    .endr
.endm
.macro late                      // what is older takes long
    ld a0, 0(t1)
    addi t1, t1, 64
.endm
_start:
    li ra, 0
    li sp, 0
    la t1, handler
    csrw mtvec, t1
    li t1, -1
    csrw pmpaddr0, t1
    li t1, 0x1F
    csrw pmpcfg0, t1
    la t1, table1
    srli t1, t1, 2
    ori t1, t1, 1
    la t3, table2
    sd t1, 8(t3)
    la t1, table0
    srli t1, t1, 2
    ori t1, t1, 1
    la t3, table1
    sd t1, 0(t3)
    li t1, 0x00400000 >> 2 | 0xC7
    sd t1, 8(t3)
    la t3, table0
    la t1, near
    srli t1, t1, 2
    ori t4, t1, 0xC7             // S
    sd t4, 0(t3)
    ori t4, t1, 0xD7             // U
    sd t4, 8(t3)
    ori t4, t1, 0x49             // S, X only
    sd t4, 16(t3)
    la t1, table2
    srli t1, t1, 12
    li t3, 8 << 60
    or t1, t1, t3
    csrw satp, t1
    sfence.vma
    li t1, 0x00400000
    li gp, 3 << 9                // VS
    li tp, 3 << 13               // FS
    li s1, 1 << 9
    li s0, 1 << 13
    li a1, 7
    csrs mstatus, gp
    csrs mstatus, tp
    vsetivli x0, 4, e32, m1, ta, ma
    vmv.v.i v1, 1
    vmv.v.i v2, 2
    fcvt.d.l ft0, a1
    li s11, 3
1:
    .irp g, 0, 1, 2, 3, 4, 5, 7, 9
    csrc mstatus, gp             // off
    gaps \g
    vadd.vv v1, v1, v2
    csrs mstatus, s1             // Initial
    gaps \g
    vadd.vv v1, v1, v2
    csrr a2, mstatus
    csrc mstatus, gp
    vadd.vv v1, v1, v2
    csrs mstatus, s1
    vmv.x.s a3, v1
    csrc sstatus, tp
    gaps \g
    fadd.d ft1, ft0, ft0
    csrs sstatus, s0
    gaps \g
    fadd.d ft1, ft1, ft0
    csrr a2, sstatus
    csrc sstatus, tp
    fld ft2, 0(t1)
    csrs sstatus, s0
    fsd ft1, 8(t1)
    csrr a2, sstatus
    // The value that is written depends on a late load
    ld a0, 0(t1)
    or a0, a0, gp
    csrrc a2, mstatus, a0
    vadd.vv v1, v1, v2
    csrrs a2, mstatus, a0
    vadd.vv v1, v1, v2
    .endr
    // MPP and MPRV
    li s2, 0x40000000
    li s3, 0x40001000
    li s4, 0x40002000
    li s5, 1 << 11
    li s6, 1 << 17
    li s7, 3 << 11
    li s8, 1 << 18
    li s9, 1 << 19
    .irp g, 0, 1, 2, 3, 4, 5, 7, 9
    .irp dir, 0, 1
    li t5, 0x40200000 - 0x00400000
    csrc mstatus, s7
    csrs mstatus, s5             // S
    csrs mstatus, s6
    csrs sstatus, s8
    add t1, t1, t5
    ld a0, 0(s2)
    ld a0, 0(s3)
    sd a0, 8(s2)
    sd a0, 8(s3)
    late
    .if \dir
    csrc mstatus, s7             // S to U: page 0 is not allowed any more
    gaps \g
    ld a2, 16(s2)
    sd a1, 24(s2)
    ld a3, 16(s3)
    amoadd.d a4, a1, (s2)
    late
    csrs mstatus, s5             // and back
    gaps \g
    sd a1, 24(s2)
    ld a2, 16(s2)
    .else
    csrrwi a5, sstatus, 0        // SUM = 0, FS and VS off, too
    gaps \g
    ld a3, 16(s3)
    sd a1, 24(s3)
    ld a2, 16(s2)
    csrs mstatus, gp
    csrs mstatus, tp
    csrs sstatus, s8
    ld a3, 16(s3)
    late
    csrrci a5, sstatus, 0x1F
    ld a3, 16(s3)
    csrs sstatus, s9
    gaps \g
    ld a3, 0(s4)
    late
    csrrwi a5, sstatus, 2
    ld a3, 0(s4)
    csrs mstatus, gp
    csrs mstatus, tp
    .endif
    // With a source that comes late
    ld a0, 0(s2)
    csrs sstatus, s8
    ld a3, 0(s3)
    divu a0, s8, a1
    mul a0, a0, a1
    andi a0, a0, 0
    or a0, a0, s8
    csrrc a2, sstatus, a0
    gaps \g
    ld a3, 0(s3)
    csrc mstatus, s6
    sub t1, t1, t5
    .endr
    .endr
    // Interrupts by CSRRW
    csrw mideleg, x0
    li s2, 8
    li s3, 2
    .irp g, 0, 1, 2, 3, 4, 5, 7, 9
    csrw mie, s3
    csrsi mstatus, 8
    ld a0, 0(t1)
    addi t1, t1, 64
    gaps \g
    csrrw a0, mip, s3            // pending: at once
    addi a4, a4, 1
    addi a4, a4, 1
    csrw mie, x0
    csrw mip, s3
    gaps \g
    csrrw a0, mie, s3            // enabled: at once
    addi a4, a4, 1
    addi a4, a4, 1
    csrw mie, x0
    csrci mstatus, 8
    csrw sip, s3
    csrw mie, s3
    gaps \g
    csrr a0, mstatus
    or a0, a0, s2
    csrw mstatus, a0             // MIE
    addi a4, a4, 1
    addi a4, a4, 1
    csrci mstatus, 8
    csrwi mip, 2
    csrrsi a0, mstatus, 8
    csrci mstatus, 8             // too late
    addi a4, a4, 1
    csrsi mip, 2
    csrci mip, 2
    csrsi mstatus, 8
    addi a4, a4, 1
    .endr
    csrci mstatus, 8
    addi s11, s11, -1
    beqz s11, 2f
    la t5, 1b
    jr t5
2:  li t5, 0x10000000
    sd x0, 0(t5)
3:  j 3b
    .align 2
handler:
    csrr t6, mcause
    bltz t6, 1f
    csrr t6, mepc
    addi t6, t6, 4
    csrw mepc, t6
    addi ra, ra, 1
    csrr t6, mstatus             // MRET takes MPRV and MPP away: go on without it
    li t4, 1 << 12
    csrc mstatus, t4
    csrr t6, mepc
    jr t6
1:  csrci mip, 2
    addi sp, sp, 1
    mret
    .data
    .align 12
near:   .space 4096
table0: .space 4096
table1: .space 4096
table2: .space 4096
