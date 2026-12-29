// A core without the vector unit (SLOP_VECTOR=0). Every vector instruction and
// every use of a vector CSR must be an illegal instruction in M, S and U,
// whatever was written to VS: cause 2, tval = the instruction, epc = its
// address, no register or memory written.
//  1-3:   M, S and U, with the traps going to M, FS = Off.
//  4-5:   S and U, with illegal instructions delegated to S.
//  6-10:  the same with FS = Clean, which it still is behind them.
//  11:    misa.V reads 0 and cannot be set.
//  12:    VS reads 0 in mstatus and sstatus whatever is written, and SD says
//         only whether FS is Dirty.
//  13:    FLW, FLD, FSW, FSD and C.FLD, C.FSD, which share their opcodes with vector
//         loads and stores, work.
//  14:    events 8 and 15 (a vector instruction retires, and the core waits for
//         one) can be chosen and count nothing.
// It fails on a core with vectors.
// Exit store 0 = pass; else t0 = test number, | (index of the first
// instruction that went wrong + 1) << 8.
    .option arch, +v
    .option norvc
    .text
    .globl _start
.equ EXIT, 0x10000000
.equ VS, 3 << 9
.equ FS, 3 << 13
.equ CLEAN, 2 << 13

_start:
    la t1, m_trap
    csrw mtvec, t1
    la t1, s_trap
    csrw stvec, t1
    li t1, -1
    csrw pmpaddr15, t1
    li t1, 0x1f
    slli t1, t1, 56
    csrw pmpcfg2, t1
    // Operands: a0 = destination, a1 = a valid address, a2 = store data and
    // stride, a3 = result of a load or divide.
    li a0, 0x5a5a
    la a1, word
    li a2, 8
    li s3, 7
    li s4, 1                        // 1-5
next_fs:
    csrw medeleg, x0
    li s0, 3                        // mode of the first three: M, S, U
    mv t0, s4
next_mode:
    la s1, probes                   // the instruction that must trap next
    li s2, 0                        // set by the S handler
    li a3, 0
    li t1, FS | (3 << 11)
    csrc mstatus, t1
    slli t1, s0, 11
    li t2, VS                       // does nothing
    or t1, t1, t2
    li t2, 6
    bltu t0, t2, 1f
    li t2, CLEAN
    or t1, t1, t2
1:  csrs mstatus, t1
    csrw mepc, s1
    mret

// Every trap of tests 1-10 ends here or in s_trap. M: an ecall at the end
// of the probes moves on.
    .balign 64
m_trap:
    csrr t1, mcause
    li t2, 2
    bne t1, t2, m_end
    csrr t1, medeleg                // delegated: must not reach M
    bnez t1, fail_probe
    csrr t1, mepc
    bne t1, s1, fail_probe
    lwu t2, 0(s1)
    csrr t1, mtval
    bne t1, t2, fail_probe
    csrr t1, mstatus
    srli t1, t1, 11
    andi t1, t1, 3
    bne t1, s0, fail_probe          // MPP = the mode it ran in
    addi s1, s1, 4
    csrw mepc, s1
    mret
m_end:
    la t2, probes_end
    bne s1, t2, fail_probe          // one of them did not trap
    li t2, 8
    add t2, t2, s0                  // ecall cause = 8 + mode
    bne t1, t2, fail_probe
    li t1, 0x5a5a
    bne a0, t1, fail
    li t2, 0x1111
    ld t1, 0(a1)
    bne t1, t2, fail
    bne a3, t2, fail                // the last one of "behind a load"
    ld t1, 8(a1)
    bnez t1, fail
    csrr t1, medeleg
    sltu t1, x0, t1
    bne s2, t1, fail                // the S handler ran iff delegated
    csrr t1, mstatus                // SD and VS = 0, FS as it was set
    bltz t1, fail
    li t2, FS | VS
    and t1, t1, t2
    li t2, 6
    bltu t0, t2, 1f
    li t2, CLEAN
    xor t1, t1, t2
1:  bnez t1, fail
    // M, S, U; then S, U again with illegal instructions delegated.
    sub t2, t0, s4
    addi t0, t0, 1
    li s0, 1
    beqz t2, next_mode              // S
    addi t2, t2, -1
    li s0, 0
    beqz t2, next_mode              // U
    addi t2, t2, -1
    li s0, 1
    li t1, 1 << 2
    csrw medeleg, t1
    beqz t2, next_mode              // S, delegated
    addi t2, t2, -1
    li s0, 0
    beqz t2, next_mode              // U, delegated
    li s4, 6
    beq t0, s4, next_fs             // all of it with FS on
    j checks

    .balign 64
s_trap:
    csrr t1, scause
    li t2, 2
    bne t1, t2, fail_probe
    csrr t1, sepc
    bne t1, s1, fail_probe
    lwu t2, 0(s1)
    csrr t1, stval
    bne t1, t2, fail_probe
    csrr t1, sstatus
    srli t1, t1, 8
    andi t1, t1, 1
    bne t1, s0, fail_probe          // SPP
    li s2, 1
    addi s1, s1, 4
    csrw sepc, s1
    sret

checks:
    li t0, 11
    csrw medeleg, x0
    la s1, probes
    csrr t1, misa
    li t2, 1 << 21
    and t3, t1, t2
    bnez t3, fail
    csrs misa, t2
    csrr t3, misa
    bne t1, t3, fail

    li t0, 12
    .macro status reg, fs, sd       // write VS = 3 and this FS; read VS = 0, FS, SD
    li t2, VS | FS
    csrc \reg, t2
    li t2, VS | (\fs << 13)
    csrs \reg, t2
    csrr t1, \reg
    li t2, VS
    and t2, t1, t2
    bnez t2, fail
    srli t2, t1, 13
    andi t2, t2, 3
    li t3, \fs
    bne t2, t3, fail
    srli t2, t1, 63
    li t3, \sd
    bne t2, t3, fail
    .endm
    .irp reg, mstatus, sstatus
    status \reg, 0, 0
    status \reg, 1, 0
    status \reg, 2, 0
    status \reg, 3, 1
    li t2, VS | FS                  // CSRRW and the immediate form
    csrr t1, \reg
    xor t1, t1, t2                  // VS on, FS off
    csrw \reg, t1
    csrr t1, \reg
    and t1, t1, t2
    bnez t1, fail
    csrr t1, \reg
    srli t1, t1, 63
    bnez t1, fail
    .endr

    li t0, 13
    li t2, FS
    csrs mstatus, t2
    la a4, fpdata
    fld f8, 0(a4)
    flw f9, 8(a4)
    fsd f8, 16(a4)
    fsw f9, 24(a4)
    .option rvc
    c.fld f10, 0(a4)
    c.fsd f10, 32(a4)
    .option norvc
    ld t1, 0(a4)
    ld t2, 16(a4)
    bne t1, t2, fail
    ld t2, 32(a4)
    bne t1, t2, fail
    lwu t1, 8(a4)
    ld t2, 24(a4)
    bne t1, t2, fail                // only 4 bytes
    fmv.x.d t1, f9
    srai t2, t1, 32
    addi t2, t2, 1
    bnez t2, fail                   // NaN-boxed

    li t0, 14
    li t1, 8
    csrw mhpmevent3, t1
    li t1, 15
    csrw mhpmevent4, t1
    csrw mhpmcounter3, x0
    csrw mhpmcounter4, x0
    la t1, 1f
    csrw mtvec, t1
    vadd.vv v8, v16, v24
    .balign 4
1:  .rept 16
    nop
    .endr
    csrr t1, mhpmcounter3
    bnez t1, fail
    csrr t1, mhpmcounter4
    bnez t1, fail
pass:
    li t1, EXIT
    sd x0, 0(t1)
1:  j 1b
fail_probe:
    la t1, probes
    sub t1, s1, t1
    slli t1, t1, 6                  // (index + 1) << 8
    addi t1, t1, 256
    or t0, t0, t1
fail:
    li t1, EXIT
    sd t0, 0(t1)
1:  j 1b

    .balign 64
probes:
    // One of each class, all of them legal with vectors
    vsetvli a0, a2, e8, m1, ta, ma
    vsetivli a0, 4, e64, m1, ta, ma
    vsetvl a0, a2, a2
    vadd.vv v8, v16, v24
    vadd.vx v8, v16, a2
    vadd.vi v8, v16, 1
    vmul.vv v8, v16, v24
    vdiv.vx v8, v16, a2
    vredsum.vs v8, v16, v24
    vfadd.vv v8, v16, v24
    vfadd.vf v8, v16, f8
    vfsqrt.v v8, v16
    vmseq.vv v0, v16, v24
    vmand.mm v0, v16, v24
    vslideup.vi v8, v16, 1
    vrgather.vv v8, v16, v24
    vmv.x.s a0, v8
    vmv.s.x v8, a2
    vfmv.f.s f8, v8
    vcpop.m a0, v8
    vfirst.m a0, v8
    vmv8r.v v8, v16
    vle8.v v8, (a1)
    vle64.v v8, (a1), v0.t
    vlse32.v v8, (a1), a2
    vluxei16.v v8, (a1), v16
    vloxei8.v v8, (a1), v16
    vle32ff.v v8, (a1)
    vl8re64.v v8, (a1)
    vlm.v v8, (a1)
    vlseg2e8.v v8, (a1)
    vse8.v v8, (a1)
    vse64.v v8, (a1), v0.t
    vsse32.v v8, (a1), a2
    vsuxei16.v v8, (a1), v16
    vsoxei8.v v8, (a1), v16
    vs8r.v v8, (a1)
    vsm.v v8, (a1)
    vsseg2e8.v v8, (a1)
    // The seven CSRs: vstart, vxsat, vxrm, vcsr, vl, vtype, vlenb
    .irp num, 0x008, 0x009, 0x00A, 0x00F, 0xC20, 0xC21, 0xC22
    .irp op, 1, 2, 3, 5, 6, 7       // CSRRW, CSRRS, CSRRC and with an immediate
    .insn i SYSTEM, \op, a0, a2, \num - ((\num & 0x800) << 1)
    .endr
    .insn i SYSTEM, 2, a0, x0, \num - ((\num & 0x800) << 1)
    .insn i SYSTEM, 1, x0, a2, \num - ((\num & 0x800) << 1)
    .endr
    // OP-V: every funct6 with every funct3
    .irp f3, 0, 1, 2, 3, 4, 5, 6, 7
    .set f6, 0
    .rept 64
    .insn r 0x57, \f3, f6 * 2 + 1, x10, x11, x12
    .set f6, f6 + 1
    .endr
    .endr
    // Loads and stores, also reserved ones: every width that is not FP, {nf, mew, mop, vm},
    // and what stands in rs2 (0 and 12, 8, 11 and 16)
    .irp opc, 0x07, 0x27
    .irp width, 0, 5, 6, 7
    .irp f7, 0x00, 0x01, 0x03, 0x05, 0x07, 0x09, 0x11, 0x71
    .irp rs2, x0, x8, x11, x12, x16
    .insn r \opc, \width, \f7, x8, x11, \rs2
    .endr
    .endr
    .endr
    .endr
    // As the second one of a pair, behind a load and behind a divide. s1 is told which one
    // is next.
    .balignl 8, 0x030c0457          // vadd.vv v8, v16, v24
    .macro behind insn:vararg
    addi s1, s1, 4
    \insn
    addi s1, s1, 8
    ld a3, 8(a1)
    \insn
    addi s1, s1, 8
    div a3, a2, s3
    \insn
    // Not executed: behind a branch that is taken, but only known late
    addi s1, s1, 24
    ld a3, 0(a1)
    divu a3, a3, a2
    bnez a3, 1f
    \insn
    \insn
1:
    .endm
    behind vsetvli a0, a2, e8, m1, ta, ma
    behind vadd.vv v8, v16, v24
    behind vfadd.vf v8, v16, f8
    behind vle64.v v8, (a1)
    behind vse64.v v8, (a1)
    behind csrr a0, vl
    behind csrw vstart, a2
    addi s1, s1, 8
    ld a3, 0(a1)
    vadd.vv v8, v16, v24
probes_end:
    ecall
1:  j 1b

    .data
    .balign 16
word: .dword 0x1111, 0
    .dword 0, 0, 0, 0, 0, 0, 0, 0
fpdata: .dword 0x400921fb54442d18, 0x3f800000, 0, 0, 0
