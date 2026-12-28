// Early questions for pages (#350). A load or store that the small TLB of the
// out-of-order core does not know asks the MMU while it may still be on a wrong
// path. Of that the program must not see anything:
//  1: a load and a store on a wrong path, to pages without A and without D. Both
//     bits stay 0, until the same accesses are on the right path.
//  2: four pages with one place in the small TLB, loads and stores in turn: each
//     gets its data, and the program goes on.
//  3: an ecall in U mode with a load of a user page behind it, 0 to 23 cycles
//     later. In S mode the same page is refused then, and allowed with SUM. So are
//     an AMO and a store.
//  4: a page of the PMP that is denied in 4 bytes: only a load of those traps.
//  5: atomics with loads and stores of other pages behind them.
//  6: SUM on and off around loads of a kernel page and of a user page, without
//     anything between them.
//  7: MXR in the same way, with a page that can be read and one that can only be
//     executed.
//  8: the D bit that a store, an AMO or an SC sets is there for the next load.
//  9: so is the A bit that a load sets, behind FENCE R,R and FENCE.TSO as the manual asks,
//     and on this core also without them. The page of the table is known before.
// 10: but the D bit that a store sets is not there for the loads before it. They wait for
//     an older store into the same word, and all of them for two divisions.
// 11: a store on a wrong path looks for its page. Just behind it an older access asks for one,
//     too, and may walk: that must not become a walk for the store, or the D bit is set.
// M builds the tables, the rest runs in S and U. t0 = test number; exit store 0 = pass.
    .option norvc
    .text
    .globl _start

.equ EXIT,   0x10000000
.equ ROOT,   0x100000
.equ L1,     0x101000
.equ L0,     0x102000
.equ PHYS,   0x180000           // page n of the table below is here + n * 4 KiB
.equ PAGES,  0x400000
.equ P0,     PAGES              // these four have one place in the small TLB
.equ P1,     PAGES + 128 * 4096
.equ P2,     PAGES + 256 * 4096
.equ P3,     PAGES + 384 * 4096
.equ NO_A,   PAGES + 1 * 4096   // A = 0, D = 0
.equ NO_D,   PAGES + 2 * 4096   // A = 1, D = 0
.equ USER,   PAGES + 3 * 4096   // U = 1
.equ USER_X, PAGES + 131 * 4096  // not for the user, with the place of USER
.equ PLAIN,  PAGES + 4 * 4096
.equ CODE,   PAGES + 5 * 4096   // U = 1, u_code
.equ CUT,    PAGES + 7 * 4096   // the PMP denies the 4 bytes at 0x400
.equ EXEC,   PAGES + 8 * 4096   // X only
.equ SUM,    1 << 18
.equ MXR,    1 << 19

.macro PTE index, pa, flags
    li t1, (\pa) >> 2 | \flags
    li t2, L0 + (\index) * 8
    sd t1, 0(t2)
.endm
.macro WANT reg, value
    li t6, \value
    bne \reg, t6, fail
.endm
// The next instruction traps with this cause: s10 counts, s11 has the last one.
.macro TRAPS cause, op:vararg
    li s11, 0
    \op
    WANT s11, \cause
.endm

_start:
    la t1, handler_m
    csrw mtvec, t1
    la t1, handler_s
    csrw stvec, t1
    li t1, -1
    csrw pmpaddr1, t1
    li t1, (PHYS + 6 * 4096 + 0x400) >> 2
    csrw pmpaddr0, t1
    li t1, 0x1f10               // 0: 4 bytes, nothing allowed; 1: all the rest
    csrw pmpcfg0, t1
    li t1, ROOT
    li t2, ROOT + 0x3000
1:  sd x0, 0(t1)
    addi t1, t1, 8
    blt t1, t2, 1b
    // V1 R2 W4 X8 U16 A64 D128
    li t1, L1 >> 2 | 1
    li t2, ROOT
    sd t1, 0(t2)
    li t2, L1
    li t1, 0xcf                 // 2 MiB, one to one
    sd t1, 0(t2)
    li t1, L0 >> 2 | 1
    sd t1, 16(t2)
    li t1, EXIT >> 2 | 0xc7
    sd t1, 1024(t2)
    PTE 0,   PHYS,          0xc7
    PTE 128, PHYS + 0x1000, 0xc7
    PTE 256, PHYS + 0x2000, 0xc7
    PTE 384, PHYS + 0x3000, 0xc7
    PTE 1,   PHYS + 0x4000, 0x07
    PTE 2,   PHYS + 0x5000, 0x47
    PTE 3,   PHYS + 0x7000, 0xd7
    PTE 131, PHYS + 0x8000, 0xc7
    PTE 4,   PHYS + 0x9000, 0xc7
    PTE 7,   PHYS + 0x6000, 0xc7
    PTE 8,   PHYS + 0xa000, 0x49
    la t1, u_code
    srli t1, t1, 2
    ori t1, t1, 0x5b
    li t2, L0 + 5 * 8
    sd t1, 0(t2)
    // The first two words of each page: its number + 100, and 0.
    li t1, PHYS
    li t2, 100
    li t3, 16
    li t4, 0x1000
1:  sd t2, 0(t1)
    sd x0, 8(t1)
    sd x0, 16(t1)
    add t1, t1, t4
    addi t2, t2, 1
    addi t3, t3, -1
    bnez t3, 1b
    li t1, PHYS + 0x6000
    li t2, 0x1111111122222222
    sd t2, 0x3f8(t1)
    li t1, 0xb100               // page faults and ecall of U go to S
    csrw medeleg, t1
    li t1, 8 << 60 | ROOT >> 12
    csrw satp, t1
    sfence.vma
    la t1, s_main
    csrw mepc, t1
    li t1, 3 << 11
    csrc mstatus, t1
    li t1, 1 << 11
    csrs mstatus, t1
    mret

s_main:
    // 1: the last time around, the branch is guessed wrong, because it waits for two
    // divisions. t5 and t6 are there long before: PLAIN, but the last time NO_A and NO_D.
    li t0, 1
    li s0, 24
    li s1, PLAIN
    li s2, NO_A
    li s3, NO_D
    li s4, 1
    xor s5, s1, s2
    xor s6, s1, s3
1:  sfence.vma
    andi t3, s0, 7
    addi t3, t3, 6
2:  addi t3, t3, -1
    snez t4, t3
    neg t4, t4
    and t5, s5, t4
    xor t5, t5, s2
    and t6, s6, t4
    xor t6, t6, s3
    div a3, t3, s4
    div a3, a3, s4
    beqz a3, 3f
    ld a4, 0(t5)
    sd a4, 8(t6)
    j 2b
3:  addi s0, s0, -1
    bnez s0, 1b
    li a1, L0
    ld a2, 8(a1)
    andi a2, a2, 0xc0
    bnez a2, fail
    ld a2, 16(a1)
    andi a2, a2, 0xc0
    WANT a2, 0x40
    ld a2, 8(s3)                // nothing was written
    bnez a2, fail
    ld a2, 0(s2)
    WANT a2, 104
    sd a2, 8(s3)
    fence
    ld a2, 8(a1)
    andi a2, a2, 0xc0
    WANT a2, 0x40
    ld a2, 16(a1)
    andi a2, a2, 0xc0
    WANT a2, 0xc0

    // 2
    li t0, 2
    li s0, 100
    li s1, P0
    li s2, P1
    li s3, P2
    li s4, P3
    li a0, 0
1:  .irp r, s1, s2, s3, s4
    ld a2, 0(\r)
    add a0, a0, a2
    .endr
    .irp r, s4, s2, s1, s3
    ld a3, 16(\r)
    addi a3, a3, 1
    sd a3, 16(\r)
    .endr
    addi s0, s0, -1
    bnez s0, 1b
    WANT a0, 100 * (100 + 101 + 102 + 103)
    .irp r, s1, s2, s3, s4
    ld a3, 16(\r)
    WANT a3, 100
    .endr

    // 3: u_code has 24 entries of 128 bytes. The page is in the TLB of the MMU, but
    // USER_X has its place in the small one.
    li t0, 3
    li s0, 0
    li s1, USER
    li s2, USER_X
    li s3, SUM
    li s4, CODE
1:  csrs sstatus, s3
    ld a2, 0(s1)
    WANT a2, 107
    csrc sstatus, s3
    ld a2, 0(s2)
    WANT a2, 108
    csrw sepc, s4
    li t1, 1 << 8
    csrc sstatus, t1
    li s11, 0
    la s9, 2f
    sret                        // comes back at 2, in S
2:  li s9, 0
    WANT s11, 8
    li a2, 5
    TRAPS 13, ld a2, 0(s1)
    WANT a2, 5
    TRAPS 15, sd a2, 24(s1)
    TRAPS 15, amoadd.d a3, a2, (s1)
    csrs sstatus, s3
    ld a2, 0(s1)
    ld a3, 24(s1)
    csrc sstatus, s3
    WANT a2, 107
    bnez a3, fail
    addi s4, s4, 128
    addi s0, s0, 1
    li t1, 24
    blt s0, t1, 1b

    // 4
    li t0, 4
    li s1, CUT
    li s2, 20
1:  sfence.vma
    lwu a2, 0x3fc(s1)
    lw a3, 0x3f8(s1)
    lw a4, 0x404(s1)
    ld a5, 0(s1)
    li s11, 0
    addi a6, s1, 0x3f8
    lw a7, 8(a6)                // denied
    ld a4, 0(a6)
    WANT s11, 5
    WANT a2, 0x11111111
    WANT a3, 0x22222222
    WANT a4, 0x1111111122222222
    WANT a5, 106
    addi s2, s2, -1
    bnez s2, 1b

    // 5
    li t0, 5
    li s0, 50
    li s1, PLAIN
    li s2, P1
    li s3, P2
    li s4, USER_X
    li a0, 0
    li a1, 1
    addi s5, s1, 32
    sd x0, 0(s5)
1:  amoadd.d a2, a1, (s5)
    ld a3, 0(s2)
    ld a4, 0(s3)
    add a0, a0, a2
    sd a2, 24(s4)
    amoadd.d a5, a1, (s5)
    ld a6, 24(s4)
    ld a7, 0(s5)
    bne a6, a2, fail
    addi a5, a5, 1
    bne a7, a5, fail
    WANT a3, 101
    WANT a4, 102
    addi s0, s0, -1
    bnez s0, 1b
    WANT a0, 2450               // 0 + 2 + ... + 98

    // 6
    li t0, 6
    li s0, 20
    li s1, PLAIN
    li s2, USER
    li s3, SUM
1:  li a2, 1
    li a3, 1
    csrs sstatus, s3
    ld a4, 0(s1)
    ld a5, 0(s2)
    csrc sstatus, s3
    ld a6, 0(s1)
    TRAPS 13, ld a2, 0(s2)
    csrs sstatus, s3
    sd a5, 24(s2)
    sd a5, 24(s1)
    csrc sstatus, s3
    ld a7, 24(s1)
    TRAPS 13, ld a3, 24(s2)
    TRAPS 15, sd a3, 24(s2)
    WANT a2, 1
    WANT a3, 1
    WANT a4, 109
    WANT a5, 107
    WANT a6, 109
    WANT a7, 107
    addi s0, s0, -1
    bnez s0, 1b

    // 7
    li t0, 7
    li s0, 20
    li s2, EXEC
    li s3, MXR
1:  li a2, 1
    csrs sstatus, s3
    ld a4, 0(s1)
    ld a5, 0(s2)
    csrc sstatus, s3
    ld a6, 0(s1)
    TRAPS 13, ld a2, 0(s2)
    TRAPS 15, sd a2, 0(s2)
    WANT a2, 1
    WANT a4, 109
    WANT a5, 110
    WANT a6, 109
    addi s0, s0, -1
    bnez s0, 1b

    // 8: the walk of a store, an AMO, or an SC sets D. A load of the PTE behind it sees that.
    li t0, 8
    li s0, 10
    li s1, NO_D
    li s2, L0 + 16
    li s3, 0x80
1:  .irp op, sd, amo, sc
    ld a2, 0(s2)
    andi a2, a2, ~0x80
    sd a2, 0(s2)
    sfence.vma
    ld a2, 0(s1)
    ld a3, 0(s2)
    .ifc \op, sd
    sd a2, 40(s1)
    .endif
    .ifc \op, amo
    amoor.d a4, a2, (s1)
    .endif
    .ifc \op, sc
    lr.d a4, (s1)
    sc.d a5, a2, (s1)
    .endif
    ld a6, 0(s2)
    and a3, a3, s3
    bnez a3, fail
    and a6, a6, s3
    beqz a6, fail
    .endr
    addi s0, s0, -1
    bnez s0, 1b

    // 9
    li t0, 9
    li s0, 10
    li s1, NO_A
    li s2, L0 + 8
1:  .irp between, none, rr, tso
    ld a2, 0(s2)
    andi a2, a2, ~0xc0
    sd a2, 0(s2)
    sfence.vma
    ld a3, 64(s2)
    fence rw, rw
    ld a4, 0(s1)
    .ifc \between, rr
    fence r, r
    .endif
    .ifc \between, tso
    fence.tso
    .endif
    ld a6, 0(s2)
    WANT a4, 104
    andi a6, a6, 0xc0
    WANT a6, 0x40
    .endr
    addi s0, s0, -1
    bnez s0, 1b

    // 10
    li t0, 10
    li s0, 3
    li s1, PLAIN                // not with the place of L0 in the small TLB
    li s2, L0 + 32
    li s3, 7
    li s4, ((PHYS + 4 * 4096) >> 10) & 0xff   // byte 1 of the PTE
1:  .irp muls, 8, 16, 24, 32, 40, 48
    .irp kind, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11
    ld a2, 0(s2)
    andi a2, a2, ~0x80
    sd a2, 0(s2)
    fence
    sfence.vma s1
    ld t5, 0(s2)
    li t5, 1000
    fence rw, rw
    div t5, t5, s3
    div t5, t5, s3
    .rept \kind % 6
    addi t5, t5, 1
    .endr
    .if \kind < 6
    mul t4, t5, s3
    .endif
    sb s4, 1(s2)
    .irp r, a2, a3, a4, a5, a6, a7   // with both stores they fill the memory queue
    ld \r, 0(s2)
    .endr
    sd x0, 48(s1)
    .rept \muls
    mul t4, t5, s3
    .endr
    .irp r, a3, a4, a5, a6, a7
    or a2, a2, \r
    .endr
    andi a2, a2, 0x80
    beqz a2, 2f
    j fail
2:  ld a2, 0(s2)                // and for the next one it is
    andi a2, a2, 0x80
    bnez a2, 2f
    j fail
2:
    .endr
    .endr
    addi s0, s0, -1
    beqz s0, 2f
    j 1b
2:

    // 11
    li t0, 11
    li s0, 10
    li s1, PLAIN
    li s2, L0 + 32
    li s3, 7
    li s4, P0
    li s5, 1
    li s6, 0x5851f42d4c957f2d
1:  .irp other, 0, 1
    .irp later, 1, 3, 4, 5, 7
    ld a2, 0(s2)
    andi a2, a2, ~0x80
    sd a2, 0(s2)
    fence
    sfence.vma s1
    ld t5, 0(s2)
    mul s5, s5, s6
    addi s5, s5, 11
    srli a5, s5, 63             // 0 or 1: nobody can guess it
    li t5, 1000
    fence rw, rw
    div t5, t5, s3
    div t5, t5, s3
    and t3, t5, x0
    and t4, t5, x0
    .rept \later
    addi t3, t3, 0
    .endr
    .rept \later / 2
    addi t4, t4, 0
    .endr
    add t4, t4, s1
    .if \other
    add t3, t3, s4
    sd x0, 16(t3)               // a store to another page,
    .else
    add t3, t3, s1
    ld a3, 0(t3)                // or a load of the same one
    .endif
    div t6, a5, s3
    div t6, t6, s3
    add t6, t6, a5
    bnez t6, 2f
    sd x0, 48(t4)
2:  fence
    ld a2, 0(s2)
    srli a2, a2, 7
    andi a2, a2, 1
    add a2, a2, a5              // D, or no store
    WANT a2, 1
    .endr
    .endr
    addi s0, s0, -1
    beqz s0, 2f
    j 1b
2:
    li t0, 0

fail:                           // and pass, with 0
    li t1, EXIT
    sd t0, 0(t1)
1:  j 1b

// Both note the cause in s11 and go on behind the instruction, or in S at s9 if that
// is set. They use t1 only.
    .align 2
handler_s:
    csrr s11, scause
    csrr t1, sepc
    addi t1, t1, 4
    beqz s9, 1f
    li t1, 1 << 8
    csrs sstatus, t1
    mv t1, s9
1:  csrw sepc, t1
    sret
    .align 2
handler_m:
    csrr s11, mcause
    csrr t1, mepc
    addi t1, t1, 4
    csrw mepc, t1
    mret

    .align 12
u_code:
    .set k, 0
    .rept 24
    .balign 128
    mv a6, s1
    ecall
    .rept k
    addi a6, a6, 0
    .endr
    ld a7, 0(a6)
    j .
    .set k, k + 1
    .endr
    .align 12
