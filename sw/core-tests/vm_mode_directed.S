// What decides whether a page may be used changes right before an access,
// and the access right after it has to see that. vm_ctx_directed does this
// with ld and sd; here are the accesses that the out-of-order core makes one
// at a time at its head and finds in a table of pages of their own (#149): AMO,
// LR, vector loads and stores, and loads from a device. Every change is made
// twice, so that the page is in the table with the other setting:
//  1: SUM, a user page        2: MXR, a page that can only be executed
//  3: satp, two address spaces (ASID 1 and 2, no SFENCE)
//  4: MPRV from M mode        5: MPP under MPRV
//  6: a PMP entry, set and cleared
// An access that must not happen has to trap with the right cause, tval and
// epc, and must neither write its register nor memory.
// Without the vector unit ld and sd take the places of the vector loads and stores.
// t0 = test number; exit store 0 = pass.
#if SLOP_VECTOR
    .option arch, +v
#endif
    .option norvc  // norvc last: gas 13 .option arch resets it
    .text
    .globl _start

.equ EXIT,     0x10000000
.equ ROOT_A,   0x100000
.equ L1_A,     0x101000
.equ L0_A,     0x102000
.equ ROOT_B,   0x103000
.equ L1_B,     0x104000
.equ L0_B,     0x105000
.equ VA_X,     0x200000         // A: PA 0x180000 RW   B: PA 0x188000 RW
.equ VA_XO,    0x202000         // PA 0x182000 X only
.equ VA_U,     0x203000         // PA 0x183000 RW U
.equ VA_DU,    0x208000         // PA 0x20000000 (I/O read counter) U
.equ SUM,      (1 << 18)
.equ MXR,      (1 << 19)
.equ MPRV,     (1 << 17)

.macro PTEW tbl, idx, pa, flags
    li t1, \pa
    srli t1, t1, 2
    ori t1, t1, \flags
    li t2, \tbl + \idx * 8
    sd t1, 0(t2)
.endm

// The last trap was (cause, a1, epc); the register was not written.
.macro TRAPPED who, cause, epc, bad
    la t1, \who\()_cause
    ld t2, 0(t1)
    li t3, \cause
    bne t2, t3, \bad
    sd x0, 0(t1)
    ld t2, 8(t1)
    bne t2, a1, \bad
    ld t2, 16(t1)
    la t3, \epc
    bne t2, t3, \bad
    li t2, 0x5555
    bne a3, t2, \bad
.endm

// The accesses, all at a1. Those that are allowed read a2.
.macro GOOD_AMO bad
    amoadd.d a3, x0, (a1)
    bne a3, a2, \bad
.endm
.macro GOOD_LR bad
    lr.d a3, (a1)
    bne a3, a2, \bad
.endm
#if SLOP_VECTOR
.macro GOOD_VLE bad
    vmv.v.i v8, 0
    vle64.v v8, (a1)
    vmv.x.s a3, v8
    bne a3, a2, \bad
.endm
.macro GOOD_VSE bad             // writes what is there
    vmv.v.x v9, a2
    vse64.v v9, (a1)
.endm
#else
.macro GOOD_VLE bad
    ld a3, 0(a1)
    bne a3, a2, \bad
.endm
.macro GOOD_VSE bad
    sd a2, 0(a1)
.endm
#endif
.macro BAD_AMO who, cause, bad
    li a3, 0x5555
771: amoadd.d a3, a1, (a1)
    TRAPPED \who, \cause, 771b, \bad
.endm
.macro BAD_LR who, cause, bad
    li a3, 0x5555
772: lr.d a3, (a1)
    TRAPPED \who, \cause, 772b, \bad
.endm
#if SLOP_VECTOR
.macro BAD_VLE who, cause, bad
    li a3, 0x5555
    vmv.v.x v8, a3
773: vle64.v v8, (a1)
    csrwi vstart, 0
    vmv.x.s a3, v8
    TRAPPED \who, \cause, 773b, \bad
.endm
.macro BAD_VSE who, cause, bad
    li a3, 0x5555
    vmv.v.x v9, a3
774: vse64.v v9, (a1)
    csrwi vstart, 0
    TRAPPED \who, \cause, 774b, \bad
.endm
#else
.macro BAD_VLE who, cause, bad
    li a3, 0x5555
773: ld a3, 0(a1)
    TRAPPED \who, \cause, 773b, \bad
.endm
.macro BAD_VSE who, cause, bad
    li a3, 0x5555
774: sd a3, 0(a1)
    TRAPPED \who, \cause, 774b, \bad
.endm
#endif

_start:
    la sp, main_stack_top
    la t1, trap_stack_top
    addi t1, t1, -64
    csrw mscratch, t1
    la t1, s_trap_stack_top
    addi t1, t1, -64
    csrw sscratch, t1
    la t1, handler_m
    csrw mtvec, t1
    la t1, handler_s
    csrw stvec, t1
    li t1, -1
    csrw pmpaddr15, t1
    li t1, 0x1f
    slli t1, t1, 56
    csrw pmpcfg2, t1
    li t1, (1 << 9)             // VS = Initial
    csrs mstatus, t1
#if SLOP_VECTOR
    vsetivli x0, 1, e64, m1, ta, ma
#endif
    // Zero the six table pages.
    li t1, ROOT_A
    li t2, ROOT_A + 0x6000
1:  sd x0, 0(t1)
    addi t1, t1, 8
    blt t1, t2, 1b
    // Flags: V1 R2 W4 X8 U16 G32 A64 D128.
    PTEW ROOT_A, 0, L1_A, 0x01
    PTEW L1_A, 0, 0x000000, 0xCF        // 2M identity RWX
    PTEW L1_A, 1, L0_A, 0x01
    PTEW ROOT_B, 0, L1_B, 0x01
    PTEW L1_B, 0, 0x000000, 0xCF
    PTEW L1_B, 1, L0_B, 0x01
    PTEW L0_A, 0, 0x180000, 0xC7
    PTEW L0_A, 2, 0x182000, 0x49
    PTEW L0_A, 3, 0x183000, 0xD7
    PTEW L0_A, 8, 0x20000000, 0xD7
    PTEW L0_B, 0, 0x188000, 0xC7
    // Page contents.
    li t1, 0x180000
    li t2, 0xA0A0
    sd t2, 0(t1)
    li t1, 0x188000
    li t2, 0xB0B0
    sd t2, 0(t1)
    li t1, 0x182000
    li t2, 0x1234
    sd t2, 0(t1)
    li t1, 0x183000
    li t2, 0xD0D0
    sd t2, 0(t1)
    li t1, 0x200000             // untranslated PA behind VA_X
    li t2, 0xCCCC
    sd t2, 0(t1)
    // Delegate page faults and U ecalls to S; satp = A.
    li t1, 0xB100
    csrw medeleg, t1
    li t1, (8 << 16) | 1
    slli t1, t1, 44
    ori t1, t1, ROOT_A >> 12
    la t2, satp_a
    sd t1, 0(t2)
    csrw satp, t1
    li t1, (8 << 16) | 2
    slli t1, t1, 44
    ori t1, t1, ROOT_B >> 12
    la t2, satp_b
    sd t1, 0(t2)
    sfence.vma
    la t1, s_main
    csrw mepc, t1
    li t1, (3 << 11)
    csrc mstatus, t1
    li t1, (1 << 11)
    csrs mstatus, t1
    mret

// ---- S-mode body ------------------------------------------------
s_main:
    // 1: SUM. The page is used with it, then without.
    li t0, 1
    li s0, 2
    li a4, SUM
sum_again:
    li a1, VA_U
    li a2, 0xD0D0
    csrs sstatus, a4
    GOOD_AMO fail_s
    csrc sstatus, a4
    BAD_AMO s, 15, fail_s
    csrs sstatus, a4
    GOOD_LR fail_s
    csrc sstatus, a4
    BAD_LR s, 13, fail_s
    csrs sstatus, a4
    GOOD_VLE fail_s
    csrc sstatus, a4
    BAD_VLE s, 13, fail_s
    csrs sstatus, a4
    GOOD_VSE fail_s
    csrc sstatus, a4
    BAD_VSE s, 15, fail_s
    csrs sstatus, a4
    GOOD_AMO fail_s             // nothing was written
    // A device: the load that traps must not count.
    li a1, VA_DU
    ld s2, 0(a1)
    csrc sstatus, a4
    li a3, 0x5555
f1: ld a3, 0(a1)
    TRAPPED s, 13, f1, fail_s
    csrs sstatus, a4
    ld s3, 0(a1)
    csrc sstatus, a4
    addi s2, s2, 1
    bne s2, s3, fail_s
    addi s0, s0, -1
    bnez s0, sum_again

    // 2: MXR.
    li t0, 2
    li s0, 2
    li a4, MXR
    li a1, VA_XO
    li a2, 0x1234
mxr_again:
    csrs sstatus, a4
    GOOD_LR fail_s
    csrc sstatus, a4
    BAD_LR s, 13, fail_s
    csrs sstatus, a4
    GOOD_VLE fail_s
    csrc sstatus, a4
    BAD_VLE s, 13, fail_s
    csrs sstatus, a4
    BAD_AMO s, 15, fail_s       // never for a store
    csrc sstatus, a4
    addi s0, s0, -1
    bnez s0, mxr_again

    // 3: satp.
    li t0, 3
    li s0, 2
    la t1, satp_a
    ld s4, 0(t1)
    la t1, satp_b
    ld s5, 0(t1)
    li a1, VA_X
satp_again:
    li a2, 0xA0A0
    GOOD_AMO fail_s
    csrw satp, s5
    li a2, 0xB0B0
    GOOD_AMO fail_s
    csrw satp, s4
    li a2, 0xA0A0
    GOOD_VLE fail_s
    csrw satp, s5
    li a2, 0xB0B0
    GOOD_VLE fail_s
    GOOD_VSE fail_s             // into B's page
    csrw satp, s4
    li a2, 0xA0A0
    GOOD_LR fail_s
    addi s0, s0, -1
    bnez s0, satp_again

    // Hand back to M.
    la a1, m_main
    la a2, resume_addr
    sd a1, 0(a2)
    ecall
    j fail_s

// ---- M-mode MPRV / PMP ------------------------------------------
m_main:
    // 4: MPRV, with MPP = S: translated or not.
    li t0, 4
    li s0, 2
    li a1, VA_X
    li a4, MPRV
    li a5, (3 << 11)
    li a6, (1 << 11)
mprv_again:
    csrc mstatus, a5
    csrs mstatus, a6
    csrs mstatus, a4
    li a2, 0xA0A0
    GOOD_AMO fail_mprv
    csrc mstatus, a4
    li a2, 0xCCCC
    GOOD_AMO fail
    csrs mstatus, a4
    li a2, 0xA0A0
    GOOD_LR fail_mprv
    csrc mstatus, a4
    li a2, 0xCCCC
    GOOD_LR fail
    csrs mstatus, a4
    li a2, 0xA0A0
    GOOD_VLE fail_mprv
    csrc mstatus, a4
    li a2, 0xCCCC
    GOOD_VLE fail
    csrs mstatus, a4
    li a2, 0xA0A0
    GOOD_VSE fail_mprv
    csrc mstatus, a4
    li a2, 0xCCCC
    GOOD_VSE fail
    GOOD_AMO fail               // each store went to its own page
    addi s0, s0, -1
    bnez s0, mprv_again

    // 5: MPP under MPRV: S may use the page, U may not. The mret of the
    //    handler leaves MPP = U; MPRV stays, it goes back to M.
    li t0, 5
    li s0, 2
mpp_again:
    li a2, 0xA0A0
    csrs mstatus, a6
    csrs mstatus, a4
    GOOD_AMO fail_mprv
    csrc mstatus, a5
    li a3, 0x5555
f5a: amoadd.d a3, a1, (a1)
    csrs mstatus, a6
    GOOD_LR fail_mprv
    csrc mstatus, a4
    li a3, 0x5555
    TRAPPED m, 15, f5a, fail
    csrs mstatus, a4
    GOOD_VLE fail_mprv
    csrc mstatus, a5
    li a3, 0x5555
f5b: lr.d a3, (a1)
    csrc mstatus, a4
    TRAPPED m, 13, f5b, fail
    csrs mstatus, a6
    csrs mstatus, a4
    GOOD_VLE fail_mprv
    csrc mstatus, a5
    li a3, 0x5555
#if SLOP_VECTOR
    vmv.v.x v8, a3
f5c: vle64.v v8, (a1)
    csrc mstatus, a4
    csrwi vstart, 0
    vmv.x.s a3, v8
#else
f5c: ld a3, 0(a1)
    csrc mstatus, a4
#endif
    TRAPPED m, 13, f5c, fail
    addi s0, s0, -1
    bnez s0, mpp_again

    // 6: PMP entry 0 takes the page away and gives it back: access faults.
    li t0, 6
    li s0, 2
    li a2, (0x180000 >> 2) | 0x1ff     // NAPOT 4K at PA 0x180000
    csrw pmpaddr0, a2
    li a7, 0x18                 // NAPOT, no permissions
pmp_again:
    li a2, 0xA0A0
    csrs mstatus, a6
    csrs mstatus, a4
    GOOD_AMO fail_mprv
    csrw pmpcfg0, a7
    li a3, 0x5555
f6a: amoadd.d a3, a1, (a1)
    csrw pmpcfg0, x0
    csrs mstatus, a6
    csrc mstatus, a4
    TRAPPED m, 7, f6a, fail
    csrs mstatus, a4
    GOOD_VLE fail_mprv
    csrw pmpcfg0, a7
    li a3, 0x5555
f6b: lr.d a3, (a1)
    csrw pmpcfg0, x0
    csrs mstatus, a6
    csrc mstatus, a4
    TRAPPED m, 5, f6b, fail
    csrs mstatus, a4
    GOOD_AMO fail_mprv          // nothing was written
    csrc mstatus, a4
    addi s0, s0, -1
    bnez s0, pmp_again

pass:
    li t1, EXIT
    sd x0, 0(t1)
1:  j 1b
fail_mprv:
    csrc mstatus, a4
    j fail
fail_s:
    mv s11, t0
    la a1, m_fail
    la a2, resume_addr
    sd a1, 0(a2)
    ecall
1:  j 1b
m_fail:
    mv t0, s11
fail:
    li t1, EXIT
    sd t0, 0(t1)
1:  j 1b

// ---- Handlers ---------------------------------------------------
// M: note (cause, tval, epc); an S ecall with resume_addr set lands
// there in M, anything else skips the trapping instruction.
handler_m:
    csrrw sp, mscratch, sp
    sd t1, 0(sp)
    sd t2, 8(sp)
    sd t3, 16(sp)
    la t1, m_cause
    csrr t2, mcause
    sd t2, 0(t1)
    csrr t3, mtval
    sd t3, 8(t1)
    csrr t3, mepc
    sd t3, 16(t1)
    la t2, resume_addr
    ld t1, 0(t2)
    beqz t1, 1f
    sd x0, 0(t2)
    csrw mepc, t1
    li t1, (3 << 11)
    csrs mstatus, t1
    j 2f
1:  csrr t1, mepc
    addi t1, t1, 4
    csrw mepc, t1
2:  ld t1, 0(sp)
    ld t2, 8(sp)
    ld t3, 16(sp)
    csrrw sp, mscratch, sp
    mret

// S: note, then skip.
handler_s:
    csrrw sp, sscratch, sp
    sd t1, 0(sp)
    sd t2, 8(sp)
    sd t3, 16(sp)
    la t1, s_cause
    csrr t2, scause
    sd t2, 0(t1)
    csrr t3, stval
    sd t3, 8(t1)
    csrr t3, sepc
    sd t3, 16(t1)
    csrr t1, sepc
    addi t1, t1, 4
    csrw sepc, t1
    ld t1, 0(sp)
    ld t2, 8(sp)
    ld t3, 16(sp)
    csrrw sp, sscratch, sp
    sret

    .data
    .align 3
satp_a:      .quad 0
satp_b:      .quad 0
m_cause:     .quad 0, 0, 0
s_cause:     .quad 0, 0, 0
resume_addr: .quad 0
    .align 4
main_stack:  .skip 2048
main_stack_top:
trap_stack:  .skip 1024
trap_stack_top:
s_trap_stack: .skip 1024
s_trap_stack_top:
